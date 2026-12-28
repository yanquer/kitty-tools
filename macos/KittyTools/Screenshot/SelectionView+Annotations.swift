// 框选遮罩里的标注（第五轮体检 H1 从 SelectionView.swift 拆出）：选中、复制、提交一笔、撤销 / 重做、改样式、删除。

import AppKit

extension SelectionView {
  // MARK: 标注

  var selected: Annotation? {
    selectedAnnotation.flatMap { id in annotations.first { $0.id == id } }
  }

  /// 样式栏显示的样式：输入中的文字 > 选中的标注 > 新标注用的
  var shownStyle: Annotation.Style { editor?.style ?? selected?.style ?? style }

  /// 标注层显示的：已有的（正在编辑的那条文字由输入框显示）+ 正在拖出来的
  func syncAnnotations() {
    let editing = editor?.id
    var shown = annotations.compactMap { value -> Annotation? in
      guard value.id == editing else { return value }
      if let editor, value.watermark != nil, case .text(_, let origin) = value.shape {
        var preview = value
        preview.shape = .text(editor.field.string, origin: origin)
        preview.style = editor.style
        return preview
      }
      if editor?.isCaption == true {
        var base = value
        base.caption = nil
        return base
      }
      return nil
    }
    if let draft { shown.append(draft) }
    annotationCanvas?.annotations = shown
    refresh()
  }

  /// 最上面那条被点中的标注（按画的层次，见 Annotation.topmost）
  func annotation(at point: CGPoint) -> Annotation? {
    Annotation.topmost(in: annotations, at: point)
  }

  /// 按在选中标注的哪个手柄上（半径 7 内最近的，point 是手柄的位置）：按下时比选区边优先，两者叠在一起时拖的是标注
  func annotationHandle(at point: CGPoint) -> (
    annotation: Annotation, handle: Annotation.Handle, point: CGPoint
  )? {
    guard selectedItems.count <= 1, editor == nil, let selected else { return nil }
    let distance = { (grip: (Annotation.Handle, CGPoint)) in
      hypot(grip.1.x - point.x, grip.1.y - point.y)
    }
    return selected.handles.filter { distance($0) <= 7 }.min { distance($0) < distance($1) }
      .map { (selected, $0.0, $0.1) }
  }

  /// 换掉同 id 的那条（拖动、改大小时跟手，撤销在松手时记）
  func replace(_ annotation: Annotation) {
    guard let index = annotations.firstIndex(where: { $0.id == annotation.id }) else { return }
    annotations[index] = annotation
  }

  /// 正拖着标注（画、挪、改大小）：撤销 / 重做 / 删除 / 复制 / 方向键挪标注都不响应。松手时要按按下前的样子记一步撤销，
  /// 中途改了标注列表，撤销栈和松手时的那一步就对不上了
  var isDraggingAnnotation: Bool {
    if eraseBefore != nil { return true }
    // 连击的第二下按着：看拖开了是哪种
    let current = if case .doublePress(_, _, let then)? = drag { Drag?.some(then) } else { drag }
    switch current {
    case .annotate?, .moveAnnotation?, .resizeAnnotation?, .groupMove?, .marquee?: return true
    default: return false
    }
  }

  /// ⌘D：选中的标注复制一份，往右下偏 12（原点左下，y 是 −12），选中副本
  func duplicateSelected() {
    guard !isDraggingAnnotation, !selectedItems.isEmpty else { return }
    let copies = Annotation.duplicateGroup(
      selectedItems, offset: CGSize(width: 12, height: -12), existing: annotations)
    commit(annotations + copies)
    selectAnnotations(Set(copies.map(\.id)))
  }

  /// 一次拖动（挪、改大小、⌥ 复制、放序号）松手时记一步撤销；没变不记
  func recordUndo(from before: [Annotation]) {
    guard annotations != before else { return }
    undoStack.append(before)
    redoStack = []
    refresh()
  }

