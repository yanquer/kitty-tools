// 录屏讲解工具箱：固定单行工具栏与指向触发控件的参数气泡，两个窗口均排除在成片之外。

import AppKit
import OSLog

/// 录制控制条旁的紧凑工具箱，复用截图色点与线宽控件，状态由画板单向同步。
final class RecordingToolsBar: NSView, NSWindowDelegate {
  let panel: NSPanel
  let optionsPanel: NSPanel
  var onDismissOptions: () -> Void = {}
  var onAction: (RecordingTools.Action) -> Void = { _ in }
  private let isPresentation: Bool
  private var boardButton: ToggleButton?
  private var whiteboard = false
  private let actions = HUDBar(radius: Style.Radius.panel, height: 40, blending: .behindWindow)
  private let highlight = CALayer()
  private let body = HUDBar(radius: Style.Radius.panel, height: 40, blending: .behindWindow)
  private let parameterBar = HUDBar(radius: Style.Radius.card, height: 34, blending: .behindWindow)
  private let parameterRoot = NSView()
  private let tip = CAShapeLayer()
  private let dragHandle = BarGrip(frame: .zero)
  private var foldButton: BarButton!
  private var expandedControls: [NSView] = []
  private(set) var isCollapsed = false
  private var options: NSStackView { parameterBar.stack }
  private var modes: [RecordingTools.Mode: BarButton] = [:]
  private var focuses: [RecordingTools.Focus: ToggleButton] = [:]
  private var colors: [Swatch] = []
  private var weights: [Swatch] = []
  private var sizes: [BarButton] = []
  private var undo: BarButton!
  private var clear: BarButton!
  private var currentFocus = RecordingTools.Focus.off
  private var currentMode = RecordingTools.Mode.pointer
  private var optionsTarget: OptionsTarget?
  private var dismissalMonitors: [Any] = []
  private enum OptionsTarget: Equatable {
    case tool(RecordingTools.Mode)
    case focus(RecordingTools.Focus)
  }
  private var shownOptions: [Bool] = []
  private var draggedOrigin: CGPoint?
  private var controlFrame: CGRect?
  private var visibleFrame: CGRect?
  private var isPlacing = false
  private(set) var isShown = false
  private var isBubbleShown = false
  private var toolbarMotionID = 0
  private var bubbleMotionID = 0
  private var parameterAnchor = CGPoint.zero
  private var displayedOptionsTarget: OptionsTarget?
  private var closesAfterHide = false
  static let visibilityAnimationKey = "recording-tools-visibility"
  private static let margin: CGFloat = 16

