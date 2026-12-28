// 长截图会话：截图框选后按 S（或工具栏按钮）进入。遮罩收起、露出实时画面，选区外画一圈边框，旁边一个面板
// （拼接预览、状态、按钮）。用户在选区里滚动（滚轮、触控板都行），或按空格自动滚动；一直用 ScreenCaptureKit
// 截选区（滤掉本 App，设置窗这类普通窗口照拍：filter），交给 ScrollStitcher 拼。↩ 拷贝、⌘S 存储、⇧⌘S 另存为…，Esc 取消。
// 边框和面板是不激活前台的 NSPanel，会话结束立即释放；前台 App 一直不变。面板**不当 key**（issue #57，2026-11-26）：
// 被截的 App 失焦会变样（WPS 把失焦的窗口整扇压暗，第一帧亮、之后全暗，一张都接不上；别的 App 的选中高亮、光标会变灰），
// 键盘一直留在被截的 App；面板上的键靠长截图期间临时挂的快捷键（HotKeyCenter.registerSessionKeys），按钮照样点。
// 开始滚动之前画面变了（刚拿回焦点、悬停、重画）不算对不上，拿最新那一帧重新当第一帧（restarts）。
// 预览上滚轮 = 往回看长图前面的内容（右边一条细指示条说在哪一段，双击或滚回最新那头回到跟随；浏览时不滑纸带、不闪接缝）。
// Whisker（mac-whisker §6 长截图）：面板是永远深色的 HUD（216 宽、圆角 16）；预览像纸带一样滚动、上下 18 pt 渐隐，
// 每拼上一段接缝处闪一下品牌粉；高度数字 22 pt 圆体滚动变化；选区边框 2 pt 品牌粉 + 外发光呼吸，自动滚动时只走蚂蚁线
// （同一表面只留一个循环动画，呼吸暂停），对不上时变橙、状态文字抖一下；拷贝钮和截图工具栏一样是 28 pt 品牌粉实心圆。
// 滚到底 / 到顶 / 最长是正常结束，不变色不抖；缺授权、截屏失败橙色不抖（体检 B42）。状态提示变了主动播报。
// 减弱动态效果时发光和蚂蚁线静止、不抖、不滚。

import AppKit
import Carbon.HIToolbox
import OSLog
import ScreenCaptureKit
import SwiftUI

final class ScrollCapture {
  /// annotate：交给标注遮罩（AnnotateOverlay），别的三样直接出图
  enum Action { case copy, save, saveAs, annotate }

  /// 采集暂停与自动滚动独立，恢复必须先接回最后的参照帧。
  enum Sampling: Equatable { case capturing, paused, reconnecting, stopped }

  struct Result {
    let image: CGImage
    /// 像素 / 点
    let scale: CGFloat
    let action: Action
    var clipboard: ScreenshotOutput.PreparedCopy?
  }

  /// 选区至少这么高（点）：太矮时两帧之间没几行可比
  static let minimumHeight: CGFloat = 60
  /// 长图最多多少像素高、多少像素（像素数和剪贴板历史收图的上限一致，复制后能进历史；约 160 MB 内存）
  private static let maxHeight = 30_000
  private static let maxPixels = ImageStore.maxPixels

  /// region：选区（点，AppKit 全局坐标）。取消返回 nil；开头截屏失败抛错
  /// hotKeys：长截图期间临时挂面板上的键（nil 时只能点按钮，单测用）
  static func run(
    region: CGRect, hotKeys: HotKeyCenter?,
    prepareClipboard: ((Result) -> ScreenshotOutput.PreparedCopy?)? = nil
  ) async throws -> Result? {
    guard
      let screen = NSScreen.screens.max(by: {
        area($0.frame.intersection(region)) < area($1.frame.intersection(region))
      }), area(screen.frame.intersection(region)) > 0
    else { return nil }
    let capture = try await ScrollCapture(region: region, screen: screen)
    capture.hotKeys = hotKeys
    capture.prepareClipboard = prepareClipboard
    return await capture.collect()
  }

  private static func area(_ rect: CGRect) -> CGFloat {
    rect.isNull ? 0 : rect.width * rect.height
  }

  /// 选区（点，全局坐标，对齐到像素）
  private let region: CGRect
  private let scale: CGFloat
  private let screen: NSScreen
  private let grabImage: @MainActor @Sendable () async throws -> CGImage
  private var stitcher: ScrollStitcher
  private let border: NSPanel
  private let borderView: ScrollBorderView
  private let panel: ScrollCapturePanel
  private(set) var pixelPreview: ScrollPixelPreviewPanel?
  private var pixelPreviewFailed = false
  private var outputFailed = false
  private var trim = ScrollTrim()
  private var inspectedEdge: ScrollTrim.Edge?
  var outputRows: Range<Int> { trim.kept(in: stitcher.rows) }
  private var continuation: CheckedContinuation<Result?, Never>?
  private var loop: Task<Void, Never>?
  private var hotKeys: HotKeyCenter?
  /// HUD 接到出图命令时取票，避免异步交回之前改动系统剪贴板。
  var prepareClipboard: ((Result) -> ScreenshotOutput.PreparedCopy?)?
  /// 用户开始滚了没有（选区外的滚轮、拖动，或开了自动滚动）：之前画面的变化都不是滚动（restarts）
  private var hasScrolled = false
  private let sessionID = UUID()
  private typealias CaptureTask = Task<(image: CGImage, posted: CGFloat), any Error>
  private var inFlight: CaptureTask?
  private var pauseWaiter: CheckedContinuation<Void, Never>?
  private var samplingGeneration = 0
  private(set) var sampling: Sampling = .capturing
  /// 当前可输出的画布高度，也用于面板读数。
  var capturedHeight: Int { stitcher.outputHeight }

  // 自动滚动：跟着屏幕刷新每一帧发一小段像素滚轮，匀速滚（2026-11-05 用户：原来截一帧跳一大步，「一顿一顿」）；
  // 抓帧照旧一帧接一帧，按实测位移校准滚轮的倍率，对不上就退回、放慢，连着几帧不动就是到头了；
  // 比上次接上的那一帧最多领先半个选区高（maxLead），拼不过来就先等着
  private var isAutoScrolling = false
  /// 每秒滚出几个选区高：面板按钮行上面的「慢 / 标准 / 快」，记住上次（2026-11-04 用户反馈太快；先放在设置里，
  /// 用户说「放在预览的底部更好」）
  private var speed = Prefs.ScrollSpeed.current()
  /// 发出去 1 点滚轮，画面实际滚几像素：开头按屏幕倍率猜，之后按实测校准（calibrated）
  private var gain: CGFloat = 2
  /// 现在每秒发多少点（沿 direction）
  private var velocity: CGFloat = 0
  /// 不到 1 点的零头，留到下一帧
  private var carry: CGFloat = 0
  /// 这一轮会话一共发了多少点（沿 direction 为正、往回退为负，只增减不清零）；和下面三个时刻的值相减，
  /// 就是两帧之间发了多少，拿来和画面实际滚的比
  private var posted: CGFloat = 0
  /// 这一帧、上一帧开截时 posted 是多少；长图上一次接上的那一帧（拼接的参照帧）开截时是多少
  private var postedAtCapture: CGFloat = 0
  private var postedAtPreviousCapture: CGFloat = 0
  private var postedAtReference: CGFloat = 0
  /// 往哪个方向滚（1 往下、-1 往上）：跟着用户手动滚的方向
  private var direction: CGFloat = 1
  /// 滚轮事件的正负号：实测位移和发出去的方向相反就翻过来（不依赖系统对合成事件怎么处理「自然滚动」）
  private var wheelSign: CGFloat = 1
  /// 连续几帧发了滚轮画面却没动（到头了）、连续几帧对不上
  private var stalls = 0
  private var lostStreak = 0
  /// 使用指定屏幕建立会话。屏外验证可用受控图像替代系统采集。
  init(
    region: CGRect, screen: NSScreen,
    captureImage: (@MainActor @Sendable () async throws -> CGImage)? = nil
  )
    async throws
  {
    self.screen = screen
    scale = screen.backingScaleFactor
    // 对齐到像素，夹进这块屏；sourceRect：屏内坐标，点，原点在左上
    let (snapped, source) = RegionSelector.captureRect(region, in: screen.frame, scale: scale)
    self.region = snapped
    // 边框和面板先建出来（还不显示），再取窗口表：macOS 27 上菜单栏图标不算本 App 的窗口，这时本 App 要是一扇窗口都没有
    // （便签的药丸在长截图期间收起了），系统的 App 列表里就没有它，按 App 排除落空，呼吸的边框发光被截进选区边上、帧帧都变，
    // 一直「对不上」（2026-10-17 本机 macOS 27.0.1 实测）。建过的窗口要 onScreenWindowsOnly: false 才列得出来
    borderView = ScrollBorderView()
    border = Self.makeBorder(around: snapped, view: borderView)
    panel = ScrollCapturePanel(region: snapped, screen: screen)
    if let captureImage {
      grabImage = captureImage
    } else {
      grabImage = try await Self.imageCapture(screen: screen, source: source, scale: scale)
    }
    let first = try await grabImage()
    guard
      let stitcher = ScrollStitcher(
        first: first, scrollbarWidth: Int(16 * scale),
        maxHeight: min(Self.maxHeight, Self.maxPixels / max(first.width, 1)))
    else { throw CaptureError.tooSmall }
    self.stitcher = stitcher
    gain = scale
  }

  /// 滤掉本 App（含之后才建的轻提示），只把设置窗这类普通窗口列进例外（ScreenCapture.scrolledOwnWindows）；万一列表里
  /// 还是没有本 App，退回按窗口排除此刻建好的边框、面板和别的不照拍的自家窗口
  /// ponytail: 退回时之后才建的轻提示会进画面；真遇到了再连它们一起换过滤器
  static func filter(
    display: SCDisplay, content: SCShareableContent, hidesIcons: Bool? = nil
  ) -> SCContentFilter {
    let hidesIcons = hidesIcons ?? UserDefaults.standard.bool(forKey: Prefs.captureHideDesktopIcons)
    let kept = ScreenCapture.scrolledOwnWindows(ScreenCapture.ownWindows())
    let icons = hidesIcons ? ScreenCapture.desktopIconWindows(in: content.windows) : []
    let finder = hidesIcons
      ? content.applications.filter { $0.bundleIdentifier == "com.apple.finder" } : []
    guard let me = content.applications.first(where: { $0.processID == getpid() }),
      icons.isEmpty || !finder.isEmpty
    else {
      let excluded = content.windows.filter {
        $0.owningApplication?.processID == getpid() && !kept.contains($0.windowID)
      }
      return SCContentFilter(display: display, excludingWindows: excluded + icons)
    }
    let iconIDs = Set(icons.map(\.windowID))
    return SCContentFilter(
      display: display, excludingApplications: [me] + finder,
      exceptingWindows: content.windows.filter {
        kept.contains($0.windowID) || (hidesIcons
          && $0.owningApplication?.bundleIdentifier == "com.apple.finder"
          && !iconIDs.contains($0.windowID))
      })
  }