  /// 再按一次同一个工具就收起（回到拖动平移选区）；选上时读这个工具上次的样式
  func choose(_ next: Annotation.Tool) {
    finishEraseStroke()
    erasing = false
    endEditing()
    pickingColor = false  // 换工具就不取色了
    let chosen = tool == next ? nil : next
    // 先换样式再换工具：托盘换工具那一下拿到的就是这个工具的样式（反过来色点先显示旧样式、再弹一下）
    if let chosen { style = Annotation.Style.remembered(for: chosen, in: styleDefaults) }
    tool = chosen
    selectedAnnotation = nil
    refreshCursor()
    announce(
      chosen.map { String(localized: "\($0.title)工具") } ?? String(localized: "已收起工具"))
  }

  /// 改了标注就记一步撤销（没变不记）
  func commit(_ next: [Annotation]) {
    guard next != annotations else { return }
    undoStack.append(annotations)
    redoStack = []
    annotations = next
  }

  func undo() {
    guard !isDraggingAnnotation else { return }
    endEditing()
    guard let previous = undoStack.popLast() else { return NSSound.beep() }
    redoStack.append(annotations)
    annotations = previous
    if selected == nil { selectedAnnotation = nil }
  }

  func redo() {
    guard !isDraggingAnnotation else { return }
    endEditing()
    guard let next = redoStack.popLast() else { return NSSound.beep() }
    undoStack.append(annotations)
    annotations = next
    if selected == nil { selectedAnnotation = nil }
  }

  /// 改颜色 / 粗细 / 选项：作用于正在输入的文字、选中的标注（修旧版改样式不作用于选中项，#47）或当前工具的新标注，
  /// 并记成那个工具的样式（Prefs.screenshotToolStyles）
  func restyle(_ change: (inout Annotation.Style) -> Void) {
    hudMenu?.dismiss()  // 点托盘也是点在菜单外面：同点栏上的按钮，先收菜单
    finishSizeEditing(commit: true)  // 输入着尺寸点了托盘：点别处提交
    if var editor {
      change(&editor.style)
      self.editor = editor
      apply(editor.style, to: editor.field)
      layoutEditor()
      if annotations.contains(where: { $0.id == editor.id && $0.watermark != nil }) {
        syncAnnotations()
      }
      if !editor.isCaption,
        !annotations.contains(where: { $0.id == editor.id && $0.watermark != nil })
      {
        remember(editor.style, for: .text)
      }
    } else if !selectedItems.isEmpty {
      let ids = Set(selectedItems.map(\.id))
      let next = Annotation.restyled(
        annotations, ids: ids, colorOnly: selectionMix.mixedTools, change: change)
      commit(next)
      if let selected, selected.watermark == nil { remember(selected.style, for: selected.tool) }
    } else if let tool {
      var changed = style
      change(&changed)
      remember(changed, for: tool)
    }
    refresh()
  }

  /// 记住这个工具的样式；是当前工具的话新标注也用它
  private func remember(_ changed: Annotation.Style, for owner: Annotation.Tool) {
    Annotation.Style.remember(changed, for: owner, in: styleDefaults)
    if owner == tool { style = changed }
  }

  func deleteSelected() {
    guard !isDraggingAnnotation else { return }
    let ids = Set(selectedItems.map(\.id))
    guard !ids.isEmpty else { return }
    selectAnnotations([])
    commit(annotations.filter { !ids.contains($0.id) })
  }

  func toggleWatermarkMenu(from button: NSView, angle: Bool) {
    guard let value = selected?.watermark else { return }
    let label = angle ? "水印角度" : "水印透明度"
    if closesMenu(label) { return }
    present(
      .watermarkValues(current: value, angle: angle) { [weak self] picked in
        self?.restyleWatermark { if angle { $0.angle = picked } else { $0.opacity = picked } }
      }, anchor: button.convert(button.bounds, to: self))
  }