  /// 只构建工具窗口，present 才上屏；所有按钮不拿第一响应者。
  init(presentation: Bool = false) {
    isPresentation = presentation
    panel = NSPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: true)
    optionsPanel = NSPanel(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    super.init(frame: .zero)
    wantsLayer = true
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 3)
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.isMovableByWindowBackground = true
    panel.allowsToolTipsWhenApplicationIsInactive = true
    panel.contentView = self
    addSubview(body)
    addSubview(actions)
    body.installHighlight(highlight)
    makeTools()
    makeOptions()
    makeBubble()
    update(RecordingTools(), escapes: false)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel(isPresentation ? "演示画布工具" : "录屏讲解工具")
    panel.delegate = self
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 主行按操作、画图、鼠标效果、撤销清空与关闭分组，焦点按钮再次点击即关闭效果。
  private func makeTools() {
    dragHandle.wantsLayer = true
    dragHandle.toolTip = "拖动工具栏"
    dragHandle.setAccessibilityElement(true)
    dragHandle.setAccessibilityRole(.image)
    dragHandle.setAccessibilityLabel("拖动工具栏")
    foldButton = barButton(
      NSImage(systemSymbolName: "chevron.left", accessibilityDescription: nil)!,
      tip: "折叠工具栏", action: #selector(foldClicked))
    expandedControls = RecordingTools.Mode.allCases.map { mode in
      let button = barButton(
        NSImage(systemSymbolName: mode.symbol, accessibilityDescription: nil) ?? NSImage(),
        tip: mode.title, action: #selector(modeClicked(_:)))
      button.tag = mode.rawValue
      modes[mode] = button
      return button
    }
    expandedControls.append(makeWhiteboardButton())
    var views: [NSView] = []
    for mode in [RecordingTools.Focus.halo, .spotlight] {
      let button = ToggleButton()
      button.tag = mode.rawValue
      button.target = self
      button.action = #selector(focusClicked(_:))
      focuses[mode] = button
      views.append(button)
    }
    undo = barButton(
      NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)!,
      tip: "撤销上一条标注", action: #selector(undoClicked))
    clear = barButton(
      NSImage(systemSymbolName: "trash", accessibilityDescription: nil)!,
      tip: "清空笔迹", action: #selector(clearClicked))
    clear.contentTintColor = Style.HUD.danger
    let close = barButton(
      NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)!,
      tip: isPresentation ? "结束演示" : "关闭并清空画板，继续录屏", action: #selector(closeClicked))
    views += [barSeparator(), undo, clear, close]
    actions.install(views)
    rebuildToolbar()
  }

  /// 录屏与独立演示使用同一白板开关。
  private func makeWhiteboardButton() -> NSView {
    let button = ToggleButton()
    button.target = self
    button.action = #selector(whiteboardClicked)
    boardButton = button
    setWhiteboard(false)
    return button
  }

  /// 同步白板选择状态与可访问性文案。
  func setWhiteboard(_ enabled: Bool) {
    whiteboard = enabled
    boardButton?.show("rectangle.inset.filled", on: enabled, animated: false)
    boardButton?.describe = { enabled ? "关闭白板，返回桌面标注" : "白板" }
    boardButton?.setAccessibilityValue(enabled ? "已开启" : "已关闭")
  }

  /// 白板状态由所属演示会话统一管理。
  @objc private func whiteboardClicked() { onAction(.whiteboard(!whiteboard)) }

  /// 两种布局共享拖动把手和折叠按钮，普通工具在展开状态挂回同一套控件。
  private func rebuildToolbar() {
    for view in body.stack.arrangedSubviews { view.removeFromSuperview() }
    body.install([dragHandle, foldButton] + (isCollapsed ? [] : expandedControls))
    actions.isHidden = isCollapsed
    updateFoldButton()
    arrange()
    body.layoutSubtreeIfNeeded()
    if !isCollapsed { body.moveHighlight(highlight, to: modes[currentMode], wasSelected: false) }
    highlight.isHidden = isCollapsed
  }

  /// 折叠按钮以同一位置切换方向，紧凑状态的提示包含当前工具。
  private func updateFoldButton() {
    foldButton.image = NSImage(
      systemSymbolName: isCollapsed ? "chevron.right" : "chevron.left",
      accessibilityDescription: nil)
    foldButton.toolTip = isCollapsed ? "展开工具栏（当前\(currentMode.title)）" : "折叠工具栏"
    foldButton.setAccessibilityLabel(isCollapsed ? "展开工具栏" : "折叠工具栏")
    foldButton.setAccessibilityValue(isCollapsed ? "已折叠，当前\(currentMode.title)" : "已展开")
  }

  /// 折叠只调整工具栏占用，当前工具可继续使用，位置按本次交互的左边缘保持。
  func setCollapsed(_ collapsed: Bool) {
    guard !closesAfterHide, collapsed != isCollapsed else { return }
    let origin = panel.frame.origin
    isCollapsed = collapsed
    if controlFrame != nil { draggedOrigin = origin }
    if collapsed { dismissOptions() }
    rebuildToolbar()
    if let anchor = controlFrame, let visible = panel.screen?.visibleFrame ?? visibleFrame {
      arrange(anchor: anchor, visible: visible)
    }
    if isShown { setSurfaceShown(true, parameters: false, replay: true) }
  }

  /// 点击折叠或展开，复用已有显隐弹出动效。
  @objc private func foldClicked() { setCollapsed(!isCollapsed) }

  /// 参数复用截图的颜色、线宽色点和空心范围圆，由气泡按触发工具组合。
  private func makeOptions() {
    colors = Annotation.Palette.allCases.map { color in
      let button = Swatch(fill: color.color, diameter: 14, outlined: true, label: "\(color.title)色")
      button.tag = color.rawValue
      button.target = self
      button.action = #selector(colorClicked(_:))
      return button
    }
    weights = Annotation.Weight.allCases.map { weight in
      let button = Swatch(
        fill: Style.HUD.text, diameter: [4, 7, 10][weight.rawValue], outlined: false,
        label: "线宽：\(weight.title)")
      button.tag = weight.rawValue
      button.target = self
      button.action = #selector(weightClicked(_:))
      return button
    }
    sizes = Annotation.Weight.allCases.map { size in
      let title = ["小", "中", "大"][size.rawValue]
      let button = barButton(
        NSImage(systemSymbolName: "circle", accessibilityDescription: nil)!,
        tip: "焦点范围：\(title)", action: #selector(sizeClicked(_:)),
        size: CGSize(width: 26, height: 26))
      button.tag = size.rawValue
      button.symbolConfiguration = .init(pointSize: [8, 12, 16][size.rawValue], weight: .medium)
      return button
    }
    options.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
  }

  /// 气泡使用独立的普通 NSPanel，箭头与参数面板共同指向触发控件，永不拿键盘。
  private func makeBubble() {
    optionsPanel.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
    optionsPanel.collectionBehavior = panel.collectionBehavior
    optionsPanel.isOpaque = false
    optionsPanel.backgroundColor = .clear
    optionsPanel.hasShadow = false
    optionsPanel.hidesOnDeactivate = false
    optionsPanel.isReleasedWhenClosed = false
    optionsPanel.animationBehavior = .none
    optionsPanel.allowsToolTipsWhenApplicationIsInactive = true
    parameterRoot.wantsLayer = true
    tip.fillColor = Style.HUD.solidFill.cgColor
    parameterRoot.layer?.addSublayer(tip)
    parameterRoot.addSubview(parameterBar)
    optionsPanel.contentView = parameterRoot
    parameterRoot.setAccessibilityElement(true)
    parameterRoot.setAccessibilityRole(.group)
    parameterRoot.setAccessibilityLabel(isPresentation ? "演示工具参数" : "录屏工具参数")
  }

  /// 同步选择状态，操作说明保留在工具提示和无障碍帮助中。
  func update(_ state: RecordingTools, escapes: Bool) {
    if state.mode != currentMode, state.isDrawing {
      optionsTarget = .tool(state.mode)
    } else if state.focus != currentFocus, state.focus != .off {
      optionsTarget = .focus(state.focus)
    }
    if state.mode != currentMode && !isCollapsed {
      body.moveHighlight(highlight, to: modes[state.mode], wasSelected: true)
    }
    if state.isWhiteboard != whiteboard { setWhiteboard(state.isWhiteboard) }
    currentMode = state.mode
    currentFocus = state.focus
    if isCollapsed { optionsTarget = nil }
    updateFoldButton()
    if case .tool(let tool) = optionsTarget, state.mode != tool { optionsTarget = nil }
    if case .focus(let focus) = optionsTarget, state.focus != focus { optionsTarget = nil }
    let exitHint = escapes ? "Esc 返回操作窗口" : "点箭头返回操作窗口"
    for (mode, button) in modes {
      let selected = state.mode == mode
      button.contentTintColor = selected ? Style.Shot.onAccent : Style.HUD.text
      button.showsHover = !selected
      button.setAccessibilityValue(selected ? "已选择" : "未选择")
      let description = mode.title + (selected && state.isDrawing ? "（\(exitHint)）" : "")
      button.toolTip = description
      button.setAccessibilityLabel(description)
    }
    for (mode, button) in focuses {
      let selected = state.focus == mode
      button.show(mode.symbol, on: selected, animated: false)
      button.showsHover = !selected
      button.layer?.backgroundColor = selected ? Style.HUD.selectedFill.cgColor : nil
      button.setAccessibilityValue(selected ? "已开启" : "已关闭")
      let description = "\(mode.title)：\(selected ? "开，再点关闭" : "关")"
      button.describe = { description }
    }
    for button in colors {
      button.setChosen(button.tag == state.style.color.rawValue, animated: false)
    }
    for button in weights {
      button.setChosen(button.tag == state.style.weight.rawValue, animated: false)
    }
    for button in sizes {
      let selected = button.tag == state.focusSize.rawValue
      button.showsHover = !selected
      button.contentTintColor = selected ? Style.Shot.accent : Style.HUD.text
      button.layer?.backgroundColor = selected ? Style.HUD.selectedFill.cgColor : nil
      button.setAccessibilityValue(selected ? "已选择" : "未选择")
    }
    undo.isEnabled = state.canUndo
    clear.isEnabled = state.canUndo
    setAccessibilityHelp(
      state.isDrawing
        ? "\(state.mode.title)，\(exitHint)"
        : (isPresentation ? "操作窗口，使用关闭按钮结束演示" : "操作窗口，标注会录入视频"))
    arrangeOptions()
    arrange()
  }

  /// 仅在参数种类变化时重排，改变颜色和线宽时保留正在跟踪的按钮。
  private func arrangeOptions() {
    guard optionsTarget != nil else { return hideOptionsWindow() }
    let shown: [Bool]
    switch optionsTarget {
    case .tool: shown = [true, true, false]
    case .focus(.halo): shown = [true, false, true]
    case .focus(.spotlight): shown = [false, false, true]
    default: shown = [false, false, false]
    }
    guard shown != shownOptions else { return }
    shownOptions = shown
    for view in options.arrangedSubviews { view.removeFromSuperview() }
    let groups: [[NSView]] = [
      shown[0] ? colors : [], shown[1] ? weights : [], shown[2] ? sizes : [],
    ]
    for group in groups where !group.isEmpty {
      if !options.arrangedSubviews.isEmpty { options.addArrangedSubview(barSeparator()) }
      group.forEach(options.addArrangedSubview)
    }
    if options.arrangedSubviews.isEmpty {
      optionsTarget = nil
      hideOptionsWindow()
    } else {
      parameterBar.fit()
    }
  }

  /// 主工具行始终保持同样尺寸，参数气泡使用独立窗口。
  private func arrange() {
    body.frame.origin = CGPoint(x: Self.margin, y: Self.margin)
    actions.frame.origin = CGPoint(x: body.frame.maxX + 6, y: Self.margin)
    let end = isCollapsed ? body.frame.maxX : actions.frame.maxX
    frame.size = CGSize(width: end + Self.margin, height: 40 + Self.margin * 2)
  }

  var hasOptions: Bool { optionsTarget != nil }

  /// 手动摆过的工具栏使用自身所在屏幕，参数变化时保持本次录制中的位置。
  var draggedScreen: NSScreen? { draggedOrigin == nil ? nil : panel.screen }

  /// 将主栏与气泡摆到屏幕坐标，不显示窗口，供实际呈现和屏外验证共用。
  func arrange(anchor: CGRect, visible: CGRect) {
    controlFrame = anchor
    visibleFrame = visible
    isPlacing = true
    panel.setFrame(
      RecordingTools.frame(
        size: frame.size, anchor: anchor, visible: visible, dragged: draggedOrigin), display: false)
    isPlacing = false
    arrangeBubble(avoiding: anchor, visible: visible)
    panel.invalidateCursorRects(for: self)
  }

  /// 主栏移动后，气泡重新定位到原来的触发按钮。
  private func arrangeBubble(avoiding anchor: CGRect, visible: CGRect) {
    guard hasOptions, let button = optionsAnchor else { return }
    body.layoutSubtreeIfNeeded()
    actions.layoutSubtreeIfNeeded()
    let local = button.convert(button.bounds, to: self)
    let source = CGRect(
      x: panel.frame.minX + local.minX, y: panel.frame.minY + body.frame.midY - 16,
      width: button.bounds.width, height: 32)
    let placement = RecordingTools.bubble(
      size: parameterBar.frame.size, anchor: source, visible: visible, avoiding: anchor)
    optionsPanel.setFrame(placement.frame, display: false)
    parameterRoot.frame = CGRect(origin: .zero, size: placement.frame.size)
    parameterBar.frame.origin = CGPoint(
      x: RecordingTools.bubbleMargin,
      y: RecordingTools.bubbleMargin + (placement.pointsUp ? 0 : RecordingTools.bubbleArrowHeight))
    updateTip(placement)
  }

  /// 按钮继续接收点击，其余栏内区域由根视图接收拖动，沿用录制 HUD 的原生拖动方式。
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit == nil || hit is NSButton ? hit : self
  }

  /// 非激活窗口中的第一次点击即可拖动。
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// 把手显示拖动光标，位置跟随主栏的实际布局。
  override func resetCursorRects() {
    super.resetCursorRects()
    addCursorRect(dragHandle.convert(dragHandle.bounds, to: self), cursor: .openHand)
  }

  /// 原生拖动保持前台应用，松手后夹回所在屏幕的可见区。
  override func mouseDown(with event: NSEvent) {
    NSCursor.closedHand.push()
    defer { NSCursor.pop() }
    layer?.removeAnimation(forKey: Self.visibilityAnimationKey)
    if isBubbleShown { parameterRoot.layer?.removeAnimation(forKey: Self.visibilityAnimationKey) }
    let before = panel.frame.origin
    panel.performDrag(with: event)
    guard panel.frame.origin != before else { return }
    draggedOrigin = panel.frame.origin
    if let anchor = controlFrame, let visible = panel.screen?.visibleFrame ?? visibleFrame {
      arrange(anchor: anchor, visible: visible)
    }
  }

  /// 拖动过程中连续保存位置，并让已经打开的气泡跟随按钮移动。
  func windowDidMove(_ notification: Notification) {
    guard !isPlacing, let anchor = controlFrame,
      let visible = panel.screen?.visibleFrame ?? visibleFrame
    else { return }
    draggedOrigin = panel.frame.origin
    arrangeBubble(avoiding: anchor, visible: visible)
  }

  /// 箭头使用圆弧过渡，尖端对准触发控件，靠屏幕边缘时只移动气泡主体。
  private func updateTip(_ placement: RecordingTools.BubblePlacement) {
    let x = placement.tipX
    let edge = placement.pointsUp ? parameterBar.frame.maxY : parameterBar.frame.minY
    let direction: CGFloat = placement.pointsUp ? 1 : -1
    let path = RecordingTools.bubbleTip(at: CGPoint(x: x, y: edge), pointsUp: placement.pointsUp)
    parameterAnchor = CGPoint(x: x, y: edge + direction * RecordingTools.bubbleArrowHeight)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    tip.contentsScale = optionsPanel.backingScaleFactor
    tip.path = path
    CATransaction.commit()
  }

  private var optionsAnchor: NSButton? {
    switch optionsTarget {
    case .tool(let mode): modes[mode]
    case .focus(let focus): focuses[focus]
    case nil: nil
    }
  }

  /// 贴着录制控制条显示主栏，参数气泡跟随本次点击的按钮，两个窗口均不激活应用。
  func present(anchor: CGRect, visible: CGRect) {
    guard !closesAfterHide else { return }
    arrange(anchor: anchor, visible: visible)
    panel.orderFrontRegardless()
    setSurfaceShown(true, parameters: false)
    guard hasOptions else { return hideOptionsWindow() }
    let appearing = !isBubbleShown
    let changed = displayedOptionsTarget != optionsTarget
    optionsPanel.orderFrontRegardless()
    setSurfaceShown(true, parameters: true, replay: changed)
    displayedOptionsTarget = optionsTarget
    if appearing { monitorOutsideClicks() }
  }

  /// 气泡打开时才安装被动鼠标监听，点到其他位置只收气泡，原点击继续传递。
  private func monitorOutsideClicks() {
    guard dismissalMonitors.isEmpty else { return }
    let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
      MainActor.assumeIsolated { self?.dismissOptionsIfOutside(at: NSEvent.mouseLocation) }
    }
    let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
      MainActor.assumeIsolated { self?.dismissOptionsIfOutside(at: NSEvent.mouseLocation) }
      return event
    }
    dismissalMonitors = [global, local].compactMap { $0 }
    if dismissalMonitors.count != 2 {
      Log.record.error(
        "录屏参数气泡点外收起监听未全部建立 window=\(self.optionsPanel.windowNumber) installed=\(self.dismissalMonitors.count)"
      )
    }
  }

