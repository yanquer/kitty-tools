// 截图与截图翻译的冻结帧：按下热键时先把每块屏幕截成静止图，框选、裁剪、取色都只读这一帧（先截后选，PLAN §10）。
// ScreenCaptureKit 逐屏截：各屏的缩放比例可以不同，一屏一张、各按自己的像素尺寸（修旧版混合缩放错位，§11 #14）；
// 几块屏同时截（体检 B47：以前一块截完才截下一块，热键到遮罩的等待随屏幕数线性增加）。
// 同一时刻拍一份窗口快照（CGWindowList，从前到后），截图模式悬停高亮、单击截整窗都按它命中（§11 #41）；每扇窗口记着
// 归哪个进程，悬停时只问那个 App 窗口里的元素（ElementFinder，2026-11-08）。
// 本 App 开着的窗口（浮层、设置窗、引导、钉图）照常截进去、能悬停选中；截图自己的装饰排除（keptOwnWindows）。
// 设置 › 截图的两个开关（第四轮体检 X8 X9）：带上鼠标指针（只有截图这一路，cursor 参数）、截图录屏时隐藏桌面图标
// （访达画桌面图标的那扇窗口排除在外，desktopIconWindows；录屏那边见 ScreenRecorder.makeFilter）。

import AppKit
import OSLog
import ScreenCaptureKit

@MainActor enum ScreenCapture {
  // 旧 SDK 的 async 重载要求把仍由调用方持有的过滤器送出主 actor。同步提交，回调只交回图像。
  static func captureImage(contentFilter: SCContentFilter, configuration: SCStreamConfiguration)
    async throws -> CGImage
  {
    #if compiler(>=6.2)
      return try await SCScreenshotManager.captureImage(
        contentFilter: contentFilter, configuration: configuration)
    #else
      return try await withCheckedThrowingContinuation { continuation in
        SCScreenshotManager.captureImage(contentFilter: contentFilter, configuration: configuration)
        {
          @Sendable image, error in
          if let image {
            continuation.resume(returning: image)
          } else {
            continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
          }
        }
      }
    #endif
  }