  /// 边框和 HUD 已创建后获取过滤器，后续重复采集使用相同的选区和配置。
  private static func imageCapture(screen: NSScreen, source: CGRect, scale: CGFloat)
    async throws -> @MainActor @Sendable () async throws -> CGImage
  {
    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: false)
    guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
      throw CaptureError.noDisplay
    }
    // 滤掉本 App 的全部窗口（含之后才建的轻提示）；万一列表里还是没有本 App，退回按窗口排除此刻建好的边框和面板
    // ponytail: 退回时之后才建的轻提示会进画面；真遇到了再连它们一起换过滤器
    let hidesIcons = UserDefaults.standard.bool(forKey: Prefs.captureHideDesktopIcons)
    let filter = Self.filter(display: display, content: content, hidesIcons: hidesIcons)
    let configuration = SCStreamConfiguration()
    configuration.sourceRect = source
    configuration.width = Int((source.width * scale).rounded())
    configuration.height = Int((source.height * scale).rounded())
    configuration.showsCursor = false
    let capture = DisplayCapture(
      displayID: display.displayID, filter: filter, configuration: configuration, hidesIcons: hidesIcons)
    return { try await capture.image() }
  }

  /// 截图沿用当前过滤器。排除整组访达窗口时在后台刷新例外名单，避免每一帧重取窗口表。
  private final class DisplayCapture {
    let displayID: CGDirectDisplayID
    let configuration: SCStreamConfiguration
    let hidesIcons: Bool
    var filter: SCContentFilter
    var nextRefresh = ContinuousClock.now + .seconds(1)
    var refresh: Task<Void, Never>?

    init(
      displayID: CGDirectDisplayID, filter: SCContentFilter,
      configuration: SCStreamConfiguration, hidesIcons: Bool
    ) {
      self.displayID = displayID
      self.filter = filter
      self.configuration = configuration
      self.hidesIcons = hidesIcons
    }

    deinit { refresh?.cancel() }

    func image() async throws -> CGImage {
      if hidesIcons, refresh == nil, ContinuousClock.now >= nextRefresh {
        refresh = Task { @MainActor [weak self] in
          defer {
            self?.nextRefresh = .now + .seconds(1)
            self?.refresh = nil
          }
          do {
            let content = try await SCShareableContent.excludingDesktopWindows(
              false, onScreenWindowsOnly: false)
            guard let self, !Task.isCancelled,
              let display = content.displays.first(where: { $0.displayID == displayID })
            else { return }
            filter = ScrollCapture.filter(display: display, content: content, hidesIcons: hidesIcons)
          } catch {
            if !Task.isCancelled {
              LocalLog.scroll.error("长截图刷新访达窗口失败，将继续使用上一份窗口名单：\(error)")
            }
          }
        }
      }
      return try await SCScreenshotManager.captureImage(
        contentFilter: filter, configuration: configuration)
    }
  }

  private enum CaptureError: LocalizedError {
    case noDisplay, tooSmall

    var errorDescription: String? {
      switch self {
      case .noDisplay: String(localized: "找不到选区所在的屏幕")
      case .tooSmall: String(localized: "选区太小")
      }
    }
  }

  /// 开始当前会话并等到输出或取消，屏外验证使用同一采集循环而不展示面板。
  func collect(presentsPanel: Bool = true) async -> Result? {
    await withCheckedContinuation { start(continuation: $0, presentsPanel: presentsPanel) }
  }

  /// HUD 和屏外验证共用会话命令入口。
  func perform(_ action: ScrollCaptureHUD.Item) {
    guard continuation != nil else { return }
    if action != .escape { disarm() }
    switch action {
    case .toggleAuto: toggleAutoScroll()
    case .toggleSampling: toggleSampling()
    case .togglePixelPreview: togglePixelPreview()
    case .browsePreview(let direction):
      panel.hudView.movePreview(by: direction)
    case .nudgeTrim(let delta):
      panel.hudView.nudgeTrim(by: delta)
    case .trim(let edge, let row):
      guard sampling == .paused else { return }
      let previous = trim
      trim.move(edge, to: row, in: stitcher.rows)
      guard previous != trim || inspectedEdge != edge else { return }
      inspectedEdge = edge
      outputFailed = false
      updateStatus()
      pixelPreview?.showTrim(outputRows, focusing: edge)
    case .restoreFullImage:
      guard sampling == .paused else { return }
      trim = ScrollTrim()
      inspectedEdge = nil
      outputFailed = false
      updateStatus()
      pixelPreview?.showTrim(outputRows)
    case .speed(let speed): setSpeed(speed)
    case .cancel: finish(nil)
    case .escape:
      if pixelPreview != nil { closePixelPreview() } else { escape() }
    case .output(let output): finish(output)
    case .saveMenu: break
    }
  }

  private func start(continuation: CheckedContinuation<Result?, Never>, presentsPanel: Bool) {
    self.continuation = continuation
    panel.hudView.onBrowse = { [weak self] in self?.browsePreview() }
    panel.hudView.onAction = { [unowned self] in perform($0) }
    panel.hudView.speed = Prefs.ScrollSpeed.current()
    if presentsPanel {
      border.orderFrontRegardless()
      panel.orderFrontRegardless()
      registerKeyboardShortcuts()
    }
    updateStatus()
    // 第一帧先摆进预览（原来要等拼上第二段才有，开头预览是空的）；预览按自己的大小出图，先布局
    panel.layoutIfNeeded()
    refreshPreview(force: true)
    // 手动滚时静止睡着的那一觉，选区里一滚就叫醒（滚轮落在别的 App 上，global 监听收得到；落在自家面板上是往回看预览，
    // 不管）。自动滚动自己发的滚轮这里也收得到，那时的 160 ms 一帧不能被它叫醒
    // 拖动（拖别的 App 的滚动条）也算开始滚了（hasScrolled）
    wheelMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .leftMouseDragged]) {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.hasScrolled = true
        guard !self.isAutoScrolling else { return }
        self.nap?.cancel()
      }
    }
    loop = Task { await run() }
  }

  /// 面板不当 key，暂停时才接管方向键，把采集时的方向键留给被截的 App。
  private func registerKeyboardShortcuts() {
    guard let hotKeys, panel.isVisible else { return }
    hotKeys.registerSessionKeys(
      ScrollCaptureHUD.sessionKeys(
        a: HotKey.keyCode(typing: "a", command: false),
        c: HotKey.keyCode(typing: "c", command: true),
        s: HotKey.keyCode(typing: "s", command: true),
        p: HotKey.keyCode(typing: "p", command: false),
        i: HotKey.keyCode(typing: "i", command: false),
        v: HotKey.keyCode(typing: "v", command: false),
        paused: sampling == .paused
      ).map { key in
        HotKeyCenter.SessionKey(hotKey: key.hotKey, characters: key.characters) {
          [weak self] in self?.panel.hudView.press(key.item)
        }
      })
  }

  /// 一直截选区：手动滚时尽量密（两帧之间滚得越少越容易对上），自动滚时每截一帧滚一步、等画面画完；
  /// 画面停着不动时放慢（interval）。拷像素、逐行哈希这些在主线程外算（ScrollStitcher.frame，第四轮体检 F1），
  /// 接到长图上仍在主线程、一帧接一帧按顺序来。
  /// 手动滚、画面在动时：这一帧一截完就开截下一帧，和算这一帧叠着做，算完不睡（2026-11-12 用户：选区大了大部分时候
  /// 「对不上」）。两帧之间滚了多远 = 滚的速度 × 一轮的时间；原来一轮是「截 35 ms + 算 35 ms + 睡 40 ms」（整窗口
  /// 3420 × 1982 像素、Release、本机），触控板一甩每秒几千点，慢一倍的机器上一甩就滚过一整屏，之后往前怎么滚都接不上
  /// （只和上次接上的那帧比）。实录 Chrome 的帧序列回放：原来慢一倍就对不上，现在慢五倍还一路接上
  private func run() async {
    /// 正在截的下一帧和它开截时 posted 是多少
    var next: (generation: Int, task: CaptureTask)?
    defer {
      inFlight?.cancel()
      inFlight = nil
    }
    while continuation != nil {
      // 锁屏、熄屏、切走用户：不截不比（屏上是锁屏画面，截到的不是那个窗口；原来每秒 5 次照跑），自动滚动先停，
      // 醒了接着（2026-12-09 设置焕新 5b E1）。不替用户收掉长截图
      if !ScreenWake.shared.isAwake {
        next?.task.cancel()
        next = nil
        let resumes = isAutoScrolling
        stopAutoScroll()
        while continuation != nil, !ScreenWake.shared.isAwake {
          try? await Task.sleep(for: .milliseconds(500))
        }
        guard continuation != nil else { return }
        if resumes { toggleAutoScroll() }
        continue
      }
      if let pending = next, pending.generation != samplingGeneration {
        // 等系统调用退出后才发新请求，旧代次的结果或错误只丢弃。
        _ = await pending.task.result
        inFlight = nil
        next = nil
        continue
      }
      if sampling == .paused {
        await withCheckedContinuation { pauseWaiter = $0 }
        continue
      }
      let generation = samplingGeneration
      do {
        let shot = try await (next?.task ?? capture()).value
        inFlight = nil
        next = nil
        guard acceptsFrame(generation) else { continue }
        // 手动滚、上一帧画面在动：先开截下一帧，再算这一帧
        if sampling == .capturing, !isAutoScrolling, quietFrames == 0 {
          next = (generation, capture())
        }
        let frame = await stitcher.prepare(shot.image, heading: isAutoScrolling ? Int(direction) : 0, requiresReference: sampling == .reconnecting)
        guard acceptsFrame(generation) else { continue }
        accept(frame, posted: shot.posted)
      } catch {
        inFlight = nil
        next = nil
        guard acceptsFrame(generation) else { continue }
        sampling = .stopped
        stopAutoScroll()
        let reason = error as NSError
        LocalLog.capture.error(
          "长截图采集失败 session=\(self.sessionID.uuidString, privacy: .public) domain=\(reason.domain, privacy: .public) code=\(reason.code)"
        )
        notice = Status(text: "截屏失败，已停止：\(error.localizedDescription)", tone: .warning)
        updateStatus()
        return refreshPreview(force: true)
      }
      // 下一帧已经在截了（画面在动）就不睡
      let delay =
        sampling == .reconnecting
        ? .milliseconds(160)
        : Self.interval(isAutoScrolling: isAutoScrolling, quietFrames: quietFrames)
      guard next == nil, let interval = delay
      else { continue }
      // 静止时睡得久，滚轮一来就醒（不然停了一会儿再一甩，第一帧要等满 200 ms 才截、已经滚过头了）
      let nap = Task { _ = try? await Task.sleep(for: interval) }
      self.nap = nap
      await nap.value
      self.nap = nil
    }
  }

  /// 系统截图和后台算帧都可能在暂停或结束之后返回，只有当前代次可落图。
  private func acceptsFrame(_ generation: Int) -> Bool {
    continuation != nil && sampling != .paused && samplingGeneration == generation
  }

  /// 恢复阶段先用最后的参照帧确认接缝，失败时保留画布和参照。
  private func accept(_ prepared: ScrollStitcher.Prepared, posted: CGFloat) {
    let reconnecting = sampling == .reconnecting
    var outcome = stitcher.apply(prepared)
    if !reconnecting, Self.restarts(outcome, hasScrolled: hasScrolled, stitched: counts.moved > 0) {
      stitcher.restart(from: prepared.frame)
      outcome = .unchanged
      counts.restarts += 1
      previewIsStale = true
    }
    if reconnecting, outcome != .lost {
      sampling = .capturing
      isLost = false
      LocalLog.capture.notice("长截图已接回参照 session=\(self.sessionID.uuidString, privacy: .public)")
    } else if reconnecting, !isLost {
      LocalLog.capture.notice("长截图等待重叠区域 session=\(self.sessionID.uuidString, privacy: .public)")
    }
    postedAtPreviousCapture = postedAtCapture
    postedAtCapture = posted
    quietFrames = outcome == .unchanged ? quietFrames + 1 : 0
    handle(outcome)
  }

  /// 开截一帧（记下开截时发了多少滚轮，自动滚动拿它和画面实际滚的比）
  private func capture() -> CaptureTask {
    let (posted, grabImage) = (self.posted, self.grabImage)
    let task = CaptureTask { @MainActor @Sendable in
      try Task.checkCancellation()
      return (try await grabImage(), posted)
    }
    inFlight = task
    return task
  }

  /// 连着几帧画面没变
  private var quietFrames = 0
  /// 静止时两帧之间在睡的那一觉：选区外的滚轮（global 监听）把它叫醒
  private var nap: Task<Void, Never>?
  private var wheelMonitor: Any?

  /// 这一帧对不上时要不要拿它重新当第一帧（纯函数，配单测）：还没开始滚、也还没拼上过东西时，画面的变化都不是滚动——
  /// 被截的 App 刚拿回焦点（框选遮罩收起的那一下）、悬停高亮、重画——第一帧要是截在变之前，之后每一帧都对不上
  /// （issue #57：WPS 的 PDF 第一帧亮、之后全暗）。开始滚了以后照旧报对不上（不悄悄丢掉开头那一屏）
  static func restarts(_ outcome: ScrollStitcher.Outcome, hasScrolled: Bool, stitched: Bool)
    -> Bool
  {
    outcome == .lost && !hasScrolled && !stitched
  }

  /// 截完一帧后隔多久截下一帧（纯函数，配单测）：自动滚动 160 ms（边滚边截，每帧滚出一两成选区高）；手动时画面在动
  /// 不等（nil：下一帧已经和这一帧叠着在截了），没变化 40 ms，连着 5 帧没变化（停着看、去拿鼠标）放宽到 200 ms、
  /// 滚轮一来就醒（第四轮体检 F1：静止时原来也每秒在主线程上算 25 帧）
  static func interval(isAutoScrolling: Bool, quietFrames: Int) -> Duration? {
    if isAutoScrolling { return .milliseconds(160) }
    if quietFrames == 0 { return nil }
    return .milliseconds(quietFrames >= 5 ? 200 : 40)
  }

  // MARK: 状态

  /// 这一次会话里每种结果各有几帧、开始滚动之前重取了几次第一帧（诊断日志的汇总）
  private(set) var counts = (moved: 0, unchanged: 0, lost: 0, restarts: 0)
  /// 普通采集连续失配才提醒，暂停后寻找接缝时立即反馈。自动滚动的回退计数单独维护。
  private static let lossThreshold = 4
  private var consecutiveMisses = 0
  private(set) var isLost = false
  private var isFull = false
  /// 要停留的提示（授权、到头了、截屏失败）：拼上新内容时清掉
  private var notice: Status?
  /// 上一次主动播报的话：同一句不反复念
  private var announced: String?
  private var previewIsStale = true
  private var lastPreview = ContinuousClock.now - .seconds(1)
  private var browseTask: Task<Void, Never>?

  private func handle(_ outcome: ScrollStitcher.Outcome) {
    // 自上次接上以来、自上一帧以来各发了多少滚轮（自动滚动拿来校准、判断到头）
    let sent = postedAtCapture - postedAtReference
    let sentThisFrame = postedAtCapture - postedAtPreviousCapture
    if outcome != .lost { consecutiveMisses = 0 }
    switch outcome {
    case .moved: counts.moved += 1
    case .unchanged: counts.unchanged += 1
    case .lost: counts.lost += 1
    case .full: break
    }
    switch outcome {
    case .moved(let grown):
      postedAtReference = postedAtCapture
      isLost = false
      if grown != 0 {
        notice = nil
        previewIsStale = true
        escapeArm = .init()  // 又接上了新的一段：Esc 的上膛解除
      }
    case .lost:
      consecutiveMisses += 1
      if sampling == .reconnecting || consecutiveMisses >= Self.lossThreshold { isLost = true }
      // 诊断（issue #57）：各步投票的最高票，用户报「对不上」时拿日志看是哪一步、差多少（一次会话最多记 40 帧）
      if counts.lost <= 40 {
        let attempts = stitcher.attempts.map(\.description).joined(separator: ", ")
        Log.screenshot.info(
          "对不上（\(self.isAutoScrolling ? "自动" : "手动")）：\(attempts)"
        )
      }
    case .full:
      isFull = true
      stopAutoScroll()
    case .unchanged: break
    }
    if isAutoScrolling { autoScroll(after: outcome, sent: sent, sentThisFrame: sentThisFrame) }
    updateStatus()
    refreshPreview(force: false)
  }

  /// 预览最多每 0.2 秒重画一次（要缩放一大块像素），浏览时缩短到 30 ms。
  /// 一开始就算没画过：start 里先摆上第一帧
  private func refreshPreview(force: Bool, interval: Duration = .milliseconds(200)) {
    guard previewIsStale, force || ContinuousClock.now - lastPreview > interval else {
      return
    }
    previewIsStale = false
    lastPreview = .now
    panel.hudView.updatePreview(stitcher: stitcher, scale: panel.backingScaleFactor)
    if inspectedEdge == nil {
      pixelPreview?.follow(from: panel.hudView.browseFrom, growingUp: stitcher.isGrowingUp)
    }
  }

  /// 快速拖动只绘制最新位置，捕获停止后也能绘制节流期间的最后一次请求。
  private func browsePreview() {
    inspectedEdge = nil
    disarm()
    previewIsStale = true
    let interval = Duration.milliseconds(30)
    refreshPreview(force: false, interval: interval)
    updateStatus()
    guard previewIsStale, browseTask == nil else { return }
    let delay = max(.zero, interval - lastPreview.duration(to: .now))
    browseTask = Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard let self else { return }
      browseTask = nil
      refreshPreview(force: true)
      updateStatus()
    }
  }

  /// 状态行的一句话
  struct Status: Equatable {
    var text: String
    var tone = ScrollCaptureHUD.Tone.normal
    /// 主动播报（VoiceOver 的焦点多半不在面板上）：提示、到头、最长、对不上；平常的操作说明不播
    var announces = true
  }

  /// 要停留的提示 > 最长 > 对不上 > 操作说明。滚到底 / 到顶 / 最长是正常结束，用平常的颜色（体检 B42）；
  /// 但对不上（没到最长，同边框变橙的条件）盖过平常色的提示：停在「已经滚到底了」后手动滚得太快，要看到橙字、听到播报。纯函数，配单测
  static func status(
    notice: Status?, isFull: Bool, isLost: Bool, isAutoScrolling: Bool, isBrowsing: Bool = false,
    isArmed: Bool = false, sampling: Sampling = .capturing
  ) -> Status {
    // Esc 上膛了（U3）：等着再按一次，盖过别的提示（危险色，同录制条放弃上膛）
    if isArmed { return Status(text: "再按一次 Esc 放弃这张长图", tone: .danger) }
    if sampling == .paused { return Status(text: "采集已暂停，按 P 继续") }
    if sampling == .reconnecting {
      return isLost
        ? Status(text: "尚未接上：滚回刚才的接缝", tone: .lost)
        : Status(text: "正在寻找接缝…")
    }
    if let notice, !(isLost && !isFull && notice.tone == .normal) { return notice }
    if isFull { return Status(text: String(localized: "已经最长了，按 ↩ 拷贝")) }
    if isLost { return Status(text: String(localized: "对不上了：往回滚一点，再慢慢滚"), tone: .lost) }
    // 滚轮往回看长图（哪一段看右边的指示条）：不播报，滚的时候别一直念
    if isBrowsing { return Status(text: String(localized: "双击预览回到最新"), announces: false) }
    return Status(
      text: isAutoScrolling
        ? String(localized: "自动滚动中，按空格或移出选区停止") : String(localized: "在选区里滚动，或按空格自动滚动"),
      announces: false)
  }

  private func updateStatus() {
    let status =
      outputFailed
      ? Status(text: "长图生成失败，可重试出图", tone: .warning)
      : pixelPreviewFailed
        ? Status(text: "部分实际像素预览未显示，采集仍暂停", tone: .warning)
        : Self.status(
          notice: notice, isFull: isFull, isLost: isLost, isAutoScrolling: isAutoScrolling,
          isBrowsing: panel.hudView.browseFrom != nil, isArmed: escapeArm.isArmed(at: .now),
          sampling: sampling)
    panel.hudView.sampling = sampling
    panel.hudView.trim = trim
    let message =
      outputRows != stitcher.rows && status.tone == .normal ? "已裁剪 · " + status.text : status.text
    panel.hudView.show(
      message, tone: status.tone, width: stitcher.width, height: outputRows.count)
    borderView.update(
      lost: isLost && !isFull, marching: isAutoScrolling, paused: sampling == .paused)
    if panel.isVisible, status.announces, message != announced {
      NSAccessibility.post(
        element: panel, notification: .announcementRequested,
        userInfo: [
          .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
    announced = status.announces ? message : nil
  }

  /// 暂停冻结画布和参照。继续只启用手动采集来寻找接缝。
  private func toggleSampling() {
    switch sampling {
    case .capturing, .reconnecting:
      sampling = .paused
      samplingGeneration &+= 1
      isLost = false
      consecutiveMisses = 0
      notice = nil
      inFlight?.cancel()
      nap?.cancel()
      stopAutoScroll()
      refreshPreview(force: true)
      LocalLog.capture.notice(
        "长截图暂停采集 session=\(self.sessionID.uuidString, privacy: .public) height=\(self.capturedHeight) generation=\(self.samplingGeneration)"
      )
    case .paused:
      closePixelPreview()
      inspectedEdge = nil
      sampling = .reconnecting
      wakePausedLoop()
      LocalLog.capture.notice("长截图开始寻找接缝 session=\(self.sessionID.uuidString, privacy: .public)")
    case .stopped: return
    }
    registerKeyboardShortcuts()
    updateStatus()
  }

  /// 实际像素窗口只在暂停时打开，从当前拼接画布按需获取切片。
  private func togglePixelPreview() {
    guard sampling == .paused else { return }
    if pixelPreview != nil { return closePixelPreview() }
    let display = panel.screen ?? screen
    let preview = ScrollPixelPreviewPanel(
      beside: panel.frame, in: display.visibleFrame, width: stitcher.width, rows: stitcher.rows,
      scale: display.backingScaleFactor,
      image: { [weak self] rows, columns in
        guard let self, self.sampling == .paused else { return nil }
        return self.stitcher.pixelSlice(rows: rows, columns: columns)
      }, onRenderFailure: { [weak self] in self?.pixelPreviewRenderFailed() })
    preview.onDismiss = { [weak self] in self?.closePixelPreview() }
    pixelPreview = preview
    if inspectedEdge == nil {
      preview.follow(from: panel.hudView.browseFrom, growingUp: stitcher.isGrowingUp)
    }
    preview.showTrim(outputRows, focusing: inspectedEdge)
    panel.hudView.showsPixelPreview = true
    if panel.isVisible { preview.orderFrontRegardless() }
    LocalLog.capture.debug("长截图打开实际像素 session=\(self.sessionID.uuidString, privacy: .public)")
  }

  /// 关闭只释放预览，继续采集和出图各自沿用原入口。
  private func closePixelPreview() {
    guard let preview = pixelPreview else { return }
    pixelPreview = nil
    preview.orderOut(nil)
    panel.hudView.showsPixelPreview = false
    if pixelPreviewFailed {
      pixelPreviewFailed = false
      updateStatus()
    }
    LocalLog.capture.debug("长截图关闭实际像素 session=\(self.sessionID.uuidString, privacy: .public)")
  }

  /// 切片创建失败时在 HUD 提示并保留画布，出图和继续仍可使用。
  private func pixelPreviewRenderFailed() {
    guard pixelPreview != nil, !pixelPreviewFailed else { return }
    pixelPreviewFailed = true
    LocalLog.capture.error(
      "长截图实际像素切片创建失败 session=\(self.sessionID.uuidString, privacy: .public) stage=slice")
    updateStatus()
  }

  /// 继续或结束都释放同一个暂停等待，避免会话在后台滞留。
  private func wakePausedLoop() {
    let waiter = pauseWaiter
    pauseWaiter = nil
    waiter?.resume()
  }

  // MARK: Esc

  /// Esc 放弃要按两下（第四轮体检 U3）：长图已经比第一帧长时第一下只上膛（状态行危险色「再按一次 Esc 放弃这张长图」
  /// 并播报），约 2 秒内再按才放弃；期间接上了新的一段、点了别的、按了别的键都解除。只有一帧时照旧一下放弃。
  /// 点 ✕ 照旧一下放弃（点按钮是存心的）
  private var escapeArm = RecordingHUD.Discard()

  private func escape() {
    guard Self.escapeArms(height: stitcher.outputHeight, frameHeight: stitcher.height),
      !escapeArm.press(at: .now)
    else { return finish(nil) }
    updateStatus()
    // 过了时候状态行回到原来那句（抓帧循环每帧也会刷新；截屏出错停了的时候靠这一下）
    Task { [weak self] in
      try? await Task.sleep(for: RecordingHUD.Discard.window)
      self?.updateStatus()
    }
  }

  private func disarm() {
    guard escapeArm.isArmed(at: .now) else { return }
    escapeArm = .init()
    updateStatus()
  }

  /// 第一下 Esc 要不要上膛（纯函数，配单测）：长图比第一帧长了（拼上过东西）才要，只有一帧时一下就放弃
  static func escapeArms(height: Int, frameHeight: Int) -> Bool { height > frameHeight }

  // MARK: 自动滚动

  /// 选区里真正在动的那一块有多高（点）：自动滚动的领先上限按它算，不按选区高（2026-11-13 用户：页面里某个小的
  /// 滚动区域长截图一直「对不上」——选区比这块大时，两帧之间能接上的位移只和这块有关）。还没量出来时是整个选区
  private var band: CGFloat {
    let rows = stitcher.movingRows
    return rows.isEmpty ? region.height : min(region.height, CGFloat(rows.count) / scale)
  }

  private func toggleAutoScroll() {
    if isAutoScrolling { return stopAutoScroll() }
    guard sampling == .capturing else { return }
    guard Permissions.isAccessibilityTrusted else {
      Permissions.requestAccessibility()
      notice = Status(
        text: String(localized: Permissions.lacking("自动滚动需要「辅助功能」授权，授权后点 ▶ 开始")),
        tone: .warning)
      return updateStatus()
    }
    direction = stitcher.isGrowingUp ? -1 : 1
    hasScrolled = true
    stalls = 0
    lostStreak = 0
    carry = 0
    postedAtReference = posted  // 停着时没发过滚轮：参照帧开截时就是现在这个数
    velocity = Self.velocity(speed: speed, height: region.height, scale: scale, gain: gain)
    notice = nil
    isAutoScrolling = true
    stitcher.tracksColumns = true  // 要它的左右边界才能把滚轮对准在动那一块
    panel.hudView.isAutoScrolling = true
    panel.hudView.onFrame = { [unowned self] in tick($0) }
    aimAtBand()
    updateStatus()
  }

  /// 面板上换了速度：下一帧就按新的速度发，记下来下次照用
  private func setSpeed(_ speed: Prefs.ScrollSpeed) {
    self.speed = speed
    velocity = Self.velocity(speed: speed, height: region.height, scale: scale, gain: gain)
    UserDefaults.standard.set(speed.rawValue, forKey: Prefs.scrollCaptureSpeed)
  }

  private func stopAutoScroll() {
    guard isAutoScrolling else { return }
    isAutoScrolling = false
    stitcher.tracksColumns = false
    panel.hudView.onFrame = nil
    panel.hudView.isAutoScrolling = false
    updateStatus()
  }

  /// 选区里在动的那一块在屏幕上的位置（点，全局坐标）
  private var bandRect: CGRect {
    Self.bandRect(
      region: region, scale: scale, rows: stitcher.movingRows, columns: stitcher.movingColumns)
  }

  /// 同上（纯函数配单测）：rows / columns 是帧里的像素行、像素列，换算成屏幕上的点。还不知道是哪些行时是整个选区；
  /// 知道列时只取那几列（选区比这块宽时，滚轮落在两边照样滚到外层页面）
  static func bandRect(region: CGRect, scale: CGFloat, rows: Range<Int>, columns: Range<Int>)
    -> CGRect
  {
    guard !rows.isEmpty else { return region }
    let top = region.maxY - CGFloat(rows.lowerBound) / scale
    let bottom = region.maxY - CGFloat(rows.upperBound) / scale
    var rect = CGRect(
      x: region.minX, y: bottom, width: region.width, height: max(top - bottom, 1))
    if !columns.isEmpty {
      let left = region.minX + CGFloat(columns.lowerBound) / scale
      let right = min(region.minX + CGFloat(columns.upperBound) / scale, region.maxX)
      if right > left {
        rect = CGRect(x: left, y: rect.minY, width: right - left, height: rect.height)
      }
    }
    return rect
  }

  /// 把光标放到在动那一块的中间：滚轮事件交给光标下的窗口，光标停在选区里别的地方（外层页面）就滚错了对象，
  /// 画面不动、怎么滚都「对不上」（2026-11-13）。光标已经在那一块上就不动；停在自家面板上（刚点了 ▶）也挪进去
  private func aimAtBand() {
    guard isAutoScrolling else { return }
    let mouse = NSEvent.mouseLocation
    let rect = bandRect
    guard !rect.contains(mouse) || NSMouseInRect(mouse, panel.frame, false) else { return }
    warpCursor(to: CGPoint(x: rect.midX, y: rect.midY))
  }

  /// 把光标挪到屏幕上的某一点（点，全局坐标、原点左下）：C 接口用的是原点在左上的那块主屏坐标
  private func warpCursor(to point: CGPoint) {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    CGWarpMouseCursorPosition(CGPoint(x: point.x, y: primaryHeight - point.y))
  }

  /// 屏幕每刷新一帧（自动滚动时）：按速度发这一帧的那一小段。光标在面板附近（去点 ⏸、看预览）先不发（滚轮会落到
  /// 面板上），移出选区 = 想停下（也免得滚到别的窗口）
  private func tick(_ seconds: CFTimeInterval) {
    guard isAutoScrolling, !panel.hudView.isScrubbing else { return }
    let mouse = NSEvent.mouseLocation
    if NSMouseInRect(mouse, panel.frame.insetBy(dx: -16, dy: -16), false) { return }
    guard NSMouseInRect(mouse, region, false) else { return stopAutoScroll() }
    let next = Self.tickPoints(
      velocity: velocity, seconds: seconds, carry: carry,
      room: Self.room(
        lead: posted - postedAtReference, band: band, scale: scale, gain: gain))
    carry = next.carry
    if next.points != 0 { postScroll(next.points) }
  }

  /// 每截一帧：按实测位移校准倍率和速度；对不上就退回自上次接上以来发的一半、先放慢一半（接上了再按速度算回来），
  /// 连着 4 帧对不上停下；发了滚轮画面却连着 3 帧不动 = 到头了。sent / sentThisFrame：自上次接上、自上一帧以来发了多少点
  private func autoScroll(
    after outcome: ScrollStitcher.Outcome, sent: CGFloat, sentThisFrame: CGFloat
  ) {
    guard !panel.hudView.isScrubbing else { return }
    let mouse = NSEvent.mouseLocation
    if NSMouseInRect(mouse, panel.frame.insetBy(dx: -16, dy: -16), false) { return }
    guard NSMouseInRect(mouse, region, false) else { return stopAutoScroll() }
    switch outcome {
    case .moved:
      stalls = 0
      lostStreak = 0
      let shift = CGFloat(stitcher.lastShift) * direction  // 沿 direction 为正（像素）
      if abs(sent) >= 4, (shift > 0) != (sent > 0) { wheelSign = -wheelSign }
      gain = Self.calibrated(gain, shift: shift, sent: sent, scale: scale)
      velocity = Self.velocity(speed: speed, height: region.height, scale: scale, gain: gain)
    case .lost:
      lostStreak += 1
      if lostStreak >= Self.lossThreshold {
        notice = Status(text: String(localized: "对不上，已停止自动滚动"), tone: .lost)
        return stopAutoScroll()
      }
      // 也许是滚轮根本没落在在动的那一块上（光标停在选区里的外层页面上）：先把它挪进去
      aimAtBand()
      let lead = posted - postedAtReference
      // 退回自上次接上以来发的一半；领先得比在动那块还多时退到这块的一半以内（只退一半还是接不上）
      let allowed = Self.room(lead: 0, band: band, scale: scale, gain: gain)
      let back = max(lead / 2, lead - allowed / 2).rounded()
      if back > 0 { postScroll(-back) }
      velocity /= 2
    case .full:
      stopAutoScroll()
    case .unchanged:
      // 领先到头时这一帧可能一点没发（room 是 0），但上次接上以来发过、画面没动，照样算
      guard sentThisFrame >= 1 || sent >= 1 else { return }
      stalls += 1
      if stalls >= 3 {
        notice = Status(
          text: direction > 0 ? String(localized: "已经滚到底了") : String(localized: "已经滚到顶了"))
        stopAutoScroll()
      }
    }
  }

  /// 每秒发多少点（纯函数配单测）：每秒要滚出 speed 个选区高（像素），除以实测的倍率；最少 10 点，最多每秒三个选区高
  static func velocity(
    speed: Prefs.ScrollSpeed, height: CGFloat, scale: CGFloat, gain: CGFloat
  ) -> CGFloat {
    min(max(speed.heightsPerSecond * height * scale / max(gain, 0.01), 10), height * 3)
  }

  /// 按这一段实测校准倍率（纯函数配单测）：发了 sent 点、画面滚了 shift 像素。发得太少、画面往回走不算；
  /// 新旧各取一半（滚轮发出去到画面画出来有延迟，单看一段会偏），夹在屏幕倍率的 1/4 到 8 倍之间
  static func calibrated(_ gain: CGFloat, shift: CGFloat, sent: CGFloat, scale: CGFloat)
    -> CGFloat
  {
    guard sent >= 4, shift > 0 else { return gain }
    return min(max((gain + shift / sent) / 2, scale / 4), scale * 8)
  }

  /// 这一帧发几点（纯函数配单测）：速度 × 这一帧的时长再加上次的零头，发整数点，零头留到下一帧；
  /// 一帧最多按 50 ms 算（卡了一下不猛冲一大段）；最多发 room 点（领先到头了：发不完的扔掉，零头清零）
  static func tickPoints(
    velocity: CGFloat, seconds: CFTimeInterval, carry: CGFloat, room: CGFloat = .infinity
  ) -> (points: CGFloat, carry: CGFloat) {
    let amount = velocity * CGFloat(min(max(seconds, 0), 0.05)) + carry
    let whole = amount.rounded(.towardZero)
    let allowed = max(room, 0).rounded(.towardZero)
    if whole > allowed { return (allowed, 0) }
    return (whole, amount - whole)
  }

  /// 自上次接上的那一帧开截以来，滚出去的最多占「在动的那一块」高的这么多：两帧之间要有重叠才拼得上（离线实测
  /// 整屏都在滚时能接上八成高的位移，留出吸顶栏、页脚和 App 画得慢的余量；只看一小块在滚时七成还接得上、八成就不行，
  /// 见 `ScrollStitcherTests`）
  static let maxLead: CGFloat = 0.5

  /// 还能再发几点（纯函数配单测）：lead 是自上次接上的那一帧开截以来发了多少点（往回退过可以是负数）。
  /// 匀速滚动不等抓帧，两帧之间滚了多远 = 速度 × 抓帧、算帧、拼接的时间，后者跟着选区面积涨（2026-11-06 用户：选区框大了
  /// 反复「对不上」；实测整屏一帧 Debug 构建要 2 秒多、Release 约 0.3 秒，小选区 0.2 秒），不封顶时选区越大越容易
  /// 两帧之间滚过一整屏，退回、接上、再全速又滚过头，反反复复。到顶就停发，下一帧接上了再接着滚。
  /// band 是画面里真正在动的那一块的高（点），不是选区高：选区里只嵌着一个小滚动区在滚时，能接上的位移只和它有关
  /// （2026-11-13 用户：页面里的小滚动区域一直「对不上」）
  static func room(lead: CGFloat, band: CGFloat, scale: CGFloat, gain: CGFloat) -> CGFloat {
    max(maxLead * band * scale / max(gain, 0.01) - lead, 0)
  }

  /// 按方向滚 points 点（负数往回滚）。像素级滚动事件，发到 HID 层：和真滚轮一样交给光标下的窗口
  private func postScroll(_ points: CGFloat) {
    posted += points
    // wheel1 为负是内容往上走（往下滚）
    let delta = Int32((-points * direction * wheelSign).rounded())
    guard
      let event = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0,
        wheel3: 0)
    else { return }
    // 标成连续的（同触控板）：App 按像素直接滚，不给每一小段各放一次平滑动画（那样会拖着、忽快忽慢）
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    event.post(tap: .cghidEventTap)
  }

  // MARK: 结束

  private func finish(_ action: Action?) {
    guard let continuation else { return }
    let result: Result?
    if let action {
      let rows = outputRows
      guard let image = stitcher.pixelSlice(rows: rows, columns: 0..<stitcher.width) else {
        LocalLog.capture.error(
          "长截图输出失败 session=\(self.sessionID.uuidString, privacy: .public) stage=image first=\(rows.lowerBound) end=\(rows.upperBound)"
        )
        outputFailed = true
        updateStatus()
        return
      }
      if rows != stitcher.rows {
        LocalLog.capture.notice(
          "长截图裁剪输出 session=\(self.sessionID.uuidString, privacy: .public) first=\(rows.lowerBound) end=\(rows.upperBound) height=\(image.height)"
        )
      }
      var output = Result(image: image, scale: scale, action: action)
      output.clipboard = prepareClipboard?(output)
      result = output
    } else {
      result = nil
    }
    self.continuation = nil
    hotKeys?.unregisterSessionKeys()  // 另存为的存储面板要 ↩ / Esc
    closePixelPreview()
    loop?.cancel()
    inFlight?.cancel()
    nap?.cancel()
    wakePausedLoop()
    browseTask?.cancel()
    browseTask = nil
    wheelMonitor.map(NSEvent.removeMonitor)
    wheelMonitor = nil
    isAutoScrolling = false
    panel.hudView.onFrame = nil
    border.orderOut(nil)
    panel.orderOut(nil)
    Log.screenshot.info(
      "结束：帧 \(self.stitcher.width)×\(self.stitcher.height)，接上 \(self.counts.moved)、没动 \(self.counts.unchanged)、对不上 \(self.counts.lost)、重取第一帧 \(self.counts.restarts)，长图 \(self.stitcher.outputHeight) 像素"
    )
    continuation.resume(returning: result)
  }

  /// 选区外一圈 2 点的边框（窗口外扩 ScrollBorderView.margin 给外发光）：不接鼠标（滚轮直接落到下面的窗口）。
  /// 录屏的边框也用它（ScreenRecorder，另加 .canJoinAllSpaces）：状态栏层级、普通 NSPanel，截图冻结帧和录制都自动排除
  static func makeBorder(around region: CGRect, view: ScrollBorderView) -> NSPanel {
    let margin = ScrollBorderView.margin
    let panel = NSPanel(
      contentRect: region.insetBy(dx: -margin, dy: -margin),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    // 状态栏层级：低于它的无边框窗口会被 AppKit 挪到菜单栏下面，选区贴着屏幕顶时边框就画进内容里了
    panel.level = .statusBar
    panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.isReleasedWhenClosed = false
    panel.animationBehavior = .none
    panel.contentView = view
    return panel
  }
}

/// 选区边框：2 pt 品牌粉线画在选区外 1 pt（不压内容），外发光 1.2 s 呼吸；自动滚动时换成虚线 [8, 6] 0.5 s 走一轮
/// （呼吸停在中间值：同一表面同时只有一个循环动画）；对不上时变橙。录屏用静止的一份（animates: false，发光停在中间值，
/// 同减弱动态效果）：录制表面的 ambient 留给第 2 批 HUD 的红点。录屏暂停（issue #48）：灰色、静止的虚线、不发光
final class ScrollBorderView: NSView {
  /// 窗口比选区每边大这么多：线 2 pt + 发光
  static let margin: CGFloat = 14
  private let line = CAShapeLayer()
  private let animates: Bool
  private var lost = false
  private var marching = false
  private(set) var isPaused = false

  init(animates: Bool = true) {
    self.animates = animates
    super.init(frame: .zero)
    wantsLayer = true
    line.fillColor = nil
    line.lineWidth = 2
    line.shadowOffset = .zero
    line.shadowRadius = 6
    layer?.addSublayer(line)
    applyColor()
    applyAmbient()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    line.frame = bounds
    line.contentsScale = window?.backingScaleFactor ?? 2
    let inset = Self.margin - 1
    let path = CGPath(rect: bounds.insetBy(dx: inset, dy: inset), transform: nil)
    line.path = path
    // 发光按实线描边的轮廓给 shadowPath（Whisker §3）：不然呼吸的每一帧都要按图层内容离屏算一遍整框的阴影。
    // 蚂蚁线时发光也是整圈实线（静止在中间值）
    line.shadowPath = path.copy(
      strokingWithWidth: line.lineWidth, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
    CATransaction.commit()
  }

  /// 录屏暂停 / 继续（issue #48，拍板 Q4）：暂停时一眼看出「现在没在录」，又不挡用户干别的
  func setPaused(_ paused: Bool) {
    guard paused != isPaused else { return }
    isPaused = paused
    applyColor()
    applyAmbient()
  }

  func update(lost: Bool, marching: Bool, paused: Bool = false) {
    if lost != self.lost {
      self.lost = lost
      applyColor()
    }
    guard marching != self.marching || paused != isPaused else { return }
    self.marching = marching
    isPaused = paused
    applyAmbient()
  }

  /// 唯一的循环动画：自动滚动时蚂蚁线（发光停在呼吸的中间值），平时发光呼吸；减弱动态效果时都静止
  private func applyAmbient() {
    line.removeAnimation(forKey: "breathe")
    line.removeAnimation(forKey: "march")
    let reduced = Style.reduceMotion || !animates || isPaused
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    line.lineDashPattern = marching ? [8, 6] : isPaused ? [6, 4] : nil
    line.shadowOpacity = isPaused ? 0 : reduced || marching ? 0.4 : 0.25
    CATransaction.commit()
    guard !reduced, !isPaused else { return }
    if marching {
      let march = CABasicAnimation(keyPath: "lineDashPhase")
      march.fromValue = 0
      march.toValue = -14
      march.duration = Style.Beat.march
      march.repeatCount = .infinity
      line.add(march, forKey: "march")
    } else {
      let breathe = CABasicAnimation(keyPath: "shadowOpacity")
      breathe.fromValue = 0.25
      breathe.toValue = 0.6
      breathe.duration = Style.Beat.slowBreathe
      breathe.autoreverses = true
      breathe.repeatCount = .infinity
      breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      line.add(breathe, forKey: "breathe")
    }
  }

  private func applyColor() {
    let color = (isPaused ? NSColor.systemGray : lost ? .systemOrange : Style.Shot.accent).cgColor
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.2)
    line.strokeColor = color
    line.shadowColor = color
    CATransaction.commit()
  }
}

/// 长截图的面板窗口。无边框窗口默认当不了 key（收不到 Esc、↩、空格），所以要子类化
final class ScrollCapturePanel: NSPanel {
  let hudView: ScrollCaptureHUD

  /// 贴在选区右边、和选区一样高（放不下放左边；两边都放不下就以固定高度放进选区右上角，别盖住一整列内容），
  /// 和选区顶边对齐
  init(region: CGRect, screen: NSScreen) {
    hudView = ScrollCaptureHUD()
    let visible = screen.visibleFrame
    let gap: CGFloat = 10
    let width = ScrollCaptureHUD.width
    var x = region.maxX + gap
    if x + width > visible.maxX - gap { x = region.minX - gap - width }
    let inside = x < visible.minX + gap
    if inside { x = min(region.maxX, visible.maxX) - gap - width }
    let size = CGSize(
      width: width,
      height: min(inside ? 320 : max(region.height, 260), visible.height - 2 * gap))
    let y = max(
      min(region.maxY - (inside ? gap : 0), visible.maxY - gap) - size.height, visible.minY + gap)
    // styleMask 必须在 init 里一次写全：.nonactivatingPanel 初始化后再加不生效
    super.init(
      contentRect: CGRect(origin: CGPoint(x: x, y: y), size: size),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    level = .floating
    collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    animationBehavior = .none
    isMovableByWindowBackground = true
    // 本 App 从不激活：不设的话按钮的提示（快捷键）永远不出来
    allowsToolTipsWhenApplicationIsInactive = true
    contentView = hudView
    initialFirstResponder = hudView
  }

  /// 不当 key（issue #57）：被截的 App 失焦会变样；按键走 HotKeyCenter.registerSessionKeys
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// 面板内容：预览（最近拼上的那头）、高度、状态（固定两行高：换提示时上面的读数和预览不跳）、自动滚动的速度（慢 / 标准 / 快）、
/// 按钮（自动滚动 ｜ 另存为…、
/// 存储 ｜ 取消、拷贝：同截图工具栏、录制条，取消紧挨主圆钮；32 × 32）。面板不当 key，按键由长截图期间临时挂的快捷键交进来（press）。
/// 永远深色的 HUD 皮肤（和截图工具栏一致）：普通 NSView 包一层材质。15 是 `.hudWindow` 的毛玻璃，圆角裁切、描边、
/// 内圈 rim 都在毛玻璃自己的图层上（和它以前自己就是 NSVisualEffectView 时一样，外层只是透明的壳）；
/// macOS 26 起是液态玻璃（mac-whisker §2「26 分支」）
final class ScrollCaptureHUD: NSView {
  enum Item: Equatable {
    case toggleAuto, toggleSampling, togglePixelPreview, restoreFullImage, cancel
    case trim(ScrollTrim.Edge, Int)
    case browsePreview(Int), nudgeTrim(Int)
    /// 换了自动滚动的速度（按钮行上面那一行）
    case speed(Prefs.ScrollSpeed)
    /// 按了 Esc（✕ 是 cancel）：长图拼上过东西时第一下只上膛（第四轮体检 U3）
    case escape
    /// 存储右边的 ▾：弹「存储到「桌面」/ 另存为…」（同截图工具栏）
    case saveMenu
    case output(ScrollCapture.Action)
  }

  /// 状态文字的样子（体检 B42）：平常（含正常结束）次要文字色；缺授权、截屏失败橙色；对不上橙色，刚变成对不上时抖一下；
  /// Esc 上膛等着再按一次是危险色（U3）
  enum Tone { case normal, warning, lost, danger }

  static let width: CGFloat = 216
  /// 预览上下渐隐的高度
  private static let fade: CGFloat = 18

  var onAction: (Item) -> Void = { _ in }
  /// 预览位置变化后由会话重取该段并更新状态行。
  var onBrowse: () -> Void = {}
  /// 预览正看着长图哪一段（起始行，ScrollStitcher 的绝对行号；nil = 跟着最近接的那头）。
  /// 会话只读它，截图自检直接设它摆出浏览态
  var browseFrom: Int?
  var isScrubbing: Bool { scrubber.isDragging }
  var isAutoScrolling = false {
    didSet {
      let symbol = isAutoScrolling ? "pause.fill" : "play.fill"
      autoButton.image = Self.symbol(symbol)
      // 15：栏按钮的字号（barButton）；播放三角往右挪、暂停不挪（产品体检 V1）
      autoButton.imageShift = Style.opticalOffset(symbol, size: 15)
      autoButton.contentTintColor = isAutoScrolling ? Style.Shot.accent : Style.HUD.text
    }
  }
  /// 采集按钮给出下一步动作，恢复接缝前留出手动滚动时间。
  var sampling: ScrollCapture.Sampling = .capturing {
    didSet {
      guard sampling != oldValue else { return }
      let paused = sampling == .paused
      let title = paused ? "继续采集（P）" : "暂停采集（P）"
      samplingButton.image = Self.symbol(paused ? "play.circle.fill" : "pause.circle")
      samplingButton.contentTintColor = paused ? Style.Shot.accent : Style.HUD.text
      samplingButton.toolTip = title
      samplingButton.setAccessibilityLabel(title)
      samplingButton.isEnabled = sampling != .stopped
      autoButton.isEnabled = sampling == .capturing
      pixelButton.isHidden = !paused
      restoreButton.isHidden = !paused
      updateTrimOverlay()
      speedWidth?.constant = Self.width - 20 - (paused ? 80 : 40)
    }
  }
  /// 显示实际像素时高亮入口，并提供关闭动作的提示。
  var showsPixelPreview = false {
    didSet {
      let title = showsPixelPreview ? "关闭实际像素（I）" : "查看实际像素（I）"
      pixelButton.toolTip = title
      pixelButton.setAccessibilityLabel(title)
      pixelButton.contentTintColor = showsPixelPreview ? Style.Shot.accent : Style.HUD.text
    }
  }
  /// 自动滚动时屏幕每刷新一帧调一次（参数是离上一帧的秒数，匀速发滚轮用）；设成 nil 停掉显示器回调
  var onFrame: ((CFTimeInterval) -> Void)? {
    didSet {
      frameLink?.invalidate()
      frameLink = nil
      lastFrameTime = nil
      guard onFrame != nil else { return }
      let link = displayLink(target: self, selector: #selector(stepFrame(_:)))
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 60)
      link.add(to: .main, forMode: .common)
      frameLink = link
    }
  }
  private var frameLink: CADisplayLink?
  private var lastFrameTime: CFTimeInterval?
  /// 自动滚动的速度（按钮行上面那一行；会话开始时设成上次选的）
  var speed = Prefs.ScrollSpeed.normal {
    didSet {
      speedControl.selectedSegment = Prefs.ScrollSpeed.allCases.firstIndex(of: speed) ?? 1
    }
  }
  private let speedControl = HUDSegmentedControl(
    labels: Prefs.ScrollSpeed.allCases.map(\.title), trackingMode: .selectOne, target: nil,
    action: nil)
  private let preview = NSImageView()
  private let fadeMask = CAGradientLayer()
  /// 接缝处的品牌粉闪光（每拼上一段）
  private let seam = CAGradientLayer()
  /// HUD 内圈描边（外圈是毛玻璃图层的边；26 不画）
  private let rim = CALayer()
  private let status = NSTextField(wrappingLabelWithString: "")
  private let reading = HeightReading()
  private var autoButton = BarButton()
  private var samplingButton = BarButton()
  private var pixelButton = BarButton()
  private var speedWidth: NSLayoutConstraint?
  private var buttons: [(item: Item, button: BarButton)] = []
  /// 开着的存储菜单（点别处、按键时收起；别叫 menu，NSView 自己有一个同名的右键菜单属性）
  private var openMenu: HUDMenu?
  /// 上次预览时长图的高度（像素）：算这次往前推了多少
  private var previewedHeight = 0
  private var lastTone = Tone.normal
  private let scrubber = ScrollPreviewScrubber()
  private let trimOverlay = ScrollTrimOverlay(frame: .zero)
  private let restoreButton = NSButton(title: "恢复全图", target: nil, action: nil)
  var trim = ScrollTrim() {
    didSet { if oldValue != trim { updateTrimOverlay() } }
  }
  /// 上次画预览时：显示的是长图的哪一段、长图一共哪些行、预览里 1 点等于多少行、往哪头长
  private var shown = 0..<0
  private var total = 0..<0
  private var rowsPerPoint: CGFloat = 1
  private var growingUp = false

  init() {
    // 材质：15 是毛玻璃，26 是液态玻璃；内容放进 surface：15 就是材质本身（vibrancy 和原来一样），26 是玻璃的 contentView
    let material: NSView
    let surface: NSView
    if #available(macOS 26, *) {
      // 液态玻璃：圆角交给玻璃，不画描边（两个无障碍开关交给它）；HUD 永远深色
      // 面板当 key（收按键）：圆角外的黑边见 NSGlassEffectView.clipped（2026-11-06 用户看到的就是这里）
      // 玻璃里垫 HUD 底色：面板压在亮的窗口上时，「透明」的液态玻璃几乎全透（见 Style.HUD.glass）
      surface = NSView()
      surface.autoresizingMask = [.width, .height]  // 玻璃按 Auto Layout 撑满它；掩码和那组约束一致
      material = Style.HUD.glass(cornerRadius: Style.Radius.panel, content: surface)
    } else {
      let effect = NSVisualEffectView()
      effect.material = .hudWindow
      effect.blendingMode = .behindWindow
      effect.state = .active  // 本 App 从不激活，跟随窗口状态会一直是灰的
      effect.appearance = NSAppearance(named: .vibrantDark)
      effect.wantsLayer = true
      effect.layer?.cornerRadius = Style.Radius.panel
      effect.layer?.cornerCurve = .continuous
      effect.layer?.masksToBounds = true
      // HUD 描边：外 0.5 pt black 0.5（图层边）+ 内 0.5 pt white 0.14（往里 0.5，增强对比度时 1 pt white 0.35）
      effect.layer?.borderWidth = 0.5
      effect.layer?.borderColor = Style.HUD.outerStroke.cgColor
      surface = effect
      material = effect
    }
    super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: 260))
    wantsLayer = true
    material.frame = bounds
    material.autoresizingMask = [.width, .height]
    addSubview(material)
    rim.cornerRadius = Style.Radius.panel - 0.5
    rim.cornerCurve = .continuous
    rim.borderWidth = Style.HUD.strokeWidth
    rim.borderColor = Style.HUD.innerStroke.cgColor

    preview.imageScaling = .scaleProportionallyDown
    preview.imageAlignment = .alignTop
    preview.wantsLayer = true
    preview.layer?.cornerRadius = Style.Radius.control
    preview.layer?.cornerCurve = .continuous
    preview.layer?.masksToBounds = true
    preview.layer?.backgroundColor = Style.HUD.chipFill.cgColor
    fadeMask.colors = [
      NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor,
    ]
    preview.layer?.mask = fadeMask
    seam.colors = [Style.Shot.accent.cgColor, Style.Shot.accent.withAlphaComponent(0).cgColor]
    seam.opacity = 0
    preview.layer?.addSublayer(seam)
    preview.setContentCompressionResistancePriority(.init(1), for: .vertical)
    preview.setContentHuggingPriority(.init(1), for: .vertical)

    status.font = .systemFont(ofSize: 11)
    status.textColor = Style.HUD.secondaryText
    status.alignment = .center
    status.maximumNumberOfLines = 2
    status.isSelectable = false  // 可选中的话点一下就被字段编辑器抢走第一响应者，Esc / ↩ / 空格全失灵
    status.wantsLayer = true
    status.setContentCompressionResistancePriority(.required, for: .vertical)
    // 状态区固定两行高（最长的提示——缺授权、截屏失败——要两行），一行的竖直居中：开关自动滚动、出提示时上面的高度读数
    // 和预览不跟着上下跳（原来「自动滚动中…」折成两行，一开自动滚动读数就跳 14 pt）
    status.stringValue = "一\n二"  // 只拿来量两行高，不显示
    let content = Self.width - 20
    let twoLines =
      status.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: content, height: 1000)).height
      ?? 28
    status.stringValue = ""
    status.translatesAutoresizingMaskIntoConstraints = false
    let statusBox = NSView()
    statusBox.addSubview(status)
    let readingView = NSHostingView(rootView: HeightReadingView(reading: reading))
    readingView.sizingOptions = [.intrinsicContentSize]
    restoreButton.controlSize = .small
    restoreButton.bezelStyle = .rounded
    restoreButton.refusesFirstResponder = true
    restoreButton.target = self
    restoreButton.action = #selector(restoreFullImage)
    let readingRow = NSStackView(views: [readingView, restoreButton])
    readingRow.alignment = .centerY
    readingRow.spacing = 8
    restoreButton.isHidden = true
    restoreButton.isEnabled = false

    // 截图家族同一套叫法（体检 B41）：拷贝 / 存储到「桌面」（访达里的名字，不写 Desktop）/ 另存为…。
    // 顺序同截图工具栏、录制条：▶ 标注 ｜ 存储 ▾ ｜ ✕ ✓（取消紧挨主圆钮）。
    // 2026-10-26 加「标注」时另存为收进存储右边的 ▾（同截图工具栏）：六颗 32 pt 的钮在 196 的内容宽里排不下
    let items: [(Item, String, String)] = [
      (.toggleAuto, "play.fill", String(localized: "自动滚动（空格）")),
      (.output(.annotate), "pencil.tip.crop.circle", String(localized: "标注（A）")),
      (.output(.save), "square.and.arrow.down", ShotKey.tip(ScreenshotOutput.saveTitle, key: "⌘S")),
      (.saveMenu, "chevron.down", String(localized: "\(ScreenshotOutput.saveTitle) / 另存为…")),
      (.cancel, "xmark", String(localized: "取消（Esc）")),
      (.output(.copy), "checkmark", String(localized: "拷贝（↩）")),
    ]
    var row: [NSView] = []
    for (index, (item, symbol, tip)) in items.enumerated() {
      if index == 2 || index == 4 { row.append(barSeparator()) }
      // 拷贝是主按钮：和截图工具栏的拷贝钮一样，28 pt 品牌粉实心圆 + 白对勾；其余同各条 HUD 栏的 32 × 32
      let primary = index == items.count - 1
      let size: CGSize =
        switch item {
        case .output(.copy): CGSize(width: 28, height: 28)
        case .output(.save): CGSize(width: 30, height: 32)
        case .saveMenu: CGSize(width: 14, height: 32)
        default: CGSize(width: 32, height: 32)
        }
      // 播放三角、存储箭头按视觉重心摆（产品体检 V1 V3；15 是栏按钮的字号）；自动滚动那颗换成暂停时不挪、也是它
      let shift = primary ? .zero : Style.opticalOffset(symbol, size: 15)
      let button =
        primary
        ? barButton(
          Self.primaryImage(), tip: tip, action: #selector(clicked(_:)), size: size)
        : barButton(
          Self.symbol(symbol), tip: tip, action: #selector(clicked(_:)), size: size,
          shifted: shift != .zero)
      button.imageShift = shift
      button.tag = buttons.count
      button.contentTintColor = Style.HUD.text
      if case .saveMenu = item {
        button.contentTintColor = Style.HUD.secondaryText
        button.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
      }
      button.showsHover = !primary  // 粉圆是图，悬停底会在圆后面露出一块方角
      buttons.append((item, button))
      row.append(button)
    }
    autoButton = buttons[0].button
    let bar = NSStackView(views: row)
    bar.spacing = 2
    bar.setCustomSpacing(0, after: buttons[2].button)  // 存储和它的 ▾ 贴着（同截图工具栏）
    bar.setCustomSpacing(4, after: buttons[4].button)  // 主圆钮前隔 4（同工具栏、录制条）
    // 按钮行就是内容那么宽。不设的话它在 centerX 对齐的竖栈里宽度不定（内容宽到面板内宽之间都满足约束，
    // hasAmbiguousLayout）：有时被拉满，按钮靠左排、整行偏左（截图自检里每次运行出现在不同的图上）
    bar.setHuggingPriority(.required, for: .horizontal)
    for view in [readingView, bar] as [NSView] {
      view.setContentHuggingPriority(.required, for: .vertical)
    }

    // 采集开关和自动滚动速度使用同一行，保留底部操作行和面板宽度。
    speedControl.controlSize = .small
    speedControl.segmentDistribution = .fillEqually
    speedControl.refusesFirstResponder = true  // 同按钮：点了不抢第一响应者，Esc / ↩ / 空格照旧归 HUD
    speedControl.selectedSegment = 1
    speedControl.toolTip = String(localized: "自动滚动的速度")
    speedControl.setAccessibilityLabel(String(localized: "自动滚动速度"))
    speedControl.setContentHuggingPriority(.required, for: .vertical)
    // 26 起选中的那段是系统强调色：选了具体强调色时换成 HUD 用的那份（15 上选中段是中性的，不动；Accent.swift 文件头）
    if #available(macOS 26, *), Accent.shared.controlOverride != nil {
      speedControl.selectedSegmentBezelColor = Style.Shot.accent
    }
    samplingButton = barButton(
      Self.symbol("pause.circle"), tip: "暂停采集（P）", action: #selector(samplingClicked(_:)),
      size: CGSize(width: 32, height: 32))
    samplingButton.contentTintColor = Style.HUD.text
    pixelButton = barButton(
      Self.symbol("magnifyingglass"), tip: "查看实际像素（I）", action: #selector(pixelClicked(_:)))
    let speedRow = NSStackView(views: [speedControl, samplingButton, pixelButton])
    speedRow.alignment = .centerY
    speedRow.spacing = 8
    speedRow.detachesHiddenViews = true
    pixelButton.isHidden = true
    speedRow.setContentHuggingPriority(.required, for: .vertical)
    let speedWidth = speedControl.widthAnchor.constraint(equalToConstant: content - 40)
    self.speedWidth = speedWidth

    let stack = NSStackView(views: [
      previewContainer(width: content), readingRow, statusBox, speedRow, bar,
    ])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.distribution = .fill  // 预览（抗拉伸优先级最低）吃掉剩下的高度
    stack.spacing = 6
    stack.setCustomSpacing(2, after: readingRow)
    stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
    stack.translatesAutoresizingMaskIntoConstraints = false
    surface.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
      stack.topAnchor.constraint(equalTo: surface.topAnchor),
      stack.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
      statusBox.widthAnchor.constraint(equalToConstant: content),
      speedRow.widthAnchor.constraint(equalToConstant: content),
      speedWidth,
      statusBox.heightAnchor.constraint(equalToConstant: twoLines),
      status.leadingAnchor.constraint(equalTo: statusBox.leadingAnchor),
      status.trailingAnchor.constraint(equalTo: statusBox.trailingAnchor),
      status.centerYAnchor.constraint(equalTo: statusBox.centerYAnchor),
    ])
    // 盖在内容上面（只是一圈 0.5 pt，挨着边，碰不到内容）
    if #unavailable(macOS 26) { surface.layer?.addSublayer(rim) }
    speedControl.target = self
    speedControl.action = #selector(speedChanged(_:))
    scrubber.onStart = { [weak self] in
      guard let self, let openMenu else { return true }
      openMenu.dismiss()
      return false
    }
    trimOverlay.canStart = scrubber.onStart
    trimOverlay.onMove = { [weak self] edge, row in self?.onAction(.trim(edge, row)) }
    scrubber.onSeek = { [weak self] row in self?.seek(row) }
    scrubber.onLatest = { [weak self] in self?.setBrowseFrom(nil) }
  }

  /// 位置条在同一个预览格内独立于渐隐蒙版，继承预览可伸缩的布局优先级。
  private func previewContainer(width: CGFloat) -> NSView {
    let frame = NSView()
    frame.setContentCompressionResistancePriority(.init(1), for: .vertical)
    frame.setContentHuggingPriority(.init(1), for: .vertical)
    for child in [preview, trimOverlay, scrubber] as [NSView] {
      child.translatesAutoresizingMaskIntoConstraints = false
      frame.addSubview(child)
    }
    NSLayoutConstraint.activate([
      frame.widthAnchor.constraint(equalToConstant: width),
      preview.leadingAnchor.constraint(equalTo: frame.leadingAnchor),
      preview.trailingAnchor.constraint(equalTo: frame.trailingAnchor),
      preview.topAnchor.constraint(equalTo: frame.topAnchor),
      preview.bottomAnchor.constraint(equalTo: frame.bottomAnchor),
      trimOverlay.leadingAnchor.constraint(equalTo: preview.leadingAnchor),
      trimOverlay.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
      trimOverlay.topAnchor.constraint(equalTo: preview.topAnchor),
      trimOverlay.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
      scrubber.trailingAnchor.constraint(equalTo: frame.trailingAnchor),
      scrubber.widthAnchor.constraint(equalToConstant: 18),
      scrubber.topAnchor.constraint(equalTo: frame.topAnchor),
      scrubber.bottomAnchor.constraint(equalTo: frame.bottomAnchor),
    ])
    return frame
  }

  override func layout() {
    super.layout()
    layoutFade()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    rim.frame = bounds.insetBy(dx: 0.5, dy: 0.5)
    CATransaction.commit()
  }

  /// 渐隐蒙版跟着预览的大小走（布局时和每次更新预览时都设，免得蒙版是 0 大小把预览整个遮掉）
  private func layoutFade() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let bounds = preview.bounds
    fadeMask.frame = bounds
    let edge = NSNumber(value: Double(min(Self.fade / max(bounds.height, 1), 0.3)))
    fadeMask.locations = [0, edge, NSNumber(value: 1 - edge.doubleValue), 1]
    CATransaction.commit()
  }

  /// 位置指示条画在哪：预览框 box 右边 3 pt 处的一条（宽 3、上下各留 2），高度按看得见的那段占长图多少
  /// （最矮 20），从上往下走。nil = 不画（长图整张都在预览里）。纯函数，配单测
  static func scrubberFrame(in box: CGRect, shown: Range<Int>, total: Range<Int>) -> CGRect? {
    guard shown.count > 0, total.count > shown.count, box.height > 4 else { return nil }
    let track = max(box.height - 4, 0)
    let height = min(max(track * CGFloat(shown.count) / CGFloat(total.count), 20), track)
    // 长图从上往下、视图原点在左下：看的是最前面时条贴预览顶边
    let progress =
      CGFloat(shown.lowerBound - total.lowerBound) / CGFloat(total.count - shown.count)
    return CGRect(
      x: box.maxX - 6, y: box.maxY - 2 - height - (track - height) * progress, width: 3,
      height: height)
  }

  /// 在预览上滚动 = 往回看长图前面的内容。面板本来就不把滚轮传给下面的窗口（自动滚动时鼠标在面板附近会暂停发滚轮，
  /// 手动滚时鼠标不在选区里画面不动），所以这里收滚轮不和滚页面打架；滚回最近接的那头就回到跟随
  override func scrollWheel(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    guard shown.count > 0, total.count > shown.count,
      preview.convert(preview.bounds, to: self).contains(point)
    else { return super.scrollWheel(with: event) }
    // 真滚轮按行给，一格算 16 点
    let points =
      event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 16
    setBrowseFrom(
      Self.browse(
        from: browseFrom, by: points, shown: shown, total: total, rowsPerPoint: rowsPerPoint,
        growingUp: growingUp))
  }

  /// 鼠标、旁白和方向键都用同一个绝对行号入口。
  private func seek(_ row: Int) {
    setBrowseFrom(Self.browseStart(row, shown: shown, total: total, growingUp: growingUp))
  }

  /// 同一位置无需重绘，回到生长端则恢复自动跟随。
  private func setBrowseFrom(_ next: Int?) {
    guard next != browseFrom else { return }
    browseFrom = next
    onBrowse()
  }

  /// 滚轮浏览：滚了 points 点（正的是往回看长图前面的内容）后看哪一段，nil = 滚回最近接的那头、回到跟随。
  /// 纯函数，配单测
  static func browse(
    from: Int?, by points: CGFloat, shown: Range<Int>, total: Range<Int>, rowsPerPoint: CGFloat,
    growingUp: Bool
  ) -> Int? {
    let moved = CGFloat(from ?? shown.lowerBound) - points * rowsPerPoint
    return browseStart(Int(moved.rounded()), shown: shown, total: total, growingUp: growingUp)
  }

  /// 两种生长方向分别判断最近拼接端，全部可见时不进入浏览态。
  private static func browseStart(
    _ target: Int, shown: Range<Int>, total: Range<Int>, growingUp: Bool
  )
    -> Int?
  {
    let limit = total.upperBound - shown.count
    guard limit > total.lowerBound else { return nil }
    let row = min(max(target, total.lowerBound), limit)
    // 最新的内容接在哪头就以哪头为「跟随」
    return (growingUp ? row <= total.lowerBound : row >= limit) ? nil : row
  }

  /// 双击预览：回到最新那头（面板靠背景拖动，别的点击照旧交给它）
  override func mouseDown(with event: NSEvent) {
    if openMenu != nil { return openMenu?.dismiss() ?? () }  // 点菜单外面：只收菜单
    let point = convert(event.locationInWindow, from: nil)
    guard event.clickCount == 2, browseFrom != nil,
      preview.convert(preview.bounds, to: self).contains(point)
    else { return super.mouseDown(with: event) }
    setBrowseFrom(nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// tone：平常 / 要注意（缺授权、截屏失败，橙色）/ 对不上（橙色，刚变成对不上时抖一下 0.35 s）/ 等着再按一次 Esc（危险色）
  func show(_ text: String, tone: Tone = .normal, width: Int, height: Int) {
    status.stringValue = text
    status.textColor =
      switch tone {
      case .normal: Style.HUD.secondaryText
      case .danger: Style.HUD.danger
      case .warning, .lost: .systemOrange
      }
    if tone == .lost, lastTone != .lost, !Style.reduceMotion, let layer = status.layer {
      let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
      shake.values = [0, -6, 6, -4, 4, 0]
      shake.duration = Style.Beat.shake
      layer.add(shake, forKey: "shake")
    }
    lastTone = tone
    reading.width = width
    reading.height = height
  }

  func updatePreview(stitcher: ScrollStitcher, scale: CGFloat) {
    let box = preview.bounds.size
    guard box.width > 0, box.height > 0 else { return }
    let pixels = Int(box.width * scale)
    let tall = Int(box.height * scale)
    let range = stitcher.previewRange(width: pixels, maxHeight: tall, from: browseFrom)
    // 滚到最近接的那头（或长图整张都放得下）= 回到跟随
    let rows = stitcher.rows
    browseFrom =
      (stitcher.isGrowingUp
        ? range.lowerBound <= rows.lowerBound : range.upperBound >= rows.upperBound)
      ? nil : range.lowerBound
    guard let image = stitcher.preview(width: pixels, maxHeight: tall, from: browseFrom)
    else { return }
    shown = range
    total = rows
    rowsPerPoint = CGFloat(stitcher.width) / box.width
    growingUp = stitcher.isGrowingUp
    layoutFade()
    scrubber.update(shown: shown, total: total)
    preview.imageAlignment = growingUp ? .alignBottom : .alignTop
    preview.image = NSImage(
      cgImage: image,
      size: CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale))
    updateTrimOverlay()
    // 第一帧不算新拼上的一段：不滑、不闪
    let grown = previewedHeight == 0 ? 0 : stitcher.outputHeight - previewedHeight
    previewedHeight = stitcher.outputHeight
    // 浏览时看的是前面的内容，新接上的那段不在眼前：不滑、不闪
    guard grown > 0, browseFrom == nil, !Style.reduceMotion, let layer = preview.layer else {
      return
    }
    // 纸带：预览已经撑满时，新内容从长的那头推进来（旧内容先停在原位，再滑过去）
    let shift = CGFloat(grown) * box.width / CGFloat(max(stitcher.width, 1))
    if CGFloat(image.height) / scale >= box.height - 1 {
      let slide = CABasicAnimation(keyPath: "sublayerTransform.translation.y")
      slide.fromValue = growingUp ? min(shift, box.height) : -min(shift, box.height)
      slide.toValue = 0
      slide.duration = Style.Beat.stripSlide
      slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer.add(slide, forKey: "tape")
    }
    // 接缝闪一下：强调色 0.25 → 0，从长的那头往里渐隐 24 pt
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let height: CGFloat = 24
    seam.frame = CGRect(
      x: 0, y: growingUp ? box.height - height : 0, width: box.width, height: height)
    seam.startPoint = CGPoint(x: 0.5, y: growingUp ? 1 : 0)
    seam.endPoint = CGPoint(x: 0.5, y: growingUp ? 0 : 1)
    CATransaction.commit()
    let flash = CABasicAnimation(keyPath: "opacity")
    flash.fromValue = 0.25
    flash.toValue = 0
    flash.duration = Style.Beat.seamFlash
    seam.add(flash, forKey: "flash")
  }

  /// 让裁剪遮罩与实际缩略图使用同一个行区间和对齐方向。
  private func updateTrimOverlay() {
    let kept = trim.kept(in: total)
    restoreButton.isEnabled = kept != total
    trimOverlay.update(
      shown: shown, total: total, kept: kept, height: preview.image?.size.height ?? 0,
      alignBottom: growingUp, paused: sampling == .paused)
  }

  /// 恢复整张已拼图像，暂停和浏览位置保持。
  @objc private func restoreFullImage() {
    openMenu?.dismiss()
    onAction(.restoreFullImage)
  }

  @objc private func stepFrame(_ link: CADisplayLink) {
    let seconds = lastFrameTime.map { link.timestamp - $0 } ?? link.duration
    lastFrameTime = link.timestamp
    onFrame?(seconds)
  }

  @objc private func speedChanged(_ sender: NSSegmentedControl) {
    let all = Prefs.ScrollSpeed.allCases
    guard all.indices.contains(sender.selectedSegment) else { return }
    openMenu?.dismiss()
    speed = all[sender.selectedSegment]
    onAction(.speed(speed))
  }

  /// 点击采集按钮先收起存储菜单，再切换采集状态。
  @objc private func samplingClicked(_ sender: NSButton) {
    openMenu?.dismiss()
    onAction(.toggleSampling)
  }

  /// 实际像素按钮和 I 键共用同一会话命令。
  @objc private func pixelClicked(_ sender: NSButton) {
    openMenu?.dismiss()
    onAction(.togglePixelPreview)
  }

  @objc private func clicked(_ sender: NSButton) {
    let item = buttons[sender.tag].item
    if case .saveMenu = item { return toggleSaveMenu() }
    openMenu?.dismiss()
    onAction(item)
  }

  /// 存储右边的 ▾：HUD 菜单「存储到「桌面」⌘S / 另存为… ⇧⌘S」（同截图工具栏的那一份），再点一下收起
  private func toggleSaveMenu() {
    guard openMenu == nil else { return openMenu?.dismiss() ?? () }
    guard let body = button(for: .output(.save)), let caret = button(for: .saveMenu) else { return }
    let next = HUDMenu(
      [
        .init(title: ScreenshotOutput.saveTitle, key: "⌘S") { [weak self] in
          self?.onAction(.output(.save))
        },
        .init(title: String(localized: "另存为…"), key: "⇧⌘S") { [weak self] in
          self?.onAction(.output(.saveAs))
        },
      ], label: String(localized: "存储选项"))
    openMenu = next
    next.onDismiss = { [weak self, weak next] in
      if self?.openMenu === next { self?.openMenu = nil }
    }
    next.present(
      in: self,
      anchor: body.convert(body.bounds, to: self).union(caret.convert(caret.bounds, to: self)))
  }

  private func button(for item: Item) -> NSButton? {
    buttons.first {
      switch ($0.item, item) {
      case (.saveMenu, .saveMenu), (.toggleAuto, .toggleAuto), (.cancel, .cancel): true
      case (.output(let a), .output(let b)): a == b
      default: false
      }
    }?.button
  }

  /// 字母取当前布局下打出该字符的位置。暂停时才附加预览和裁剪键。
  static func sessionKeys(
    a: Int, c: Int, s: Int, p: Int = kVK_ANSI_P, i: Int = kVK_ANSI_I,
    v: Int = kVK_ANSI_V, paused: Bool = false
  ) -> [(hotKey: HotKey, characters: String, item: Item)] {
    let command = UInt32(cmdKey)
    var keys: [(Int, UInt32, String, Item)] = [
      (kVK_Escape, 0, "\u{1b}", .escape),
      (kVK_Return, 0, "\r", .output(.copy)),
      (kVK_ANSI_KeypadEnter, 0, "\u{3}", .output(.copy)),
      (kVK_Space, 0, " ", .toggleAuto),
      (a, 0, "a", .output(.annotate)),
      (p, 0, "p", .toggleSampling),
      (c, command, "c", .output(.copy)),
      (s, command, "s", .output(.save)),
      (s, command | UInt32(shiftKey), "s", .output(.saveAs)),
    ]
    if paused {
      keys += [
        (i, 0, "i", .togglePixelPreview),
        (v, 0, "v", .togglePixelPreview),
        (kVK_UpArrow, 0, "\u{f700}", .browsePreview(-1)),
        (kVK_DownArrow, 0, "\u{f701}", .browsePreview(1)),
        (kVK_LeftArrow, 0, "\u{f702}", .nudgeTrim(-1)),
        (kVK_RightArrow, 0, "\u{f703}", .nudgeTrim(1)),
      ]
    }
    var used: Set<HotKey> = []
    return keys.compactMap { code, modifiers, characters, item in
      let key = HotKey(keyCode: UInt32(code), modifiers: modifiers)
      return used.insert(key).inserted ? (key, characters, item) : nil
    }
  }

  func movePreview(by direction: Int) {
    guard sampling == .paused else { return }
    _ = scrubber.adjust(by: CGFloat(direction) * 0.1)
  }

  func nudgeTrim(by delta: Int) {
    guard sampling == .paused else { return }
    _ = trimOverlay.nudgeActive(by: delta)
  }

  /// 收起菜单。同一个开关的重复按键略过，暂停后可马上打开实际像素预览。
  func press(_ item: Item) {
    openMenu?.dismiss()
    if item == .toggleAuto && sampling != .capturing { return }
    if item == .togglePixelPreview && sampling != .paused { return }
    if item == .toggleAuto || item == .toggleSampling || item == .togglePixelPreview {
      let now = ContinuousClock.now
      if let lastToggle, lastToggle.item == item, now - lastToggle.time <= .milliseconds(300) {
        return
      }
      lastToggle = (item, now)
    }
    onAction(item)
  }

  private var lastToggle: (item: Item, time: ContinuousClock.Instant)?

  private static func symbol(_ name: String) -> NSImage {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)!
  }

  /// 粉圆 + 白对勾画成一张图：按钮的图层比 28 pt 的对齐矩形高，直接给图层上底色会变成竖胶囊（实测）。
  /// 画图闭包在绘制时才跑（不保证在主 actor 上）：用到的值先取出来
  private static func primaryImage() -> NSImage {
    let fill = Style.Shot.accent
    let check = symbol("checkmark").withSymbolConfiguration(
      .init(pointSize: 13, weight: .bold).applying(.init(paletteColors: [Style.Shot.onAccent])))!
    return NSImage(size: NSSize(width: 28, height: 28), flipped: false) { rect in
      fill.setFill()
      NSBezierPath(ovalIn: rect).fill()
      let size = check.size
      check.draw(
        in: NSRect(
          x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width,
          height: size.height))
      return true
    }
  }
}

