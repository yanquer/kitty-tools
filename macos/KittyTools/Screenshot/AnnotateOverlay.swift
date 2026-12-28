// 标注遮罩（2026-10-26；原来是一扇正经窗口，用户手测说「我要的是截图后出现工具栏的那种效果」，当天改成遮罩）：
// 长截图拼完按 A、截图历史里双击一条，都用它——整屏盖一层暗底，图摆在中间，工具栏贴在图下方，
// 和截图框选确定之后那一套看齐（图外面一圈也是选区那道双描边、直角，2026-10-30 用户要的）；标完拷贝 / 存储 / 另存为 / 识字。
// 窗口形态是无边框的 NSPanel 子类（要当 key 收按键、收文字输入；mac-overlay-panel §1 的例外之一），
// 状态栏层级、盖住鼠标所在的那块屏、**不激活本 App**（同截图遮罩，前台 App 不变）。
// 图比遮罩里那块地方大时（长截图）在框里滚动、能缩放，所以长图照样标得了。
// 画布不把长图整张贴给图层（长图上限 30000 像素高，超过约 16384 会撞 GPU 纹理上限）：draw 里按脏区裁出看得见的那一段
// 画（CGImage.cropping 是零拷贝的视图）。缩放交给 NSScrollView 的 magnification（拍板 A3：默认按宽适配、最大 1:1，
// ⌘0 适配宽度、⌘1 原始大小、⌘+ / ⌘-），标注坐标一律存图的点坐标，所以缩放不影响画好的标注。
// 画布和标注交互在 ScrollCanvas.swift；这里管窗口、滚动、缩放、工具栏和样式托盘、出图。
// 裁剪（第四轮体检 X17，工具栏的裁剪钮 / X）：出图按框裁，给出去的标注平移到裁好的图里，回写历史用 historyOriginal（裁好的原图）。
// 从截图历史改标注时（第五轮体检 U7）工具栏多一颗「完成」：只把标注存回历史、不出图；打开以后一笔没改的，一下 Esc 就关。

import AppKit
import Carbon.HIToolbox
import OSLog

@MainActor final class AnnotateOverlay: NSObject {
  /// 出图：动作、合成好的图、像素 / 点、画了哪些标注（AppDelegate 接到截图那条路上，顺手把标注回写进历史）
  typealias Output = @MainActor (RegionSelector.Action, CGImage, CGFloat, [Annotation]) -> Void

  /// 缩放的上下限和一档（⌘+ / ⌘-；钉图的 ⌘+ / ⌘- 也用这一档）
  private static let zoomRange: ClosedRange<CGFloat> = 0.1...4
  static let zoomStep: CGFloat = 1.25
  private static var saveMenuLabel: String { String(localized: "存储选项") }

  private var image: CGImage { canvas.image }
  var baseImage: CGImage { canvas.croppedOriginal()?.image ?? canvas.image }
  /// 像素 / 点
  private let scale: CGFloat
  /// 单测直接摆状态、发按键用
  let panel: AnnotatePanel
  /// 整屏的暗底（图那一块挖空）
  private let shade = CALayer()
  /// 图外面一圈双描边，同截图选区（SelectionView.refresh）：内 1.5 pt 强调色 + 外 1 pt black 0.28
  private let outline = CAShapeLayer()
  private let outlineOuter = CAShapeLayer()
  /// 图在遮罩里占的那一块（点，面板坐标）
  private var box = CGRect.zero
  /// Esc 第一下是「再按一次放弃」（改过时；遮罩里不弹系统框，同录屏放弃两下）：约 2 秒内再按才放弃，期间画了、换了工具、
  /// 按了别的键都解除（同长截图的 escapeArm）。原来是一个不过期的标记：按过一下 Esc 接着画，几分钟后再碰一下 Esc 就全丢了
  private var escapeArm = RecordingHUD.Discard()
  /// 打开时就有的标注（历史里「改标注」给的）：没动过它们就算没改过（U7）
  private let opened: [Annotation]
  /// 「完成」：标注存回历史、不出图（只在从截图历史改标注时有，U7）
  private let done: ((CGImage, [Annotation]) async -> Bool)?
  private var savingHistory = false
  private(set) var historySave: Task<Bool, Never>?
  private let scrollView = NSScrollView()
  /// 画布（单测直接改标注）
  let canvas: ScrollCanvas
  private let bar: EditorToolbar
  private let appliesToPin: Bool
  private let strictOutput: Bool
  private let styleBar = StyleBar()
  /// 开着的 HUD 菜单（存储右边 ▾ 的、托盘上字号的；同时最多一个）：Esc、点外面先收它（同截图遮罩、长截图面板）
  private(set) var menu: HUDMenu?
  private let output: Output
  /// 关掉了（AppDelegate 放掉这个会话）
  var onClose: () -> Void = {}
  /// 所属会话提供可见错误提示，不以读屏播报替代实际失败状态。
  var onProblem: (String) -> Void = { Island.announce("\($0)") }

