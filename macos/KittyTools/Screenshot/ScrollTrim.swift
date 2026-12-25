// 长截图的非破坏性首尾裁剪。两个端点、预览遮罩和输出统一使用拼接画布的绝对行号。
import AppKit

/// 未移动的边随画布生长，移动的边固定在行与行之间；末端为开区间。
struct ScrollTrim: Equatable {
  enum Edge { case top, bottom }
  private var top: Int?
  private var bottom: Int?

  /// 回弹缩短画布时把旧选择夹回有效行，至少保留一行。
  func kept(in rows: Range<Int>) -> Range<Int> {
    guard !rows.isEmpty else { return rows }
    let first = min(max(top ?? rows.lowerBound, rows.lowerBound), rows.upperBound - 1)
    let end = min(max(bottom ?? rows.upperBound, first + 1), rows.upperBound)
    return first..<end
  }

  /// 越过另一条裁线时在相邻一行停住，拖回原边界后恢复自动延伸。
  mutating func move(_ edge: Edge, to row: Int, in rows: Range<Int>) {
    guard !rows.isEmpty else { return }
    let current = kept(in: rows)
    switch edge {
    case .top:
      let next = min(max(row, rows.lowerBound), current.upperBound - 1)
      top = next == rows.lowerBound ? nil : next
    case .bottom:
      let next = min(max(row, current.lowerBound + 1), rows.upperBound)
      bottom = next == rows.upperBound ? nil : next
    }
  }

  /// 小预览与实际像素使用相同的上下边界；遮罩只参与显示。
  @MainActor static func draw(
    kept: Range<Int>, shown: Range<Int>, in rect: CGRect, context: CGContext
  ) {
    guard !rect.isEmpty, !shown.isEmpty else { return }
    context.saveGState()
    defer { context.restoreGState() }
    context.clip(to: rect)
    let step = rect.height / CGFloat(shown.count)
    let upper = rect.maxY - CGFloat(kept.lowerBound - shown.lowerBound) * step
    let lower = rect.maxY - CGFloat(kept.upperBound - shown.lowerBound) * step
    context.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
    if upper < rect.maxY {
      context.fill(CGRect(x: rect.minX, y: upper, width: rect.width, height: rect.maxY - upper))
    }
    if lower > rect.minY {
      context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: lower - rect.minY))
    }
    context.setFillColor(Style.Shot.accent.cgColor)
    for y in [upper, lower] where y >= rect.minY && y <= rect.maxY {
      context.fill(CGRect(x: rect.minX, y: y - 0.5, width: rect.width, height: 1))
    }
  }
}

/// 暂停时叠在缩略图上的裁剪手柄。滚动位置条和两个端点各自命中。
final class ScrollTrimOverlay: NSView {
  var onMove: (ScrollTrim.Edge, Int) -> Void = { _, _ in }
  var canStart: () -> Bool = { true }
  private var shown = 0..<0
  private var total = 0..<0
  private var kept = 0..<0
  private var imageHeight: CGFloat = 0
  private var alignBottom = false
  private let top = ScrollTrimHandle(edge: .top)
  private let bottom = ScrollTrimHandle(edge: .bottom)
  fileprivate var activeEdge: ScrollTrim.Edge? {
    didSet {
      top.needsDisplay = true
      bottom.needsDisplay = true
    }
  }

  /// 创建首尾两个独立的滑块，重合时仍能从左右两侧分别操作。
  override init(frame: NSRect) {
    super.init(frame: frame)
    for handle in [top, bottom] { addSubview(handle) }
    isHidden = true
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 同步已显示的图像切片和当前裁线，滚动之后手柄仍能在可见边缘抓到。
  func update(
    shown: Range<Int>, total: Range<Int>, kept: Range<Int>, height: CGFloat, alignBottom: Bool,
    paused: Bool
  ) {
    self.shown = shown
    self.total = total
    self.kept = kept
    imageHeight = height
    self.alignBottom = alignBottom
    isHidden = shown.isEmpty || (!paused && kept == total)
    if !paused, activeEdge != nil { activeEdge = nil }
    for handle in [top, bottom] { handle.isHidden = !paused }
    needsLayout = true
    needsDisplay = true
  }

  /// 缩略图不足一屏时采用与 NSImageView 相同的垂直对齐。
  private var imageRect: CGRect {
    let height = min(bounds.height, imageHeight)
    return CGRect(
      x: 0, y: alignBottom ? 0 : bounds.height - height, width: bounds.width, height: height)
  }

  /// 仅手柄接鼠标，其余位置交给已有的滚动和双击操作。
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    return hit === self ? nil : hit
  }