  /// 点击主栏或参数区域继续操作，其他位置收起参数气泡。
  func dismissOptionsIfOutside(at point: CGPoint) {
    guard !panel.frame.contains(point), !optionsPanel.frame.contains(point) else { return }
    dismissOptions()
  }

  /// 收起参数并通知会话更新临时 Esc，画板模式与已有笔迹保持当前状态。
  func dismissOptions() {
    guard hasOptions else { return }
    optionsTarget = nil
    hideOptionsWindow()
    onDismissOptions()
  }

  /// 收走气泡并成对卸载鼠标监听，模型同步时不反向发送状态回调。
  private func hideOptionsWindow(animated: Bool = true) {
    dismissalMonitors.forEach(NSEvent.removeMonitor)
    dismissalMonitors = []
    setSurfaceShown(false, parameters: true, animated: animated)
  }

  /// 收起主栏和参数气泡。
  func hide(animated: Bool = true) {
    setSurfaceShown(false, parameters: false, animated: animated)
    let hadOptions = hasOptions
    optionsTarget = nil
    hideOptionsWindow(animated: animated)
    if hadOptions { onDismissOptions() }
  }

  /// 结束时立即停止交互，显示过的窗口渐隐后释放，强制收尾则当场拆开引用。
  func close(animated: Bool = true) {
    if closesAfterHide, animated { return }
    closesAfterHide = true
    onDismissOptions = {}
    onAction = { _ in }
    let fading =
      animated && (isShown || layer?.animation(forKey: Self.visibilityAnimationKey) != nil)
    hide(animated: fading)
    if !fading { releaseContent() }
  }

