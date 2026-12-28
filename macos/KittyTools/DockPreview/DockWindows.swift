// 程序坞预览：列一个 App 的窗口、切过去、关掉（第九族，2026-10-22）。
// 列：辅助功能的窗口表（kAXWindows：当前桌面上的，加最小化的）+ 窗口服务器全表里这个 App 在别的桌面上的（辅助功能看不到它们，
// AltTab 的 README 讲过；要知道在哪个桌面，WindowServer.place）。只要普通窗口：标准窗口和对话框、宽高都不小于 100 点；
// 调色板、浮动工具条、关掉却还留着的（哪个桌面都不在）不要。排序按打开先后（窗口编号随创建递增），最小化的排最后（拍板 C3）。
// 窗口编号靠私有的 _AXUIElementGetWindow；接口不在时按「标题 + 位置大小」去窗口服务器的表里配，配不上唯一一扇的不列。
// 隐藏着（⌘H）却向辅助功能一扇都不报的 App（微信）：从全表里认出它留着的窗口（merge）；切过去时像点程序坞图标那样再打开（focus）。
// 切：最小化的先还原、隐藏的 App 先显示，再按编号拿到最前（WindowServer.bringToFront，不成就 activate），最后让它当主窗口、抬到前面。
// 关：按那扇窗口的关闭钮（别的桌面上的拿不到辅助功能对象，关不了，界面不给 ✕，拍板 C4）。
// 点图标收起（issue #75，DockClick）：此刻在屏上有几扇普通窗口、最前面那扇露没露着（窗口服务器的在屏列表）、当前窗口全不全屏、隐藏整个 App、
// 最小化当前桌面上看得见的那几扇和还原它们、收完把前台交给下一扇。
// 程序坞右边最小化的那一格是哪扇窗口：按格子的标题在全表里找（minimizedCandidates，2026-12-09）。
// 本 App 自己的窗口不走辅助功能（主线程读自己的会卡到超时）：开着的普通窗口直接问 NSApp（own），切、关、最小化也是。
// 读别的 App 的辅助功能：每个对象读之前先设 0.3 秒超时（卡住的 App 默认要等 6 秒；DockWatcher.value 里统一设），在主线程读。
// ponytail: 在主线程列，实测中位约 20 ms、最长约 50 ms（PLAN §10）；碰上卡住的 App 每个属性最多等 0.3 秒，几扇窗口就是一两秒——
// 真碰到了再改成第一次超时（.cannotComplete）就不往下读，或者整个挪出主线程（要先把 AXUIElement 的读法收进 @concurrent 的一类）。

import AppKit
import ApplicationServices
import OSLog

/// 预览里的一扇窗口
struct DockWindow: Identifiable, Equatable {
  enum State: Equatable {
    /// 在当前桌面上（可能被别的窗口挡着）
    case shown
    case minimized
    /// App 被隐藏了（⌘H）
    case hidden
    /// 在别的桌面上（包括全屏 App 自己占的那个）
    case elsewhere
    /// 不是窗口：窗口切换器列的「没有窗口的 App」那一格（选中就打开那个 App，编号是 WindowSwitcher.placeholderID 编的）
    case windowless
  }

  let id: CGWindowID
  let title: String
  let state: State
  /// 窗口大小（点），缩略图按它的比例
  let size: CGSize
  /// 窗口在哪（窗口服务器的坐标：原点主屏左上、y 向下）；最小化的是收起前的位置。窗口切换器按它认「在别的屏幕上」，不知道是 .zero
  var frame: CGRect = .zero
}

@MainActor final class DockWindows {
  /// 一次窗口布局操作的目标，辅助功能对象只在主线程的短会话里持有。
  struct LayoutWindow {
    let id: CGWindowID
    let pid: pid_t
    let element: AXUIElement
    let frame: CGRect
  }

  /// 当前前台 App 的新窗口观察者，停用时同步移除主运行循环源。
  final class LayoutObservation {
    private var observer: AXObserver?
    private let application: AXUIElement
    private let pid: pid_t
    private let onWindow: (LayoutWindow) -> Void
    private var active = true
    private var pending: [UUID: Task<Void, Never>] = [:]

    /// 观察新建窗口，不接收标题、正文等内容属性。
    init(app: NSRunningApplication, onWindow: @escaping (LayoutWindow) -> Void) throws {
      pid = app.processIdentifier
      application = AXUIElementCreateApplication(pid)
      self.onWindow = onWindow
      var created: AXObserver?
      let status = AXObserverCreate(
        pid,
        { _, element, _, context in
          guard let context else { return }
          MainActor.assumeIsolated {
            let owner = Unmanaged<LayoutObservation>.fromOpaque(context).takeUnretainedValue()
            guard owner.active else { return }
            owner.created(element)
          }
        }, &created)
      guard status == .success, let created else {
        throw DockWindows.problem(status, stage: "创建新窗口观察者")
      }
      AXUIElementSetMessagingTimeout(application, DockWatcher.messagingTimeout)
      let added = AXObserverAddNotification(
        created, application, kAXWindowCreatedNotification as CFString,
        Unmanaged.passUnretained(self).toOpaque())
      guard added == .success else { throw DockWindows.problem(added, stage: "观察新建窗口") }
      observer = created
      CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    isolated deinit { stop() }

    /// 移除观察通知和运行循环源，后续回调不会再触发窗口动作。
    func stop() {
      active = false
      for task in pending.values { task.cancel() }
      pending.removeAll()
      guard let observer else { return }
      AXObserverRemoveNotification(observer, application, kAXWindowCreatedNotification as CFString)
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
      self.observer = nil
    }

    /// 给目标应用一次初始布局的时间，随后只读取普通窗口，退出时取消待处理回调。
    private func created(_ element: AXUIElement) {
      guard pending.count < 32 else {
        LocalLog.windows.error("layout created window queue full pid=\(self.pid)")
        return
      }
      let token = UUID()
      pending[token] = Task { [weak self] in
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        guard let self, active else { return }
        defer { pending.removeValue(forKey: token) }
        do {
          guard
            try DockWindows.checkedValue(element, kAXSubroleAttribute) as? String
              == kAXStandardWindowSubrole,
            try DockWindows.checkedValue(element, kAXMinimizedAttribute) as? Bool != true
          else { return }
          onWindow(try DockWindows.layoutWindow(element, pid: pid))
        } catch {
          LocalLog.windows.error(
            "layout created window read failed pid=\(self.pid) error=\(String(describing: error), privacy: .public)"
          )
        }
      }
    }
  }