/// 长图预览右侧的定位滑块，鼠标只操作已拼接内容，不拖动窗口。
final class ScrollPreviewScrubber: NSView {
  var onStart: () -> Bool = { true }
  var onSeek: (Int) -> Void = { _ in }
  var onLatest: () -> Void = {}
  private let track = CALayer()
  private let thumb = CALayer()
  private var total = 0..<0
  private var visibleRows = 0
  private var row = 0
  private var grabOffset: CGFloat?
  var isDragging: Bool { grabOffset != nil }

  /// 几何用图层绘制，命中宽度独立于细线，并对旁白提供可调整的百分比。
  init() {
    super.init(frame: .zero)
    wantsLayer = true
    track.cornerRadius = 1.5
    thumb.cornerRadius = 1.5
    layer?.addSublayer(track)
    layer?.addSublayer(thumb)
    isHidden = true
    toolTip = "拖动或点按定位，双击回到最新"
    setAccessibilityElement(true)
    setAccessibilityRole(.slider)
    setAccessibilityLabel("长截图预览位置")
    setAccessibilityMinValue(0)
    setAccessibilityMaxValue(100)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  /// 更新范围和已绘制的位置，整图放得下时滑块让位给预览本身。
  func update(shown: Range<Int>, total: Range<Int>) {
    self.total = total
    visibleRows = shown.count
    row = shown.lowerBound
    isHidden = visibleRows == 0 || total.count <= visibleRows
    if isHidden { grabOffset = nil }
    placeThumb()
  }

  override func layout() {
    super.layout()
    placeThumb()
  }

  /// 滑块高度沿用可见行比例，拖动中只更改位置和强调色。
  private func placeThumb() {
    let frame = ScrollCaptureHUD.scrubberFrame(
      in: bounds, shown: row..<(row + visibleRows), total: total)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    track.isHidden = frame == nil
    thumb.isHidden = frame == nil
    if let frame {
      track.frame = CGRect(
        x: frame.minX, y: bounds.minY + 2, width: frame.width, height: bounds.height - 4)
      track.backgroundColor = Style.HUD.solidFill.withAlphaComponent(0.8).cgColor
      thumb.frame = frame
      thumb.backgroundColor = (isDragging ? Style.Shot.accent : Style.HUD.secondaryText).cgColor
    }
    CATransaction.commit()
  }

  /// 轨道可直接跳转，抓住滑块时保留按下点相对滑块中心的距离。
  override func mouseDown(with event: NSEvent) {
    guard !isHidden, !thumb.isHidden, onStart() else { return }
    if event.clickCount == 2 { return onLatest() }
    let y = convert(event.locationInWindow, from: nil).y
    grabOffset = (thumb.frame.minY...thumb.frame.maxY).contains(y) ? thumb.frame.midY - y : 0
    seek(at: y)
    placeThumb()
  }

  /// 在窗口外仍用最后一个实际坐标，目标行夹在已捕获的首尾之间。
  override func mouseDragged(with event: NSEvent) {
    seek(at: convert(event.locationInWindow, from: nil).y)
  }

  /// 采用松手位置后结束拖动，后续预览不再占用自动滚动的暂停状态。
  override func mouseUp(with event: NSEvent) {
    guard isDragging else { return }
    seek(at: convert(event.locationInWindow, from: nil).y)
    grabOffset = nil
    placeThumb()
  }

  /// 从指针的位置反算预览首行，最小滑块高度与绘制共用。
  private func seek(at y: CGFloat) {
    guard let grabOffset else { return }
    let travel = track.bounds.height - thumb.bounds.height
    guard travel > 0 else { return }
    _ = seek(to: (track.frame.maxY - thumb.bounds.height / 2 - y - grabOffset) / travel)
  }

  /// 百分比从长图的顶端向下增加，与拼接生长方向无关。
  private var progress: CGFloat {
    CGFloat(row - total.lowerBound) / CGFloat(max(1, total.count - visibleRows))
  }

  /// 更新滑块和模型，两帧之间的连续按键也按最新位置累计。
  private func seek(to progress: CGFloat) -> Bool {
    guard !isHidden, progress.isFinite, total.count > visibleRows else { return false }
    let offset = Int((min(max(progress, 0), 1) * CGFloat(total.count - visibleRows)).rounded())
    let target = total.lowerBound + offset
    guard row != target else { return true }
    row = target
    placeThumb()
    onSeek(target)
    return true
  }

  /// 键盘和旁白按全长的十分之一移动，可从正常跟随状态开始浏览。
  @discardableResult func adjust(by delta: CGFloat) -> Bool {
    guard seek(to: progress + delta) else { return false }
    NSAccessibility.post(element: self, notification: .valueChanged)
    return true
  }

  override func accessibilityValue() -> Any? { Int((progress * 100).rounded()) }
  override func accessibilityPerformIncrement() -> Bool { adjust(by: 0.1) }
  override func accessibilityPerformDecrement() -> Bool { adjust(by: -0.1) }
}

/// 长图的高度读数（SwiftUI：数字滚动变化）
@Observable final class HeightReading {
  var width = 0
  var height = 0
}

private struct HeightReadingView: View {
  let reading: HeightReading
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(spacing: 0) {
      // 换字只淡入淡出、不用 numericText / interpolate：那两种每变一次都逐帧重画变形、带模糊的字，画出来的字形位图
      // 留在系统的字形缓存里不还，用得越多常驻内存越高（2026-12-09 泄漏探针，mac-whisker §8）
      Text(reading.height, format: .number.grouping(.never))
        .font(.system(size: 22, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .contentTransition(.opacity)
        .animation(Style.Motion.snap.animation(reduced: reduceMotion), value: reading.height)
      Text("像素高 · 宽 \(String(reading.width))")
        .font(.system(size: 10))
        .foregroundStyle(Color(nsColor: Style.HUD.tertiaryText))
    }
    .foregroundStyle(Color(nsColor: Style.HUD.text))
    .accessibilityElement(children: .combine)
  }
}

/// 长截图面板上的速度分段：面板不激活本 App、常常不是 key，第一下点击就要换档（同面板上的按钮）
private final class HUDSegmentedControl: NSSegmentedControl {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