  /// 动画结束或立即收尾时，拆开窗口和内容的相互持有关系。
  private func releaseContent() {
    toolbarMotionID += 1
    bubbleMotionID += 1
    layer?.removeAnimation(forKey: Self.visibilityAnimationKey)
    parameterRoot.layer?.removeAnimation(forKey: Self.visibilityAnimationKey)
    panel.orderOut(nil)
    optionsPanel.orderOut(nil)
    removeFromSuperview()
    panel.contentView = nil
    optionsPanel.contentView = nil
  }

  /// 构造与 Whisker 一致的弹出、渐显和渐隐动画，减弱动态效果时仅改变透明度。
  static func visibilityAnimation(
    show: Bool, anchor: CGPoint, rise: CGFloat, from layer: CALayer? = nil, reduced: Bool
  ) -> CAAnimationGroup {
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = layer?.opacity ?? (show ? 0 : 1)
    fade.toValue = show ? 1 : 0
    fade.duration = reduced ? 0.2 : (show ? Style.fadeIn : Style.fadeOut)
    fade.timingFunction = CAMediaTimingFunction(
      name: reduced ? .easeInEaseOut : (show ? .easeOut : .easeIn))
    var animations: [CAAnimation] = [fade]
    if show, !reduced,
      let grow = Style.Motion.pop.caAnimation(keyPath: "transform", reduced: false, bounce: 0.18)
        as? CABasicAnimation
    {
      var collapsed = CATransform3DMakeTranslation(-anchor.x, -anchor.y, 0)
      collapsed = CATransform3DConcat(collapsed, CATransform3DMakeScale(0.94, 0.94, 1))
      collapsed = CATransform3DConcat(
        collapsed, CATransform3DMakeTranslation(anchor.x, anchor.y + rise, 0))
      grow.fromValue = NSValue(caTransform3D: layer?.transform ?? collapsed)
      grow.toValue = NSValue(caTransform3D: CATransform3DIdentity)
      animations.append(grow)
    }
    let group = CAAnimationGroup()
    group.animations = animations
    group.duration = animations.map(\.duration).max() ?? fade.duration
    return group
  }