  /// 读取指定 App 的焦点窗口，完整保留系统返回的失败原因。
  static func layoutFocused(_ app: NSRunningApplication) throws -> LayoutWindow {
    let application = AXUIElementCreateApplication(app.processIdentifier)
    guard let raw = try checkedValue(application, kAXFocusedWindowAttribute),
      CFGetTypeID(raw) == AXUIElementGetTypeID()
    else { throw problem(.noValue, stage: "取得当前窗口") }
    return try layoutWindow(raw as! AXUIElement, pid: app.processIdentifier)
  }

  /// 读取 App 的普通可见窗口，批量排布不处理最小化、全屏和无效窗口。
  static func layoutWindows(_ app: NSRunningApplication) throws -> [LayoutWindow] {
    let application = AXUIElementCreateApplication(app.processIdentifier)
    let windows = try checkedValue(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
    var targets: [LayoutWindow] = []
    for element in windows.prefix(128) {
      guard try checkedValue(element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
        try checkedValue(element, kAXMinimizedAttribute) as? Bool != true,
        try checkedValue(element, "AXFullScreen") as? Bool != true
      else { continue }
      targets.append(try layoutWindow(element, pid: app.processIdentifier))
    }
    return targets
  }

  /// 命中指定 App 的窗口，供拖拽和鼠标侧键使用，不激活或抬起窗口。
  static func layoutAt(_ point: CGPoint, app: NSRunningApplication) throws -> LayoutWindow? {
    let application = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(application, DockWatcher.messagingTimeout)
    var found: AXUIElement?
    let status = AXUIElementCopyElementAtPosition(
      application, Float(point.x), Float(point.y), &found)
    guard status == .success else { throw problem(status, stage: "取得鼠标下的窗口") }
    guard let found else { return nil }
    if try checkedValue(found, kAXRoleAttribute) as? String == kAXWindowRole {
      return try layoutWindow(found, pid: app.processIdentifier)
    }
    guard let raw = try checkedValue(found, kAXWindowAttribute),
      CFGetTypeID(raw) == AXUIElementGetTypeID()
    else { return nil }
    return try layoutWindow(raw as! AXUIElement, pid: app.processIdentifier)
  }

  /// 只认标题或工具栏空白处的双击，按钮、标签页和正文元素保持原有行为。
  static func layoutTitleBar(at point: CGPoint, app: NSRunningApplication) throws -> LayoutWindow? {
    let application = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(application, DockWatcher.messagingTimeout)
    var found: AXUIElement?
    let status = AXUIElementCopyElementAtPosition(
      application, Float(point.x), Float(point.y), &found)
    guard status == .success else { throw problem(status, stage: "读取标题栏") }
    guard let found, let window = try layoutAt(point, app: app),
      point.y - window.frame.minY >= 0, point.y - window.frame.minY <= 40
    else { return nil }
    let role = try checkedValue(found, kAXRoleAttribute) as? String
    if role == kAXToolbarRole || role == kAXWindowRole { return window }
    if let title = try checkedValue(window.element, kAXTitleUIElementAttribute),
      CFEqual(title, found)
    {
      return window
    }
    return nil
  }

  /// 核对普通窗口身份、有限尺寸与全屏状态，系统未返回编号时拒绝缓存身份。
  private static func layoutWindow(_ element: AXUIElement, pid: pid_t) throws -> LayoutWindow {
    guard try checkedValue(element, kAXRoleAttribute) as? String == kAXWindowRole,
      try checkedValue(element, "AXFullScreen") as? Bool != true,
      try checkedValue(element, kAXMinimizedAttribute) as? Bool != true
    else { throw problem(.actionUnsupported, stage: "取得可布局的普通窗口") }
    let frame = try layoutFrame(element)
    let id: CGWindowID
    if let known = WindowServer.windowID(of: element) {
      id = known
    } else {
      let title = try checkedValue(element, kAXTitleAttribute) as? String ?? ""
      let matches = serverEntries(pid: pid).filter {
        $0.layer == 0 && WindowLayout.matches($0.frame, frame)
          && (title.isEmpty || $0.title == title)
      }
      guard matches.count == 1, let matched = matches.first else {
        throw problem(.actionUnsupported, stage: "核对目标窗口身份")
      }
      id = matched.id
    }
    return LayoutWindow(id: id, pid: pid, element: element, frame: frame)
  }

  /// 重新读取窗口实际位置和尺寸，供操作后验收及拖拽识别使用。
  static func layoutFrame(_ element: AXUIElement) throws -> CGRect {
    let origin = try checkedGeometry(element, kAXPositionAttribute, point: true)
    let size = try checkedGeometry(element, kAXSizeAttribute, point: false)
    let frame = CGRect(x: origin.width, y: origin.height, width: size.width, height: size.height)
    guard WindowLayoutGeometry.valid(frame) else {
      throw problem(.illegalArgument, stage: "读取窗口位置和尺寸")
    }
    return frame
  }

  /// 明确查询窗口是否支持尺寸写入，通信失败与不支持调整大小分别传递。
  static func layoutCanResize(_ window: LayoutWindow) throws -> Bool {
    AXUIElementSetMessagingTimeout(window.element, DockWatcher.messagingTimeout)
    var settable = DarwinBoolean(false)
    let status = AXUIElementIsAttributeSettable(
      window.element, kAXSizeAttribute as CFString, &settable)
    if status == .attributeUnsupported { return false }
    guard status == .success else { throw problem(status, stage: "检查窗口是否可调整大小") }
    return settable.boolValue
  }

  /// 读取动作选择器显示的目标标题，内容只展示在本机界面中。
  static func layoutTitle(_ window: LayoutWindow) throws -> String? {
    try checkedValue(window.element, kAXTitleAttribute) as? String
  }

  /// 写入尺寸和位置后再写一次尺寸，兼容跨屏时 App 按旧屏限制大小的行为。
  static func layoutApply(_ frame: CGRect, to window: LayoutWindow) throws {
    guard WindowLayoutGeometry.valid(frame) else {
      throw problem(.illegalArgument, stage: "校验目标区域")
    }
    AXUIElementSetMessagingTimeout(window.element, DockWatcher.messagingTimeout)
    var sizeSettable = DarwinBoolean(false)
    var positionSettable = DarwinBoolean(false)
    let sizeStatus = AXUIElementIsAttributeSettable(
      window.element, kAXSizeAttribute as CFString, &sizeSettable)
    let positionStatus = AXUIElementIsAttributeSettable(
      window.element, kAXPositionAttribute as CFString, &positionSettable)
    guard positionStatus == .success, positionSettable.boolValue else {
      throw problem(
        positionStatus == .success ? .attributeUnsupported : positionStatus, stage: "检查窗口是否可移动")
    }
    var size = frame.size
    var point = frame.origin
    let changes =
      abs(window.frame.width - frame.width) > 1 || abs(window.frame.height - frame.height) > 1
    if changes, sizeStatus != .success || !sizeSettable.boolValue {
      throw problem(
        sizeStatus == .success ? .attributeUnsupported : sizeStatus, stage: "检查窗口是否可调整大小")
    }
    if changes {
      try layoutSet(AXValueCreate(.cgSize, &size), attribute: kAXSizeAttribute, on: window.element)
    }
    try layoutSet(
      AXValueCreate(.cgPoint, &point), attribute: kAXPositionAttribute, on: window.element)
    if changes {
      try layoutSet(AXValueCreate(.cgSize, &size), attribute: kAXSizeAttribute, on: window.element)
    }
    try layoutSet(
      AXValueCreate(.cgPoint, &point), attribute: kAXPositionAttribute, on: window.element)
  }

  /// 单个属性写入失败时向上保留原始 AX 错误，调用方记录阶段和回退结果。
  private static func layoutSet(_ value: AXValue?, attribute: String, on element: AXUIElement)
    throws
  {
    guard let value else { throw problem(.illegalArgument, stage: attribute) }
    let status = AXUIElementSetAttributeValue(element, attribute as CFString, value)
    guard status == .success else { throw problem(status, stage: attribute) }
  }

  /// 最近一次列出来的窗口的辅助功能对象（切过去、关掉要用；别的桌面上的没有）
  private var elements: [CGWindowID: AXUIElement] = [:]

  /// 辅助功能表里的一扇（纯数据，给 merge 用）
  struct AXEntry: Equatable {
    var id: CGWindowID?
    var title: String
    var subrole: String
    var minimized: Bool
    /// 窗口服务器的坐标（原点主屏左上、y 向下），和 ServerEntry.frame 同一套
    var frame: CGRect
    /// 子角色不认识、角色却是窗口（只对不认识的子角色读）：Steam、安卓模拟器、部分 Adobe 的主窗口
    var isOddWindow = false
    /// 是主窗口或者全屏着（只对不在普通层级的读）
    var isMainOrFullScreen = false
  }

  /// 窗口服务器全表里的一扇（纯数据）
  struct ServerEntry: Equatable {
    var id: CGWindowID
    var title: String
    var layer: Int
    var alpha: Double
    var frame: CGRect
    /// nil = 不知道（查桌面的接口不在）
    var place: WindowServer.Place?
    var pid: pid_t = 0
    /// 正画在屏上（最小化的、别的桌面上的、App 被隐藏的都不在屏上）
    var onScreen = false
  }

  /// 小于这个（点）的不算普通窗口
  static let minimumSide: CGFloat = 100

  /// 最近一次读取或操作的原始错误；调用方据此区分失败与有效空结果。
  private(set) var lastError: NSError?

  /// 列出窗口，可共用一次取得的窗口服务器全表；遇到无响应的进程立即结束本次读取。
  func list(_ app: NSRunningApplication, serverInfo: [[String: Any]]? = nil) -> [DockWindow] {
    elements = [:]
    lastError = nil
    guard Permissions.isAccessibilityTrusted else { return [] }
    return windows(of: app, server: Self.serverEntries(pid: app.processIdentifier, info: serverInfo))
  }

  /// 窗口切换器一次列的结果：每个 App 的窗口（顺序同传进来的 App）、在屏上的窗口从前到后的名次、读辅助功能慢的 App
  struct Listing {
    var groups: [(app: NSRunningApplication, windows: [DockWindow])] = []
    var zOrder: [CGWindowID: Int] = [:]
    var slow: [pid_t] = []
    var failed: Set<pid_t> = []
    /// 屏上露着普通窗口的 App（「没有窗口的 App」那一格不给它们：辅助功能读失败读出来的空表不算没有窗口）
    var onScreen: Set<pid_t> = []
  }

  /// 窗口切换器（2026-12-14）：一次列好几个 App，全表只读一次。zOrder：在屏上的普通窗口的前后（另读一次在屏列表——它才是从前
  /// 到后排的、就是最近用过的先后；全表 optionAll 大体按窗口编号排，评审时本机实测对不上）。读一个 App 的辅助功能超过 slowAfter
  /// 秒的记进 slow（调用方过一阵再列它）
  func list(_ apps: [NSRunningApplication], slowAfter: TimeInterval) -> Listing {
    elements = [:]
    guard Permissions.isAccessibilityTrusted else { return Listing() }
    let server = Self.serverEntries(pid: nil)
    var listing = Listing()
    for (index, window) in Self.screenWindows().enumerated() where window.layer == 0 {
      listing.zOrder[window.id] = index
      if window.alpha > 0, Self.isBigEnough(window.frame.size) {
        listing.onScreen.insert(window.pid)
      }
    }
    let byPID = Dictionary(grouping: server, by: \.pid)
    for app in apps {
      let start = CACurrentMediaTime()
      lastError = nil
      let windows = windows(of: app, server: byPID[app.processIdentifier] ?? [])
      if lastError != nil { listing.failed.insert(app.processIdentifier) }
      if CACurrentMediaTime() - start > slowAfter { listing.slow.append(app.processIdentifier) }
      listing.groups.append((app, windows))
    }
    return listing
  }

  /// 一个 App 的窗口：辅助功能的表 + 全表里它的那几扇（server 只含这个 App 的）；辅助功能对象记进 elements
  private func windows(of app: NSRunningApplication, server: [ServerEntry]) -> [DockWindow] {
    let pid = app.processIdentifier
    if pid == getpid() { return Self.own(NSApp.windows, appHidden: NSApp.isHidden) }
    let appElement = AXUIElementCreateApplication(pid)
    let windows: [AXUIElement]
    do {
      windows = try Self.checkedValue(appElement, kAXWindowsAttribute) as? [AXUIElement] ?? []
    } catch {
      lastError = error as NSError
      Log.dockPreview.warning("读取窗口列表失败：\(Log.reason(error))")
      return []
    }
    var axEntries: [AXEntry] = []
    for window in windows {
      let origin = DockWatcher.point(window, kAXPositionAttribute) ?? .zero
      let size = DockWatcher.size(window, kAXSizeAttribute) ?? .zero
      let subrole = DockWatcher.value(window, kAXSubroleAttribute) as? String ?? ""
      axEntries.append(
        AXEntry(
          id: WindowServer.windowID(of: window),
          title: DockWatcher.value(window, kAXTitleAttribute) as? String ?? "",
          subrole: subrole,
          minimized: DockWatcher.value(window, kAXMinimizedAttribute) as? Bool ?? false,
          frame: CGRect(origin: origin, size: size),
          isOddWindow: !Self.knownSubroles.contains(subrole)
            && DockWatcher.value(window, kAXRoleAttribute) as? String == kAXWindowRole))
    }
    let ids = Self.resolveIDs(axEntries, server: server)
    let raised = Set(server.lazy.filter { $0.layer != 0 }.map(\.id))
    // 不在前台的 App，窗口自己不一定还报是主窗口：再和 App 的主窗口比一下
    let main = raised.isEmpty ? nil : DockWatcher.value(appElement, kAXMainWindowAttribute)
    for (index, window) in windows.enumerated() {
      guard let id = ids[index] else { continue }
      elements[id] = window
      axEntries[index].id = id
      if raised.contains(id) {
        axEntries[index].isMainOrFullScreen =
          main.map { CFEqual(window, $0) } ?? false
          || DockWatcher.value(window, kAXMainAttribute) as? Bool == true
          || DockWatcher.value(window, "AXFullScreen") as? Bool == true
      }
    }
    return Self.merge(
      ax: axEntries, server: server, appHidden: app.isHidden,
      readsTitles: Permissions.isScreenRecordingAllowed)
  }

  /// 本 App 开着的普通窗口（设置、全部便签、截图历史……，NSWindow.isOpenOrdinary）
  static func own(_ windows: [NSWindow], appHidden: Bool) -> [DockWindow] {
    sorted(
      windows.filter(\.isOpenOrdinary).compactMap { window in
        guard let id = CGWindowID(exactly: window.windowNumber) else { return nil }
        let state: DockWindow.State =
          window.isMiniaturized
          ? .minimized : appHidden ? .hidden : window.isOnActiveSpace ? .shown : .elsewhere
        return DockWindow(
          id: id, title: window.title, state: state, size: window.frame.size,
          frame: WindowSwitcher.serverRect(window.frame))
      })
  }

  /// 是本 App 自己的窗口就给出来，别的 App 的是 nil
  private static func own(_ window: DockWindow) -> NSWindow? {
    NSApp.window(withWindowNumber: Int(window.id))
  }

  private static func checkedValue(_ element: AXUIElement, _ attribute: String) throws -> AnyObject?
  {
    AXUIElementSetMessagingTimeout(element, DockWatcher.messagingTimeout)
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
    guard status == .success || status == .noValue || status == .attributeUnsupported else {
      throw problem(status, stage: attribute)
    }
    return value
  }

  /// 读取窗口位置或大小，并核对系统返回值的类型。
  private static func checkedGeometry(
    _ element: AXUIElement, _ attribute: String, point: Bool
  ) throws -> CGSize {
    guard let value = try checkedValue(element, attribute) else { return .zero }
    guard CFGetTypeID(value) == AXValueGetTypeID() else {
      throw problem(.illegalArgument, stage: attribute)
    }
    let ax = value as! AXValue
    if point {
      var result = CGPoint.zero
      guard AXValueGetValue(ax, .cgPoint, &result) else {
        throw problem(.illegalArgument, stage: attribute)
      }
      return CGSize(width: result.x, height: result.y)
    }
    var result = CGSize.zero
    guard AXValueGetValue(ax, .cgSize, &result) else {
      throw problem(.illegalArgument, stage: attribute)
    }
    return result
  }

  /// 将系统错误转换为可跨界面传递的原始阶段和错误码。
  private static func problem(_ status: AXError, stage: String) -> NSError {
    let names = [
      kAXPositionAttribute: "窗口位置", kAXSizeAttribute: "窗口大小",
      kAXWindowsAttribute: "应用窗口列表", kAXFocusedWindowAttribute: "当前窗口",
      kAXRoleAttribute: "窗口类型", kAXSubroleAttribute: "窗口子类型",
      kAXMinimizedAttribute: "窗口最小化状态", kAXTitleAttribute: "窗口标题",
      kAXTitleUIElementAttribute: "标题栏", "AXFullScreen": "窗口全屏状态",
    ]
    return NSError(
      domain: "KittyTools.WindowAccessibility", code: Int(status.rawValue),
      userInfo: [
        NSLocalizedDescriptionKey: "\(names[stage] ?? stage)失败（系统代码 \(status.rawValue)）",
        "KittyTools.AXStage": stage,
      ])
  }

  /// 提交目标窗口的激活操作；只能激活应用时明确返回失败，供调用方说明结果。
  @discardableResult func focus(_ window: DockWindow, of app: NSRunningApplication) -> Bool {
    lastError = nil
    if let own = Self.own(window) {
      NSApp.bringForward(own)
      return true
    }
    if app.isHidden, Self.unhide(app, thenFocus: window.id) { return true }
    let element = elements[window.id]
    if window.state == .minimized, !setMinimized(false, window: window) { return false }
    let exact = WindowServer.bringToFront(pid: app.processIdentifier, window: window.id)
    if !exact { app.activate() }
    if let element {
      let main = AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
      let raised = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
      if raised == .success { return true }
      if !exact { return failed(raised, stage: "抬起窗口", id: window.id) }
      LocalLog.windows.notice(
        "focus AX fallback id=\(window.id) main=\(main.rawValue) raise=\(raised.rawValue)")
    }
    guard exact else { return failed(.cannotComplete, stage: "应用已激活，目标窗口未确认", id: window.id) }
    return true
  }

  /// 让隐藏着的 App 回来。隐藏时向辅助功能一扇都不报的（微信）光取消隐藏，它不把窗口摆回来，得像点程序坞图标那样再打开一次
  /// （2026-12-25 本机 27.3 实测）：这时返回 true。给了 id 的打开后切到那一扇（它自己摆出来的不一定是选中的那扇），没给的不抢前台
  @discardableResult static func unhide(
    _ app: NSRunningApplication, thenFocus id: CGWindowID? = nil
  ) -> Bool {
    let reopens = reportsNoWindows(app)
    app.unhide()
    guard reopens, let url = app.bundleURL else { return false }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = id != nil
    Task {
      _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
      if let id { _ = WindowServer.bringToFront(pid: app.processIdentifier, window: id) }
    }
    return true
  }

  private static func reportsNoWindows(_ app: NSRunningApplication) -> Bool {
    let element = AXUIElementCreateApplication(app.processIdentifier)
    return (DockWatcher.value(element, kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == true
  }

  /// 同点它的程序坞图标（系统给它「重新打开」，没有窗口的多数会开一扇新窗口）；没有 App 包的退回 activate
  static func reopen(_ app: NSRunningApplication) {
    guard let url = app.bundleURL else {
      app.activate()
      return
    }
    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
  }

  /// 能不能关（拿得到它的关闭钮）
  /// 能取得辅助功能对象时，才提供窗口管理操作。
  func canManage(_ window: DockWindow) -> Bool { elements[window.id] != nil }

  /// 能否取得关闭钮；其他桌面的窗口可能只支持切换。
  func canClose(_ window: DockWindow) -> Bool {
    if let own = Self.own(window) { return own.styleMask.contains(.closable) }
    guard let element = elements[window.id] else { return false }
    return DockWatcher.value(element, kAXCloseButtonAttribute) != nil
  }

  /// 最小化那扇窗口（第四轮体检 X15）：设 AXMinimized；设不了时 false
  @discardableResult func minimize(_ window: DockWindow) -> Bool {
    if let own = Self.own(window) {
      own.miniaturize(nil)
      return true
    }
    guard let element = elements[window.id] else { return false }
    AXUIElementSetMessagingTimeout(element, DockWatcher.messagingTimeout)
    return AXUIElementSetAttributeValue(
      element, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
  }

  /// 进出全屏（窗口切换器的 F，2026-12-15）：设辅助功能的 AXFullScreen 为它现在的反面；拿不到辅助功能对象（别的桌面上的）、
  /// 设不了时 false
  @discardableResult func toggleFullScreen(_ window: DockWindow) -> Bool {
    if let own = Self.own(window) {
      // 只有全部便签窗口能全屏
      guard own.collectionBehavior.contains(.fullScreenPrimary) else { return false }
      own.toggleFullScreen(nil)
      return true
    }
    guard let element = elements[window.id] else { return false }
    let now = DockWatcher.value(element, "AXFullScreen") as? Bool ?? false
    return AXUIElementSetAttributeValue(
      element, "AXFullScreen" as CFString, (!now) as CFBoolean) == .success
  }

  /// 按窗口关闭钮，失败保留系统原始原因；关闭请求可能由目标应用转为保存确认。
  @discardableResult func close(_ window: DockWindow) -> Bool {
    if let own = Self.own(window) {
      guard own.attachedSheet == nil else { return false }
      own.close()
      return true
    }
    lastError = nil
    guard let element = elements[window.id] else {
      return failed(.invalidUIElement, stage: "取得窗口", id: window.id)
    }
    do {
      guard let button = try Self.checkedValue(element, kAXCloseButtonAttribute),
        CFGetTypeID(button) == AXUIElementGetTypeID()
      else { return failed(.actionUnsupported, stage: "取得关闭按钮", id: window.id) }
      let press = button as! AXUIElement
      AXUIElementSetMessagingTimeout(press, DockWatcher.messagingTimeout)
      let status = AXUIElementPerformAction(press, kAXPressAction as CFString)
      return status == .success || failed(status, stage: "关闭窗口", id: window.id)
    } catch {
      lastError = error as NSError
      LocalLog.windows.error(
        "close failed id=\(window.id) error=\(String(describing: error), privacy: .public)")
      return false
    }
  }

  /// 设置最小化状态，目标不支持或系统拒绝时返回原始错误。
  @discardableResult func setMinimized(_ minimized: Bool, window: DockWindow) -> Bool {
    lastError = nil
    if let own = Self.own(window) {
      if minimized { own.miniaturize(nil) } else { own.deminiaturize(nil) }
      return true
    }
    guard let element = elements[window.id] else {
      return failed(.invalidUIElement, stage: "取得窗口", id: window.id)
    }
    AXUIElementSetMessagingTimeout(element, DockWatcher.messagingTimeout)
    let status = AXUIElementSetAttributeValue(
      element, kAXMinimizedAttribute as CFString, minimized ? kCFBooleanTrue : kCFBooleanFalse)
    return status == .success || failed(status, stage: "设置最小化", id: window.id)
  }

  /// 统一记录操作失败的阶段、窗口编号和原始系统错误。
  private func failed(_ status: AXError, stage: String, id: CGWindowID) -> Bool {
    lastError = Self.problem(status, stage: stage)
    LocalLog.windows.error(
      "window operation failed id=\(id) stage=\(stage, privacy: .public) AXError=\(status.rawValue)"
    )
    return false
  }

  // MARK: 点图标收起（issue #75，DockClick）

  /// 在屏列表里的一扇窗口（只取判断要的几样；列表是从最前到最后排的）
  struct ScreenWindow: Equatable {
    var id: CGWindowID = 0
    var pid: pid_t
    var layer: Int
    var alpha: Double
    /// 窗口服务器的坐标（原点主屏左上），只拿来互相比，不换算
    var frame: CGRect
  }

  /// 这个 App 此刻在屏上：有几扇看得见的普通窗口、最前面那扇有没有被别的 App 的窗口挡住。窗口服务器的在屏列表一次读完
  /// （隐藏的、最小化的、别的桌面上的都不在里面），不碰辅助功能
  static func look(pid: pid_t) -> (visible: Int, uncovered: Bool) {
    look(screenWindows(), pid: pid)
  }

  /// 收完、这个 App 屏上不剩看得见的窗口时，把前台交给屏上最上面那扇别的窗口（同 Windows 最小化后焦点落到下一扇；隐藏时系统
  /// 自己会交）。按编号拿到最前并当 key（同切窗口），不成就 activate 它的 App；一扇都没有（只剩桌面）就不动
  static func bringNextToFront(after app: NSRunningApplication) {
    guard !hasVisibleWindow(app),
      let next = nextFront(screenWindows(), excluding: app.processIdentifier)
    else { return }
    if !WindowServer.bringToFront(pid: next.pid, window: next.id) {
      NSRunningApplication(processIdentifier: next.pid)?.activate()
    }
  }

  /// 屏上最上面那扇别的 App 的普通窗口（纯函数）：刚最小化的那几扇动画还没走完时还在列表里，按进程排除
  static func nextFront(_ windows: [ScreenWindow], excluding pid: pid_t) -> ScreenWindow? {
    windows.first {
      $0.pid != pid && $0.id != 0 && $0.layer == 0 && $0.alpha > 0 && isBigEnough($0.frame.size)
    }
  }

  /// 这扇窗口还开着没有（启动器里选了一扇之前列到的窗口时核对）。在屏上的看在屏列表（App 卡着也认得），不在屏上的照列窗口的办法
  /// 重列一遍这个 App。别改成按窗口号问窗口服务器（2026-12-24 本机 27.3 拿另一个进程的窗口实测）：
  /// CGWindowListCopyWindowInfo 的 optionIncludingWindow 只回在屏上的，最小化、隐藏的不回；CGWindowListCreateDescriptionFromArray
  /// 连刚关掉的也回，问它在哪个桌面还答「当前桌面」
  func exists(_ window: DockWindow, of app: NSRunningApplication) -> Bool {
    if let own = Self.own(window) { return own.isOpenOrdinary }
    if app.isTerminated { return false }
    if let match = Self.screenWindows().first(where: { $0.id == window.id }) {
      return match.pid == app.processIdentifier
    }
    // 单独复查最小化、其他桌面的窗口，不清掉切换器缓存的其他应用 AX 对象。
    return DockWindows().list(app).contains { $0.id == window.id }
  }

  /// 这个 App 在屏上最前面那扇普通窗口在哪（窗口服务器的坐标）；没有就 nil（窗口切换器「出在前台窗口所在的屏」）
  static func frontFrame(pid: pid_t) -> CGRect? {
    screenWindows().first {
      $0.pid == pid && $0.layer == 0 && $0.alpha > 0 && isBigEnough($0.frame.size)
    }?.frame
  }

  /// 在屏上的普通窗口（第 0 层、看得见、不太小），从最前到最后
  static func normalScreenWindows() -> [ScreenWindow] {
    screenWindows().filter { $0.layer == 0 && $0.alpha > 0 && isBigEnough($0.frame.size) }
  }

  /// 窗口服务器的在屏列表（从最前到最后）
  private static func screenWindows() -> [ScreenWindow] {
    let info =
      CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return info.compactMap { window -> ScreenWindow? in
      guard let owner = window[kCGWindowOwnerPID as String] as? Int32,
        let number = window[kCGWindowNumber as String] as? Int,
        let id = CGWindowID(exactly: number),
        let bounds = window[kCGWindowBounds as String] as? [String: Any],
        let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
      else { return nil }
      return ScreenWindow(
        id: id, pid: owner, layer: window[kCGWindowLayer as String] as? Int ?? 0,
        alpha: window[kCGWindowAlpha as String] as? Double ?? 1, frame: frame)
    }
  }

  /// 只看普通窗口（第 0 层、不透明度不是 0、不太小）：这个 App 有几扇；它最前面那扇之前（更靠前）的别的窗口有没有一扇跟它
  /// 相交——有就算被挡住（擦个边也算，宁可严：挡住时第一下照系统先切过来）。一扇都没有时不算露着
  static func look(_ windows: [ScreenWindow], pid: pid_t) -> (visible: Int, uncovered: Bool) {
    let normal = windows.filter { $0.layer == 0 && $0.alpha > 0 && isBigEnough($0.frame.size) }
    guard let top = normal.firstIndex(where: { $0.pid == pid }) else { return (0, false) }
    let covered = normal[..<top].contains { $0.frame.intersects(normal[top].frame) }
    return (normal.count { $0.pid == pid }, !covered)
  }

  /// 隐藏整个 App（同 ⌘H）：辅助功能设 AXHidden，设不成退回 NSRunningApplication.hide
  static func hide(_ app: NSRunningApplication) {
    let element = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(element, DockWatcher.messagingTimeout)
    if AXUIElementSetAttributeValue(element, kAXHiddenAttribute as CFString, kCFBooleanTrue)
      != .success
    {
      app.hide()
    }
  }

  /// 最小化 App 在当前桌面上看得见的普通窗口（标准窗口、对话框，不太小、还没最小化的），交回最小化成功的那几扇
  /// （辅助功能 kAXWindows 的顺序 = 前后顺序，最前面的在头）。frontOnly 只收最前面那一扇：App 的主窗口是其中一扇就收它，
  /// 不然收排在最前的
  static func minimizeVisible(_ app: NSRunningApplication, frontOnly: Bool) -> [AXUIElement] {
    let element = AXUIElementCreateApplication(app.processIdentifier)
    var visible = visibleWindows(element)
    if frontOnly, let first = visible.first {
      let main = DockWatcher.value(element, kAXMainWindowAttribute)
      visible = [visible.first { window in main.map { CFEqual(window, $0) } ?? false } ?? first]
    }
    return visible.filter {
      AXUIElementSetAttributeValue($0, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        == .success
    }
  }

  /// 还有没有没最小化的普通窗口（辅助功能读，刚设完最小化马上读得到；不看在不在屏上）
  static func hasVisibleWindow(_ app: NSRunningApplication) -> Bool {
    !visibleWindows(AXUIElementCreateApplication(app.processIdentifier)).isEmpty
  }

  /// 当前桌面上没最小化的普通窗口（标准窗口、对话框，和子角色不认识、有标题的窗口——Steam 这类，同 lists；不太小），辅助功能
  /// kAXWindows 的顺序
  private static func visibleWindows(_ element: AXUIElement) -> [AXUIElement] {
    let windows = DockWatcher.value(element, kAXWindowsAttribute) as? [AXUIElement] ?? []
    func isOrdinary(_ window: AXUIElement) -> Bool {
      let subrole = DockWatcher.value(window, kAXSubroleAttribute) as? String ?? ""
      if knownSubroles.contains(subrole) { return normalSubroles.contains(subrole) }
      return DockWatcher.value(window, kAXRoleAttribute) as? String == kAXWindowRole
        && (DockWatcher.value(window, kAXTitleAttribute) as? String)?.isEmpty == false
    }
    return windows.filter { window in
      isOrdinary(window)
        && DockWatcher.value(window, kAXMinimizedAttribute) as? Bool != true
        && isBigEnough(DockWatcher.size(window, kAXSizeAttribute) ?? .zero)
    }
  }

  /// 这几扇里还有没有最小化着的（自己点回来了、关掉了的不算）
  static func anyMinimized(_ windows: [AXUIElement]) -> Bool {
    windows.contains { DockWatcher.value($0, kAXMinimizedAttribute) as? Bool == true }
  }

  /// 还原这几扇里还最小化着的（从后往前），再把最前面那扇抬到最前
  static func restore(_ windows: [AXUIElement]) {
    for window in windows.reversed()
    where DockWatcher.value(window, kAXMinimizedAttribute) as? Bool == true {
      AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    }
    if let first = windows.first { AXUIElementPerformAction(first, kAXRaiseAction as CFString) }
  }

  /// App 当前那扇窗口是不是全屏（辅助功能的 AXFullScreen；读不到当不是）
  static func isFullScreen(_ app: NSRunningApplication) -> Bool {
    let element = AXUIElementCreateApplication(app.processIdentifier)
    guard let window = DockWatcher.value(element, kAXFocusedWindowAttribute),
      CFGetTypeID(window) == AXUIElementGetTypeID()
    else { return false }
    return DockWatcher.value(window as! AXUIElement, "AXFullScreen") as? Bool ?? false
  }

  // MARK: 窗口服务器的全表

  /// 程序坞上最小化的窗口那一格是哪扇窗口的候选（2026-12-09）：格子只有标题和位置，没有指向 App 的属性；标题是那扇窗口在
  /// 窗口服务器全表里的名字（不是辅助功能的标题：Chrome 那一格是「New Tab」，辅助功能里是「New Tab - Google Chrome」，本机探针）。
  /// 没有屏幕录制授权时全表里的名字都是空的，配不上
  static func minimizedCandidates(titled title: String) -> [ServerEntry] {
    minimizedCandidates(title, in: serverEntries(pid: nil, titled: title))
  }

  /// 窗口服务器全表里的窗口（含别的桌面上的、最小化的、关掉却留着的）：pid 给了只要这个 App 的，titled 给了只要叫这个名字的
  private static func serverEntries(pid: pid_t?, titled title: String? = nil, info supplied: [[String: Any]]? = nil) -> [ServerEntry] {
    let info =
      supplied ?? CGWindowListCopyWindowInfo(
        [.optionAll, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return info.compactMap { window in
      let owner = window[kCGWindowOwnerPID as String] as? Int32 ?? 0
      let name = window[kCGWindowName as String] as? String ?? ""
      guard pid.map({ $0 == owner }) ?? true, title.map({ $0 == name }) ?? true,
        let number = window[kCGWindowNumber as String] as? Int,
        let id = CGWindowID(exactly: number),
        let bounds = window[kCGWindowBounds as String] as? [String: Any],
        let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
      else { return nil }
      let layer = window[kCGWindowLayer as String] as? Int ?? 0
      return ServerEntry(
        id: id, title: name, layer: layer,
        alpha: window[kCGWindowAlpha as String] as? Double ?? 1, frame: frame,
        // 只有可能列进来的才问在哪个桌面（一扇约 0.02 ms）
        place: layer == 0 ? WindowServer.place(of: id) : nil, pid: owner,
        onScreen: window[kCGWindowIsOnscreen as String] as? Bool ?? false)
    }
  }

  // MARK: 纯函数

  /// 算普通窗口的子角色
  static let normalSubroles: Set<String> = [kAXStandardWindowSubrole, kAXDialogSubrole]
  /// 认识的子角色：普通窗口和各种浮着的小窗口（调色板、系统对话框）；别的要再看角色
  static let knownSubroles = normalSubroles.union([
    kAXFloatingWindowSubrole, kAXSystemDialogSubrole, kAXSystemFloatingWindowSubrole,
  ])

  /// 辅助功能里的这一扇列不列（对标排查 dock-A5 / A6，规则同 AltTab）。server 是全表里同编号的那条，查不到是 nil。
  /// 子角色不认识的：角色是窗口、有标题、在普通层级才列。全透明的不列；不在普通层级的（浮在最上层的小条）只在它是主窗口或者
  /// 全屏时列——代价：用户自己置顶的那扇，不是主窗口时列不到
  private static func lists(_ entry: AXEntry, title: String, server: ServerEntry?) -> Bool {
    if let server, server.alpha == 0 || (server.layer != 0 && !entry.isMainOrFullScreen) {
      return false
    }
    return normalSubroles.contains(entry.subrole)
      || (entry.isOddWindow && !title.isEmpty && server?.layer == 0)
  }

  /// 每扇辅助功能里的窗口的编号：有私有接口给的就用；没有的按「标题 + 位置大小」在全表里找唯一一扇（同样标题同样位置的
  /// 两扇都不认），已经被别的认走的不再认
  static func resolveIDs(_ ax: [AXEntry], server: [ServerEntry]) -> [CGWindowID?] {
    var taken = Set(ax.compactMap(\.id))
    return ax.map { entry in
      if let id = entry.id { return id }
      let matches = server.filter {
        $0.layer == 0 && !taken.contains($0.id) && $0.title == entry.title
          && abs($0.frame.minX - entry.frame.minX) < 1 && abs($0.frame.minY - entry.frame.minY) < 1
          && abs($0.frame.width - entry.frame.width) < 1
          && abs($0.frame.height - entry.frame.height) < 1
      }
      guard matches.count == 1 else { return nil }
      taken.insert(matches[0].id)
      return matches[0].id
    }
  }

  /// 两张表并成预览里的窗口：辅助功能的（普通窗口、有编号、不太小）在前，再加只在全表里、确定在别的桌面上的；
  /// 按编号排，最小化的放最后。全表里拿不到子角色：别的桌面上贴在文稿窗口上的表单（存储对话框）也是一扇层级 0 的窗口，
  /// 没标题、整个落在同一个 App 另一扇别的桌面上的窗口里面的，当它是那种，不列。没有屏幕录制授权时全表里的标题都是空的
  /// （界面写 App 名）。没标题、又扁又宽（宽至少是高的 4 倍）、搭在同一个 App 一扇更高的窗口上（相交或贴边）的也不列：
  /// 2026-11-06 用户报别的桌面上全屏的 Chrome 多出两张扁扁的「Google Chrome」卡片——除了 1760 × 868 的主窗口，全表里
  /// 还有 1508 × 178、1760 × 166 两扇没标题的，伸出主窗口上沿、只和它部分重叠，原来只认「整个套在里面」的漏掉了
  /// （是 Chrome 的哪个控件分不清，按形状认）。
  /// App 隐藏着、辅助功能一扇都不报时（微信 ⌘H 之后：主窗口在全表里还在、算当前桌面、不在屏上；对标排查 dock-A2，2026-12-25 本机
  /// 27.3 实测）从全表里认：够大、不在屏上、在当前桌面、有标题的，同名的只留最大那扇（微信另有一扇 280 × 380 的同名小窗口一直留着）。
  /// 没标题的不要：不少 App 常年留着几扇没标题、看不见、也算当前桌面的大窗口（本机的 900 × 700、1278 × 178）。没有屏幕录制授权时
  /// 全表里的标题都是空的（readsTitles 为假），分不出来，只留最大那扇。
  /// ponytail: 表单是按「没标题 + 套在别的窗口里」猜的，别的桌面上没标题的小窗口恰好套在大窗口里会被漏掉；
  /// 要准得拿到它的辅助功能对象（AltTab 用 _AXUIElementCreateWithRemoteToken 逐个试），手测看了再说（HANDTEST「程序坞预览手测」3）。
  static func merge(ax: [AXEntry], server: [ServerEntry], appHidden: Bool, readsTitles: Bool = true)
    -> [DockWindow]
  {
    let byID = Dictionary(server.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var result: [DockWindow] = []
    var seen = Set<CGWindowID>()
    for entry in ax {
      guard let id = entry.id else { continue }
      // 有的 App 辅助功能里标题是空的、全表里有（dock-A7）
      let title = entry.title.isEmpty ? byID[id]?.title ?? "" : entry.title
      guard lists(entry, title: title, server: byID[id]), isBigEnough(entry.frame.size),
        seen.insert(id).inserted
      else { continue }
      let state: DockWindow.State =
        entry.minimized ? .minimized : appHidden ? .hidden : .shown
      result.append(
        DockWindow(
          id: id, title: title, state: state, size: entry.frame.size, frame: entry.frame))
    }
    if appHidden, ax.isEmpty {
      let left = server.filter {
        $0.layer == 0 && $0.alpha > 0 && !$0.onScreen && $0.place == .current
          && isBigEnough($0.frame.size) && !(readsTitles && $0.title.isEmpty)
      }
      for entries in Dictionary(grouping: left, by: \.title).values {
        guard
          let entry = entries.max(by: {
            $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
          }), seen.insert(entry.id).inserted
        else { continue }
        result.append(
          DockWindow(
            id: entry.id, title: entry.title, state: .hidden, size: entry.frame.size,
            frame: entry.frame))
      }
    }
    let elsewhere = server.filter {
      $0.layer == 0 && $0.alpha > 0 && $0.place == .other && isBigEnough($0.frame.size)
    }
    for entry in elsewhere {
      let attached =
        entry.title.isEmpty
        && elsewhere.contains {
          $0.id != entry.id && $0.frame != entry.frame
            && ($0.frame.contains(entry.frame)
              || (isStrip(entry.frame.size) && $0.frame.height > entry.frame.height
                && $0.frame.insetBy(dx: -1, dy: -1).intersects(entry.frame)))
        }
      guard !attached, seen.insert(entry.id).inserted else { continue }
      result.append(
        DockWindow(
          id: entry.id, title: entry.title, state: .elsewhere, size: entry.frame.size,
          frame: entry.frame))
    }
    return sorted(result)
  }

  /// 按打开先后（编号），最小化的放最后
  private static func sorted(_ windows: [DockWindow]) -> [DockWindow] {
    windows.sorted {
      let left = $0.state == .minimized
      let right = $1.state == .minimized
      return left != right ? right : $0.id < $1.id
    }
  }

  /// 最小化的那一格的候选：名字和格子的标题一样、普通层级、不在屏上、在当前桌面（最小化的窗口问桌面答的是当前桌面，本机探针；
  /// 别的桌面上的、关掉却还留着的不算），不太小。再由 minimizedWindow 挑出辅助功能里真是最小化的那一扇
  static func minimizedCandidates(_ title: String, in server: [ServerEntry]) -> [ServerEntry] {
    guard !title.isEmpty else { return [] }
    return server.filter {
      $0.title == title && $0.layer == 0 && !$0.onScreen
        && ($0.place == .current || $0.place == nil) && isBigEnough($0.frame.size)
    }
  }

  /// 候选里辅助功能列出来真是最小化的那一扇；不是正好一扇就 nil。只有一个候选时不列（调用方列那个 App 时本来就要核对）；
  /// 几个候选时按 App 列：微信除了最小化的主窗口，全表里还有一扇同名、没上屏、辅助功能里没有的 280 × 380 小窗口（2026-12-09 本机）。
  /// ponytail: 真最小化的同名几扇分不清是哪一格（同一个 App 最小化了两扇「New Tab」），这时不弹；要准得按程序坞里格子的先后
  /// 对上最小化的先后（公开接口拿不到最小化的时刻）
  static func minimizedWindow(
    among candidates: [ServerEntry], minimized: (pid_t) -> Set<CGWindowID>
  ) -> ServerEntry? {
    guard candidates.count > 1 else { return candidates.first }
    // 每个 App 只列一次
    var listed: [pid_t: Set<CGWindowID>] = [:]
    let hits = candidates.filter { candidate in
      let ids = listed[candidate.pid] ?? minimized(candidate.pid)
      listed[candidate.pid] = ids
      return ids.contains(candidate.id)
    }
    return hits.count == 1 ? hits[0] : nil
  }

  /// 又扁又宽的条（工具栏、标签栏这类附属窗口的形状）
  private static func isStrip(_ size: CGSize) -> Bool { size.width >= size.height * 4 }

  private static func isBigEnough(_ size: CGSize) -> Bool {
    size.width >= minimumSide && size.height >= minimumSide
  }
}
