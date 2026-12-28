// 统一日志（2026-12-14 日志方案，拍板页 https://claude.ai/artifact/JMykYdao98ReAbAQLPcqze「全部按推荐」，PLAN §10「日志」）：
// 每一条同时写系统日志（os.Logger，`log stream --predicate 'subsystem BEGINSWITH "com.yy.kitty-tools.native"'` 照旧能看）
// 和自己的日志文件（LogFile：~/Library/Logs/<产品名>/<日期>.log，重启、闪退后还在；设置 › 关于里能看、导出诊断包时带上）。
// 平时就全记：每个用户动作、每个后台活一行，出错都记；高频的（鼠标移动、剪贴板每次轮询、滚动每一帧、拖动中的每一步）
// 只记开始、结束和汇总。
// 红线（mac-native §9）：只记事件和数字——不记剪贴板内容、原文译文、搜索词、便签正文、文件名和路径、窗口标题、网址、
// 请求头、密钥；别的 App 记 bundle id；错误只记 Log.reason。LogTests 扫源码守着（插值里带 text / url / path / name 这类
// 字眼的要在同一行或上一行写「日志可记：理由」）。

import Foundation
import OSLog

nonisolated enum Log {
  /// 一个功能（或外壳的一块）的日志。area 写进文件的第三列，也是查看窗口按功能筛的键：功能用 Feature 的 rawValue
  struct Channel: Sendable {
    let area: String
    private let logger: Logger

    init(_ area: String) {
      self.area = area
      logger = Logger(subsystem: Log.subsystem, category: area)
    }

    init(_ feature: Feature) { self.init(feature.rawValue) }

    /// 照常发生的事：用户的一个动作、后台的一轮活
    func info(_ message: String) { write(.info, message) }
    /// 不对劲但兜住了：退回了别的做法、重试了、跳过了
    func warning(_ message: String) { write(.warning, message) }
    /// 没做成
    func error(_ message: String) { write(.error, message) }

    private func write(_ level: LogLine.Level, _ message: String) {
      // 文件里写什么系统日志就写什么，标成公开（不公开的话系统日志里是 <private>，反倒比文件少）
      switch level {
      case .info: logger.info("\(message, privacy: .public)")
      case .warning: logger.warning("\(message, privacy: .public)")
      case .error: logger.error("\(message, privacy: .public)")
      }
      LogFile.shared.append(LogLine(date: .now, level: level, area: area, message: message))
    }
  }

  fileprivate static let subsystem = Bundle.main.bundleIdentifier ?? "com.yy.kitty-tools.native"

  // MARK: 外壳和数据

  /// 启动退出、睡眠唤醒、屏幕变化、授权、设置改动、面板开关、菜单栏（OverlayPanel 的帧被改也在这里）
  static let app = Channel("app")
  /// 全局快捷键：按下了哪个、每次重新注册（几个、哪些没注册上）、停用
  static let hotkeys = Channel("hotkeys")
  /// 数据库、每日备份、设置的导出导入、恢复
  static let storage = Channel("storage")
  /// 便签同步（同步文件夹 / WebDAV）一轮怎么走的
  static let sync = Channel("sync")
  /// 应用内更新：检查、下载、校验、安装
  static let update = Channel("update")
  /// 公开网址（PublicLinks，issue #78）：谁发来的、认不认、什么语气；提示的字不记
  static let links = Channel("links")

  // MARK: 功能和插件（Feature 一个一条）

  static let clipboard = Channel(.clipboard)
  static let snippets = Channel(.snippets)
  static let launcher = Channel(.launcher)
  static let translate = Channel(.translate)
  /// 截图框选、出图、钉图、长截图（帧对不上时各步投票的结果，issue #57）、截图历史
  static let screenshot = Channel(.screenshot)
  static let record = Channel(.record)
  static let notes = Channel(.notes)
  static let reminders = Channel(.reminders)
  static let statusScreen = Channel(.statusScreen)
  static let launchpad = Channel(.launchpad)
  static let dockPreview = Channel(.dockPreview)
  static let finderMenu = Channel(.finderMenu)
  static let keepAwake = Channel(.keepAwake)
  static let bluetoothSnooze = Channel(.bluetoothSnooze)
  static let smoothScroll = Channel(.smoothScroll)
  static let appShortcuts = Channel(.appShortcuts)
  static let keyRemapping = Channel(.keyRemapping)
  static let trackpadGestures = Channel(.trackpadGestures)
  static let transcribe = Channel(.transcribe)
  static let menuBarTidy = Channel(.menuBarTidy)
  static let windowLayout = Channel(.windowLayout)
  /// 刘海岛：每块屏认成什么和它的几何、窗口摆错、正在播放服务
  static let island = Channel(.island)

  /// 枚举值的 case 名，带的值不要（可能是路径、网址：访达右键的「移到某文件夹」「用某 App 打开」）
  static func caseName(_ value: Any) -> String {
    Mirror(reflecting: value).children.first?.label ?? String(describing: value)
  }

  /// 错误只记这个：域和代码（数据库的错误记 SQLite 的原话）。localizedDescription、\(error) 会带文件名和路径
  static func reason(_ error: any Error) -> String {
    if let failure = error as? Database.Failure { return failure.description }
    let error = error as NSError
    return "\(error.domain) \(error.code)"
  }
}