  // Xcode 16 的 SDK 未标注返回值的隔离域。把每次查询的新快照交给调用方独占。
  nonisolated static func shareableContent(onScreenWindowsOnly: Bool) async throws
    -> sending SCShareableContent
  {
    try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: onScreenWindowsOnly)
  }

  /// 普通和快捷截图从同一组偏好取值，纯识字、翻译和录屏框选可排除指针。
  struct StillOptions: Equatable {
    let includesCursor: Bool
    let hidesDesktopIcons: Bool
    let cornerRadius: CGFloat

    init(_ defaults: UserDefaults = .standard, allowsCursor: Bool = true) {
      includesCursor = allowsCursor && defaults.bool(forKey: Prefs.screenshotCursor)
      hidesDesktopIcons = defaults.bool(forKey: Prefs.captureHideDesktopIcons)
      cornerRadius = Self.cornerRadius(in: defaults)
    }

    /// 普通框选和快捷区域输出使用相同的点半径。
    static func cornerRadius(in defaults: UserDefaults) -> CGFloat {
      let value = defaults.double(forKey: Prefs.screenshotCornerRadius)
      return CGFloat(min(max(value, 0), Prefs.screenshotCornerRadii.upperBound))
    }

    /// 在收面板或等待系统采集前固定指针和热点。
    @MainActor func cursor(at location: CGPoint) -> Result<ScreenshotCursor?, any Error> {
      Result { includesCursor ? try ScreenshotCursor.capture(at: location) : nil }
    }
  }

  struct Shot {
    let screen: NSScreen
    /// 该屏的物理像素图
    let image: CGImage
    /// 冻结那一刻与该屏相交的窗口（该屏视图坐标，点，原点左下），从前到后
    var windows: [CGRect] = []
    /// 和 windows 一一对应：悬停时问哪几个进程要窗口里的元素（ElementFinder；按顺序，第一个问出东西的算）
    var owners: [[pid_t]] = []
    /// 和 windows 一一对应：窗口号（单击窗口出图时单独截它、带透明圆角和阴影，WindowShot）；菜单栏那条、程序坞、
    /// 自家窗口里只算一块的（便签那叠）是 nil
    var windowIDs: [CGWindowID?] = []
    /// 保留静态指针图层，窗口补画后可按原透明度重新合成。
    var cursor: ScreenshotCursor?
  }

  /// 悬停列表里的一扇窗口：矩形（AppKit 全局坐标）、问哪几个进程要里面的元素（一般就是窗口的主人；菜单栏那条见
  /// hoverWindows），和窗口层级（程序坞那一条按它插进去）
  struct Window: Equatable {
    var frame: CGRect
    var pids: [pid_t]
    var layer = 0
    /// 窗口号（WindowShot 单独截它）；菜单栏那条、程序坞、只算一块的自家窗口没有
    var id: CGWindowID? = nil
  }

  /// 本 App 窗口的几项特征（取自 NSApp.windows），决定它留不留在冻结帧里
  struct OwnWindow {
    let id: CGWindowID
    let className: String
    let level: Int
    let isVisible: Bool
    let alpha: CGFloat
    /// 挂在哪个窗口上（sheetParent ?? parent 的窗口号）：sheet、确认框、弹出框这类子窗口
    var parent: CGWindowID? = nil
    /// 窗口里真有东西的那一块（AppKit 全局坐标）；**nil = 整个窗口**（别的窗口都是）。便签屏幕边缘那叠的面板
    /// （NoteDeckPanel）是一大块透明窗口，悬停列表里只算它里面的便签 / 标签列；它这时什么都没画（收着、正在收）给的是
    /// .zero——太小的（windowFrames 按 20 pt 筛）不进悬停列表，不是「整个窗口」
    var content: CGRect? = nil

    /// 菜单的窗口（菜单栏、右键、⋯、弹出按钮的菜单）：AppKit 画菜单的窗口，类名带 Menu、在弹出菜单层级
    var isMenu: Bool {
      level == NSWindow.Level.popUpMenu.rawValue && className.contains("Menu")
    }
  }

  /// 截下所有屏幕。调用前先确认有「屏幕录制」授权（Permissions），否则每块屏幕会各弹一个系统框。
  /// 本 App 的窗口只留 keptOwnWindows 认下的，其余排除
  static func freeze(
    cursor: ScreenshotCursor? = nil, hidesDesktopIcons: Bool? = nil, menus: Bool = false
  ) async throws -> [Shot] {
    let hidesIcons = hidesDesktopIcons ?? StillOptions(allowsCursor: false).hidesDesktopIcons
    let content = try await ScreenCapture.shareableContent(onScreenWindowsOnly: true)
    let own = ownWindows()
    let kept = keptOwnWindows(own, menus: menus)
    let listed = windowFrames(
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? [],
      ownPID: getpid(), keeping: kept, primaryHeight: NSScreen.screens.first?.frame.height ?? 0,
      contents: Dictionary(
        own.compactMap { window in window.content.map { (window.id, $0) } },
        uniquingKeysWith: { first, _ in first }))
    // 菜单栏那条问前台 App（它自己的菜单）和控制中心（Wi‑Fi、时钟这些系统图标）；程序坞那一条要辅助功能才读得到
    let menuBar = [
      NSWorkspace.shared.frontmostApplication?.processIdentifier,
      NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter")
        .first?.processIdentifier,
    ].compactMap { $0 }
    // 菜单栏自动隐藏、全屏 App 的桌面上，那一条还在窗口列表里却看不见：不收，免得挡住窗口顶上
    let mainMenu = Int(CGWindowLevelForKey(.mainMenuWindow))
    let windows = hoverWindows(
      listed.filter { $0.layer != mainMenu || isReserved($0.frame) }, menuBar: menuBar,
      dock: Permissions.isAccessibilityTrusted ? ElementFinder.dockBar() : nil)
    let excluded = screenshotExcludedWindows(
      in: content.windows, own: own, keeping: kept, hidesDesktopIcons: hidesIcons)
    let jobs = content.displays.compactMap { display -> (NSScreen, SCContentFilter)? in
      guard let screen = NSScreen.screens.first(where: { $0.displayID == display.displayID })
      else { return nil }
      return (screen, SCContentFilter(display: display, excludingWindows: excluded))
    }
    // 几块屏一起等系统截（真正的活在 ScreenCaptureKit 的进程里）：每块屏一个任务，都留在主 actor 上，只带着
    // Filters（主 actor 隔离的类是 Sendable）和下标走——SCContentFilter 不是 Sendable，不能直接捕获进任务
    // （TaskGroup 的 @MainActor 子任务在 Swift 6.2 的区域检查器里报「不认识的模式」，所以用一组 Task）。
    // 按屏幕原来的顺序收；一块失败就取消其余的，整个抛出去
    let filters = Filters(jobs.map(\.1))
    let tasks = jobs.indices.map { index in
      Task {
        let filter = filters.items[index]
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = Int(filter.contentRect.width * scale)
        configuration.height = Int(filter.contentRect.height * scale)
        configuration.showsCursor = false
        return try await ScreenCapture.captureImage(
          contentFilter: filter, configuration: configuration)
      }
    }
    defer { for task in tasks { task.cancel() } }
    var images: [CGImage] = []
    for (index, task) in tasks.enumerated() {
      let image = try await task.value
      images.append(try await cursor?.render(over: image, screen: jobs[index].0.frame) ?? image)
    }
    return zip(jobs, images).map { job, image in
      let screen = job.0
      let origin = screen.frame.origin
      let here = windows.filter { $0.frame.intersects(screen.frame) }
      return Shot(
        screen: screen, image: image,
        windows: here.map { $0.frame.offsetBy(dx: -origin.x, dy: -origin.y) },
        owners: here.map(\.pids), windowIDs: here.map(\.id),
        cursor: cursor)
    }
  }

  /// 访达画桌面图标的那扇窗口（X9）：访达的、层级正好是桌面图标那一层（27.0.1 实测就一扇，铺满整块屏）
  static func isDesktopIcons(bundleID: String?, layer: Int) -> Bool {
    bundleID == "com.apple.finder" && layer == Int(CGWindowLevelForKey(.desktopIconWindow))
  }

  static func desktopIconWindows(in windows: [SCWindow]) -> [SCWindow] {
    windows.filter {
      isDesktopIcons(bundleID: $0.owningApplication?.bundleIdentifier, layer: $0.windowLayer)
    }
  }

  /// 排除自家未留用的窗口和访达的桌面图标层。只有未知的状态栏窗口照旧保留。
  private static func screenshotExcludedWindows(
    in windows: [SCWindow], own: [OwnWindow], keeping kept: Set<CGWindowID>,
    hidesDesktopIcons: Bool
  ) -> [SCWindow] {
    let known = Set(own.map(\.id))
    let excluded = windows.filter { window in
      window.owningApplication?.processID == getpid() && !kept.contains(window.windowID)
        && (known.contains(window.windowID) || window.windowLayer != NSWindow.Level.statusBar.rawValue)
    }
    return excluded + (hidesDesktopIcons ? desktopIconWindows(in: windows) : [])
  }

  /// 免框选采集只读取目标屏幕或窗口；所有系统异常继续向调用方传递。
  static func quick(
    _ request: QuickScreenshot.Request, operation: String,
    cursorSnapshot: Result<ScreenshotCursor?, any Error>? = nil
  ) async throws
    -> RegionSelector.Capture
  {
    let began = ContinuousClock.now
    Log.capture.notice(
      "快捷截图开始 operation=\(operation, privacy: .public) action=\(request.action.rawValue, privacy: .public)"
    )
    do {
      let cursor = try (cursorSnapshot ?? Result {
        request.includesCursor ? try ScreenshotCursor.capture(at: request.pointer) : nil
      }).get()
      let screens = NSScreen.screens
      var windowID: CGWindowID?
      var chosen: (index: Int, region: CGRect)?
      if request.action.area == .window {
        guard let pid = request.foregroundPID else {
          throw QuickScreenshot.Failure(message: "无法确定前台应用，请重新选择窗口")
        }
        guard
          let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else {
          throw QuickScreenshot.Failure(message: "读取窗口列表失败，请重试")
        }
        guard let found = QuickScreenshot.windowID(in: windows, pid: pid) else {
          throw QuickScreenshot.Failure(message: "前台应用没有可截取的普通窗口")
        }
        windowID = found
      } else {
        chosen = try QuickScreenshot.region(for: request, screens: screens.map(\.frame))
      }
      let content = try await ScreenCapture.shareableContent(onScreenWindowsOnly: true)
      let filter: SCContentFilter
      let region: CGRect
      let source: CGRect?
      if let windowID {
        guard let window = content.windows.first(where: { $0.windowID == windowID }),
          QuickScreenshot.valid(window.frame)
        else {
          throw QuickScreenshot.Failure(message: "目标窗口无法采集，请重新选择窗口")
        }
        filter = SCContentFilter(desktopIndependentWindow: window)
        let height = screens.first?.frame.height ?? 0
        region = CGRect(
          x: window.frame.minX, y: height - window.frame.maxY, width: window.frame.width,
          height: window.frame.height)
        source = nil
      } else if let chosen {
        let screen = screens[chosen.index]
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID })
        else {
          throw QuickScreenshot.Failure(message: "目标屏幕无法采集，请重试")
        }
        let own = ownWindows()
        let excluded = screenshotExcludedWindows(
          in: content.windows, own: own, keeping: keptOwnWindows(own),
          hidesDesktopIcons: request.hidesDesktopIcons)
        filter = SCContentFilter(display: display, excludingWindows: excluded)
        let aligned = RegionSelector.captureRect(
          chosen.region, in: screen.frame, scale: CGFloat(filter.pointPixelScale))
        region = aligned.region
        source = aligned.source
      } else {
        throw QuickScreenshot.Failure(message: "没有有效的截图目标")
      }
      let image = try await quickImage(filter: filter, region: region, source: source)
      let composed = try await cursor?.render(over: image, screen: region) ?? image
      let radius = request.pixelCornerRadius(width: composed.width, pointWidth: region.width)
      let rounded = radius > 0 ? WindowShot.rounded(composed, radius: radius) ?? composed : composed
      var capture = RegionSelector.Capture(
        image: rounded, frame: region, action: request.action.saves ? .save : .copy)
      capture.sourceWasCaptured = true
      capture.sourceAppName = request.sourceName
      Log.capture.notice(
        "快捷截图采集完成 operation=\(operation, privacy: .public) elapsed=\(String(describing: began.duration(to: .now)), privacy: .public)"
      )
      return capture
    } catch {
      Log.capture.error(
        "快捷截图失败 operation=\(operation, privacy: .public) cause=\(String(reflecting: error), privacy: .public)"
      )
      throw error
    }
  }

  /// 窗口不带额外阴影，区域按点采集；限制像素预算以避免连续快捷截图分配超大画布。
  private static func quickImage(filter: SCContentFilter, region: CGRect, source: CGRect?)
    async throws -> CGImage
  {
    let scale = CGFloat(filter.pointPixelScale)
    let width = region.width * scale
    let height = region.height * scale
    guard width.isFinite, height.isFinite, width >= 1, height >= 1,
      width * height <= CGFloat(ImageStore.maxPixels)
    else {
      throw QuickScreenshot.Failure(message: "截图尺寸过大，请使用普通框选截图")
    }
    let configuration = SCStreamConfiguration()
    configuration.width = Int(width.rounded())
    configuration.height = Int(height.rounded())
    configuration.showsCursor = false
    configuration.ignoreShadowsSingleWindow = true
    if let source { configuration.sourceRect = source }
    return try await ScreenCapture.captureImage(
      contentFilter: filter, configuration: configuration)
  }

  /// 冻结这一步最多等多久（第四轮体检 E22）：截屏的系统服务偶尔不返回，一直等下去 isCapturing 就一直为真、
  /// 截图家族的热键全被静默忽略。平常几十毫秒
  static let freezeTimeout: Duration = .seconds(5)

  /// 等 work 最多 limit：超时返回 nil；work 照样跑完，晚到的结果丢掉（系统调用取消不了）。work 抛错就抛出去。配单测
  static func within<T>(_ limit: Duration, _ work: @escaping @MainActor () async throws -> T)
    async throws -> T?
  {
    let race = Race<T>()
    await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
      race.wake = wake
      race.timer = Task {
        try? await Task.sleep(for: limit)
        race.finish(nil)
      }
      Task {
        do {
          race.finish(.success(try await work()))
        } catch {
          race.finish(.failure(error))
        }
      }
    }
    // 交出去就放手：race 还被没跑完的那个任务拿着（超时后晚到的 work），别让它多拖着整屏的冻结帧
    let result = race.result
    race.result = nil
    return try result?.get()
  }

  /// within 里先到的那一个（结果或超时）：先到的叫醒等着的、停掉计时，后到的不算
  private final class Race<T> {
    /// 引用只由 MainActor 上的任务持有，空析构显式非隔离，避开 Swift 6.3 在 macOS 15 部署目标下的优化器崩溃。
    #if compiler(>=6.2)
      nonisolated deinit {}
    #endif

    var wake: CheckedContinuation<Void, Never>?
    var result: Result<T, any Error>?
    var timer: Task<Void, Never>?

    // Xcode 26.3 / Swift 6.2.4 的 EarlyPerfInliner 会在合成的 deinit 上崩溃；
    // 显式空 deinit 让优化器走稳定的 SIL 路径。

    func finish(_ result: Result<T, any Error>?) {
      guard let wake else { return }
      self.wake = nil
      self.result = result
      timer?.cancel()
      timer = nil
      wake.resume()
    }
  }

  /// NSWindow.windowNumber → CGWindowID；不是窗口服务器里的窗口号时 nil。两种情况：没显示过的窗口是负数（defer 建的
  /// 面板第一次露出来之前）；macOS 27 上菜单栏图标的窗口（NSStatusBarWindow）给 2³²（0x1_0000_0000，实测崩溃报告），
  /// 装不进 UInt32——直接 CGWindowID(_:) 会让截图、录屏一开始就闪退（0.4.0）。窗口号一律经这里转
  static func windowID(_ number: Int) -> CGWindowID? {
    number > 0 ? CGWindowID(exactly: number) : nil
  }

  /// 鼠标在 point（AppKit 全局坐标）按下会点中的窗口归哪个进程（别的 App 的也认）；没点中窗口时 nil。
  /// 浮层和便签那叠的「点别处」用它认出点的是输入法的窗口（OverlayPanel.isInputMethodClick）
  static func ownerPID(at point: CGPoint) -> pid_t? {
    guard let id = windowID(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)),
      let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?
        .first
    else { return nil }
    return info[kCGWindowOwnerPID as String] as? pid_t
  }

  /// 本 App 此刻的窗口（NSApp.windows），窗口号转不成 CGWindowID 的不列（见 windowID）
  static func ownWindows() -> [OwnWindow] {
    let number = { (window: NSWindow) in windowID(window.windowNumber) }
    return NSApp.windows.compactMap { window in
      number(window).map {
        OwnWindow(
          id: $0, className: String(describing: type(of: window)), level: window.level.rawValue,
          isVisible: window.isVisible, alpha: window.alphaValue,
          parent: (window.sheetParent ?? window.parent).flatMap(number),
          content: (window as? NoteDeckPanel)?.contentFrame())
      }
    }
  }

  /// freeze 里各屏截图任务共用的 filter（见 freeze）
  private final class Filters {
    let items: [SCContentFilter]
    init(_ items: [SCContentFilter]) { self.items = items }
  }

  /// 本 App 哪些窗口留在冻结帧和悬停列表里（用户 2026-09-26：截图要能截到本 App 自己）：开着的普通窗口都留——
  /// 剪贴板面板、翻译浮窗、启动器、⌘Y 放大预览、设置窗、引导、钉图、便签屏幕边缘那叠的面板（NoteDeckPanel，浮动层级：
  /// 打开着的便签是内容；边上的药丸在状态栏层级，按层级不留）、浮动便签（NoteFloatPanel，普通或浮动层级；它收回时的
  /// 替身是 PanelStandIn，不留），截图时能悬停、单击选中；菜单栏图标也留
  /// （状态栏层级、类名带 StatusBar）。其余排除：刚 orderOut 的（不可见或全透明）、面板淡出中的替身（PanelStandIn）、状态栏层级及以上的
  /// 截图装饰（刘海岛、飞行卡片、常驻缩略图、长截图 / 录屏的边框、上一次的遮罩、菜单），以及按类名认的遮罩、长截图面板、
  /// 菜单、工具提示。录屏时菜单栏的停止项（NSStatusBarWindow）同菜单栏图标一样留在冻结帧里（它本来就在菜单栏上，
  /// 不在悬停列表里：windowFrames 只收程序坞以下的层、弹出菜单和菜单栏那一条），可以接受。
  /// menus：本 App 的菜单正开着（热键在菜单开着时按的，2026-12-11 用户：截不到弹出菜单）时菜单的窗口（isMenu）也留，
  /// 能悬停、单击选中；没开着时的是正在淡出的那份，照旧排除。纯函数，配单测
  static func keptOwnWindows(_ windows: [OwnWindow], menus: Bool = false) -> Set<CGWindowID> {
    let status = NSWindow.Level.statusBar.rawValue
    let chrome = [
      "SelectionOverlay", "ScrollCapturePanel", "ScrollPixelPreviewPanel", "PanelStandIn", "Menu",
      "ToolTip",
    ]
    return Set(
      windows.filter { window in
        if window.isMenu { return menus && window.isVisible && window.alpha > 0 }
        if window.level == status { return window.className.contains("StatusBar") }
        return window.isVisible && window.alpha > 0 && window.level < status
          && !chrome.contains { window.className.contains($0) }
      }.map(\.id))
  }

  /// 录屏时本 App 哪些窗口录进去（R4-a，白名单）：过滤器排除整个本 App，只把这几类面板列进例外——OverlayPanel（剪贴板、
  /// 启动器、翻译浮窗、两个 ⌘Y）、钉图 PinPanel、便签屏幕边缘那叠的面板 NoteDeckPanel（扇出的标签和打开的便签是内容，
  /// 同钉图；边上的药丸是状态栏层级的普通 NSPanel，不列）、浮动便签 NoteFloatPanel（同样是内容）、设置窗（普通 NSWindow）和它的 SwiftUI sheet（引导、速查表，实测类名
  /// SheetPresentationWindow）、选文件夹 / 另存为（NSOpenPanel / NSSavePanel，不挂在窗口上），以及挂在这些窗口上的子窗口
  /// （确认框 _NSAlertPanel 的 sheet、弹出框 _NSPopoverWindow，一层套一层也跟着）。**不看可见不可见**：收起着的、开过又
  /// 收起的开录后露出来照样录进去（第 0 批实测）。本 App 的菜单（isMenu：设置里的弹出菜单、右键菜单、菜单栏图标的菜单）
  /// 同别的 App 的菜单一样录进去（2026-12-11 用户：录不到弹出菜单；原来永远不列）。刘海岛、飞行卡片、常驻缩略图、截图遮罩、
  /// 长截图面板、录制边框和停止项、工具提示永远不列：以后新加的装饰窗口默认不进画面。除菜单外层级到状态栏及以上的一律不列
  /// （同名类也不行）。纯函数，配单测
  static func recordedOwnWindows(_ windows: [OwnWindow]) -> Set<CGWindowID> {
    let status = NSWindow.Level.statusBar.rawValue
    let panels: Set = [
      "OverlayPanel", "PinPanel", "NoteDeckPanel", "NoteFloatPanel", "NSWindow",
      "SheetPresentationWindow", "NSOpenPanel", "NSSavePanel",
    ]
    var ids = Set(
      windows.filter { (panels.contains($0.className) && $0.level < status) || $0.isMenu }.map(\.id)
    )
    while true {
      let children = windows.filter { window in
        !ids.contains(window.id) && window.level < status
          && window.parent.map(ids.contains) == true
          && !["Menu", "ToolTip"].contains { window.className.contains($0) }
      }
      if children.isEmpty { return ids }
      ids.formUnion(children.map(\.id))
    }
  }

  /// 长截图时本 App 哪些窗口照拍（2026-11-20：以前整个本 App 都滤掉，对着设置窗、全部便签窗口长截图拍到的是它们后面的东西）：
  /// 录屏白名单里去掉浮层和屏幕上的那几样——设置窗、全部便签、截图历史（NSWindow）、它们的 sheet、选文件 / 另存为框，和挂在
  /// 上面的确认框、弹出框照拍；浮层（没固定的开始前收了，固定着的压在选区上会吞滚轮）、钉图（压在选区上的淡到 0.3 让开，拍进去
  /// 是一块鬼影）、浮动便签和那叠不拍；边框、长截图面板、轻提示这些装饰本来就不在白名单里。纯函数，配单测
  static func scrolledOwnWindows(_ windows: [OwnWindow]) -> Set<CGWindowID> {
    let onScreen: Set = ["OverlayPanel", "PinPanel", "NoteDeckPanel", "NoteFloatPanel"]
    return recordedOwnWindows(windows.filter { !onScreen.contains($0.className) })
  }

  /// 窗口列表（CGWindowListCopyWindowInfo 的结果，从前到后）→ 可截的窗口矩形（AppKit 全局坐标，原点在主屏左下）和
  /// 归哪个进程，顺序不变。只要普通层到浮动面板（低于程序坞）、展开着的弹出菜单和菜单栏那一条（主菜单层级，归 WindowServer，
  /// 2026-11-08 用户：程序坞和菜单栏截不到；程序坞那扇是盖满整屏的透明窗口，不在这里收，见 hoverWindows）；去掉全透明、太小的和自家窗口
  /// （keeping 里的除外：keptOwnWindows 留下的）。contents：自家窗口里只算哪一块（OwnWindow.content，已经是 AppKit
  /// 全局坐标；太小的同样不要）。纯函数，配单测
  static func windowFrames(
    _ info: [[String: Any]], ownPID: pid_t, keeping: Set<CGWindowID>, primaryHeight: CGFloat,
    contents: [CGWindowID: CGRect] = [:]
  ) -> [Window] {
    let popUpMenu = Int(CGWindowLevelForKey(.popUpMenuWindow))
    let dock = Int(CGWindowLevelForKey(.dockWindow))
    let mainMenu = Int(CGWindowLevelForKey(.mainMenuWindow))
    return info.compactMap { window in
      guard let layer = window[kCGWindowLayer as String] as? Int,
        (0..<dock).contains(layer) || layer == popUpMenu
          // 主菜单层级只要 WindowServer 的那一条（别的 App 也能把窗口放在这一层）
          || (layer == mainMenu
            && window[kCGWindowOwnerName as String] as? String == "Window Server"),
        (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
        let bounds = window[kCGWindowBounds as String] as? [String: Any],
        let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
        rect.width >= 20, rect.height >= 20
      else { return nil }
      let pid = window[kCGWindowOwnerPID as String] as? Int32 ?? 0
      let id = window[kCGWindowNumber as String] as? Int ?? 0
      if pid == ownPID, !keeping.contains(CGWindowID(id)) { return nil }
      if pid == ownPID, let content = contents[CGWindowID(id)] {
        return content.width >= 20 && content.height >= 20
          ? Window(frame: content, pids: [pid], layer: layer) : nil
      }
      // CG 全局坐标原点在主屏左上、y 向下。菜单栏那一条不给窗口号：它不是一扇能单独截的窗口
      return Window(
        frame: CGRect(
          x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height),
        pids: [pid], layer: layer, id: layer == mainMenu ? nil : windowID(id))
    }
  }

  /// 这一块（AppKit 全局坐标）是不是屏幕给菜单栏、程序坞留出来的地方：它的中心在某块屏里、又在那块屏的可用区外面。
  /// 菜单栏、程序坞自动隐藏（或者全屏 App 的桌面上）时可用区不给它们留地方，冻结时多半也看不见，悬停列表不收
  static func isReserved(_ frame: CGRect) -> Bool {
    let center = CGPoint(x: frame.midX, y: frame.midY)
    return NSScreen.screens.contains {
      $0.frame.contains(center) && !$0.visibleFrame.contains(center)
    }
  }

  /// 悬停列表的最后一步（纯函数，配单测）：菜单栏那条（主菜单层级）归 WindowServer，问它没用，换成 menuBar 这几个进程；
  /// 程序坞那一条（dock，ElementFinder.dockBar 读的）插在第一扇比它层级低的窗口前面（在菜单栏、弹出菜单后面）
  static func hoverWindows(_ windows: [Window], menuBar: [pid_t], dock: Window?) -> [Window] {
    let mainMenu = Int(CGWindowLevelForKey(.mainMenuWindow))
    var result = windows.map {
      $0.layer == mainMenu ? Window(frame: $0.frame, pids: menuBar, layer: $0.layer) : $0
    }
    if let dock {
      result.insert(dock, at: result.firstIndex { $0.layer < dock.layer } ?? result.endIndex)
    }
    return result
  }
}

extension NSScreen {
  /// ScreenCaptureKit 的 SCDisplay.displayID 对得上的屏幕编号
  var displayID: CGDirectDisplayID? {
    (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }
}