  /// 布局手柄并更新旁白的相对行号。
  override func layout() {
    super.layout()
    guard !shown.isEmpty else { return }
    for handle in [top, bottom] {
      let isTop = handle.edge == .top
      let row = isTop ? kept.lowerBound : kept.upperBound
      let y =
        imageRect.maxY - CGFloat(row - shown.lowerBound) * imageRect.height / CGFloat(shown.count)
      handle.frame = CGRect(
        x: isTop ? 3 : bounds.width - 61,
        y: min(max(y - 9, 0), max(bounds.height - 18, 0)).rounded(),
        width: 40, height: 18)
      handle.setAccessibilityValue(row - total.lowerBound + (isTop ? 1 : 0))
      handle.setAccessibilityMinValue(isTop ? 1 : kept.lowerBound - total.lowerBound + 1)
      handle.setAccessibilityMaxValue(isTop ? kept.upperBound - total.lowerBound : total.count)
    }
  }

  /// 绘制当前预览切片中被裁去的部分。
  override func draw(_ dirtyRect: NSRect) {
    guard kept != total, let context = NSGraphicsContext.current?.cgContext else { return }
    ScrollTrim.draw(kept: kept, shown: shown, in: imageRect, context: context)
  }

  /// 拖动开始保存指针到边线的偏移，边线在屏外时从可见切片的边缘起拖。
  fileprivate func grabOffset(for edge: ScrollTrim.Edge, at y: CGFloat) -> CGFloat {
    guard !shown.isEmpty else { return 0 }
    let row = min(
      max(edge == .top ? kept.lowerBound : kept.upperBound, shown.lowerBound), shown.upperBound)
    return imageRect.maxY - CGFloat(row - shown.lowerBound) * imageRect.height
      / CGFloat(shown.count) - y
  }

  /// 将指针还原成绝对边界行，顶部为第一行之前，底部为最后一行之后。
  fileprivate func drag(_ edge: ScrollTrim.Edge, at y: CGFloat) {
    guard imageRect.height > 0, !shown.isEmpty else { return }
    let fraction = min(max((imageRect.maxY - y) / imageRect.height, 0), 1)
    onMove(edge, shown.lowerBound + Int((CGFloat(shown.count) * fraction).rounded()))
  }

  /// 旁白每次调整一个源图像素。
  fileprivate func nudge(_ edge: ScrollTrim.Edge, by delta: Int) -> Bool {
    guard !top.isHidden, !isHidden, canStart() else { return false }
    onMove(edge, (edge == .top ? kept.lowerBound : kept.upperBound) + delta)
    needsLayout = true
    layoutSubtreeIfNeeded()
    NSAccessibility.post(element: edge == .top ? top : bottom, notification: .valueChanged)
    return true
  }

  /// 方向键精调最后点过的端点，右移加一行，左移减一行。
  func nudgeActive(by delta: Int) -> Bool {
    guard let activeEdge else { return false }
    return nudge(activeEdge, by: delta)
  }
}

/// 原生响应链中的裁剪端点，分别支持拖动与旁白逐行微调。
private final class ScrollTrimHandle: NSView {
  let edge: ScrollTrim.Edge
  private var grab: CGFloat?
  private var dragged = false
  private var overlay: ScrollTrimOverlay? { superview as? ScrollTrimOverlay }

  /// 标签和滑块的无障碍名称都标明当前端点。
  init(edge: ScrollTrim.Edge) {
    self.edge = edge
    super.init(frame: .zero)
    let name = edge == .top ? "起点" : "终点"
    toolTip = "拖动裁剪" + name + "，← / → 微调一行"
    setAccessibilityElement(true)
    setAccessibilityRole(.slider)
    setAccessibilityLabel("裁剪" + name)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// 深色把手在亮、暗图上都有清楚的外沿。
  override func draw(_ dirtyRect: NSRect) {
    let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
    (overlay?.activeEdge == edge ? Style.Shot.accent : Style.HUD.solidFill).setFill()
    shape.fill()
    Style.Shot.accent.setStroke()
    shape.stroke()
    let name = (edge == .top ? "起点" : "终点") as NSString
    let style: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white,
    ]
    let size = name.size(withAttributes: style)
    name.draw(
      at: CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
      withAttributes: style)
  }

  /// 从当前显示的裁线位置开始记录相对位移。
  override func mouseDown(with event: NSEvent) {
    guard let overlay, overlay.canStart() else { return }
    overlay.activeEdge = edge
    dragged = false
    grab = overlay.grabOffset(for: edge, at: overlay.convert(event.locationInWindow, from: nil).y)
  }

  /// 手柄在拖动中随裁线移动，因此始终使用上层视图坐标。
  override func mouseDragged(with event: NSEvent) {
    guard let overlay, let grab else { return }
    dragged = true
    overlay.drag(edge, at: overlay.convert(event.locationInWindow, from: nil).y + grab)
  }
  /// 已经拖动时采用松手的最终位置，单击仅选中这个端点。
  override func mouseUp(with event: NSEvent) {
    if dragged { mouseDragged(with: event) }
    dragged = false
    grab = nil
  }
  override func accessibilityPerformIncrement() -> Bool { overlay?.nudge(edge, by: 1) ?? false }
  override func accessibilityPerformDecrement() -> Bool { overlay?.nudge(edge, by: -1) ?? false }
}
