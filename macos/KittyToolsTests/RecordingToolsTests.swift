// 录屏讲解工具的纯状态、资源上限、窗口点穿、焦点与工具回调。全部窗口只建不显示，不注册热键、不修改真实偏好。

import AppKit
import Testing

@testable import KittyTools

@MainActor
struct RecordingToolsTests {
  private let region = CGRect(x: -20000, y: -20000, width: 640, height: 360)

  /// 模式切换取消半条笔迹，保留已经提交的标注；关闭工具箱恢复操作模式。
  @Test func modesCancelDraftAndKeepCommittedInk() {
    var tools = RecordingTools()
    let began1 = tools.begin(at: .zero)
    #expect(!began1)
    tools.apply(.mode(.arrow))
    let began2 = tools.begin(at: CGPoint(x: 10, y: 10))
    #expect(began2)
    tools.finish(at: CGPoint(x: 120, y: 90), constrained: false)
    #expect(tools.annotations.count == 1)
    let began3 = tools.begin(at: CGPoint(x: 20, y: 20))
    #expect(began3)
    #expect(tools.draft != nil)
    tools.apply(.mode(.pen))
    #expect(tools.draft == nil && tools.annotations.count == 1)
    tools.apply(.focus(.halo))
    tools.apply(.whiteboard(true))
    tools.apply(.mode(.pointer))
    #expect(!tools.isWhiteboard && tools.focus == .halo && tools.annotations.count == 1)
    tools.apply(.whiteboard(true))
    #expect(tools.mode == .pen)
    tools.apply(.close)
    #expect(!tools.isDrawing && tools.annotations.isEmpty)
    #expect(!tools.isWhiteboard && tools.focus == .off)
  }

  /// 每种持久笔迹都沿用 Annotation 的形状构造，激光笔不写入持久笔迹。
  @Test(arguments: RecordingTools.Mode.allCases.filter { $0 != .pointer })
  func allDrawingToolsCommitTheExpectedShape(_ mode: RecordingTools.Mode) {
    var tools = RecordingTools()
    tools.apply(.mode(mode))
    let began4 = tools.begin(at: CGPoint(x: 40, y: 40))
    #expect(began4)
    tools.update(to: CGPoint(x: 60, y: 70), constrained: false)
    tools.finish(at: CGPoint(x: 140, y: 100), constrained: false)
    #expect(tools.draft == nil)
    #expect(tools.annotations.first?.tool == mode.annotationTool)
    #expect(tools.annotations.count == (mode == .laser ? 0 : 1))
  }

  /// Shift 约束与截图一致，颜色线宽跟随新笔迹，已经完成的标注保持原样。
  @Test func constrainedShapesAndIndependentStyles() throws {
    var tools = RecordingTools()
    tools.apply(.mode(.rectangle))
    let began5 = tools.begin(at: .zero)
    #expect(began5)
    tools.finish(at: CGPoint(x: 30, y: 60), constrained: true)
    let first = try #require(tools.annotations.first)
    #expect(first.bounds.width == first.bounds.height)
    tools.apply(.color(.blue))
    tools.apply(.weight(.large))
    let began6 = tools.begin(at: .zero)
    #expect(began6)
    tools.finish(at: CGPoint(x: 100, y: 40), constrained: false)
    #expect(tools.annotations.first == first)
    #expect(tools.annotations.last?.style.color == .blue)
    #expect(tools.annotations.last?.style.weight == .large)
  }

  /// 空笔迹不提交，画笔的单击保留一个点，撤销和清空均能处理空状态。
  @Test func emptyStrokesUndoAndClear() {
    var tools = RecordingTools()
    tools.apply(.mode(.rectangle))
    let began7 = tools.begin(at: .zero)
    #expect(began7)
    tools.finish(at: .zero, constrained: false)
    #expect(tools.annotations.isEmpty)
    tools.apply(.mode(.pen))
    let began8 = tools.begin(at: CGPoint(x: 10, y: 10))
    #expect(began8)
    tools.finish(at: CGPoint(x: 10, y: 10), constrained: false)
    #expect(tools.canUndo && tools.annotations.count == 1)
    tools.apply(.undo)
    tools.apply(.undo)
    #expect(!tools.canUndo)
    tools.apply(.clear)
    #expect(tools.annotations.isEmpty)
  }