  var isVisible: Bool { panel.isVisible }

  /// screen：盖哪块屏（默认鼠标所在的那块）。annotations：打开时就画上的标注（历史里「改标注」给的，
  /// 坐标是这张图的点坐标）。done：给了工具栏就多一颗「完成」（合成好的图、画了哪些标注；从截图历史改标注时，U7）
  init(
    image: CGImage, scale: CGFloat, annotations: [Annotation] = [], screen: NSScreen? = nil,
    done: ((CGImage, [Annotation]) async -> Bool)? = nil,
    appliesToPin: Bool = false, strictOutput: Bool = false,
    output: @escaping Output
  ) {
    self.scale = scale
    self.output = output
    opened = annotations
    self.done = done
    bar = EditorToolbar(mode: appliesToPin ? .pinShot : .longShot, done: done != nil)
    self.appliesToPin = appliesToPin
    self.strictOutput = strictOutput
    canvas = ScrollCanvas(image: image, scale: scale)
    let target =
      screen ?? NSScreen.underMouse ?? NSScreen.screens[0]
    panel = AnnotatePanel(
      contentRect: target.frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    super.init()

    scrollView.hasVerticalScroller = true
    scrollView.hasHorizontalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.allowsMagnification = true
    scrollView.minMagnification = Self.zoomRange.lowerBound
    scrollView.maxMagnification = Self.zoomRange.upperBound
    scrollView.drawsBackground = false
    scrollView.automaticallyAdjustsContentInsets = false
    scrollView.contentView = CenteringClipView()  // 图比框窄 / 矮时居中，不贴着左下角
    scrollView.documentView = canvas
    scrollView.wantsLayer = true
    bar.onClick = { [unowned self] item in clicked(item) }
    // 点托盘先收开着的菜单（点托盘时菜单不自己收：字号菜单开着再点一下数字要收起，见 menuTakes）
    styleBar.onColor = { [unowned self] color in
      restyle {
        $0.color = color
        $0.custom = nil
      }
    }
    styleBar.onEyedropper = { [unowned self] in
      menu?.dismiss()
      canvas.beginPickingColor()
    }
    styleBar.onWeight = { [unowned self] weight in
      restyle {
        $0.weight = weight
        $0.diameter = nil  // 序号拖角改过的大小：点了三档就回到三档
      }
    }
    styleBar.onOption = { [unowned self] option in restyle { $0.option = option } }
    styleBar.onFontStep = { [unowned self] step in restyle { $0 = $0.stepped(step, for: .text) } }
    styleBar.onFontMenu = { [unowned self] button in toggleFontMenu(from: button) }
    styleBar.onWatermarkMenu = { [unowned self] button, angle in
      toggleWatermarkMenu(from: button, angle: angle)
    }
    styleBar.onAutoRedact = { [unowned self] in
      menu?.dismiss()
      canvas.autoRedact()
    }
    styleBar.onNumber = { [unowned self] delta in
      menu?.dismiss()
      canvas.renumberSelected(by: delta)
    }
    canvas.onState = { [unowned self] in
      escapeArm = .init()  // 画布上有了变化（画、选、换工具、撤销）：Esc 的上膛解除
      syncBars()
    }
    canvas.onProblem = { [weak self] in self?.onProblem($0) }
    canvas.onImageChange = { [weak self] in self?.imageChanged() }

    let content = AnnotateOverlayView()
    content.frame = CGRect(origin: .zero, size: target.frame.size)
    content.onKey = { [unowned self] key in self.key(key) }
    panel.intercept = { [unowned self] event in savingHistory || menuTakes(event) }
    content.wantsLayer = true
    // 整屏压暗（同截图遮罩的 shade）：图那一块由 scrollView 盖住，所以直接铺一层就行
    shade.frame = content.bounds
    shade.backgroundColor = Style.HUD.scrim.cgColor
    content.layer?.addSublayer(shade)
    outline.lineWidth = 1.5
    outline.strokeColor = Style.Shot.accent.cgColor
    outlineOuter.lineWidth = 1
    outlineOuter.strokeColor = NSColor.black.withAlphaComponent(0.28).cgColor
    for layer in [outlineOuter, outline] {
      layer.fillColor = nil
      content.layer?.addSublayer(layer)
    }
    box = Self.imageBox(pointSize: pointSize, in: target.visibleFrame, origin: target.frame.origin)
    scrollView.frame = box
    content.addSubview(scrollView)
    // 先藏起来再加进去（同遮罩里的两条栏）：PopView 的 isShown 一开始就是 false，
    // setShown(false) 会直接返回、不动 isHidden——不这么做的话没选工具时托盘就停在窗口左下角露着
    // （2026-10-26 手测报的）
    for view in [styleBar, bar] as [NSView] {
      view.isHidden = true
      content.addSubview(view)
    }
    panel.contentView = content
    NotificationCenter.default.addObserver(
      self, selector: #selector(magnified), name: NSScrollView.didEndLiveMagnifyNotification,
      object: scrollView)
    // 缩放、滚动都会改视口：描边跟着图走
    scrollView.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(placeOutline), name: NSView.boundsDidChangeNotification,
      object: scrollView.contentView)
    panel.level = .statusBar  // 同截图遮罩：盖住菜单栏和程序坞
    panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.allowsToolTipsWhenApplicationIsInactive = true  // 本 App 不激活，按钮的提示照样出
    canvas.annotations = annotations
    panel.initialFirstResponder = canvas
    placeBar()
    bar.grow(true, from: box.minY >= bar.frame.height + 2 * Self.barMargin ? .top : .bottom)
    syncBars()
    zoomToFit()
    scrollToTop()
    placeOutline()
  }