  /// 管理两个表面的动画目标与收尾，失效的旧回调不能关闭重新打开的窗口。
  func setSurfaceShown(_ show: Bool, parameters: Bool, animated: Bool = true, replay: Bool = false)
  {
    guard !show || !closesAfterHide else { return }
    let previous = parameters ? isBubbleShown : isShown
    guard show != previous || replay || !animated else { return }
    if parameters {
      isBubbleShown = show
      bubbleMotionID += 1
    } else {
      isShown = show
      toolbarMotionID += 1
    }
    let generation = parameters ? bubbleMotionID : toolbarMotionID
    let window = parameters ? optionsPanel : panel
    let root: NSView = parameters ? parameterRoot : self
    window.ignoresMouseEvents = !show
    guard let layer = root.layer else {
      root.isHidden = !show
      if !show { window.orderOut(nil) }
      return
    }
    let interrupted = layer.animation(forKey: Self.visibilityAnimationKey) != nil
    let from =
      replay || (show && !interrupted) ? nil : (layer.presentation() ?? (show ? nil : layer))
    let heldTransform = from?.transform ?? CATransform3DIdentity
    let above = controlFrame.map { panel.frame.midY > $0.midY } ?? true
    let anchor =
      parameters
      ? parameterAnchor : CGPoint(x: bounds.midX, y: above ? body.frame.minY : body.frame.maxY)
    let animation = Self.visibilityAnimation(
      show: show, anchor: anchor, rise: anchor.y < root.bounds.midY ? -6 : 6,
      from: from, reduced: Style.reduceMotion)
    layer.removeAnimation(forKey: Self.visibilityAnimationKey)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    root.isHidden = false
    layer.opacity = show ? 1 : 0
    layer.transform = show ? CATransform3DIdentity : heldTransform
    if animated {
      CATransaction.setCompletionBlock { [weak self, weak root, weak window] in
        MainActor.assumeIsolated {
          guard let self,
            (parameters ? self.bubbleMotionID : self.toolbarMotionID) == generation,
            !(parameters ? self.isBubbleShown : self.isShown)
          else { return }
          root?.isHidden = true
          window?.orderOut(nil)
          root?.layer?.transform = CATransform3DIdentity
          if !parameters, self.closesAfterHide { self.releaseContent() }
        }
      }
      layer.add(animation, forKey: Self.visibilityAnimationKey)
    } else if !show {
      root.isHidden = true
      window.orderOut(nil)
      layer.transform = CATransform3DIdentity
    }
    CATransaction.commit()
  }