  /// 到达上限后拒绝新标注；撤销后可继续画，激光笔也不会被持久标注条数限制。
  @Test func annotationLimitRejectsWithoutDroppingExistingInk() {
    var tools = RecordingTools()
    tools.apply(.mode(.arrow))
    for _ in 0..<RecordingTools.maximumAnnotations {
      let began9 = tools.begin(at: .zero)
      #expect(began9)
      tools.finish(at: CGPoint(x: 40, y: 40), constrained: false)
    }
    let old = tools.annotations
    let began10 = tools.begin(at: .zero)
    #expect(!began10)
    #expect(tools.annotations == old)
    tools.apply(.undo)
    let began11 = tools.begin(at: .zero)
    #expect(began11)
    tools.apply(.mode(.laser))
    let began12 = tools.begin(at: .zero)
    #expect(began12)
  }

  /// 长时间连续画图始终限制采样点，降采样保留起点和最新终点。
  @Test func longStrokesBoundMemoryAndKeepEndpoints() throws {
    var tools = RecordingTools()
    tools.apply(.mode(.pen))
    let began13 = tools.begin(at: .zero)
    #expect(began13)
    for index in 1...20000 {
      tools.update(to: CGPoint(x: index * 2, y: index % 2), constrained: false)
    }
    tools.finish(at: CGPoint(x: 40002, y: 20), constrained: false)
    guard case .pen(let points) = try #require(tools.annotations.first).shape else {
      Issue.record("长笔迹没有保存为画笔")
      return
    }
    #expect(points.count <= RecordingTools.maximumPoints)
    #expect(points.first == .zero && points.last == CGPoint(x: 40002, y: 20))
  }

  /// 画板窗口从不当 key，画图时接收鼠标，返回操作模式和结束时恢复点穿。
  @Test func canvasWindowOnlyCapturesMouseWhileDrawing() throws {
    let canvas = try #require(RecordingCanvas(region: region))
    defer { canvas.close() }
    #expect(type(of: canvas.panel) == NSPanel.self)
    #expect(!canvas.panel.isVisible && !canvas.panel.canBecomeKey && !canvas.panel.canBecomeMain)
    #expect(canvas.panel.ignoresMouseEvents && canvas.windowID != nil)
    #expect(canvas.view.ink.isHidden)
    #expect(canvas.panel.level == .statusBar)
    let windows = [
      ScreenCapture.OwnWindow(
        id: 9, className: "NSPanel", level: canvas.panel.level.rawValue,
        isVisible: true, alpha: 1)
    ]
    #expect(ScreenCapture.keptOwnWindows(windows).isEmpty)
    #expect(ScreenCapture.recordedOwnWindows(windows).isEmpty)
    canvas.apply(.mode(.pen))
    #expect(!canvas.panel.ignoresMouseEvents)
    #expect(canvas.view.hitTest(CGPoint(x: 10, y: 10)) === canvas.view)
    canvas.apply(.mode(.pointer))
    #expect(canvas.panel.ignoresMouseEvents && canvas.view.hitTest(.zero) == nil)
    canvas.close()
    #expect(canvas.panel.ignoresMouseEvents && canvas.state.annotations.isEmpty)
  }

  /// 通过屏外鼠标入口触发满额拒绝，核对真实提示和持久日志路径，不发送系统事件。
  @Test func fullCanvasRejectsWithAnExplicitNotice() throws {
    let canvas = try #require(RecordingCanvas(region: region))
    defer { canvas.close() }
    canvas.apply(.mode(.arrow))
    var notice: String?
    canvas.onNotice = { notice = $0 }
    let down = try #require(
      NSEvent.mouseEvent(
        with: .leftMouseDown, location: CGPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
        windowNumber: canvas.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
        pressure: 1))
    let up = try #require(
      NSEvent.mouseEvent(
        with: .leftMouseUp, location: CGPoint(x: 80, y: 80), modifierFlags: [], timestamp: 0,
        windowNumber: canvas.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
        pressure: 0))
    for _ in 0..<RecordingTools.maximumAnnotations {
      canvas.view.mouseDown(with: down)
      canvas.view.mouseUp(with: up)
    }
    canvas.view.mouseDown(with: down)
    #expect(canvas.state.annotations.count == RecordingTools.maximumAnnotations)
    #expect(notice == "画板已达 256 条标注，请撤销或清空后继续")
  }

  /// 焦点只显示在被录区域，工具栏、屏外和关闭状态均不会留下聚光灯。
  @Test func focusRespectsRegionToolsAndSizes() throws {
    let canvas = try #require(RecordingCanvas(region: region))
    defer { canvas.close() }
    canvas.apply(.focus(.halo))
    canvas.updatePointer(at: CGPoint(x: region.midX, y: region.midY), animated: false)
    #expect(canvas.focusPath?.boundingBox.width == 96)
    canvas.apply(.radius(.large))
    canvas.updatePointer(at: CGPoint(x: region.midX, y: region.midY), animated: false)
    #expect(canvas.focusPath?.boundingBox.width == 160)
    canvas.excludedFrames = { [self.region] }
    canvas.updatePointer(at: CGPoint(x: region.midX, y: region.midY), animated: false)
    #expect(canvas.focusPath == nil)
    canvas.excludedFrames = { [] }
    canvas.apply(.focus(.spotlight))
    canvas.updatePointer(at: CGPoint(x: region.midX, y: region.midY), animated: false)
    #expect(canvas.focusPath?.boundingBox == canvas.view.bounds)
    canvas.updatePointer(at: CGPoint(x: region.maxX + 10, y: region.midY), animated: false)
    #expect(canvas.focusPath == nil)
  }

  @Test func pausedCanvasSuspendsAndRestoresPointerEffects() throws {
    let canvas = try #require(RecordingCanvas(region: region))
    defer { canvas.close() }
    let pointer = CGPoint(x: region.midX, y: region.midY)
    canvas.apply(.focus(.halo))
    canvas.apply(.mode(.laser))
    canvas.updatePointer(at: pointer, animated: false)
    #expect(canvas.focusPath != nil && canvas.laserCount == 1)

    canvas.setPointerEffectsPaused(true)
    canvas.apply(.mode(.pointer))
    canvas.updatePointer(at: pointer, animated: false)
    #expect(canvas.state.focus == .halo && canvas.state.mode == .pointer)
    #expect(canvas.focusPath == nil && canvas.laserCount == 0)

    canvas.setPointerEffectsPaused(false)
    canvas.updatePointer(at: pointer, animated: false)
    #expect(canvas.focusPath != nil && canvas.laserCount == 0)
  }

  /// 激光轨迹不会无界增长，换回操作模式或收尾时全部移除。
  @Test func laserLayersAreBoundedAndReleased() throws {
    let canvas = try #require(RecordingCanvas(region: region))
    defer { canvas.close() }
    canvas.apply(.mode(.laser))
    for index in 0..<300 {
      canvas.addLaser(to: CGPoint(x: index, y: 100), at: Double(index) * 0.01, animated: false)
    }
    #expect(canvas.laserCount == 96)
    #expect(canvas.state.annotations.isEmpty)
    canvas.apply(.mode(.pointer))
    #expect(canvas.laserCount == 0)
  }

  /// 激光线段淡出后自动移除，停手时不需要定时轮询或真实显示窗口。
  @Test func laserAnimationRemovesItsLayersAfterFading() async throws {
    let canvas = try #require(RecordingCanvas(region: region))
    defer { canvas.close() }
    for index in 0..<3 {
      canvas.addLaser(
        to: CGPoint(x: 100 + index * 10, y: 100), at: Double(index) * 0.01, animated: true)
    }
    #expect(canvas.laserCount == 3)
    for _ in 0..<60 where canvas.laserCount > 0 {
      try await Task.sleep(for: .milliseconds(50))
    }
    #expect(canvas.laserCount == 0)
  }

  /// 工具窗口只建不显示，入口回调、焦点状态和画笔样式可在屏外同步。
  @Test func toolsBarCallbacksAndWindowProperties() throws {
    let bar = RecordingToolsBar()
    defer { bar.close() }
    #expect(!bar.panel.isVisible && !bar.panel.canBecomeKey)
    #expect(bar.panel.level.rawValue > NSWindow.Level.popUpMenu.rawValue + 2)
    var selected = RecordingTools.Mode.pointer
    bar.onAction = { action in
      if case .mode(let mode) = action { selected = mode }
    }
    try #require(bar.button(for: .pen)).performClick(nil)
    #expect(selected == .pen)
    var state = RecordingTools()
    state.apply(.mode(.pen))
    bar.update(state, escapes: true)
    #expect(bar.button(for: .pen)?.accessibilityValue() as? String == "已选择")
    #expect(bar.frame.width < 560 && bar.frame.height < 200)
  }

  /// 主行高度固定，参数使用独立气泡，重复点击工具可收起，鼠标效果再次点击即关闭。
  @Test func toolsKeepOneRowAndRevealIndependentOptions() throws {
    let bar = RecordingToolsBar()
    defer { bar.close() }
    let hud = try #require(bar.subviews.first as? HUDBar)
    #expect(bar.subviews.count == 1)
    #expect(bar.button(for: .pen)?.isDescendant(of: hud) == true)
    #expect(bar.focusButton(for: .halo)?.isDescendant(of: hud) == true)
    #expect(bar.frame.height == 72)
    #expect(bar.focusButton(for: .off) == nil)
    var state = RecordingTools()
    bar.onAction = { action in
      state.apply(action)
      bar.update(state, escapes: true)
    }
    try #require(bar.focusButton(for: .halo)).performClick(nil)
    #expect(state.focus == .halo && bar.hasOptions && bar.frame.height == 72)
    try #require(bar.focusButton(for: .halo)).performClick(nil)
    #expect(state.focus == .off && !bar.hasOptions && bar.frame.height == 72)
    try #require(bar.button(for: .pen)).performClick(nil)
    #expect(state.mode == .pen && bar.hasOptions && bar.frame.height == 72)
    #expect(bar.accessibilityHelp()?.contains("Esc 返回操作窗口") == true)
    try #require(bar.button(for: .pointer)).performClick(nil)
    #expect(bar.frame.height == 72)
    try #require(bar.focusButton(for: .spotlight)).performClick(nil)
    #expect(state.focus == .spotlight && bar.hasOptions && bar.frame.height == 72)
    try #require(bar.whiteboardButton()).performClick(nil)
    #expect(state.isWhiteboard && state.mode == .pen && state.focus == .spotlight)
    let close = try #require(hud.stack.arrangedSubviews.last as? NSButton)
    close.performClick(nil)
    #expect(!state.isWhiteboard && !state.isDrawing && state.focus == .off && !bar.hasOptions)
  }

  /// 画图与鼠标效果同时开启时，参数气泡跟随最后点击的控件，收起后普通模型刷新不会重新弹出。
  @Test func optionsTrackTheirTriggerAndStayDismissed() throws {
    let bar = RecordingToolsBar()
    defer { bar.close() }
    var state = RecordingTools()
    bar.onAction = { action in
      state.apply(action)
      bar.update(state, escapes: true)
    }
    let pen = try #require(bar.button(for: .pen))
    let halo = try #require(bar.focusButton(for: .halo))
    let visible = CGRect(x: 0, y: 0, width: 1400, height: 900)
    let anchor = CGRect(x: 900, y: 350, width: 200, height: 40)
    pen.performClick(nil)
    bar.arrange(anchor: anchor, visible: visible)
    let penFrame = bar.optionsPanel.frame
    halo.performClick(nil)
    bar.arrange(anchor: anchor, visible: visible)
    #expect(state.mode == .pen && state.focus == .halo)
    #expect(bar.optionsPanel.frame.midX > penFrame.midX)
    #expect(!bar.optionsPanel.frame.intersects(anchor))
    #expect(!bar.panel.isVisible && !bar.optionsPanel.isVisible)
    #expect(!bar.optionsPanel.canBecomeKey && !bar.optionsPanel.canBecomeMain)
    var dismissals = 0
    bar.onDismissOptions = { dismissals += 1 }
    bar.dismissOptionsIfOutside(
      at: CGPoint(x: bar.optionsPanel.frame.midX, y: bar.optionsPanel.frame.midY))
    #expect(bar.hasOptions)
    bar.dismissOptionsIfOutside(at: CGPoint(x: bar.panel.frame.midX, y: bar.panel.frame.midY))
    #expect(bar.hasOptions)
    bar.dismissOptionsIfOutside(at: CGPoint(x: visible.maxX + 10, y: visible.maxY + 10))
    #expect(!bar.hasOptions && dismissals == 1)
    #expect(state.mode == .pen && state.focus == .halo)
    bar.update(state, escapes: true)
    #expect(!bar.hasOptions)
    pen.performClick(nil)
    #expect(bar.hasOptions)
    pen.performClick(nil)
    #expect(!bar.hasOptions && state.mode == .pen)
  }

  /// 气泡在上下边缘自动翻向，负坐标屏幕与横向夹边时箭头仍位于可用直边内。
  @Test(arguments: [
    CGRect(x: 0, y: 0, width: 800, height: 600),
    CGRect(x: -1920, y: -200, width: 1920, height: 1056),
  ])
  func bubblePointsToItsTriggerAndStaysVisible(_ visible: CGRect) {
    for width: CGFloat in [96, 326] {
      for x in [visible.minX + 20, visible.midX, visible.maxX - 52] {
        for y in [visible.minY + 20, visible.midY, visible.maxY - 52] {
          let anchor = CGRect(x: x, y: y, width: 32, height: 32)
          let placement = RecordingTools.bubble(
            size: CGSize(width: width, height: 34), anchor: anchor, visible: visible)
          #expect(visible.contains(placement.frame))
          #expect(placement.tipX >= RecordingTools.bubbleMargin + 19)
          #expect(placement.tipX <= placement.frame.width - RecordingTools.bubbleMargin - 19)
          if y <= visible.midY { #expect(!placement.pointsUp) }
          if y == visible.maxY - 52 { #expect(placement.pointsUp) }
        }
      }
    }
  }

  /// 气泡默认向上，只有上方会遮住录制控制条时翻到下方。
  @Test func bubblePrefersAboveAndAvoidsTheControlBar() {
    let visible = CGRect(x: 0, y: 0, width: 800, height: 600)
    let trigger = CGRect(x: 300, y: 250, width: 32, height: 32)
    let normal = RecordingTools.bubble(
      size: CGSize(width: 200, height: 34), anchor: trigger, visible: visible)
    #expect(!normal.pointsUp)
    let blocked = RecordingTools.bubble(
      size: CGSize(width: 200, height: 34), anchor: trigger, visible: visible,
      avoiding: CGRect(x: 250, y: 300, width: 200, height: 40))
    #expect(blocked.pointsUp)
  }

  /// 用屏外窗口移动模拟拖动，位置不随录制条或参数变化复位，气泡连续跟随。
  @Test func draggedToolbarKeepsItsPositionAndMovesTheBubble() throws {
    let bar = RecordingToolsBar()
    defer { bar.close() }
    let visible = CGRect(x: -20000, y: -20000, width: 1400, height: 1000)
    let anchor = CGRect(x: -19300, y: -19700, width: 200, height: 40)
    var state = RecordingTools()
    state.apply(.mode(.pen))
    bar.update(state, escapes: true)
    bar.arrange(anchor: anchor, visible: visible)
    #expect(bar.panel.isMovableByWindowBackground)
    let desired = CGPoint(x: -19800, y: -19500)
    bar.panel.setFrameOrigin(desired)
    bar.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: bar.panel))
    let bubble = bar.optionsPanel.frame
    state.apply(.color(.blue))
    bar.update(state, escapes: true)
    bar.arrange(anchor: anchor.offsetBy(dx: 100, dy: -100), visible: visible)
    #expect(bar.panel.frame.origin == desired)
    #expect(bar.optionsPanel.frame == bubble)
    bar.panel.setFrameOrigin(CGPoint(x: desired.x + 100, y: desired.y + 50))
    bar.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: bar.panel))
    #expect(bar.optionsPanel.frame.origin == CGPoint(x: bubble.minX + 100, y: bubble.minY + 50))
    #expect(!bar.panel.isVisible && !bar.optionsPanel.isVisible && !bar.panel.isKeyWindow)
  }

  /// 拖动区域接到根视图，工具按钮仍然接收自己的点击。
  @Test func dragHandleAndButtonsHaveSeparateHitTargets() throws {
    let bar = RecordingToolsBar()
    defer { bar.close() }
    let hud = try #require(bar.subviews.first as? HUDBar)
    let handle = try #require(hud.stack.arrangedSubviews.first)
    #expect(handle.layer?.sublayers?.count == 6 && handle.toolTip == "拖动工具栏")
    bar.layoutSubtreeIfNeeded()
    #expect(bar.hitTest(CGPoint(x: 28, y: 36)) === bar)
    let pen = try #require(bar.button(for: .pen))
    let point = pen.convert(CGPoint(x: pen.bounds.midX, y: pen.bounds.midY), to: bar.superview)
    #expect(bar.hitTest(point) === pen)
  }

  /// 折叠后只保留六点把手与展开按钮，参数关闭，当前画图工具可继续使用。
  @Test func collapsedToolbarKeepsDragAndExpandControls() throws {
    let bar = RecordingToolsBar()
    defer { bar.close(animated: false) }
    let hud = try #require(bar.subviews.first as? HUDBar)
    let fold = try #require(hud.stack.arrangedSubviews.dropFirst().first as? NSButton)
    let expanded = bar.frame.size
    var state = RecordingTools()
    state.apply(.mode(.pen))
    bar.update(state, escapes: true)
    var dismissed = 0
    bar.onDismissOptions = { dismissed += 1 }
    fold.performClick(nil)
    #expect(bar.isCollapsed && !bar.hasOptions && dismissed == 1)
    #expect(hud.stack.arrangedSubviews.count == 2)
    #expect(bar.frame.width < 130 && bar.frame.height == expanded.height)
    #expect(fold.accessibilityLabel() == "展开工具栏" && fold.image != nil)
    state.apply(.focus(.halo))
    bar.update(state, escapes: true)
    #expect(!bar.hasOptions && bar.accessibilityHelp()?.contains("画笔") == true)
    #expect(bar.hitTest(CGPoint(x: 28, y: 36)) === bar)
    fold.performClick(nil)
    #expect(!bar.isCollapsed && bar.frame.size == expanded)
    #expect(bar.button(for: .pen)?.accessibilityValue() as? String == "已选择")
    #expect(fold.accessibilityLabel() == "折叠工具栏")
  }

  /// 折叠与展开保持左边缘，紧凑状态仍可移动，参数刷新不会恢复旧位置。
  @Test func collapsedToolbarCanMoveAndExpandAtItsNewPosition() {
    let bar = RecordingToolsBar()
    defer { bar.close(animated: false) }
    let visible = CGRect(x: -20000, y: -20000, width: 1400, height: 1000)
    let anchor = CGRect(x: -19300, y: -19700, width: 200, height: 40)
    bar.arrange(anchor: anchor, visible: visible)
    let original = bar.panel.frame.origin
    bar.setCollapsed(true)
    #expect(bar.panel.frame.origin == original)
    let dragged = CGPoint(x: -19800, y: -19500)
    bar.panel.setFrameOrigin(dragged)
    bar.windowDidMove(Notification(name: NSWindow.didMoveNotification, object: bar.panel))
    bar.arrange(anchor: anchor.offsetBy(dx: 200, dy: 100), visible: visible)
    #expect(bar.panel.frame.origin == dragged && bar.isCollapsed)
    bar.setCollapsed(false)
    #expect(bar.panel.frame.origin == dragged && !bar.isCollapsed)
    #expect(visible.contains(bar.panel.frame))
    #expect(!bar.panel.isVisible && !bar.panel.isKeyWindow)
  }

  /// 指示尾末端保留圆弧宽度，朝上与朝下使用同一条对称曲线，避免回到尖 V 形。
  @Test(arguments: [true, false])
  func bubbleTipHasARoundedEnd(_ pointsUp: Bool) {
    let origin = CGPoint(x: 50, y: 50)
    let path = RecordingTools.bubbleTip(at: origin, pointsUp: pointsUp)
    let direction: CGFloat = pointsUp ? 1 : -1
    let nearEnd = origin.y + direction * (RecordingTools.bubbleArrowHeight - 0.5)
    #expect(path.contains(CGPoint(x: origin.x - 1.5, y: nearEnd)))
    #expect(path.contains(CGPoint(x: origin.x + 1.5, y: nearEnd)))
    #expect(path.boundingBox.width == RecordingTools.bubbleArrowHalfWidth * 2)
    #expect(path.boundingBox.height == RecordingTools.bubbleArrowHeight)
  }

  /// 弹出包含缩放和渐显，收起渐隐，减弱动态效果仅保留透明度动画。
  @Test func surfaceAnimationsRespectReducedMotionAndCurrentOpacity() throws {
    let source = CALayer()
    source.opacity = 0.6
    let opening = RecordingToolsBar.visibilityAnimation(
      show: true, anchor: CGPoint(x: 100, y: 8), rise: -6, from: source, reduced: false)
    let animations = try #require(opening.animations as? [CABasicAnimation])
    #expect(animations.map(\.keyPath) == ["opacity", "transform"])
    #expect(try #require(animations.first?.fromValue as? NSNumber).floatValue == 0.6)
    let closing = RecordingToolsBar.visibilityAnimation(
      show: false, anchor: .zero, rise: 6, from: source, reduced: false)
    #expect(closing.duration == Style.fadeOut)
    for show in [true, false] {
      let reduced = RecordingToolsBar.visibilityAnimation(
        show: show, anchor: .zero, rise: 6, reduced: true)
      #expect(reduced.animations?.count == 1 && reduced.duration == 0.2)
      #expect((reduced.animations?.first as? CABasicAnimation)?.keyPath == "opacity")
    }
  }

  /// 屏外仅驱动图层动画，关闭中重新打开不会被旧回调隐藏，真正结束时立即清理。
  @Test func visibilityCanReverseWithoutStaleHideCallbacks() async throws {
    let bar = RecordingToolsBar()
    defer { bar.close() }
    bar.setSurfaceShown(true, parameters: false)
    #expect(bar.isShown && !bar.panel.ignoresMouseEvents)
    #expect(bar.layer?.animation(forKey: RecordingToolsBar.visibilityAnimationKey) != nil)
    bar.hide()
    #expect(!bar.isShown && bar.panel.ignoresMouseEvents)
    bar.setSurfaceShown(true, parameters: false)
    try await Task.sleep(for: .milliseconds(350))
    #expect(bar.isShown && !bar.isHidden && !bar.panel.ignoresMouseEvents)
    #expect(!bar.panel.isVisible)
    var state = RecordingTools()
    state.apply(.mode(.pen))
    bar.update(state, escapes: true)
    let parameters = try #require(bar.optionsPanel.contentView)
    let surface = try #require(parameters.subviews.first as? HUDBar)
    let count = surface.stack.arrangedSubviews.count
    bar.setSurfaceShown(true, parameters: true)
    bar.dismissOptions()
    bar.update(state, escapes: true)
    #expect(surface.stack.arrangedSubviews.count == count && count > 0)
    bar.setSurfaceShown(true, parameters: true)
    try await Task.sleep(for: .milliseconds(350))
    #expect(!parameters.isHidden && !bar.optionsPanel.ignoresMouseEvents)
    bar.close(animated: false)
    #expect(!bar.isShown && bar.isHidden && bar.layer?.animationKeys()?.isEmpty != false)
  }

  /// 结束时先点穿和渐隐，再释放两层窗口，全部验证在不显示窗口的图层上进行。
  @Test func closingReleasesContentAfterTheFade() async throws {
    let bar = RecordingToolsBar()
    defer { bar.close(animated: false) }
    bar.setSurfaceShown(true, parameters: false)
    bar.close()
    #expect(!bar.isShown && bar.panel.ignoresMouseEvents)
    #expect(bar.panel.contentView != nil)
    try await Task.sleep(for: .milliseconds(350))
    #expect(bar.panel.contentView == nil && bar.optionsPanel.contentView == nil)
    #expect(!bar.panel.isVisible && !bar.optionsPanel.isVisible)
  }

  /// 小屏、负坐标副屏和控制条贴边时工具箱仍保持在可见区内。
  @Test(arguments: [
    CGRect(x: 0, y: 0, width: 800, height: 600),
    CGRect(x: -1920, y: -200, width: 1920, height: 1056),
  ])
  func toolsPlacementClampsToVisibleScreen(_ visible: CGRect) {
    for y in [visible.minY, visible.midY, visible.maxY - 40] {
      for x in [visible.minX, visible.midX, visible.maxX - 40] {
        let frame = RecordingTools.frame(
          size: CGSize(width: 400, height: 180),
          anchor: CGRect(x: x, y: y, width: 180, height: 40), visible: visible)
        #expect(visible.contains(frame))
      }
    }
  }

  /// 结束时没有窗口和闭包环留住画板或工具箱。
  @Test func closingReleasesCanvasAndToolbar() throws {
    weak var weakCanvas: RecordingCanvas?
    weak var weakBar: RecordingToolsBar?
    try autoreleasepool {
      let canvas = try #require(RecordingCanvas(region: region))
      let bar = RecordingToolsBar()
      weakCanvas = canvas
      weakBar = bar
      canvas.close()
      bar.close()
    }
    #expect(weakCanvas == nil && weakBar == nil)
  }
}