  /// 图在遮罩里占哪一块（点，面板坐标）：按可见区的 80% 适配、最大 1:1，居中；
  /// 下面给工具栏留出 56。纯函数，配单测
  static func imageBox(pointSize: CGSize, in visible: CGRect, origin: CGPoint) -> CGRect {
    let room = CGSize(width: visible.width * 0.84, height: visible.height * 0.78)
    guard pointSize.width > 0, pointSize.height > 0 else {
      return CGRect(origin: .zero, size: room)
    }
    let ratio = min(min(room.width / pointSize.width, room.height / pointSize.height), 1)
    let size = CGSize(
      width: max((pointSize.width * ratio).rounded(), 240),
      height: max((pointSize.height * ratio).rounded(), 160))
    // 面板盖的是整块屏，可见区（去掉菜单栏）要换成面板里的坐标
    let area = CGRect(
      x: visible.minX - origin.x, y: visible.minY - origin.y, width: visible.width,
      height: visible.height)
    return CGRect(
      x: (area.midX - size.width / 2).rounded(),
      y: (area.midY - size.height / 2 + 28).rounded(), width: size.width, height: size.height)
  }

  /// 图的点尺寸（标注的坐标系；长图的像素 / scale）
  private var pointSize: CGSize { canvas.bounds.size }

  /// 工具栏离窗口左右和底边多远（窄窗口里也要留出这么多）
  static let barMargin: CGFloat = 16

  /// 按宽适配的缩放（拍板 A3）：窄的长图不放大，最大 1:1。纯函数，配单测
  static func fitMagnification(pointWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
    guard pointWidth > 0, viewportWidth > 0 else { return 1 }
    return min(1, max(zoomRange.lowerBound, viewportWidth / pointWidth))
  }