  /// 标注剪贴板只在截图编辑且手势结束后操作。
  var canUseAnnotationClipboard: Bool {
    annotates && isAdjusting && drag == nil && eraseBefore == nil && editor == nil
      && !sizeField.isEditing && !pickingColor && !translating
  }

  func toggleAnnotationClipboardMenu() {
    if closesMenu(HUDMenu.annotationClipboardLabel) { return }
    guard let button = toolbar?.button(for: .annotationClipboard) else { return }
    let menu = HUDMenu.annotationClipboard(
      canCopy: canUseAnnotationClipboard && AnnotationClipboard.canCopy(selectedItems),
      canPaste: canUseAnnotationClipboard && annotationClipboard.hasContent
    ) { [weak self] action in self?.useAnnotationClipboard(action) }
    present(menu, anchor: button.convert(button.bounds, to: self))
  }

  func useAnnotationClipboard(_ action: AnnotationClipboard.Action) {
    guard canUseAnnotationClipboard, let selection else { return }
    let message: String
    switch action {
    case .copy:
      let count = annotationClipboard.copy(selectedItems)
      message = count == 0 ? "请先选择可复制的标注" : "已复制 \(count) 条标注"
    case .paste:
      let copies = annotationClipboard.paste(in: selection, existing: annotations)
      if !copies.isEmpty {
        commit(annotations + copies)
        selectAnnotations(Set(copies.map(\.id)))
      }
      message = copies.isEmpty ? "请先复制标注" : "已粘贴 \(copies.count) 条标注"
    }
    flashHint([message])
    announce(message)
  }

  func finishEraseStroke() {
    guard let before = eraseBefore else { return }
    eraseBefore = nil
    erasePoint = nil
    recordUndo(from: before)
  }

  func chooseEraser() {
    finishEraseStroke()
    endEditing()
    pickingColor = false
    tool = nil
    selectedAnnotation = nil
    erasing.toggle()
    clickSelected = nil
    toolbar?.setEraserSelected(erasing)
    refreshCursor()
    announce(erasing ? "对象橡皮擦，拖过删除整条标注" : "已收起对象橡皮擦")
  }

  func erase(to point: CGPoint) {
    let from = erasePoint ?? point
    annotations.removeAll { $0.intersectsEraser(from: from, to: point) }
    erasePoint = point
  }

  func selectAnnotations(_ ids: Set<UUID>, preferred: UUID? = nil) {
    let live = annotations.filter { ids.contains($0.id) }
    selectedAnnotation =
      preferred.flatMap { id in live.contains { $0.id == id } ? id : nil } ?? live.first?.id
    extraSelected = Set(live.map(\.id)).subtracting(selectedAnnotation.map { [$0] } ?? [])
  }

  func toggleSelection(_ id: UUID) {
    var ids = Set(selectedItems.map(\.id))
    if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
    selectAnnotations(ids, preferred: selectedAnnotation)
    announce("已选择 \(ids.count) 条标注")
  }

  func addWatermark() {
    guard isAdjusting, !isDraggingAnnotation, let selection else { return }
    endEditing()
    let value = Annotation.watermark(in: selection)
    commit(annotations + [value])
    selectedAnnotation = value.id
    beginEditing(at: CGPoint(x: selection.minX + 16, y: selection.maxY - 16), existing: value)
  }

  func restyleWatermark(_ change: (inout Annotation.Watermark) -> Void) {
    guard !isDraggingAnnotation else { return }
    endEditing()
    guard selectedItems.count == 1, let selected, var value = selected.watermark else { return }
    change(&value)
    var next = selected
    next.watermark = value
    commit(annotations.map { $0.id == next.id ? next : $0 })
    refresh()
  }

  func editCaption() {
    guard canEditCaption, let selected else { return }
    beginEditing(at: selected.captionOrigin, captionHost: selected)
  }
}