  /// 返回画图工具按钮供屏外测试核对选择和回调。
  func button(for mode: RecordingTools.Mode) -> NSButton? { modes[mode] }
  /// 返回两种会话共用的白板按钮。
  func whiteboardButton() -> NSButton? { boardButton }

  /// 返回鼠标效果按钮，关闭状态由再次点击当前效果表达。
  func focusButton(for focus: RecordingTools.Focus) -> NSButton? { focuses[focus] }
  /// 选择画图工具或操作窗口。
  @objc private func modeClicked(_ sender: NSButton) {
    guard let mode = RecordingTools.Mode(rawValue: sender.tag) else { return }
    optionsTarget = mode == .pointer || optionsTarget == .tool(mode) ? nil : .tool(mode)
    onAction(.mode(mode))
  }
  /// 再次点击已开启的鼠标效果时关闭。
  @objc private func focusClicked(_ sender: NSButton) {
    guard let focus = RecordingTools.Focus(rawValue: sender.tag) else { return }
    let next: RecordingTools.Focus = currentFocus == focus ? .off : focus
    optionsTarget = next == .off ? nil : .focus(next)
    if next == .off { hideOptionsWindow() }
    onAction(.focus(next))
  }
  /// 调整后续笔迹与跟随光圈的颜色。
  @objc private func colorClicked(_ sender: NSButton) {
    guard let color = Annotation.Palette(rawValue: sender.tag) else { return }
    onAction(.color(color))
  }
  /// 调整后续笔迹的线宽。
  @objc private func weightClicked(_ sender: NSButton) {
    guard let weight = Annotation.Weight(rawValue: sender.tag) else { return }
    onAction(.weight(weight))
  }
  /// 调整鼠标效果的范围。
  @objc private func sizeClicked(_ sender: NSButton) {
    guard let size = Annotation.Weight(rawValue: sender.tag) else { return }
    onAction(.radius(size))
  }
  /// 撤销上一条标注。
  @objc private func undoClicked() { onAction(.undo) }
  /// 清空本次录制的标注。
  @objc private func clearClicked() { onAction(.clear) }
  /// 收起工具箱并恢复点穿。
  @objc private func closeClicked() { onAction(.close) }
}