  /// 显示：同截图遮罩——不激活本 App（前台 App 不变），面板自己当 key 收按键
  func show() {
    panel.orderFrontRegardless()
    panel.makeKey()
    panel.makeFirstResponder(canvas)
  }

  /// 提到最前、拿回键盘（再开一扇时这扇改过、没被换掉，第七轮体检 E11）；第一响应者不动：正在输入的文字接着打
  func raise() {
    panel.orderFrontRegardless()
    panel.makeKey()
  }

  func close() {
    savingHistory = false
    historySave = nil
    canvas.cancelTransform()
    NotificationCenter.default.removeObserver(self)
    panel.orderOut(nil)
    onClose()
  }

  // MARK: 缩放与位置

  private func zoomToFit() {
    setMagnification(
      Self.fitMagnification(
        pointWidth: pointSize.width, viewportWidth: scrollView.contentSize.width))
  }

  private func setMagnification(_ value: CGFloat) {
    scrollView.magnification = min(max(value, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
    canvas.zoom = scrollView.magnification  // 选中框和手柄的线宽按它补偿
  }

  /// 捏合缩放完（没经 setMagnification）：手柄的粗细跟上
  @objc private func magnified() { canvas.zoom = scrollView.magnification }

  /// 描边套住看得见的那块图：长图溢出时就是图框，图比框小（很小的截图、缩小看）时贴着图本身
  @objc private func placeOutline() {
    guard let content = panel.contentView else { return }
    let shown = content.backingAlignedRect(
      canvas.convert(canvas.bounds, to: content).intersection(scrollView.frame),
      options: .alignAllEdgesNearest)
    guard !shown.isNull else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    outline.path = CGPath(rect: shown.insetBy(dx: -0.75, dy: -0.75), transform: nil)
    outlineOuter.path = CGPath(rect: shown.insetBy(dx: -2, dy: -2), transform: nil)
    CATransaction.commit()
  }

  /// 长图从上往下看：一打开停在最上面（画布原点在左下，顶边是最大的 y）
  private func scrollToTop() {
    panel.layoutIfNeeded()
    let clip = scrollView.contentView
    canvas.scroll(NSPoint(x: 0, y: max(canvas.bounds.height - clip.documentVisibleRect.height, 0)))
  }

  /// 工具栏浮在内容底部居中（离底 16，同截图工具栏离选区 10 的那条边）
  /// 工具栏和样式托盘跟着画布的状态走：托盘在工具栏上方 6 pt、x 对着当前工具那颗钮（夹在窗口里 10 pt）
  private func syncBars() {
    bar.setEraserSelected(canvas.erasing)
    bar.update(
      tool: canvas.tool, canUndo: canvas.canUndo, canRedo: canvas.canRedo,
      cropping: canvas.isCropping, canCaption: canvas.canEditCaption)
    guard let owner = canvas.styleOwner, let content = panel.contentView else {
      return styleBar.setShown(false)
    }
    styleBar.update(
      tool: owner, style: canvas.shownStyle, number: canvas.selectedCounterNumber,
      selection: canvas.selectionMix, watermark: canvas.shownWatermark)
    let button = bar.toolButtonFrame(owner).offsetBy(dx: bar.frame.minX, dy: bar.frame.minY)
    let size = styleBar.preferredSize
    let x = max(
      10, min(button.midX - size.width / 2, content.bounds.maxX - size.width - 10)
    ).rounded()
    // 栏在图下面时托盘再往下叠，栏在图上面时往上叠（同遮罩里的做法）
    let below = bar.frame.minY < box.minY
    let y = below ? bar.frame.minY - 6 - size.height : bar.frame.maxY + 6
    styleBar.move(
      to: CGRect(x: x, y: y, width: size.width, height: size.height), animated: styleBar.isShown)
    styleBar.setShown(true, anchorX: button.midX - x, growingFrom: .bottom)
  }

  /// 工具栏贴在图下方 10 pt、水平以图为中心（同截图工具栏贴着选区）；下面放不下就放上方，
  /// 都放不下贴在图里底部。纯函数那一半在 SelectionView.toolbarPlacement，这里直接用它
  private func placeBar() {
    guard let content = panel.contentView else { return }
    bar.fit(to: content.bounds.width - 20)
    // 不跟「工具栏位置」走（2026-11-05 拍板 Q7）：图摆在屏幕正中、不是拖出来的，没有松手的那一点可贴
    bar.frame.origin =
      SelectionView.toolbarPlacement(size: bar.frame.size, selection: box, in: content.bounds)
      .origin
  }

  // MARK: 出图

  /// 合成好的长图（有标注才重渲，拍板 C2）
  private func composed() -> CGImage { canvas.composed() }

  private func clicked(_ item: EditorToolbar.Item) {
    guard !savingHistory else { return }
    if item != .saveMenu && item != .annotationClipboard { menu?.dismiss() }
    switch item {
    case .output(let action): emit(action)
    case .cancel: dismiss()
    case .saveMenu: toggleSaveMenu()
    case .tool(let tool):
      canvas.finishCropping(apply: true)
      canvas.choose(tool)
    case .crop: canvas.toggleCropping()
    case .erase: canvas.chooseEraser()
    case .caption: canvas.editCaption()
    case .watermark: canvas.addWatermark()
    case .transform: toggleTransformMenu()
    case .annotationClipboard: toggleAnnotationClipboardMenu()
    case .undo: canvas.undo()
    case .redo: canvas.redo()
    case .done: finish()
    // 长图的工具栏里没有这几颗（识字、翻译旁的 ▾ 只在截图框选里）
    case .scroll, .record, .recognizeMenu, .translateMenu: break
    }
  }

  /// 底图改变后重排显示区域，继续使用同一画布与撤销历史。
  private func imageChanged() {
    guard let screen = panel.screen ?? NSScreen.main else { return }
    box = Self.imageBox(pointSize: pointSize, in: screen.visibleFrame, origin: screen.frame.origin)
    scrollView.frame = box
    zoomToFit()
    scrollToTop()
    placeBar()
    placeOutline()
    syncBars()
  }

  /// 变换是显式菜单动作，后台工作期间不能重复提交或输出旧方向的图片。
  private func toggleTransformMenu() {
    guard !canvas.isTransforming, let button = bar.button(for: .transform) else { return }
    let next = HUDMenu(
      ImageTransform.Action.allCases.map { action in
        .init(title: action.title) { [weak self] in self?.canvas.transform(action) }
      }, label: "旋转与镜像")
    present(next, anchor: button.convert(button.bounds, to: panel.contentView))
  }

  /// 历史、长截图、外部图和钉图使用同一个标注命令菜单。
  private func toggleAnnotationClipboardMenu() {
    if let menu {
      let same = menu.accessibilityLabel() == HUDMenu.annotationClipboardLabel
      menu.dismiss()
      if same { return }
    }
    guard let button = bar.button(for: .annotationClipboard) else { return }
    let next = HUDMenu.annotationClipboard(
      canCopy: canvas.canUseAnnotationClipboard
        && AnnotationClipboard.canCopy(canvas.selectedItems),
      canPaste: canvas.canUseAnnotationClipboard && canvas.annotationClipboard.hasContent
    ) { [weak self] action in self?.canvas.useAnnotationClipboard(action) }
    present(next, anchor: button.convert(button.bounds, to: panel.contentView))
  }

  /// 存储右边的 ▾：HUD 菜单「存储到「桌面」⌘S / 另存为… ⇧⌘S」，锚在存储钮下方（同截图工具栏、长截图面板的那一份，
  /// 第四轮体检 U13：原来直接另存为）；开着时再点一下收起
  private func toggleSaveMenu() {
    if let menu {
      let wasSave = menu.accessibilityLabel() == Self.saveMenuLabel
      menu.dismiss()
      if wasSave { return }
    }
    guard let content = panel.contentView, let body = bar.button(for: .output(.save)),
      let caret = bar.button(for: .saveMenu)
    else { return }
    let next = HUDMenu(
      [
        .init(title: ScreenshotOutput.saveTitle, key: ShotKey.save.label ?? "") { [weak self] in
          self?.emit(.save)
        },
        .init(title: String(localized: "另存为…"), key: ShotKey.saveAs.label ?? "") { [weak self] in
          self?.emit(.saveAs)
        },
      ], label: Self.saveMenuLabel)
    present(
      next,
      anchor: body.convert(body.bounds, to: content).union(caret.convert(caret.bounds, to: content))
    )
  }

  /// 托盘上字号的数字：字号档位菜单锚在数字下方（同截图遮罩）；开着时再点一下收起
  private func toggleFontMenu(from button: NSView) {
    if let menu {
      let wasFont = menu.accessibilityLabel() == HUDMenu.fontMenuLabel
      menu.dismiss()
      if wasFont { return }
    }
    guard let content = panel.contentView else { return }
    present(
      .fontSizes(current: canvas.shownStyle.textSize) { [weak self] size in
        self?.canvas.restyle { $0.fontSize = size }
      }, anchor: button.convert(button.bounds, to: content))
  }

  /// 水印参数用同一 HUD 菜单，修改只影响当前标注。
  private func toggleWatermarkMenu(from button: NSView, angle: Bool) {
    let label = angle ? "水印角度" : "水印透明度"
    if let menu {
      let same = menu.accessibilityLabel() == label
      menu.dismiss()
      if same { return }
    }
    guard let value = canvas.shownWatermark, let content = panel.contentView else { return }
    present(
      .watermarkValues(current: value, angle: angle) { [weak self] picked in
        self?.canvas.restyleWatermark {
          if angle { $0.angle = picked } else { $0.opacity = picked }
        }
      }, anchor: button.convert(button.bounds, to: content))
  }

  private func restyle(_ change: (inout Annotation.Style) -> Void) {
    menu?.dismiss()
    canvas.restyle(change)
  }

  private func present(_ next: HUDMenu, anchor: CGRect) {
    guard let content = panel.contentView else { return }
    menu = next
    next.onDismiss = { [weak self, weak next] in
      if self?.menu === next { self?.menu = nil }
    }
    next.present(in: content, anchor: anchor)
  }

  /// 开着菜单时先过一遍窗口收到的事件（画布是第一响应者、自己认 Esc，等它冒泡上来就晚了）。按键：先收菜单，Esc 到此
  /// 为止（同截图遮罩：Esc 先关 HUD 菜单），别的键照常。按下鼠标：点在菜单、工具栏上照常（工具栏的钮自己先收菜单，
  /// ▾ 再点一下收起）；点在托盘上收菜单、照常点（字号的数字例外：菜单交给它收起 / 换）；点在别处（图、暗底）只收菜单，这一下不做别的。返回 true = 吃掉
  private func menuTakes(_ event: NSEvent) -> Bool {
    guard let menu, let content = panel.contentView else { return false }
    switch event.type {
    case .keyDown:
      menu.dismiss()
      return Int(event.keyCode) == kVK_Escape
    case .leftMouseDown, .rightMouseDown:
      let point = content.convert(event.locationInWindow, from: nil)
      if menu.frame.contains(point) || bar.frame.contains(point) { return false }
      // 点在字号数字上：菜单交给它收起 / 换成字号菜单；托盘别处先收菜单再照常点
      if styleBar.isShown, styleBar.opensFontMenu(at: point) { return false }
      menu.dismiss()
      return !(styleBar.isShown && styleBar.frame.contains(point))
    default:
      return false
    }
  }

  /// 拷贝 / 存储 / 另存为完就收起遮罩（这一次到此结束）；识字只是把文字拿走，遮罩留着
  private func emit(_ action: RegionSelector.Action) {
    guard !canvas.isTransforming else { return onProblem("正在变换图片，请稍后再输出") }
    guard !canvas.hasPendingGesture else { return onProblem("请先松开鼠标结束当前操作") }
    // 一键打码还在识字：等它落下再出图，不然号码跟着图出去了
    if canvas.redacting {
      NSSound.beep()
      return Island.announce("正在打码，稍等再出图")
    }
    escapeArm = .init()
    if action == .inspect || action == .recognize {
      guard let image = canvas.composedStrictly() else {
        return onProblem("标注合成失败，原图保持原样，请重试")
      }
      output(action, image, scale, canvas.croppedOriginal()?.annotations ?? canvas.annotations)
      return
    }
    // 裁剪框开着时点了出图：先收下这个框
    canvas.finishCropping(apply: true)
    let image: CGImage
    if appliesToPin || strictOutput || canvas.replacesOriginal || done != nil {
      guard let composed = canvas.composedStrictly() else {
        LocalLog.capture.error("图片标注未输出：图像合成失败")
        onProblem("标注合成失败，原图保持原样，请重试")
        return
      }
      image = composed
    } else {
      image = composed()
    }
    let annotations = canvas.croppedOriginal()?.annotations ?? canvas.annotations
    if done != nil {
      saveHistory(
        image, annotations: annotations, item: action == .saveAs ? .saveMenu : .output(action)
      ) { [weak self] in
        guard let self else { return }
        output(action, image, scale, annotations)
      }
    } else {
      output(action, image, scale, annotations)
      close()
    }
  }

  /// 「完成」（U7）：标注存回截图历史那一条、不出图，关掉。一键打码还在识字时同出图，等它落下
  private func finish() {
    if canvas.redacting {
      NSSound.beep()
      return Island.announce("正在打码，稍等再出图")
    }
    guard done != nil, !savingHistory, !canvas.isTransforming, !canvas.hasPendingGesture else { return }
    canvas.finishCropping(apply: true)
    guard let image = canvas.composedStrictly() else {
      return onProblem("标注合成失败，原图保持原样，请重试")
    }
    let annotations = canvas.croppedOriginal()?.annotations ?? canvas.annotations
    saveHistory(image, annotations: annotations, item: .done)
  }

  /// 历史回写和文件导出各自执行。只有历史写入成功才关闭编辑器。
  private func saveHistory(
    _ image: CGImage, annotations: [Annotation], item: EditorToolbar.Item,
    output: @escaping () -> Void = {}
  ) {
    guard let done, !savingHistory else { return }
    savingHistory = true
    bar.setWaiting(item)
    let save = Task { [weak self] in
      guard self?.savingHistory == true else { return false }
      return await done(image, annotations)
    }
    historySave = save
    output()
    Task { [weak self] in
      let saved = await save.value
      guard let self, savingHistory else { return }
      savingHistory = false
      historySave = nil
      bar.setWaiting(nil)
      if saved {
        if item == .done { Island.announce("已存回截图历史") }
        close()
      } else {
        onProblem(String(localized: "无法存回截图历史，编辑草稿已保留。"))
      }
    }
  }

  /// 裁剪和旋转以后，历史要和标注一起更新底图。
  var replacesOriginal: Bool { canvas.replacesOriginal }
  var isCropped: Bool { canvas.isCropped }

  /// 打开以后改过没有（U7）：标注和打开时不一样、正在输入文字、拉过裁剪框。打开一条带旧标注的、一笔没改，Esc 一下就关
  var isChanged: Bool { canvas.annotations != opened || canvas.isTyping || canvas.crop != nil || canvas.replacesOriginal }

  /// 取消：改过的要按两下（遮罩里不弹系统框，同录屏的放弃；第一下提示音 + 播报）
  private func dismiss() {
    guard isChanged, !escapeArm.press(at: .now) else { return close() }
    NSSound.beep()
    Island.announce("再按一次 Esc 放弃这些改动")
  }

  /// 窗口里的按键（内容视图收，第 2 批标注的键也走这里）
  private func key(_ event: NSEvent) -> Bool {
    if event.isStrayCopy { return true }
    if savingHistory { return true }
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if panel.firstResponder is EditorField { return typing(event, flags: flags) }
    // 识字、拷贝、存储、另存为照截图时的快捷键（ShotKeys，能改）；工具、撤销归画布（ScrollCanvas）
    let outputs: [ShotKey: RegionSelector.Action] = [
      .recognize: .recognize, .inspect: .inspect, .copy: .copy, .save: .save, .saveAs: .saveAs,
    ]
    if let action = ShotKey.matching(event).flatMap({ outputs[$0] }) {
      emit(action)
      return true
    }
    if let action = AnnotationClipboard.Action.matching(event) {
      if !event.isARepeat {
        menu?.dismiss()
        escapeArm = .init()
        canvas.useAnnotationClipboard(action)
      }
      return true
    }
    switch (event.typedKeyCode, flags) {
    case (kVK_Escape, []): dismiss()
    case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []): emit(appliesToPin ? .pin : .copy)
    case (kVK_ANSI_0, .command): zoomToFit()
    case (kVK_ANSI_1, .command): setMagnification(1)
    case (kVK_ANSI_Equal, .command), (kVK_ANSI_Equal, [.command, .shift]),
      (kVK_ANSI_KeypadPlus, .command):
      setMagnification(scrollView.magnification * Self.zoomStep)
    case (kVK_ANSI_Minus, .command), (kVK_ANSI_KeypadMinus, .command):
      setMagnification(scrollView.magnification / Self.zoomStep)
    default: return false
    }
    if Int(event.keyCode) != kVK_Escape { escapeArm = .init() }  // 按了别的键就不再上膛
    return true
  }

  /// 正在输入文字时的按键（第三轮体检 R5）：编辑键交给输入框——本 App 不激活、主菜单收不到，原来 ⌘C / ⌘S 直接出图
  /// 关窗、⌘V ⌘A ⌘X 没反应、⌘Z 把整段字撤掉（落到了画布的撤销上）。同截图遮罩（SelectionView.performKeyEquivalent）；
  /// ⌘Z / ⇧⌘Z 直接动输入框自己的撤销栈（NSWindow.undoFocusedText：发 undo: 动作的话窗口接走、字不变）。
  /// 别的 ⌘ + 字母 / 数字（出图、⌘D、缩放）打字时都不认、吞掉，免得落到画布上。不带 ⌘ 的、⌘ + 方向键 / ⌫ 这类
  /// 行编辑键（specialKey）都交回去，归输入框自己（返回 false）
  private func typing(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
    guard flags.contains(.command), event.specialKey == nil else { return false }
    // ⌘+ / ⌘−：输入文字时换字号（拍板 A2；平时是缩放）
    if let step = SelectionView.fontStep(event, flags: flags) {
      restyle { $0 = $0.stepped(step, for: .text) }
      return true
    }
    let key = event.typedKeyCode
    if key == kVK_ANSI_Z, flags.subtracting(.shift) == .command {
      if !panel.undoFocusedText(redo: flags.contains(.shift)) { NSSound.beep() }
    } else if flags == .command, let action = OverlayPanel.editActions[key] {
      _ = OverlayPanel.sendEditAction(action, from: panel.contentView)
    }
    return true
  }

}

/// 遮罩面板：无边框窗口默认当不了 key（收不到 Esc、↩、打字），所以要子类化（同截图遮罩、长截图面板；
/// mac-overlay-panel §1 的例外之一）
final class AnnotatePanel: NSPanel {
  /// 按键、按下鼠标（左右键）先问一声：返回 true = 吃掉这一下（开着 HUD 菜单时 Esc、点外面只收菜单）
  var intercept: (NSEvent) -> Bool = { _ in false }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func sendEvent(_ event: NSEvent) {
    if [.keyDown, .leftMouseDown, .rightMouseDown].contains(event.type), intercept(event) {
      return
    }
    super.sendEvent(event)
  }
}

/// 遮罩的内容视图：暗底、图框和工具栏的壳，按键在这里收（画布当第一响应者画标注，没处理的键冒泡到这里）
final class AnnotateOverlayView: NSView {
  var onKey: (NSEvent) -> Bool = { _ in false }

  override var acceptsFirstResponder: Bool { true }

  override func keyDown(with event: NSEvent) {
    if !onKey(event) { super.keyDown(with: event) }
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    onKey(event) || super.performKeyEquivalent(with: event)
  }
}

/// 内容比视口小时居中（AppKit 默认贴着左下角）
final class CenteringClipView: NSClipView {
  override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
    var rect = super.constrainBoundsRect(proposedBounds)
    guard let document = documentView else { return rect }
    let frame = document.frame
    if rect.width > frame.width { rect.origin.x = (frame.width - rect.width) / 2 }
    if rect.height > frame.height { rect.origin.y = (frame.height - rect.height) / 2 }
    return rect
  }
}
