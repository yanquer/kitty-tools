// 第二轮截图增强验证：钉图编辑与取景、静态指针坐标、演示画板复用及插件默认状态；不激活窗口。

import AppKit
import Carbon.HIToolbox
import Testing

@testable import KittyTools

@MainActor @Suite(.serialized)
struct ScreenshotExtensionTests {
  /// 创建已知像素颜色的图片，不读取真实屏幕或用户图片。
  private func image(red: CGFloat, blue: CGFloat, size: CGSize = CGSize(width: 80, height: 60))
    throws -> CGImage
  {
    let context = try #require(
      CGContext(
        data: nil, width: Int(size.width), height: Int(size.height),
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: red, green: 0, blue: blue, alpha: 1))
    context.fill(CGRect(origin: .zero, size: size))
    return try #require(context.makeImage())
  }

  /// 在绘图坐标中采样一个像素，统一颜色通道，不依赖源图存储布局。
  private func pixel(_ image: CGImage, at point: CGPoint) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 4)
    try bytes.withUnsafeMutableBytes { buffer in
      let context = try #require(
        CGContext(
          data: buffer.baseAddress, width: 1, height: 1,
          bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.translateBy(x: -point.x, y: -point.y)
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bytes
  }

  /// 直接交给屏外视图的按键，不发到系统，不抢键盘。
  private func key(_ code: Int, flags: NSEvent.ModifierFlags, window: NSWindow) throws -> NSEvent {
    try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
        charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)))
  }

  @Test func localZoomAnchorsAndClampsWithoutChangingTheImage() {
    var zoom = PinZoom()
    zoom.toggle()
    zoom.zoom(by: 2, at: CGPoint(x: 0.25, y: 0.75))
    #expect(zoom.magnification == 2)
    let anchored = CGPoint(
      x: zoom.viewport.minX + 0.25 * zoom.viewport.width,
      y: zoom.viewport.minY + 0.75 * zoom.viewport.height)
    #expect(anchored == CGPoint(x: 0.25, y: 0.75))
    zoom.pan(
      from: zoom.center, by: CGSize(width: 10000, height: -10000),
      viewSize: CGSize(width: 200, height: 100))
    #expect(zoom.viewport.minX == 0 && zoom.viewport.maxY == 1)
    zoom.zoom(by: 100, at: .zero)
    #expect(zoom.magnification == 8)
    zoom.zoom(by: 0.0001, at: .zero)
    #expect(zoom.viewport == CGRect(x: 0, y: 0, width: 1, height: 1))
    let before = zoom
    zoom.zoom(by: .nan, at: .zero)
    #expect(zoom == before)
    zoom.toggle()
    #expect(!zoom.isEnabled && zoom.magnification == 1)
  }

  @Test func pinEditingAndLocalZoomKeepOnePanelAndCopyFullImage() throws {
    let original = try image(red: 0, blue: 1)
    let replacement = try image(red: 1, blue: 0)
    let board = PinBoard()
    let annotation = Annotation(shape: .rectangle(CGRect(x: 5, y: 5, width: 20, height: 10)))
    board.pin(
      RegionSelector.Capture(
        image: replacement, frame: CGRect(x: -20000, y: -20000, width: 80, height: 60),
        action: .pin, original: original, annotations: [annotation]))
    defer { board.closeAll() }
    let panel = try #require(board.panels.first)
    panel.finishPopIn()
    panel.orderOut(nil)
    #expect(panel.original === original && panel.annotations == [annotation])
    #expect(panel.outputScale == 1 && panel.editingScale == 1)
    let view = try #require(panel.contentView)
    var edits = 0
    board.edit = { chosen in
      #expect(chosen === panel)
      edits += 1
    }
    view.keyDown(with: try key(kVK_ANSI_E, flags: .command, window: panel))
    #expect(edits == 1)
    panel.applyEdits(image: replacement, annotations: [annotation])
    #expect(panel.original === original)
    #expect(panel.image === replacement && panel.annotations == [annotation])
    let frame = panel.frame
    view.keyDown(with: try key(kVK_ANSI_Z, flags: .command, window: panel))
    #expect(panel.frame == frame)
    let menu = try #require(view.menu(for: try key(kVK_ANSI_Z, flags: .command, window: panel)))
    #expect(menu.items.contains { $0.title == "退出局部放大" && $0.state == .on })
    var copied: CGImage?
    board.output = { action, image, _ in if action == .copy { copied = image } }
    view.keyDown(with: try key(kVK_ANSI_C, flags: .command, window: panel))
    #expect(copied === replacement)
    #expect(copied?.width == original.width && copied?.height == original.height)
    #expect(!panel.isVisible && !panel.isKeyWindow)
  }

  @Test func croppingAWindowPinClearsWindowChromeAndKeepsEditableBase() throws {
    let original = try image(red: 0, blue: 1)
    let cropped = try image(red: 0, blue: 1, size: CGSize(width: 40, height: 30))
    let board = PinBoard()
    let pin = PinPanel(
      image: original, frame: CGRect(x: -20000, y: -20000, width: 80, height: 60),
      board: board, window: true)
    let view = try #require(pin.contentView)
    view.updateLayer()
    let picture = try #require(view.layer?.sublayers?.first { $0.name == "pin-picture" })
    #expect(!pin.hasShadow && picture.borderWidth == 0)

    let annotation = Annotation(shape: .rectangle(CGRect(x: 5, y: 5, width: 20, height: 10)))
    pin.applyEdits(image: cropped, annotations: [annotation], base: cropped, cropped: true)
    view.updateLayer()
    #expect(pin.original === cropped && pin.annotations == [annotation])
    #expect(pin.hasShadow && picture.borderWidth > 0)
  }

  @Test func windowPinControlsFollowImageTransformAndUndo() async throws {
    let original = try image(red: 0, blue: 1, size: CGSize(width: 240, height: 160))
    let board = PinBoard()
    let pin = PinPanel(
      image: original, frame: CGRect(x: -20000, y: -20000, width: 240, height: 160),
      board: board, window: true)
    let view = try #require(pin.contentView)
    let controls = try #require(view.subviews.first { !($0 is HUDBar) && !($0 is PinTextSelection) })
    func expectInsets(top: CGFloat, right: CGFloat) {
      #expect(abs(view.bounds.maxY - controls.frame.maxY - top - 6) <= 0.5)
      #expect(abs(view.bounds.maxX - controls.frame.maxX - right - 6) <= 0.5)
      #expect(!pin.hasShadow && !pin.isKeyWindow)
    }
    func settle() async throws {
      for _ in 0..<60 where pin.isTransforming { try await Task.sleep(for: .milliseconds(10)) }
      try #require(!pin.isTransforming)
    }
    expectInsets(top: 30, right: 48)
    pin.transform(.right)
    try await settle()
    expectInsets(top: 48, right: 30)
    pin.undoTransform()
    try await settle()
    expectInsets(top: 30, right: 48)

    let canvas = ScrollCanvas(image: original, scale: 1)
    canvas.transform(.vertical)
    for _ in 0..<60 where canvas.isTransforming { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!canvas.isTransforming)
    pin.applyEdits(
      image: canvas.image, annotations: [], base: canvas.image, transform: canvas.baseTransform)
    expectInsets(top: 64, right: 48)
  }

  @Test func pinEditorHasExplicitApplyAndStrictRendering() throws {
    let bar = EditorToolbar(mode: .pinShot)
    #expect(bar.button(for: .output(.pin))?.accessibilityLabel() == "应用到钉图")
    #expect(bar.button(for: .output(.copy)) == nil)
    #expect(bar.button(for: .output(.pin))?.toolTip == "应用到钉图（↩）")
    let base = try image(red: 0, blue: 1)
    let board = PinBoard()
    let fitted = PinPanel(
      image: base, frame: CGRect(x: -20000, y: -20000, width: 40, height: 30), board: board,
      scale: 1)
    #expect(fitted.editingScale == 1 && fitted.outputScale == 2)
    let canvas = ScrollCanvas(image: base, scale: 1)
    #expect(canvas.composedStrictly() === base)
    canvas.annotations = [Annotation(shape: .rectangle(CGRect(x: 5, y: 5, width: 20, height: 20)))]
    #expect(canvas.composedStrictly() !== base)
  }

  @Test func cursorUsesTopLeftHotspotAndRealDisplayScale() async throws {
    let frame = ScreenshotCursor.rectangle(
      location: CGPoint(x: 10, y: 10),
      size: CGSize(width: 4, height: 8), hotSpot: CGPoint(x: 1, y: 2))
    #expect(frame == CGRect(x: 9, y: 4, width: 4, height: 8))
    let cursor = ScreenshotCursor(
      image: try image(red: 1, blue: 0, size: CGSize(width: 8, height: 16)), frame: frame)
    let background = try image(red: 0, blue: 1)
    let result = try await cursor.render(
      over: background, screen: CGRect(x: 0, y: 0, width: 40, height: 30))
    #expect(result.width == 80 && result.height == 60)
    #expect(try pixel(result, at: CGPoint(x: 20, y: 12))[0] > 240)
    #expect(try pixel(result, at: CGPoint(x: 2, y: 2))[2] > 240)
    let shifted = ScreenshotCursor(image: cursor.image, frame: frame.offsetBy(dx: -100, dy: 80))
    let other = try await shifted.render(
      over: background, screen: CGRect(x: -100, y: 80, width: 40, height: 30))
    #expect(try pixel(other, at: CGPoint(x: 20, y: 12))[0] > 240)
  }

  /// 本机旧指针键迁移后，普通与快捷静态截图共用选项。其他截图入口只沿用桌面图标过滤。
  @Test func stillOptionsReadMigratedCursorAndDesktopSettings() throws {
    let suite = "kitty-still-options-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: Prefs.screenshotShowsCursorLegacy)
    defaults.set(true, forKey: Prefs.captureHideDesktopIcons)
    defaults.set(8.0, forKey: Prefs.screenshotCornerRadius)
    Prefs.migrate(defaults, domainName: suite)
    let options = ScreenCapture.StillOptions(defaults)
    #expect(options.includesCursor && options.hidesDesktopIcons)
    #expect(defaults.object(forKey: Prefs.screenshotShowsCursorLegacy) == nil)
    defaults.set(false, forKey: Prefs.screenshotShowsCursorLegacy)
    Prefs.migrate(defaults, domainName: suite)
    #expect(defaults.bool(forKey: Prefs.screenshotCursor))
    #expect(defaults.object(forKey: Prefs.screenshotShowsCursorLegacy) == nil)
    let noCursor = ScreenCapture.StillOptions(defaults, allowsCursor: false)
    #expect(!noCursor.includesCursor && noCursor.hidesDesktopIcons)
    #expect(try noCursor.cursor(at: .zero).get() == nil)
    let region = QuickScreenshot.Request(
      action: .lastCopy, pointer: .zero, foregroundPID: nil, sourceName: nil,
      lastRegion: nil, includesCursor: options.includesCursor,
      cornerRadius: options.cornerRadius)
    #expect(region.pixelCornerRadius(width: 200, pointWidth: 100) == 16)
  }

  /// 六个快捷入口的目标、复制/保存分支和静态截图设置。
  @Test func quickScreenshotActionsKeepTheirTargetsAndSettings() throws {
    let name = "kitty-quick-options-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    defaults.set(true, forKey: Prefs.screenshotCursor)
    defaults.set(true, forKey: Prefs.captureHideDesktopIcons)
    defaults.set(8.0, forKey: Prefs.screenshotCornerRadius)
    let options = ScreenCapture.StillOptions(defaults)
    let primary = CGRect(x: 0, y: 0, width: 1200, height: 700)
    let external = CGRect(x: -1000, y: 50, width: 1000, height: 600)
    let selected = CGRect(x: 50, y: 20, width: 140, height: 90)
    let branches: [(QuickScreenshot.Action, CGRect?, Bool)] = [
      (.lastCopy, selected, false), (.lastSave, selected, true),
      (.windowCopy, nil, false), (.windowSave, nil, true),
      (.screenCopy, external, false), (.screenSave, external, true),
    ]
    for (action, expected, saves) in branches {
      let request = QuickScreenshot.Request(
        action: action, pointer: CGPoint(x: -800, y: 200), foregroundPID: 75, sourceName: "App",
        lastRegion: selected, includesCursor: options.includesCursor,
        hidesDesktopIcons: options.hidesDesktopIcons, cornerRadius: options.cornerRadius)
      #expect(action.saves == saves)
      #expect(request.includesCursor && request.hidesDesktopIcons)
      if let expected {
        let chosen = try QuickScreenshot.region(for: request, screens: [primary, external])
        #expect(chosen.region == expected)
        #expect(chosen.index == (expected == external ? 1 : 0))
        #expect(request.pixelCornerRadius(width: 200, pointWidth: 100) == 16)
        #expect(request.pixelCornerRadius(width: 100, pointWidth: 100) == 8)
      } else {
        #expect(action.area == .window && request.foregroundPID == 75)
        #expect(request.pixelCornerRadius(width: 200, pointWidth: 100) == 0)
      }
    }
  }

  @Test func cursorDoesNotAllocateOnOtherScreensAndRejectsInvalidGeometry() async throws {
    let background = try image(red: 0, blue: 1)
    let cursor = ScreenshotCursor(
      image: try image(red: 1, blue: 0), frame: CGRect(x: -200, y: -200, width: 20, height: 20))
    #expect(
      try await cursor.render(over: background, screen: CGRect(x: 0, y: 0, width: 40, height: 30))
        === background)
    await #expect(throws: ScreenshotCursor.Failure.self) {
      try await cursor.render(over: background, screen: .zero)
    }
    #expect(Prefs.defaults[Prefs.screenshotCursor] as? Bool == false)
  }

  @Test func whiteboardAndOperationModeReuseRecordingCanvasWithoutShowingWindows() throws {
    let canvas = try #require(
      RecordingCanvas(region: CGRect(x: -20000, y: -20000, width: 400, height: 300), label: "演示画布"))
    defer { canvas.close() }
    canvas.apply(.mode(.pen))
    canvas.setWhiteboard(true)
    #expect(!canvas.panel.ignoresMouseEvents)
    #expect(canvas.view.layer?.backgroundColor?.alpha == 1)
    canvas.setWhiteboard(false)
    canvas.apply(.mode(.pointer))
    #expect(canvas.panel.ignoresMouseEvents && canvas.view.layer?.backgroundColor == nil)
    #expect(!canvas.panel.isVisible && !canvas.panel.isKeyWindow)
    canvas.setWhiteboard(true)
    canvas.close()
    #expect(canvas.view.layer?.backgroundColor == nil)
    for presentation in [true, false] {
      let bar = RecordingToolsBar(presentation: presentation)
      defer { bar.close(animated: false) }
      let board = try #require(RecordingCanvas(region: canvas.panel.frame))
      defer { board.close() }
      bar.onAction = { board.apply($0) }
      board.onChange = { bar.update($0, escapes: true) }
      let button = try #require(bar.whiteboardButton())
      #expect(board.state.mode == .pointer)
      button.performClick(nil)
      #expect(board.state.mode == .pen && board.state.isWhiteboard)
      #expect(board.view.layer?.backgroundColor?.alpha == 1)
      try #require(bar.button(for: .pointer)).performClick(nil)
      #expect(board.panel.ignoresMouseEvents && board.view.layer?.backgroundColor == nil)
      #expect(button.accessibilityValue() as? String == "已关闭")
    }
  }

  @Test func presentationInkLimitKeepsExistingStrokesAndReportsRejection() throws {
    let canvas = try #require(
      RecordingCanvas(region: CGRect(x: -20000, y: -20000, width: 120, height: 80), label: "演示画布"))
    defer { canvas.close() }
    canvas.apply(.mode(.pen))
    var notices: [String] = []
    canvas.onNotice = { notices.append($0) }
    for _ in 0...RecordingTools.maximumAnnotations {
      for (type, point) in [
        (NSEvent.EventType.leftMouseDown, CGPoint(x: 10, y: 10)),
        (.leftMouseUp, CGPoint(x: 35, y: 25)),
      ] {
        let event = try #require(
          NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: canvas.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
            pressure: 1))
        canvas.view.onMouse(event)
      }
    }
    #expect(canvas.state.annotations.count == RecordingTools.maximumAnnotations)
    #expect(notices.count == 1 && notices[0].contains("256"))
    #expect(!canvas.panel.isVisible)
  }

  @Test func presentationPluginIsOptInAndAppendsHotKeyIdentity() {
    #expect(Feature.presentation.isPlugin && !Feature.presentation.defaultOn)
    #expect(Feature.presentation.pluginGroup == .desktop)
    #expect(Feature.presentation.page == .presentation)
    #expect(HotKeyAction.presentation.feature == .presentation)
    #expect(HotKeyAction.presentation.defaultHotKey == nil)
    let before = HotKeyAction.allCases.prefix { $0 != .presentation }
    #expect(before.last == WindowLayoutAction.allCases.last.map(HotKeyAction.windowLayout))
    #expect(HotKeyAction(rawValue: "presentation") == .presentation)
    #expect(ShortcutsSheet.groups(enabled: []).allSatisfy { $0.page != .presentation })
    #expect(ShortcutsSheet.groups(enabled: [.presentation]).contains { $0.page == .presentation })
    #expect(
      HotKeyAction.visibleSections(enabled: [.presentation]).contains {
        $0.actions == [.presentation]
      })
    #expect(!HotKeyAction.visibleSections(enabled: []).flatMap(\.actions).contains(.presentation))
  }
}
