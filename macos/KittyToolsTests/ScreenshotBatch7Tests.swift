// 体检第 7 批（截图）单测：快速保存的目录（A28）、长截图时钉图让开（B40）、长截图状态行（B42：正常结束不变橙、只有对不上抖）、
// 选区太矮的长截图说原因（B43）、钉图的按键和右键菜单（C9 D17）、长截图时收走压在选区上的常驻缩略图（B40）、常驻缩略图开关默认开（D18）、截图家族叫法统一（B41）。
// 钉图、常驻缩略图摆在屏外 (-20000, -20000)、从不 makeKey；不读写用户偏好（样式在 Harness 的临时偏好域里），不弹面板、不抢键盘。

import AppKit
import Carbon.HIToolbox
import Testing

@testable import KittyTools

@MainActor @Suite(.serialized)
struct ScreenshotBatch7Tests {
  typealias Harness = SelectionInteractionTests.Harness

  private static let image: CGImage = {
    let context = CGContext(
      data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
    return context.makeImage()!
  }()

  /// 钉上后等淡入（0.12 s）和回弹（0.35 s）放完，透明度、大小才是终值
  private func settle() {
    RunLoop.main.run(until: Date.now.addingTimeInterval(0.5))
  }

  // MARK: A28 快速保存的目录

  // 设置里选的文件夹还在就用它；选过的文件夹没了（拔掉的移动硬盘）退回和没选过一样（系统截屏位置 → 桌面）
  @Test func quickSaveDirectoryFallsBack() throws {
    let folder = FileManager.default.temporaryDirectory.appending(
      path: "kitty-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(ScreenshotOutput.directory(saved: folder.path).path == folder.path)
    let fallback = ScreenshotOutput.directory(saved: nil)
    #expect(ScreenshotOutput.directory(saved: folder.path + "-gone") == fallback)
  }

  // MARK: B40 长截图时钉图让开

  // 和选区相交的钉图不接鼠标、淡到 0.3，不相交的不动；结束后回到用户选的透明度（2026-12-09 设置焕新 5b C11 起是淡过去的：
  // 等淡完再看）
  @Test func pinsStepAsideForScrollCapture() throws {
    let board = PinBoard()
    board.pin(Self.image, frame: CGRect(x: -20000, y: -20000, width: 200, height: 100))
    board.pin(Self.image, frame: CGRect(x: -19000, y: -20000, width: 200, height: 100))
    defer { board.closeAll() }
    settle()
    let (over, aside) = (board.panels[0], board.panels[1])
    over.opacity = 0.6
    aside.opacity = 0.8
    let overPicture = try pictureLayer(in: over)
    let asidePicture = try pictureLayer(in: aside)
    board.suspend(covering: CGRect(x: -19950, y: -19950, width: 400, height: 300))
    settle()
    #expect(over.ignoresMouseEvents)
    #expect(abs(over.alphaValue - 0.3) < 0.01 && overPicture.opacity == 1)
    #expect(!aside.ignoresMouseEvents && !aside.isSuspended)
    #expect(aside.alphaValue == 1 && abs(asidePicture.opacity - 0.8) < 0.01)
    over.opacity = 0.2
    #expect(abs(over.alphaValue - 0.3) < 0.01 && overPicture.opacity == 1)
    board.resume()
    settle()
    #expect(!over.ignoresMouseEvents && !over.isSuspended)
    #expect(over.alphaValue == 1 && abs(overPicture.opacity - 0.2) < 0.01)
    board.suspend(covering: over.frame)
    #expect(abs(over.alphaValue - 0.2) < 0.01 && overPicture.opacity == 1)
    board.resume()
    #expect(over.alphaValue == 1 && abs(overPicture.opacity - 0.2) < 0.01)
  }

  /// 定位承载钉图位图的合成层，便于与窗口和控制区的透明度分别核对。
  private func pictureLayer(in panel: PinPanel) throws -> CALayer {
    try #require(panel.contentView?.layer?.sublayers?.first { $0.name == "pin-picture" })
  }

  // 叠着两张常驻缩略图、选区只盖到最底下那张：收走它后上面那张落进同一格，也要一起收走（不留在选区上挡滚轮）
  @Test func shelfCardsFallingIntoRegionAreDismissed() {
    let shelf = ShotShelf()
    let rect = CGRect(x: -20000, y: -20000, width: 200, height: 130)
    // 带着 .saved 角标：已有文件，不往临时目录写拖出用的 PNG
    let badge = FlyCard.Badge.saved(URL(filePath: "/nonexistent/a.png"))
    for _ in 0..<2 {
      shelf.add(Self.image, png: Data(), scale: 2, source: rect, at: rect, badge: badge)
    }
    let (upper, lower) = (shelf.cards[0], shelf.cards[1])
    #expect(upper.rect.minY > lower.rect.maxY)
    shelf.dismiss(covering: CGRect(x: -19950, y: -19990, width: 100, height: 40))
    #expect(lower.isLeaving && upper.isLeaving)
    settle()  // 滑出动画放完、窗口关掉
  }

  // MARK: B42 长截图状态行

  /// 预览上滚轮浏览长图：跟随态 nil、往回看给起始行、滚回最新那头回到跟随、整张放得下时滚不动
  @Test func scrollPreviewBrowse() throws {
    func browse(_ from: Int?, _ points: CGFloat, shown: Range<Int> = 300..<400) -> Int? {
      ScrollCaptureHUD.browse(
        from: from, by: points, shown: shown, total: 0..<400, rowsPerPoint: 4, growingUp: false)
    }
    // 往回滚 10 点 = 40 行（跟随态从现在看的那段算起）
    #expect(browse(nil, 10) == 260)
    #expect(browse(260, 10) == 220)
    // 往前滚回最新那头（含滚过头）：回到跟随
    #expect(browse(260, -10) == nil)
    #expect(browse(260, -1000) == nil)
    // 滚到最前面夹住；长图整张都在预览里时滚不动
    #expect(browse(20, 100) == 0)
    #expect(browse(nil, 10, shown: 0..<400) == nil)
    // 往上接（聊天记录往上翻）：最新的在顶上，贴着顶就是跟随
    #expect(
      ScrollCaptureHUD.browse(
        from: 40, by: 20, shown: 0..<100, total: 0..<400, rowsPerPoint: 4, growingUp: true) == nil)

    // 预览右边的位置指示条：宽 3、离右边 3、上下各留 2，看最前面时贴顶、最后面时贴底
    let box = CGRect(x: 10, y: 100, width: 196, height: 220)
    let top = try #require(ScrollCaptureHUD.scrubberFrame(in: box, shown: 0..<100, total: 0..<1000))
    let bottom = try #require(
      ScrollCaptureHUD.scrubberFrame(in: box, shown: 900..<1000, total: 0..<1000))
    #expect(top.width == 3 && box.maxX - top.maxX == 3)
    #expect(abs(box.maxY - 2 - top.maxY) < 0.01 && abs(bottom.minY - (box.minY + 2)) < 0.01)
    #expect(top.size == bottom.size && top.height >= 20)
    // 半截高的长图：条占一半、落在正中
    let half = try #require(
      ScrollCaptureHUD.scrubberFrame(in: box, shown: 50..<150, total: 0..<200))
    #expect(abs(half.height - (box.height - 4) / 2) < 0.01 && abs(half.midY - box.midY) < 0.01)
    // 长图整张都在预览里：不画
    #expect(ScrollCaptureHUD.scrubberFrame(in: box, shown: 0..<200, total: 0..<200) == nil)
  }

  /// 经屏外 HUD 的原生位置条拖动和键盘入口回看，覆盖两种生长方向与窗外松手。
  @Test(arguments: [false, true]) func scrollPreviewScrubberMovesToCapturedRows(growingUp: Bool)
    throws
  {
    let page = try ScreenshotTests.render([
      "A record of captured rows", "Blue clouds glide slowly", "Swift structs and protocols",
      "敏捷的棕色狐狸跳过了懒狗", "日本語の文書見本", "한국어 텍스트", "Привет мир",
      "Good afternoon", "Different shapes appear", "Last row of this example",
    ])
    let offsets = growingUp ? [720, 480, 240, 0] : [0, 240, 480, 720]
    let frames = try offsets.map { y in
      try #require(page.cropping(to: CGRect(x: 0, y: y, width: 400, height: 480)))
    }
    var stitcher = try #require(
      ScrollStitcher(first: frames[0], scrollbarWidth: 8, maxHeight: 30_000))
    let first = stitcher
    for frame in frames.dropFirst() { _ = stitcher.add(frame) }
    #expect(stitcher.outputHeight > 900 && stitcher.isGrowingUp == growingUp)

    let bounds = CGRect(x: 0, y: 0, width: ScrollCaptureHUD.width, height: 420)
    let window = NSWindow(
      contentRect: bounds.offsetBy(dx: -20000, dy: -20000),
      styleMask: .borderless, backing: .buffered, defer: false)
    let hud = ScrollCaptureHUD()
    hud.frame = bounds
    window.contentView = hud
    hud.layoutSubtreeIfNeeded()
    let scrubber = try #require(descendants(hud).compactMap { $0 as? ScrollPreviewScrubber }.first)
    hud.updatePreview(stitcher: first, scale: 2)
    #expect(scrubber.isHidden)
    hud.updatePreview(stitcher: stitcher, scale: 2)
    #expect(!scrubber.isHidden && scrubber.accessibilityLabel() == "长截图预览位置")
    #expect(scrubber.accessibilityValue() as? Int == (growingUp ? 0 : 100))
    var requests: [Int?] = []
    var actions: [ScrollCaptureHUD.Item] = []
    hud.onAction = { actions.append($0) }
    hud.onBrowse = {
      requests.append(hud.browseFrom)
      hud.updatePreview(stitcher: stitcher, scale: 2)
    }
    defer { hud.onBrowse = {} }
    func mouse(_ type: NSEvent.EventType, y: CGFloat, clicks: Int = 1) throws -> NSEvent {
      let point = scrubber.convert(CGPoint(x: scrubber.bounds.midX, y: y), to: nil)
      return try #require(
        NSEvent.mouseEvent(
          with: type, location: point, modifierFlags: [],
          timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
          clickCount: clicks, pressure: 1))
    }
    let start = growingUp ? scrubber.bounds.maxY - 6 : scrubber.bounds.minY + 6
    let point = scrubber.convert(CGPoint(x: scrubber.bounds.midX, y: start), to: hud)
    #expect(hud.hitTest(point) === scrubber)
    scrubber.mouseDown(with: try mouse(.leftMouseDown, y: start))
    #expect(hud.isScrubbing && requests.isEmpty)
    scrubber.mouseDragged(with: try mouse(.leftMouseDragged, y: scrubber.bounds.midY))
    #expect(hud.browseFrom != nil && requests.count == 1)
    let oppositeEdge = growingUp ? scrubber.bounds.minY - 30 : scrubber.bounds.maxY + 30
    scrubber.mouseUp(with: try mouse(.leftMouseUp, y: oppositeEdge))
    #expect(!hud.isScrubbing && requests.count == 2)
    #expect(scrubber.accessibilityValue() as? Int == (growingUp ? 100 : 0))
    let arrow = UInt32(growingUp ? kVK_UpArrow : kVK_DownArrow)
    func sessionKeys() -> [(hotKey: HotKey, characters: String, item: ScrollCaptureHUD.Item)] {
      ScrollCaptureHUD.sessionKeys(
        a: kVK_ANSI_A, c: kVK_ANSI_C, s: kVK_ANSI_S, paused: hud.sampling == .paused)
    }
    #expect(!sessionKeys().contains { $0.hotKey.keyCode == arrow })
    hud.onAction = { item in
      switch item {
      case .toggleSampling: hud.sampling = .paused
      case .browsePreview(let direction): hud.movePreview(by: direction)
      default: break
      }
      actions.append(item)
    }
    hud.press(try #require(sessionKeys().first { $0.hotKey.keyCode == UInt32(kVK_ANSI_P) }).item)
    let browse = try #require(sessionKeys().first { $0.hotKey.keyCode == arrow }).item
    hud.press(browse)
    #expect(scrubber.accessibilityValue() as? Int == (growingUp ? 90 : 10))
    #expect(
      growingUp
        ? scrubber.accessibilityPerformDecrement() : scrubber.accessibilityPerformIncrement())
    #expect(scrubber.accessibilityValue() as? Int == (growingUp ? 80 : 20))
    scrubber.mouseDown(with: try mouse(.leftMouseDown, y: scrubber.bounds.midY, clicks: 2))
    #expect(hud.browseFrom == nil && !hud.isScrubbing && !window.isKeyWindow)
    #expect(actions == [.toggleSampling, .browsePreview(growingUp ? -1 : 1)])
  }

  /// 从原生布局查找目标控件，无需打开可成为前台的窗口。
  private func descendants(_ view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants($0) }
  }

  @Test func scrollStatusTones() {
    func status(
      _ notice: ScrollCapture.Status?, _ isFull: Bool, _ isLost: Bool, _ isAutoScrolling: Bool
    ) -> ScrollCapture.Status {
      ScrollCapture.status(
        notice: notice, isFull: isFull, isLost: isLost, isAutoScrolling: isAutoScrolling)
    }
    // 平常的操作说明：不变色、不播报
    let idle = status(nil, false, false, false)
    #expect(idle.tone == .normal && !idle.announces)
    #expect(status(nil, false, false, true).text.hasPrefix("自动滚动中"))
    // 最长了是正常结束：不变橙、要播报，文案是「拷贝」
    let full = status(nil, true, true, false)
    #expect(full == ScrollCapture.Status(text: "已经最长了，按 ↩ 拷贝"))
    // 对不上：橙色、抖一下
    #expect(status(nil, false, true, false).tone == .lost)
    // 停留的提示优先：到底了是平常色，缺授权是橙色不抖
    let bottom = ScrollCapture.Status(text: "已经滚到底了")
    #expect(status(bottom, true, true, false) == bottom)
    #expect(bottom.tone == .normal && bottom.announces)
    // 停在「到底了」后又对不上：对不上盖过平常色的提示（橙、抖、播报）；橙色的提示照旧优先
    #expect(status(bottom, false, true, false).tone == .lost)
    let lostStop = ScrollCapture.Status(text: "对不上，已停止自动滚动", tone: .lost)
    #expect(status(lostStop, false, true, false) == lostStop)
    // 浏览提示只盖过平常的操作说明，不播报；对不上、最长了、停留的提示都优先
    let browsing = ScrollCapture.status(
      notice: nil, isFull: false, isLost: false, isAutoScrolling: false, isBrowsing: true)
    #expect(browsing == ScrollCapture.Status(text: "双击预览回到最新", announces: false))
    for (notice, isFull, isLost) in [
      (nil, true, false), (nil, false, true), (bottom, false, false),
    ] as [(ScrollCapture.Status?, Bool, Bool)] {
      #expect(
        ScrollCapture.status(
          notice: notice, isFull: isFull, isLost: isLost, isAutoScrolling: false, isBrowsing: true)
          != browsing)
    }
  }

  /// Esc 上膛（第四轮体检 U3）：长图比第一帧长了才上膛，只有一帧时一下放弃；上膛的提示盖过别的提示、危险色、播报。
  /// 抓帧间隔（F1）：自动滚动 160 ms；手动 40 ms，连着 5 帧没变化放宽到 200 ms
  @Test func scrollEscapeArmsAndIdleInterval() {
    #expect(!ScrollCapture.escapeArms(height: 480, frameHeight: 480))
    #expect(ScrollCapture.escapeArms(height: 481, frameHeight: 480))
    let armed = ScrollCapture.status(
      notice: ScrollCapture.Status(text: "已经滚到底了"), isFull: true, isLost: true,
      isAutoScrolling: false, isBrowsing: true, isArmed: true)
    #expect(armed == ScrollCapture.Status(text: "再按一次 Esc 放弃这张长图", tone: .danger))
    #expect(armed.announces)
    #expect(
      ScrollCapture.status(notice: nil, isFull: false, isLost: false, isAutoScrolling: false).tone
        == .normal)
    // 按两下的时窗和录制条的放弃同一份（RecordingHUD.Discard，2 秒，那边有单测）
    #expect(ScrollCapture.interval(isAutoScrolling: true, quietFrames: 10) == .milliseconds(160))
    // 手动滚、画面在动：不等，下一帧和这一帧叠着截（2026-11-12：原来固定睡 40 ms，慢一些的机器上一甩就滚过一整屏）
    #expect(ScrollCapture.interval(isAutoScrolling: false, quietFrames: 0) == nil)
    #expect(ScrollCapture.interval(isAutoScrolling: false, quietFrames: 1) == .milliseconds(40))
    #expect(ScrollCapture.interval(isAutoScrolling: false, quietFrames: 4) == .milliseconds(40))
    #expect(ScrollCapture.interval(isAutoScrolling: false, quietFrames: 5) == .milliseconds(200))
  }

  // 面板按钮叫法和截图工具栏一致：拷贝 / 存储到「访达里的名字」/ 另存为…（B41）
  @Test func scrollPanelUsesShotWording() throws {
    let folder = FileManager.default.displayName(atPath: ScreenshotOutput.saveDirectory.path)
    #expect(ScreenshotOutput.saveTitle == "存储到「\(folder)」")  // 四处共用的叫法
    func views(in view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + views(in: $0) } }
    let tips = Set(views(in: ScrollCaptureHUD()).compactMap { ($0 as? NSButton)?.toolTip })
    // 面板上「另存为…」在存储右边的 ▾ 菜单里（2026-10-26 加「标注」时收进去的），按钮提示只剩这三样
    #expect(
      tips.isSuperset(of: [
        "拷贝（↩）", "存储到「\(folder)」（⌘S）", "存储到「\(folder)」 / 另存为…", "标注（A）",
      ]))
    let h = Harness()
    h.makeSelection()
    #expect(h.toolbar?.button(for: .output(.save))?.toolTip == "存储到「\(folder)」（⌘S）")
  }

  // MARK: B43 选区太矮

  // 不到 60 点高按 S：不进长截图，提示音 + 顶部提示 + 播报原因；拉高了再按就交出选区
  @Test func shortSelectionExplainsScroll() async {
    let h = Harness()
    h.drag(CGPoint(x: 300, y: 300), CGPoint(x: 700, y: 340))
    let refused = await h.outcome { h.key(kVK_ANSI_S, "s") }
    if case .color(let text)? = refused {
      #expect(text == "没交回结果")
    } else {
      Issue.record("太矮的选区也进了长截图：\(String(describing: refused))")
    }
    #expect(h.view.announcement == "选区太矮，拉高一点再长截图")
    h.key(kVK_Escape, "\u{1b}")
    h.drag(CGPoint(x: 300, y: 200), CGPoint(x: 700, y: 400))
    let accepted = await h.outcome { h.key(kVK_ANSI_S, "s") }
    guard case .scroll? = accepted else {
      Issue.record("够高的选区没进长截图：\(String(describing: accepted))")
      return
    }
  }

  /// 画了标注再按 S：照旧进长截图，但说一声标注去哪儿了（拍板 D1）
  @Test func scrollWithAnnotationsExplainsItself() async {
    let h = Harness()
    h.drag(CGPoint(x: 300, y: 200), CGPoint(x: 700, y: 400))
    h.key(kVK_ANSI_1, "1")  // 矩形
    h.drag(CGPoint(x: 340, y: 240), CGPoint(x: 500, y: 320))
    #expect(h.view.hasAnnotations)
    let outcome = await h.outcome { h.key(kVK_ANSI_S, "s") }
    guard case .scroll? = outcome else {
      Issue.record("有标注时没进长截图：\(String(describing: outcome))")
      return
    }
    #expect(h.view.announcement == "长截图不带这些标注，拼完可以在长图上标")
  }

  /// 经屏外手柄、键盘、旁白和恢复按钮检查从缩略图位置到源图行的换算。
  @Test func trimHandlesUseSourceRowsAndRestoreFullImage() throws {
    let hud = ScrollCaptureHUD()
    let window = NSWindow(
      contentRect: CGRect(x: -20000, y: -20000, width: 216, height: 420), styleMask: .borderless,
      backing: .buffered, defer: false)
    window.contentView = hud
    let stitcher = try #require(
      ScrollStitcher(first: Self.image, scrollbarWidth: 0, maxHeight: 1000))
    hud.sampling = .paused
    hud.layoutSubtreeIfNeeded()
    hud.updatePreview(stitcher: stitcher, scale: 2)
    let overlay = try #require(descendants(hud).compactMap { $0 as? ScrollTrimOverlay }.first)
    var trim = ScrollTrim()
    hud.onAction = { [weak hud] action in
      switch action {
      case .trim(let edge, let row): trim.move(edge, to: row, in: stitcher.rows)
      case .nudgeTrim(let delta): hud?.nudgeTrim(by: delta)
      case .restoreFullImage: trim = ScrollTrim()
      default: return
      }
      hud?.trim = trim
    }
    hud.layoutSubtreeIfNeeded()
    let top = try #require(overlay.subviews.first { $0.accessibilityLabel() == "裁剪起点" })
    let bottom = try #require(overlay.subviews.first { $0.accessibilityLabel() == "裁剪终点" })
    let start = top.convert(CGPoint(x: top.bounds.midX, y: top.bounds.midY), to: nil)
    /// 本地响应方法接收模拟鼠标位移，不投递到系统队列。
    func mouse(_ type: NSEvent.EventType, dy: CGFloat) throws -> NSEvent {
      try #require(
        NSEvent.mouseEvent(
          with: type, location: CGPoint(x: start.x, y: start.y + dy), modifierFlags: [],
          timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
          clickCount: 1, pressure: 1))
    }
    top.mouseDown(with: try mouse(.leftMouseDown, dy: 0))
    top.mouseDragged(with: try mouse(.leftMouseDragged, dy: -10))
    top.mouseUp(with: try mouse(.leftMouseUp, dy: -25))
    // 400 像素宽的图片显示为 196 点，实际高度为 98 点。
    #expect(trim.kept(in: stitcher.rows) == 51..<200)
    let keys = ScrollCaptureHUD.sessionKeys(
      a: kVK_ANSI_A, c: kVK_ANSI_C, s: kVK_ANSI_S, paused: true)
    let right = try #require(keys.first { $0.hotKey.keyCode == UInt32(kVK_RightArrow) })
    hud.press(right.item)
    #expect(trim.kept(in: stitcher.rows) == 52..<200)
    #expect(bottom.accessibilityPerformDecrement())
    #expect(trim.kept(in: stitcher.rows) == 52..<199)
    let reset = try #require(
      descendants(hud).compactMap { $0 as? NSButton }.first { $0.title == "恢复全图" })
    #expect(reset.isEnabled && !reset.isHidden)
    reset.performClick(nil)
    #expect(trim.kept(in: stitcher.rows) == stitcher.rows && !reset.isEnabled)
    hud.sampling = .capturing
    #expect(overlay.isHidden && reset.isHidden)
  }

  /// P 和实际按钮都切换采集，暂停时空格不会启动自动滚动。
  @Test func scrollPanelPauseControlsAreIndependent() throws {
    let hud = ScrollCaptureHUD()
    var actions: [ScrollCaptureHUD.Item] = []
    hud.onAction = { actions.append($0) }
    func buttons(in view: NSView) -> [NSButton] {
      view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons(in: $0) }
    }
    let capture = try #require(buttons(in: hud).first { $0.toolTip == "暂停采集（P）" })
    let auto = try #require(buttons(in: hud).first { $0.toolTip == "自动滚动（空格）" })
    capture.performClick(nil)
    #expect(actions == [.toggleSampling])
    hud.sampling = .paused
    #expect(capture.accessibilityLabel() == "继续采集（P）" && !auto.isEnabled)
    let pixels = try #require(buttons(in: hud).first { $0.toolTip == "查看实际像素（I）" })
    #expect(!pixels.isHidden)
    pixels.performClick(nil)
    hud.showsPixelPreview = true
    #expect(pixels.accessibilityLabel() == "关闭实际像素（I）")
    let pausedKeys = ScrollCaptureHUD.sessionKeys(
      a: kVK_ANSI_A, c: kVK_ANSI_C, s: kVK_ANSI_S, paused: true)
    for (code, count) in [(kVK_Space, 1), (kVK_ANSI_I, 2), (kVK_ANSI_P, 2)] {
      let action = try #require(pausedKeys.first { $0.hotKey.keyCode == UInt32(code) })
      for _ in 0..<count { hud.press(action.item) }
    }
    #expect(
      actions == [.toggleSampling, .togglePixelPreview, .togglePixelPreview, .toggleSampling])
    hud.sampling = .reconnecting
    #expect(!auto.isEnabled && capture.toolTip == "暂停采集（P）" && pixels.isHidden)
    hud.sampling = .capturing
    #expect(auto.isEnabled && capture.isEnabled)
  }

  /// 长截图面板：A 进标注；存储右边的 ▾ 弹「存储到「桌面」／另存为…」，点了交回 saveAs
  @MainActor @Test func scrollPanelAnnotateAndSaveMenu() throws {
    let hud = ScrollCaptureHUD()
    var actions: [ScrollCaptureHUD.Item] = []
    hud.onAction = { actions.append($0) }
    let window = NSWindow(
      contentRect: CGRect(x: -20000, y: -20000, width: ScrollCaptureHUD.width, height: 360),
      styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = hud
    window.layoutIfNeeded()
    defer { window.orderOut(nil) }
    // 面板不当 key（issue #57）：按键走长截图期间临时挂的快捷键，A 那一个交给 press
    let keys = ScrollCaptureHUD.sessionKeys(a: kVK_ANSI_A, c: kVK_ANSI_C, s: kVK_ANSI_S)
    let a = try #require(
      keys.first { $0.hotKey == HotKey(keyCode: UInt32(kVK_ANSI_A), modifiers: 0) })
    hud.press(a.item)
    if case .output(.annotate)? = actions.first {
    } else {
      Issue.record("按 A 没进标注：\(actions)")
    }
    func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }
    let caret = try #require(
      all(hud).compactMap { $0 as? NSButton }.first {
        $0.toolTip == ScreenshotOutput.saveTitle + " / 另存为…"
      })
    caret.performClick(nil)
    #expect(actions.count == 1)  // 只弹菜单，不出图
    let menu = try #require(hud.subviews.compactMap { $0 as? HUDMenu }.first)
    let rows = all(menu).filter { $0.accessibilityRole() == .button }
    #expect(rows.compactMap { $0.accessibilityLabel() } == [ScreenshotOutput.saveTitle, "另存为…"])
    _ = rows.last?.accessibilityPerformPress()
    if case .output(.saveAs)? = actions.last {
    } else {
      Issue.record("菜单里的另存为没交回：\(actions)")
    }
    #expect(hud.subviews.compactMap { $0 as? HUDMenu }.isEmpty)  // 点了就收起
  }

  /// 长截图面板上的键（issue #57：面板不当 key，挂成长截图期间的临时快捷键）：Esc 上膛 / 放弃、↩ 和小键盘 Enter 拷贝、
  /// 空格开关自动滚动、A 标注、⌘C 拷贝、⌘S 存储、⇧⌘S 另存为；字母用调用方给的键位（法语 A 在 Q 上）。空格按住不放不反复开关
  @Test func scrollPanelSessionKeys() {
    let command = UInt32(cmdKey)
    let keys = ScrollCaptureHUD.sessionKeys(a: kVK_ANSI_Q, c: kVK_ANSI_C, s: kVK_ANSI_S)
    let table = keys.map { "\($0.hotKey.keyCode)/\($0.hotKey.modifiers)/\($0.item)" }
    let want: [(Int, UInt32, ScrollCaptureHUD.Item)] = [
      (kVK_Escape, 0, .escape), (kVK_Return, 0, .output(.copy)),
      (kVK_ANSI_KeypadEnter, 0, .output(.copy)), (kVK_Space, 0, .toggleAuto),
      (kVK_ANSI_Q, 0, .output(.annotate)), (kVK_ANSI_P, 0, .toggleSampling),
      (kVK_ANSI_C, command, .output(.copy)),
      (kVK_ANSI_S, command, .output(.save)),
      (kVK_ANSI_S, command | UInt32(shiftKey), .output(.saveAs)),
    ]
    #expect(table == want.map { "\($0.0)/\($0.1)/\($0.2)" })
    let session = keys.map {
      HotKeyCenter.SessionKey(hotKey: $0.hotKey, characters: $0.characters, handler: {})
    }
    #expect(HotKeyCenter.sessionEscapeIndex(session) == 0)
    #expect(HotKeyCenter.sessionEscapeIndex(Array(session.dropFirst())) == nil)
    let paused = ScrollCaptureHUD.sessionKeys(
      a: kVK_ANSI_Q, c: kVK_ANSI_C, s: kVK_ANSI_S, paused: true)
    #expect(paused.suffix(6).map(\.item) == [
      .togglePixelPreview, .togglePixelPreview, .browsePreview(-1), .browsePreview(1),
      .nudgeTrim(-1), .nudgeTrim(1),
    ])
    #expect(paused.suffix(6).map { Int($0.hotKey.keyCode) } == [
      kVK_ANSI_I, kVK_ANSI_V, kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow,
    ])
    let hud = ScrollCaptureHUD()
    var actions: [ScrollCaptureHUD.Item] = []
    hud.onAction = { actions.append($0) }
    hud.press(.toggleAuto)
    hud.press(.toggleAuto)
    hud.press(.escape)
    #expect(actions == [.toggleAuto, .escape])
  }

  // MARK: C9 D17 钉图的按键与右键菜单

  // 右键菜单：拷贝 / 识字并拷贝 O / 翻译 / 存储到「X」⌘S / 另存为… ⇧⌘S ｜ 透明度 / 放大 ⌘+ / 缩小 ⌘- / 原始大小 ⌘0 ｜ 关闭 ⌘W
  @Test func pinMenuMatchesShotOutputs() throws {
    let board = PinBoard()
    var outputs: [RegionSelector.Action] = []
    var fileCopies: [(CGImage, CGFloat)] = []
    board.output = { action, _, _ in outputs.append(action) }
    board.copyAsFile = { fileCopies.append(($0, $1)) }
    let image = Self.image
    board.pin(image, frame: CGRect(x: -20000, y: -20000, width: 200, height: 100), scale: 2)
    defer { board.closeAll() }
    let view = try #require(board.panels.first?.contentView)
    let event = try #require(
      NSEvent.mouseEvent(
        with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    let menu = try #require(view.menu(for: event))
    let folder = FileManager.default.displayName(atPath: ScreenshotOutput.saveDirectory.path)
    // 翻译这个功能关着（跟本机的功能开关）时没有「翻译」这一项
    let translates = Feature.translate.isOn
    let outputTitles = ["拷贝", "拷贝图像", "识字并拷贝", "查看识字结果"]
      + (translates ? ["翻译"] : []) + ["存储到「\(folder)」", "另存为…"]
    let titles = Set(menu.items.map(\.title))
    #expect(titles.contains("翻译") == translates)
    #expect(titles.isSuperset(of: ["共享…", "透明度", "继续标注", "原位选字", "锁定钉图", "关闭"]))
    func key(_ title: String) -> String? {
      menu.items.first { $0.title == title }.map {
        "\($0.keyEquivalentModifierMask.rawValue):\($0.keyEquivalent)"
      }
    }
    let command = NSEvent.ModifierFlags.command.rawValue
    let shiftCommand = NSEvent.ModifierFlags([.command, .shift]).rawValue
    #expect(key("拷贝") == "\(command):c" && key("识字并拷贝") == "0:o")
    #expect(key("存储到「\(folder)」") == "\(command):s" && key("另存为…") == "\(shiftCommand):s")
    #expect(key("原始大小") == "\(command):0" && key("关闭") == "\(command):w")
    #expect(key("放大") == "\(command):+" && key("缩小") == "\(command):-")
    // 菜单项点下去走对应的输出
    for title in outputTitles + ["拷贝为 PNG 文件"] {
      let items = menu.items.filter { $0.title == title }
      #expect(items.count == 1)
      let item = try #require(items.first)
      #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
    }
    #expect(outputs == [.copy, .copy, .recognize, .inspect] + (translates ? [.translate] : []) + [.save, .saveAs])
    // 按键和菜单查同一张表（performKeyEquivalent 要钉图真是 key，经 keyDown 走同一个查表）：
    // ⌘C 拷贝、⌘S 快速保存、⇧⌘S 另存为、单键 O 识字并拷贝；按住不放不反复执行
    outputs = []
    func press(
      _ keyCode: Int, _ key: String, _ flags: NSEvent.ModifierFlags = [], repeating: Bool = false
    ) throws {
      view.keyDown(
        with: try #require(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: repeating, keyCode: UInt16(keyCode))))
    }
    try press(kVK_ANSI_C, "c", .command)
    try press(kVK_ANSI_S, "s", .command)
    try press(kVK_ANSI_S, "s", [.command, .shift])
    try press(kVK_ANSI_S, "s", [.command, .capsLock])  // 大写锁定不算修饰键
    try press(kVK_ANSI_O, "o")
    try press(kVK_ANSI_O, "o", repeating: true)
    #expect(outputs == [.copy, .save, .saveAs, .save, .recognize])
    let fileCopy = try #require(fileCopies.first)
    #expect(fileCopies.count == 1 && fileCopy.0 === image && fileCopy.1 == 2)
  }

  // 滚动拿来做什么（2026-11-24 拍板）：滚轮、平滑滚动换出来的滚轮、妙控鼠标缩放；触控板两指滑不管（缩放交给捏合）；
  // 按着 ⌘ 都是调透明度（一行 5%）
  @Test func pinScrollUse() {
    func use(
      _ delta: CGFloat, precise: Bool = false, phased: Bool = false, momentum: Bool = false,
      command: Bool = false, magicMouse: Bool = false
    ) -> PinPanel.ScrollUse {
      PinPanel.scrollUse(
        delta, precise: precise, phased: phased, momentum: momentum, command: command,
        magicMouse: magicMouse)
    }
    #expect(use(1) == .zoom(8))
    #expect(use(40, precise: true) == .zoom(8), "平滑滚动换出来的一行")
    #expect(use(40, precise: true, phased: true) == .none, "触控板")
    #expect(use(40, precise: true, phased: true, magicMouse: true) == .zoom(40), "妙控鼠标")
    #expect(use(-2, command: true) == .opacity(-0.1))
    #expect(use(8, precise: true, phased: true, command: true) == .opacity(0.05), "⌘ + 触控板")
    #expect(
      use(80, precise: true, phased: true, momentum: true, command: true) == .none, "⌘ 手势的惯性不调")
    #expect(
      use(40, precise: true, phased: true, momentum: true, magicMouse: true) == .zoom(40),
      "妙控鼠标的惯性照旧缩放")
  }

  // 拖着拨滚轮（2026-12-24）：拖动中窗口报的位置慢约 0.1 秒，缩放按指针算钉图此刻在哪；没拖着照窗口报的
  @Test func pinFrameFollowsPointerWhileDragging() {
    let stale = CGRect(x: 100, y: 100, width: 300, height: 200)
    let mouse = CGPoint(x: 400, y: 260)
    #expect(
      PinPanel.dragged(stale, grip: CGPoint(x: 150, y: 90), mouse: mouse)
        == CGRect(x: 250, y: 170, width: 300, height: 200))
    #expect(PinPanel.dragged(stale, grip: nil, mouse: mouse) == stale)
  }

  // 拖边、拖角改大小（2026-12-24）：哪里算边、哪里算角，中间照旧是挪；很小的钉图中间一半还能挪
  @Test func pinResizeHandles() {
    let rect = CGRect(x: 0, y: 0, width: 300, height: 200)
    func handle(_ x: CGFloat, _ y: CGFloat, in rect: CGRect = rect) -> RegionSelector.Handle? {
      PinPanel.resizeHandle(at: CGPoint(x: x, y: y), in: rect)
    }
    #expect(handle(3, 100) == .left && handle(297, 100) == .right)
    #expect(handle(150, 3) == .bottom && handle(150, 197) == .top)
    #expect(handle(10, 10) == .bottomLeft && handle(290, 10) == .bottomRight)
    #expect(handle(10, 190) == .topLeft && handle(290, 190) == .topRight)
    #expect(handle(3, 20) == .left, "离角远了是边")
    #expect(handle(9, 100) == nil && handle(150, 100) == nil && handle(15, 15) == nil)
    let tiny = CGRect(x: 0, y: 0, width: 24, height: 24)
    #expect(handle(12, 12, in: tiny) == nil && handle(7, 17, in: tiny) == nil)
    #expect(handle(5, 5, in: tiny) == .bottomLeft && handle(23, 12, in: tiny) == .right)
  }

  // 拖边：对边的中点不动，倍数看拖了多远；拖角：对角不动，取对角线上离指针最近的一点；拖过了头是很小的正数
  @Test func pinResizeKeepsTheOppositeSide() {
    let rect = CGRect(x: 100, y: 100, width: 300, height: 200)
    var (factor, anchor) = PinPanel.resize(.right, of: rect, to: CGPoint(x: 550, y: 999))
    #expect(factor == 1.5 && anchor == CGPoint(x: 100, y: 200))
    (factor, anchor) = PinPanel.resize(.bottom, of: rect, to: CGPoint(x: 0, y: 200))
    #expect(factor == 0.5 && anchor == CGPoint(x: 250, y: 300))
    (factor, anchor) = PinPanel.resize(.topRight, of: rect, to: CGPoint(x: 700, y: 500))
    #expect(factor == 2 && anchor == CGPoint(x: 100, y: 100))
    (factor, anchor) = PinPanel.resize(.bottomLeft, of: rect, to: CGPoint(x: 100, y: 100))
    #expect(factor == 1 && anchor == CGPoint(x: 400, y: 300))
    (factor, _) = PinPanel.resize(.topRight, of: rect, to: CGPoint(x: 0, y: 0))
    #expect(factor > 0 && factor < 0.01)
  }

  // 真的走一遍按下 / 拖动：右边跟到指针下面、左边和宽高比不动，松手后再动不变；带阴影的窗口截图拖的是图自己的右边。
  // 拖动时读的是真的指针：钉图横着对准它、竖着放到屏外，右边只看横坐标；指针在这一下里动了就重来
  @Test(arguments: [false, true]) func pinResizesByDraggingAnEdge(shadowed: Bool) throws {
    let margins = shadowed ? WindowShot.margins : NSEdgeInsets()
    for _ in 0..<20 {
      let mouse = NSEvent.mouseLocation
      let board = PinBoard()
      let edge = (mouse.x - 40).rounded()  // 图自己的右边，指针在它右边约 40 点
      board.pin(
        Self.image,
        frame: CGRect(x: edge + margins.right - 400, y: -20000, width: 400, height: 300),
        window: shadowed)
      defer { board.closeAll() }
      let panel = try #require(board.panels.first)
      panel.finishPopIn()
      let view = try #require(panel.contentView)
      let start = panel.frame
      func event(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(
          NSEvent.mouseEvent(
            with: type, location: CGPoint(x: edge - 3 - start.minX, y: 170), modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
            clickCount: 1, pressure: 1))
      }
      view.mouseDown(with: try event(.leftMouseDown))
      #expect(panel.frame == start, "按下还没动")
      view.mouseDragged(with: try event(.leftMouseDragged))
      let end = panel.frame
      view.mouseUp(with: try event(.leftMouseUp))
      guard NSEvent.mouseLocation == mouse else { continue }
      let zoom = end.width / start.width
      #expect(zoom > 1.05)
      #expect(abs(end.maxX - margins.right * zoom - (mouse.x + 3)) <= 1.5, "右边跟着指针")
      #expect(
        abs(end.minX + margins.left * zoom - (start.minX + margins.left)) <= 1.5, "左边不动")
      #expect(abs(end.height - start.height * zoom) <= 1.5, "不变形")
      view.mouseDragged(with: try event(.leftMouseDragged))
      #expect(panel.frame == end, "松手后不再跟")
      return
    }
    Issue.record("指针一直在动，没量成")
  }

  // 拖着边时指针跑到图外（拖右边时上下偏出去就是）：拖着时报的离开不换光标，松手要补上，不然改大小的光标一直留着
  @Test func pinResizeCursorGoesAwayWhenReleasedOutside() throws {
    let board = PinBoard()
    board.pin(Self.image, frame: CGRect(x: 0, y: -20000, width: 400, height: 300))
    defer { board.closeAll() }
    let panel = try #require(board.panels.first)
    panel.finishPopIn()
    let view = try #require(panel.contentView)
    func event(_ type: NSEvent.EventType) throws -> NSEvent {
      try #require(
        NSEvent.mouseEvent(
          with: type, location: CGPoint(x: 397, y: 150), modifierFlags: [], timestamp: 0,
          windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
          pressure: 1))
    }
    let exited = try #require(
      NSEvent.enterExitEvent(
        with: .mouseExited, location: CGPoint(x: 397, y: 400), modifierFlags: [], timestamp: 0,
        windowNumber: panel.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0,
        userData: nil))
    // 测试宿主在后台，NSCursor.current 不跟着变：看钉图自己记的「换过、还没还」
    func shown() -> Bool? { Mirror(reflecting: view).descendant("resizeCursorShown") as? Bool }
    view.mouseMoved(with: try event(.mouseMoved))
    #expect(shown() == true, "在边上")
    view.mouseDown(with: try event(.leftMouseDown))
    view.mouseExited(with: exited)
    #expect(shown() == true, "还拖着")
    view.mouseUp(with: try event(.leftMouseUp))
    #expect(shown() == false, "松手时已经在图外")
  }

  // 真的滚动事件和按键走到钉图上：⌘ + 滚轮调透明度（10–100%、旁白值跟着变）；触控板两指滑（带阶段、有发送设备）大小不动；
  // 鼠标工具拿滚轮换出来的（带阶段、没有发送设备，2026-12-24 用户反馈）照滚轮缩放，一行 40 点和一格一样大；
  // ⌘= / ⌘⇧=（打出 +）/ 小键盘 + 放大 1.25 倍、⌘- 缩小，都以钉图中心
  @Test func pinScrollAndZoomKeys() throws {
    let board = PinBoard()
    board.pin(Self.image, frame: CGRect(x: -20000, y: -20000, width: 200, height: 100))
    defer { board.closeAll() }
    let panel = try #require(board.panels.first)
    panel.finishPopIn()
    settle()
    let view = try #require(panel.contentView)
    func scroll(
      lines: Int32 = 0, points: Int32 = 0, phase: Int64 = 0, sender: Int64 = 1,
      command: Bool = false
    )
      throws
    {
      let event = try #require(
        CGEvent(
          scrollWheelEvent2Source: nil, units: points != 0 ? .pixel : .line, wheelCount: 1,
          wheel1: points != 0 ? points : lines, wheel2: 0, wheel3: 0))
      if phase != 0 {
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        // 发送设备的编号（没公开的字段 87）：随便一个认不出的，不是 0 就是真的设备发的
        event.setIntegerValueField(try #require(ScrollTap.senderField), value: sender)
      }
      if command { event.flags = .maskCommand }
      view.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
    }
    let start = panel.frame
    try scroll(lines: -2, command: true)
    #expect(abs(panel.opacity - 0.9) < 0.001 && panel.frame == start)
    #expect(view.accessibilityValue() as? String == "200 × 100 点，透明度 90%")
    for _ in 0..<30 { try scroll(lines: -1, command: true) }
    #expect(abs(panel.opacity - 0.1) < 0.001, "最低 10%")
    try scroll(lines: 30, command: true)
    #expect(panel.opacity == 1, "最高 100%")
    // 同一下手势照开始时定：按着 ⌘ 开始、中途松开，接着的还是调透明度（阶段字段 1 = 开始、2 = 变化）
    try scroll(points: -16, phase: 1, command: true)
    try scroll(points: -16, phase: 2)
    #expect(abs(panel.opacity - 0.8) < 0.001, "松开 ⌘ 后同一下照旧调透明度")
    try scroll(points: 30, phase: 1)
    try scroll(points: 30, phase: 2)
    #expect(panel.frame == start && abs(panel.opacity - 0.8) < 0.001, "触控板两指滑不缩放")
    try scroll(points: 0, phase: 1, sender: 0)
    try scroll(points: 40, phase: 2, sender: 0)
    let smoothed = panel.frame.width
    #expect(abs(smoothed - start.width * exp(0.08)) <= 1.5, "鼠标工具带阶段的滚轮照样缩放")
    #expect(abs(panel.opacity - 0.8) < 0.001)
    try scroll(lines: 1)
    #expect(panel.frame.width > smoothed, "滚轮照旧缩放")

    func press(_ keyCode: Int, _ key: String, _ flags: NSEvent.ModifierFlags) throws {
      view.keyDown(
        with: try #require(
          NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
            keyCode: UInt16(keyCode))))
    }
    let presses: [(Int, String, NSEvent.ModifierFlags)] = [
      (kVK_ANSI_Equal, "=", .command), (kVK_ANSI_Equal, "+", [.command, .shift]),
      (kVK_ANSI_KeypadPlus, "+", [.command, .numericPad]),
    ]
    for (code, key, flags) in presses {
      let before = panel.frame
      try press(code, key, flags)
      // 窗口的大小、位置取整到整点：差不过一点多
      #expect(abs(panel.frame.width - before.width * 1.25) <= 1.5, "\(key) 放大")
      #expect(
        abs(panel.frame.midX - before.midX) <= 1.5 && abs(panel.frame.midY - before.midY) <= 1.5)
    }
    let before = panel.frame
    try press(kVK_ANSI_Minus, "-", .command)
    #expect(abs(panel.frame.width - before.width / 1.25) <= 1.5, "⌘- 缩小")
  }

  // 透明度（2026-10-03 用户要求，原来点一下换一档）：右键「透明度 ▸」里是一行 10–100% 的滑块，拖到哪钉图就是多少（按整数
  // 百分比），旁边的百分比、滑块和钉图的旁白值跟着变，再打开时停在当前值；悬停圆钮弹出的是同一行（popUp 会卡住测试，不点）
  @Test func pinOpacitySlider() throws {
    let board = PinBoard()
    board.pin(Self.image, frame: CGRect(x: -20000, y: -20000, width: 200, height: 100))
    defer { board.closeAll() }
    let panel = try #require(board.panels.first)
    panel.finishPopIn()  // 屏外的窗口 display link 不走，回弹停不下来
    settle()  // 淡入放完
    let view = try #require(panel.contentView)
    let event = try #require(
      NSEvent.mouseEvent(
        with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    func row() throws -> (NSSlider, NSTextField) {
      let menu = try #require(view.menu(for: event))
      let row = try #require(
        menu.items.first { $0.title == "透明度" }?.submenu?.items.first?.view)
      return (
        try #require(row.subviews.compactMap { $0 as? NSSlider }.first),
        try #require(row.subviews.compactMap { $0 as? NSTextField }.first)
      )
    }
    let (slider, label) = try row()
    #expect(slider.minValue == 10 && slider.maxValue == 100 && slider.doubleValue == 100)
    #expect(label.stringValue == "100%" && slider.accessibilityLabel() == "透明度")
    slider.doubleValue = 34.6
    NSApp.sendAction(try #require(slider.action), to: slider.target, from: slider)
    let picture = try pictureLayer(in: panel)
    #expect(panel.opacity == 0.35 && panel.alphaValue == 1 && abs(picture.opacity - 0.35) < 0.01)
    #expect(label.stringValue == "35%" && slider.accessibilityValueDescription() == "35%")
    #expect(view.accessibilityValue() as? String == "200 × 100 点，透明度 35%")
    #expect(try row().0.doubleValue == 35)
    slider.doubleValue = 10
    NSApp.sendAction(try #require(slider.action), to: slider.target, from: slider)
    #expect(abs(picture.opacity - 0.1) < 0.01 && panel.alphaValue == 1)
    #expect(panel.image === Self.image)
  }

  /// 锁定时可调透明度，滑块读取同一个值，长截图让位不受滚动影响。
  @Test func pinCommandWheelUsesLockedOpacityAndSlider() throws {
    let board = PinBoard()
    let frame = CGRect(x: -20000, y: -20000, width: 200, height: 100)
    let pin = PinPanel(image: Self.image, frame: frame, board: board)
    let view = try #require(pin.contentView)
    pin.setLocked(true)
    view.scrollWheel(with: try pinScrollEvent(-1, command: true))
    #expect(pin.opacityPercent == 95 && pin.frame == frame && pin.alphaValue == 1)
    let hud = try #require(view.subviews.compactMap { $0 as? HUDBar }.first)
    let label = try #require(hud.stack.arrangedSubviews.compactMap { $0 as? NSTextField }.first)
    #expect(!hud.isHidden && label.stringValue == "透明度 95%")
    view.scrollWheel(with: try pinScrollEvent(-20, command: true))
    #expect(pin.opacityPercent == 10)
    let event = try #require(
      NSEvent.mouseEvent(
        with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    let row = try #require(
      view.menu(for: event)?.items.first { $0.title == "透明度" }?.submenu?.items.first?.view)
    let slider = try #require(row.subviews.compactMap { $0 as? NSSlider }.first)
    #expect(slider.doubleValue == 10)
    pin.suspend()
    view.scrollWheel(with: try pinScrollEvent(20, command: true))
    #expect(pin.opacityPercent == 10)
    pin.resume()
    view.scrollWheel(with: try pinScrollEvent(20, command: true))
    #expect(pin.opacityPercent == 100 && pin.frame == frame && !pin.isKeyWindow)

    let narrow = CGRect(origin: frame.origin, size: CGSize(width: 58, height: 40))
    pin.setFrame(narrow, display: false)
    pin.layoutIfNeeded()
    view.scrollWheel(with: try pinScrollEvent(-1, command: true))
    let picture = try pictureLayer(in: pin)
    #expect(pin.frame == narrow && abs(picture.opacity - 0.95) < 0.01)
    #expect(label.stringValue == "95%" && label.accessibilityLabel() == "透明度 95%")
    #expect(hud.frame.width <= view.bounds.width)
  }

  /// 连续缩放不漂（2026-12-12 用户：捏着捏着钉图慢慢往下偏）：窗口的帧只落在整点上、原点往下取整，每一步都从落下的帧接着算
  /// 会一路往左下漂；从上一步没取整的帧接着算，放大 6 档再缩小 6 档回到原处（差不过 1 点）
  @Test func pinZoomDoesNotDrift() throws {
    let board = PinBoard()
    board.pin(Self.image, frame: CGRect(x: -20000.3, y: -20000.6, width: 300.5, height: 200.3))
    defer { board.closeAll() }
    let panel = try #require(board.panels.first)
    panel.finishPopIn()
    settle()
    let view = try #require(panel.contentView)
    let event = try #require(
      NSEvent.mouseEvent(
        with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    func press(_ title: String) throws {
      let item = try #require(view.menu(for: event)?.items.first { $0.title == title })
      NSApp.sendAction(try #require(item.action), to: item.target, from: item)
    }
    let start = panel.frame
    for _ in 0..<6 { try press("放大") }
    #expect(panel.frame.width > start.width * 3)
    for _ in 0..<6 { try press("缩小") }
    let end = panel.frame
    #expect(abs(end.minX - start.minX) <= 1 && abs(end.minY - start.minY) <= 1, "\(start) → \(end)")
    #expect(abs(end.width - start.width) <= 1 && abs(end.height - start.height) <= 1)
  }

  /// 钉图捏合是连续的缩放（2026-12-10 用户：0.11.0 的「经过 100% 卡一下」让刚钉上往里捏不动，去掉）：大小带小数的钉图
  /// （窗口取整后比例略大于 1）慢慢往里捏每一下都变小，再往外捏经过 100% 每一下都变大
  @Test func pinPinchZoomsContinuously() throws {
    let board = PinBoard()
    board.pin(Self.image, frame: CGRect(x: -20000, y: -20000, width: 687.62, height: 149))
    defer { board.closeAll() }
    let panel = try #require(board.panels.first)
    panel.finishPopIn()
    settle()
    let view = try #require(panel.contentView)
    // 合成的捏合：手势事件（29）、子类型缩放（字段 110 = 8）、倍数在字段 113，NSEvent 认成 .magnify
    func pinch(_ magnification: Double) throws {
      let cg = try #require(CGEvent(source: nil))
      cg.type = try #require(CGEventType(rawValue: 29))
      cg.setIntegerValueField(try #require(CGEventField(rawValue: 110)), value: 8)
      cg.setDoubleValueField(try #require(CGEventField(rawValue: 113)), value: magnification)
      let event = try #require(NSEvent(cgEvent: cg))
      try #require(event.type == .magnify)
      view.magnify(with: event)
    }
    for (step, count) in [(-0.004, 30), (0.004, 50)] {
      for _ in 0..<count {
        let width = panel.frame.width
        try pinch(step)
        #expect(step < 0 ? panel.frame.width < width : panel.frame.width > width)
      }
    }
    #expect(panel.frame.width > 687.62 * 1.05)
  }

  /// 锁定时按住空格也只改变图片层，松开保留当前设定，重复按键不会重新触发。
  @Test func pinSpaceTemporarilyShowsOpaqueImage() throws {
    let board = PinBoard()
    let frame = CGRect(x: -20000, y: -20000, width: 200, height: 100)
    let pin = PinPanel(image: Self.image, frame: frame, board: board)
    let picture = try pictureLayer(in: pin)
    pin.setOpacityPercent(35)
    pin.setLocked(true)
    let down = try pinSpaceEvent(.keyDown)
    let repeated = try pinSpaceEvent(.keyDown, repeating: true)
    #expect(!pin.handleOpaquePreviewKey(down, ownsKeyboard: pin.isKeyWindow))
    let shiftedDown = try pinSpaceEvent(.keyDown, flags: .shift)
    #expect(!pin.handleOpaquePreviewKey(shiftedDown, ownsKeyboard: true))
    #expect(pin.handleOpaquePreviewKey(repeated, ownsKeyboard: true) && !pin.showsOpaquePreview)
    #expect(pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    #expect(pin.showsOpaquePreview && pin.opacityPercent == 35 && picture.opacity == 1)
    #expect(pin.frame == frame && pin.image === Self.image)
    let value = pin.contentView?.accessibilityValue() as? String
    #expect(value?.contains("临时全亮，设定透明度 35%") == true)
    let view = try #require(pin.contentView)
    view.scrollWheel(with: try pinScrollEvent(2, command: true))
    #expect(picture.opacity == 1 && pin.opacityPercent == 45)
    let modifiedUp = try pinSpaceEvent(.keyUp, flags: .option)
    #expect(pin.handleOpaquePreviewKey(modifiedUp, ownsKeyboard: true))
    #expect(!pin.showsOpaquePreview && abs(picture.opacity - 0.45) < 0.01)
  }

  /// 失焦、收起、让位和进入编辑会恢复，晚到的松键或重复按键不把临时状态带回来。
  @Test func pinOpaquePreviewClearsOnLifecycleChanges() throws {
    let board = PinBoard()
    let frame = CGRect(x: -20000, y: -20000, width: 200, height: 100)
    let pin = PinPanel(image: Self.image, frame: frame, board: board)
    let picture = try pictureLayer(in: pin)
    pin.setOpacityPercent(60)
    let down = try pinSpaceEvent(.keyDown)
    let up = try pinSpaceEvent(.keyUp)
    #expect(pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.resignKey()
    #expect(!pin.showsOpaquePreview && abs(picture.opacity - 0.6) < 0.01)
    #expect(!pin.handleOpaquePreviewKey(up, ownsKeyboard: false))
    let repeated = try pinSpaceEvent(.keyDown, repeating: true)
    #expect(pin.handleOpaquePreviewKey(repeated, ownsKeyboard: true) && !pin.showsOpaquePreview)

    #expect(pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.orderOut(nil)
    #expect(!pin.showsOpaquePreview && abs(picture.opacity - 0.6) < 0.01)
    #expect(pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.suspend()
    #expect(!pin.showsOpaquePreview && abs(pin.alphaValue - 0.3) < 0.01)
    #expect(!pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.resume()
    #expect(abs(picture.opacity - 0.6) < 0.01)

    #expect(pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.isEditing = true
    #expect(!pin.showsOpaquePreview && abs(picture.opacity - 0.6) < 0.01)
    #expect(!pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.isEditing = false
    #expect(pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.transform(.right)
    #expect(pin.isTransforming && !pin.showsOpaquePreview)
    pin.cancelTransform()
    #expect(pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
    pin.fadeOut()
    #expect(!pin.showsOpaquePreview && !pin.handleOpaquePreviewKey(down, ownsKeyboard: true))
  }

  // MARK: D18 截完图放哪（2026-10-26 晾衣绳拍板 B1 起是三选一）

  @Test func shotPlacementDefaultsToTheCorner() {
    Prefs.registerDefaults()  // 只写注册域（不落盘）
    let registered = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
    #expect(registered[Prefs.screenshotPlacement] as? String == "corner")
    #expect(registered[Prefs.screenshotShelfLegacy] == nil)
  }
}