nonisolated enum LocalLog {
  private static let subsystem = Bundle.main.bundleIdentifier ?? "com.yy.kitty-tools.native"
  static let storage = Logger(subsystem: subsystem, category: "storage")
  static let clipboard = Logger(subsystem: subsystem, category: "clipboard")
  /// 系统翻译的模式选择、快捷指令执行、取消及失败原因，不记录翻译正文。
  static let translate = Logger(subsystem: subsystem, category: "translate")
  /// 截图指针合成、钉图编辑及演示画布的状态与失败原因。
  static let capture = Logger(subsystem: subsystem, category: "capture")
  static let record = Logger(subsystem: subsystem, category: "record")
  /// 访达右键（FinderLink）：交给别的 App 打开没成
  static let finder = Logger(subsystem: subsystem, category: "finder")
  /// 应用卸载的扫描范围与废纸篓操作结果。
  static let uninstall = Logger(subsystem: subsystem, category: "uninstall")
  /// 刘海岛（Island）：每块屏认成刘海 / 胶囊 / 系统灵动岛和它的几何（屏幕变了时写一次）
  static let island = Logger(subsystem: subsystem, category: "island")
  /// 公开网址（PublicLinks，issue #78）：谁发来的、认不认、什么语气；提示的字不记
  static let links = Logger(subsystem: subsystem, category: "links")
  /// 刘海岛的正在播放（NowPlaying）：连不上服务、服务说 MediaRemote 不能用
  static let nowPlaying = Logger(subsystem: subsystem, category: "nowplaying")
  /// 全局快捷键（HotKeyCenter）：每次重新注册（几个、哪些没注册上）、停用（issue #27：失效时能看出是没注册上还是停着）
  static let hotkeys = Logger(subsystem: subsystem, category: "hotkeys")
  /// 键位映射插件（KeyRemapping）：读不出 / 存不下规则、系统没收映射（键盘的名字按默认的不公开记）
  static let keyRemapping = Logger(subsystem: subsystem, category: "keyremapping")
  /// 长截图（ScrollCapture）：开始时的帧大小、每一帧对不上时各步投票的结果、结束时的汇总（只有数，没有画面内容；issue #57）
  static let scroll = Logger(subsystem: subsystem, category: "scroll")
  /// 菜单栏收纳（插件，2026-12-09）：白名单开没开成、系统菜单栏进程重启
  static let menuBar = Logger(subsystem: subsystem, category: "menubar")
  /// 浮层（OverlayPanel）：帧被别的东西改了、对回去时的期望和实际（2026-12-09 启动器顶到屏幕最上面，查是谁改的）
  static let panel = Logger(subsystem: subsystem, category: "panel")

  /// 窗口枚举、最近使用跟踪及窗口操作的原始系统错误。
  static let windows = Logger(subsystem: subsystem, category: "windows")
}
