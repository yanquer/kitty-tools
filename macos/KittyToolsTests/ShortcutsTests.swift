// 快捷键界面的纯函数单测：键帽拆分（速查表 / 录制框 / 引导共用）、注册失败原因（-9868 只在只带 ⌥ 时才是系统限制）、
// 速查表 sheet 的高度放得进设置窗、录制时拒绝各 App 通用的编辑键、默认键（输入翻译 ⌥T）、安全输入挡哪些组合（issue #27）、
// 两份系统记录对上才认安全输入的持有者（PR #82）。

import Carbon.HIToolbox
import Foundation
import Synchronization
import Testing

@testable import KittyTools

struct ShortcutsTests {
  @MainActor @Test func leavingShortcutSearchStopsOnlyItsOwnRecorder() {
    let page = SettingsPageSession(appearsActive: true)
    let sheet = SettingsPageSession(appearsActive: true)
    var stops = 0
    page.trackRecording(UUID()) { stops += 10 }
    sheet.trackRecording(UUID()) { stops += 1 }
    sheet.stopRecordings()
    sheet.stopRecordings()
    #expect(stops == 1 && sheet.active && page.active)
    sheet.trackRecording(UUID()) { stops += 1 }
    sheet.pause()
    #expect(stops == 2 && !sheet.active)
  }

  @Test func keyCaps() {
    #expect(KeyCombo.caps("⇧⌘S") == ["⇧", "⌘", "S"])
    #expect(KeyCombo.caps("⌥空格") == ["⌥", "空格"])
    #expect(KeyCombo.caps("⌘1–9") == ["⌘", "1–9"])
    #expect(KeyCombo.caps("⌘-") == ["⌘", "-"])
    #expect(KeyCombo.caps("⌘方向键") == ["⌘", "方向键"])
    #expect(KeyCombo.caps("⌥⇧") == ["⌥", "⇧"])  // 录制中只按着修饰键
    #expect(KeyCombo.caps("Esc") == ["Esc"])
    #expect(KeyCombo.caps("↑↓") == ["↑↓"])
    #expect(KeyCombo.caps("") == [])
  }

  @Test func failureMessages() {
    let optionC = HotKey(keyCode: kVK_ANSI_C, modifiers: optionKey)
    let optionShiftC = HotKey(keyCode: kVK_ANSI_C, modifiers: optionKey | shiftKey)
    let commandShiftI = HotKey(keyCode: kVK_ANSI_I, modifiers: cmdKey | shiftKey)
    let internalError = OSStatus(eventInternalErr)
    #expect(HotKeyCenter.failureMessage(internalError, hotKey: optionC).contains("只带 ⌥"))
    #expect(HotKeyCenter.failureMessage(internalError, hotKey: optionShiftC).contains("只带 ⌥"))
    #expect(!HotKeyCenter.failureMessage(internalError, hotKey: commandShiftI).contains("只带 ⌥"))
    #expect(
      HotKeyCenter.failureMessage(OSStatus(eventHotKeyExistsErr), hotKey: commandShiftI)
        .contains("重复"))
  }

  /// 速查表每组至少一行、组名不重复（ForEach 按组名当 id）
  @Test func cheatSheetGroups() {
    // 功能全开着时的样子（不读宿主 App 的偏好：用户在 Dev 版里关过哪个功能也不影响）
    let all = Set(Feature.allCases)
    let groups = ShortcutsSheet.groups(enabled: all)
    let titles = groups.map(\.id)
    #expect(Set(titles).count == titles.count)
    #expect(groups.allSatisfy { !$0.entries.isEmpty })
    // 每个全局快捷键都出现在速查表里，且只出现一次
    let globals = groups.flatMap(\.globals)
    #expect(
      Set(globals) == Set(HotKeyAction.allCases) && globals.count == HotKeyAction.allCases.count)
    // 快捷键页、速查表里那一行的名字：只有状态屏另写（它的键默认是先选一个状态，设置里改成直进时是进排在最前面的），
    // 别的就是动作名
    #expect(HotKeyAction.statusScreen.rowTitle(statusEntersFirst: false) == "选一个状态进入")
    #expect(HotKeyAction.statusScreen.rowTitle(statusEntersFirst: true) == "进入排在最前面的状态")
    #expect(
      HotKeyAction.allCases.filter { $0 != .statusScreen }.allSatisfy {
        $0.rowTitle(statusEntersFirst: false) == $0.title
          && $0.rowTitle(statusEntersFirst: true) == $0.title
      })
    // 快捷键页的分组同样一个不漏、不重
    let grouped = HotKeyAction.visibleSections(enabled: all).flatMap(\.actions)
    #expect(
      Set(grouped) == Set(HotKeyAction.allCases) && grouped.count == HotKeyAction.allCases.count)
  }

  @Test func chromeHintOncePerBlock() {
    typealias Block = HotKeyCenter.SecureInputBlock
    let chrome = Block(holder: "Chrome", bundleID: "com.google.Chrome", likely: true, pid: 42)
    let shot = HotKey(keyCode: kVK_ANSI_Q, modifiers: optionKey)
    var hint = HotKeyCenter.SecureHint()
    func show(_ block: Block?, _ key: HotKey?, front: String = "editor", option: Bool = false)
      -> Bool
    {
      hint.shouldShow(block, frontID: front, screenshot: key, optionPressed: option)
    }
    #expect(!show(chrome, shot, front: "com.google.Chrome"))
    #expect(!show(Block(holder: "Chrome", bundleID: "com.google.Chrome"), shot))
    #expect(!show(chrome, nil))
    #expect(!show(chrome, shot.secureInputFallback))
    #expect(show(chrome, shot))
    #expect(!show(chrome, shot, option: true))
    #expect(!show(chrome, shot, front: "finder"))
    #expect(!show(nil, shot))
    #expect(show(chrome, shot))
    #expect(!show(nil, shot))
    let browser = Block(holder: "Safari", bundleID: "com.apple.Safari", likely: true)
    #expect(!show(browser, shot))
    #expect(show(browser, shot, option: true))
  }

  @Test func chromeScreenshotNotice() throws {
    let shot = HotKey(keyCode: kVK_ANSI_Q, modifiers: optionKey)
    let alternate = try #require(shot.secureInputFallback)
    var block = HotKeyCenter.SecureInputBlock(
      holder: "Chrome", bundleID: "com.google.Chrome", likely: true,
      fallbacks: ["A", "B", "C", "D", alternate.display])
    var actions: [String] = []
    let notice = AppDelegate.secureInputNotice(
      block, screenshot: shot, canRelease: true, capture: { actions.append("capture") },
      release: { actions.append("release") })
    #expect(notice.title.contains(alternate.display))
    #expect(notice.detail.contains("Chrome"))
    #expect(actions.isEmpty)
    let titles = [String(localized: "立即截图"), String(localized: "帮我关掉")]
    #expect(notice.actions.map(\.title) == titles)
    try #require(notice.actions.first).run()
    #expect(actions == ["capture"])
    try #require(notice.actions.last).run()
    #expect(actions == ["capture", "release"])
    let custom = HotKey(keyCode: kVK_ANSI_R, modifiers: optionKey)
    let customKey = try #require(custom.secureInputFallback)
    block.fallbacks = [customKey.display]
    let changed = AppDelegate.secureInputNotice(
      block, screenshot: custom, canRelease: false, capture: {}, release: {})
    #expect(changed.title.contains(customKey.display))
    #expect(!changed.title.contains(alternate.display))
    block.fallbacks = []
    let unavailable = AppDelegate.secureInputNotice(
      block, screenshot: shot, canRelease: false, capture: {}, release: {})
    #expect(!unavailable.title.contains(alternate.display))
    #expect(!unavailable.detail.contains(alternate.display))
    #expect(unavailable.actions.map(\.title) == [String(localized: "立即截图")])
    let disabled = AppDelegate.secureInputNotice(
      block, screenshot: nil, canRelease: false, capture: {}, release: {})
    #expect(disabled.actions.isEmpty)
  }

  /// ⌘C、⇧⌘Z 这类各 App 通用的键设成全局会在所有 App 里失效：录制时拒绝；⌥C、⌘⇧C 照常能录
  /// 安全输入开着时收不到的：只带 ⌥ / ⌥⇧ 的出字的键（字母、数字、符号；macOS 27.0.1 实测 2026-11-16、11-20）；带 ⌘ / ⌃ 的、
  /// 不出字的键（⌥空格、⌥↩、⌥↓、F 键）、连按两下照常。默认键除了启动器的 ⌥空格全是这种
  @Test func secureInputYields() {
    let yields = { (key: Int, modifiers: Int) in
      HotKey(keyCode: key, modifiers: modifiers).yieldsToSecureInput
    }
    #expect(yields(kVK_ANSI_A, optionKey))
    #expect(yields(kVK_ANSI_A, optionKey | shiftKey))
    #expect(yields(kVK_ANSI_1, optionKey))
    #expect(yields(kVK_ANSI_Slash, optionKey))
    #expect(!yields(kVK_Space, optionKey))
    #expect(!yields(kVK_Return, optionKey))
    #expect(!yields(kVK_DownArrow, optionKey))
    #expect(!yields(kVK_ANSI_A, optionKey | controlKey))
    #expect(!yields(kVK_ANSI_A, optionKey | cmdKey))
    #expect(!yields(kVK_ANSI_A, cmdKey | shiftKey))
    #expect(!yields(kVK_F5, optionKey))
    #expect(!HotKey(doubleTap: .option).yieldsToSecureInput)
    let defaults = HotKeyAction.allCases.compactMap { action in
      action.defaultHotKey.map { (action, $0) }
    }
    #expect(!defaults.isEmpty)
    let yieldsByDefault: Set<HotKeyAction> = [
      .selectionTranslate, .inputTranslate, .screenshotTranslate, .screenshot, .screenshotLastRegion,
      .recognizeText, .screenRecord, .pinClipboard, .shotHistory, .noteCapture,
      .appWindowSwitch, .appWindowSwitchPrevious,
    ]
    for (action, key) in defaults {
      #expect(key.yieldsToSecureInput == yieldsByDefault.contains(action), "\(action)")
    }
    // 录制框的提示跟着同一个判断走
    let optionC = HotKey(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(optionKey))
    let controlOptionC = HotKey(
      keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(optionKey | controlKey))
    for fallback in [true, false] {
      #expect(optionC.secureInputHint(fallback: fallback) != nil)
      #expect(
        HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
          .secureInputHint(fallback: fallback) == nil)
      #expect(controlOptionC.secureInputHint(fallback: fallback) == nil)
    }
    // 开着「输密码时加按 ⌃」时提示写出那时按的组合
    #expect(optionC.secureInputHint(fallback: true)?.contains(controlOptionC.display) == true)
    #expect(optionC.secureInputHint(fallback: false)?.contains(controlOptionC.display) == false)
  }

  /// 输密码时临时改按的组合：只带 ⌥ / ⌥⇧ 的出字的键加 ⌃（⌥C → ⌃⌥C、⌥⇧1 → ⌃⌥⇧1），别的没有；和别的快捷键、和前面要挂的撞了的不挂，
  /// 先后照给的顺序
  @Test func secureInputFallbacks() {
    let key = { (code: Int, modifiers: Int) in
      HotKey(keyCode: UInt32(code), modifiers: UInt32(modifiers))
    }
    #expect(
      key(kVK_ANSI_C, optionKey).secureInputFallback == key(kVK_ANSI_C, optionKey | controlKey))
    #expect(
      key(kVK_ANSI_1, optionKey | shiftKey).secureInputFallback
        == key(kVK_ANSI_1, optionKey | shiftKey | controlKey))
    #expect(key(kVK_Space, optionKey).secureInputFallback == nil)
    #expect(key(kVK_ANSI_C, cmdKey | optionKey).secureInputFallback == nil)
    #expect(HotKey(doubleTap: .option).secureInputFallback == nil)

    let planned = HotKeyCenter.secureInputFallbacks(for: [
      (id: 1, hotKey: key(kVK_ANSI_C, optionKey)),  // ⌃⌥C 被 4 占了：不挂
      (id: 2, hotKey: key(kVK_ANSI_A, optionKey)),  // → ⌃⌥A
      (id: 3, hotKey: key(kVK_Space, optionKey)),  // 不出字，本来就收得到
      (id: 4, hotKey: key(kVK_ANSI_C, optionKey | controlKey)),
      (id: 5, hotKey: key(kVK_ANSI_D, optionKey)),  // → ⌃⌥D
      (id: 6, hotKey: key(kVK_ANSI_D, optionKey)),  // 和 5 一样（另一处设了同一个键）：只挂前面那个
    ])
    #expect(planned.map(\.id) == [2, 5])
    #expect(
      planned.map(\.hotKey) == [
        key(kVK_ANSI_A, optionKey | controlKey), key(kVK_ANSI_D, optionKey | controlKey),
      ])
    #expect(
      HotKeyCenter.secureInputFallbacks(for: [(id: 1, hotKey: key(kVK_Space, optionKey))]).isEmpty)
    // 按 App 停用、让给前台 App 的组合不占回（第七轮体检 E16）
    #expect(
      HotKeyCenter.secureInputFallbacks(
        for: [
          (id: 1, hotKey: key(kVK_ANSI_C, optionKey)), (id: 2, hotKey: key(kVK_ANSI_A, optionKey)),
        ],
        reserved: [key(kVK_ANSI_C, optionKey | controlKey)]
      ).map(\.id) == [2])
  }

  /// 第七轮体检 E13 评审：几方停着热键时，最后一方结束才定要不要重新注册。不遮屏的状态屏（停之前注册着）里开延时截图
  /// （框选停的时候已经停了），框选先结束、状态屏后结束 → 状态屏结束时重新注册；反过来同样；停着时别处要过重新注册的也算
  @Test func nestedSuspensionsResumeOnce() {
    var holds = HotKeyHolds()
    holds.suspend()  // 状态屏：之前注册着
    holds.suspend()  // 框选：之前已经停了
    #expect(holds.resume(wasActive: false) == nil)
    #expect(holds.resume(wasActive: true) == true)
    #expect(holds == HotKeyHolds())
    holds.suspend()  // 框选：之前注册着
    holds.suspend()  // 状态屏：之前已经停了
    #expect(holds.resume(wasActive: true) == nil)
    #expect(holds.resume(wasActive: false) == true)
    // 停之前什么都没注册着：结束时不用重新注册；停着时同步落下了设置：要
    holds.suspend()
    #expect(holds.resume(wasActive: false) == false)
    holds.suspend()
    holds.pending = true
    #expect(holds.resume(wasActive: false) == true)
    // 多 resume 一次不会变成负的
    #expect(holds.resume(wasActive: false) == false)
    #expect(holds.count == 0)
  }

  /// 终端、iTerm2 的「安全键盘输入」会一直开着：不挂「加 ⌃」（E16）；别的照挂
  @Test func terminalsTakeNoFallbacks() {
    typealias Block = HotKeyCenter.SecureInputBlock
    #expect(!Block(holder: "终端", bundleID: "com.apple.Terminal").takesFallbacks)
    #expect(!Block(holder: "iTerm2", bundleID: "com.googlecode.iterm2").takesFallbacks)
    #expect(Block(holder: "Safari", bundleID: "com.apple.Safari").takesFallbacks)
    #expect(Block(holder: nil).takesFallbacks)
  }

  /// 认 IORegistry 当前控制台用户那一条；会话字典那份是前台 App，和它不一样 = 开着它的在后台（likely，写「多半是」）。
  /// IORegistry 那份没有、别的用户、不在控制台都不认
  @Test func secureInputHolderComesFromRegistry() throws {
    typealias Block = HotKeyCenter.SecureInputBlock
    func session(_ pid: Int32?, userID: UInt32 = 501, onConsole: Bool = true) -> [String: Any] {
      var result: [String: Any] = [
        "kCGSSessionUserIDKey": NSNumber(value: userID),
        "kCGSSessionOnConsoleKey": NSNumber(value: onConsole),
      ]
      result["kCGSSessionSecureInputPID"] = pid.map { NSNumber(value: $0) }
      return result
    }

    let lookup = { (session: [String: Any], users: [[String: Any]]) in
      Block.reportedHolder(session: session, consoleUsers: users)
    }
    let frontApp = session(1001)
    let browser = session(2002)
    let otherUser = session(2002, userID: 502)
    let offConsole = session(2002, onConsole: false)
    // 浏览器在前台、在它的密码框里：两份一样
    let typing = try #require(lookup(browser, [browser]))
    #expect(typing.pid == 2002 && !typing.likely)
    // 浏览器留着没关、切到了前台的别的 App（2026-12-11 实测会话字典记成前台的 Claude、IORegistry 记 Chrome）
    let left = try #require(lookup(frontApp, [browser]))
    #expect(left.pid == 2002 && left.likely)
    #expect(lookup(session(nil), [browser])?.likely == true)
    #expect(lookup(frontApp, []) == nil)
    #expect(lookup(browser, [session(nil)]) == nil)
    #expect(lookup(session(0), [session(0)]) == nil)
    #expect(lookup(browser, [otherUser]) == nil)
    #expect(lookup(browser, [offConsole]) == nil)
    #expect(lookup(offConsole, [browser]) == nil)
    #expect(lookup(browser, [otherUser, offConsole, browser])?.pid == 2002)

    // 推断出来的名字写「多半是」，开没开「加 ⌃」都一样
    var sure = Block(holder: "Google Chrome", bundleID: "com.google.Chrome")
    var likely = sure
    likely.likely = true
    #expect(likely.summary.contains("Google Chrome") && likely.summary != sure.summary)
    sure.fallbacks = ["⌃⌥C"]
    likely.fallbacks = ["⌃⌥C"]
    #expect(likely.summary.contains("Google Chrome") && likely.summary != sure.summary)
  }

  /// 后台被留着没关的 15 秒再看，开着它的在前台 3 秒；「输密码时加按 ⌃」的 KVO 属性名就是偏好的键、改了会通知
  /// （临时偏好域，不碰真实偏好；取自 PR #90）
  @Test func secureInputRecheckAndFallbackObservation() throws {
    typealias Block = HotKeyCenter.SecureInputBlock
    #expect(Block(holder: "Google Chrome", likely: true).recheckInterval == .seconds(15))
    #expect(Block(holder: "Google Chrome").recheckInterval == .seconds(3))
    #expect(#keyPath(UserDefaults.hotkeysSecureInputFallback) == Prefs.hotkeysSecureInputFallback)
    let suite = TestDefaults.name("kitty-tests.secure-fallback")
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { TestDefaults.remove(suite) }
    let changes = Mutex(0)
    let observation = defaults.observe(\.hotkeysSecureInputFallback) { _, _ in
      changes.withLock { $0 += 1 }
    }
    defaults.set(false, forKey: Prefs.hotkeysSecureInputFallback)
    #expect(!defaults.hotkeysSecureInputFallback)
    #expect(changes.withLock { $0 } == 1)
    observation.invalidate()
  }

  /// 「帮我关掉」试哪几个：后台被留着的浏览器在前，开着的 1Password 8 / Bitwarden 在后（它们在后台锁定时系统常记成别的
  /// App）；人在浏览器里（不是被留着）、终端开着「安全键盘输入」时不试浏览器 / 什么都不试
  @Test func secureInputReleaseCandidates() {
    typealias Block = HotKeyCenter.SecureInputBlock
    let none: [(pid: pid_t, bundleID: String?)] = []
    let managers: [(pid: pid_t, bundleID: String?)] = [
      (7, "com.bitwarden.desktop"), (8, "com.1password.1password"),
      (9, "com.agilebits.onepassword7"),
      (42, "com.google.Chrome"),
    ]
    let chrome = Block(
      holder: "Google Chrome", bundleID: "com.google.Chrome", likely: true, pid: 42)
    #expect(SecureInputRelease.candidates(chrome, running: none) == [42])
    #expect(SecureInputRelease.candidates(chrome, running: managers) == [42, 7, 8])
    var front = chrome
    front.likely = false
    #expect(SecureInputRelease.candidates(front, running: none).isEmpty)
    #expect(SecureInputRelease.candidates(front, running: managers) == [7, 8])
    var unknown = chrome
    unknown.pid = nil
    #expect(SecureInputRelease.candidates(unknown, running: none).isEmpty)
    let login = Block(
      holder: "loginwindow", bundleID: "com.apple.loginwindow", likely: true, pid: 99)
    #expect(SecureInputRelease.candidates(login, running: managers) == [7, 8])
    let bitwarden = Block(
      holder: "Bitwarden", bundleID: "com.bitwarden.desktop", likely: true, pid: 7)
    #expect(SecureInputRelease.candidates(bitwarden, running: managers) == [7, 8])
    let terminal = Block(holder: "终端", bundleID: "com.apple.Terminal", likely: true, pid: 3)
    #expect(SecureInputRelease.candidates(terminal, running: managers).isEmpty)
  }

  /// 挂着「加 ⌃」时，一句话和悬停说明里写出那时按什么（最多列 4 个）；没挂时照旧
  @Test func secureInputBlockMentionsFallbacks() throws {
    typealias Block = HotKeyCenter.SecureInputBlock
    let plain = Block(holder: "Safari", bundleID: "com.apple.Safari")
    #expect(plain.instead == nil)
    var with = plain
    with.fallbacks = ["⌃⌥C", "⌃⌥A", "⌃⌥D", "⌃⌥T", "⌃⌥S"]
    #expect(with.summary != plain.summary && with.summary.contains("Safari"))
    let instead = try #require(with.instead)
    #expect(instead.contains("⌃⌥T") && !instead.contains("⌃⌥S"))
    #expect(with.explanation.contains(instead))
    // 悬停说明、菜单接在 summary 后面的只有键（summary 已经说了「加按 ⌃」）
    #expect(with.keys == "⌃⌥C ⌃⌥A ⌃⌥D ⌃⌥T …" && plain.keys == nil)
    #expect(!plain.explanation.contains("⌃⌥C"))
  }

  @Test func secureInputAdvice() {
    typealias Block = HotKeyCenter.SecureInputBlock
    let holder = { (id: String?) in Block.Holder(bundleID: id) }
    #expect(holder("com.apple.Terminal") == .terminal)
    #expect(holder("com.googlecode.iterm2") == .iTerm)
    #expect(holder("com.google.Chrome") == .browser)
    #expect(holder("com.google.Chrome.canary") == .browser)
    #expect(holder("com.microsoft.edgemac.Dev") == .browser)
    #expect(holder("company.thebrowser.Browser") == .browser)
    #expect(holder("com.1password.1password") == .onePassword)
    #expect(holder("com.agilebits.onepassword7") == .onePassword)
    #expect(holder("com.apple.loginwindow") == .loginWindow)
    #expect(holder("com.tencent.xinWeChat") == .other)
    #expect(holder(nil) == .other)
    let other = Block(holder: "WeChat", bundleID: "com.tencent.xinWeChat")
    #expect(other.advice.contains("WeChat"))
    #expect(other.summary.contains("WeChat"))
    #expect(other.explanation.contains(other.advice))
    let unknown = Block(holder: nil)
    #expect(unknown.advice != other.advice && !unknown.summary.isEmpty)
    #expect(Block(holder: "终端", bundleID: "com.apple.Terminal").advice != other.advice)
    // 浏览器：在密码框里直接提交后要切到后台再切回来才放掉，关法点名是哪个浏览器
    let chrome = Block(holder: "Google Chrome", bundleID: "com.google.Chrome")
    #expect(chrome.advice.contains("Google Chrome"))
    #expect(Block(holder: nil, bundleID: "com.google.Chrome").advice != chrome.advice)
  }

  @Test func reservedEditKeys() {
    #expect(HotKey(keyCode: kVK_ANSI_C, modifiers: cmdKey).isReservedEditKey)
    #expect(HotKey(keyCode: kVK_ANSI_Z, modifiers: cmdKey | shiftKey).isReservedEditKey)
    #expect(HotKey(keyCode: kVK_ANSI_Grave, modifiers: cmdKey).isReservedEditKey)
    #expect(!HotKey(keyCode: kVK_ANSI_C, modifiers: optionKey).isReservedEditKey)
    #expect(!HotKey(keyCode: kVK_ANSI_C, modifiers: cmdKey | shiftKey).isReservedEditKey)
    #expect(HotKey.reservedEditKeys.count == 12)
  }

  /// 全局默认键沿用用户现有应用的习惯，录屏为 ⌥R；所有默认键有效、互不重复。
  @Test func defaultHotKeys() {
    let expected: [(HotKeyAction, Int, Int)] = [
      (.clipboard, kVK_ANSI_J, cmdKey),
      (.selectionTranslate, kVK_ANSI_A, optionKey),
      (.inputTranslate, kVK_ANSI_F, optionKey),
      (.screenshotTranslate, kVK_ANSI_S, optionKey),
      (.launcher, kVK_Space, optionKey),
      (.screenshot, kVK_ANSI_Q, optionKey),
      (.screenshotLastRegion, kVK_ANSI_X, optionKey),
      (.recognizeText, kVK_ANSI_D, optionKey),
      (.screenRecord, kVK_ANSI_R, optionKey),
      (.pinClipboard, kVK_ANSI_W, optionKey),
      (.shotHistory, kVK_ANSI_E, optionKey),
      (.noteCapture, kVK_ANSI_N, optionKey),
      (.windowSwitch, kVK_Tab, optionKey),
      (.windowSwitchPrevious, kVK_Tab, optionKey | shiftKey),
      (.appWindowSwitch, kVK_ANSI_Grave, optionKey),
      (.appWindowSwitchPrevious, kVK_ANSI_Grave, optionKey | shiftKey),
    ]
    for (action, code, modifiers) in expected {
      let hotKey = HotKey(keyCode: code, modifiers: modifiers)
      #expect(action.defaultHotKey == hotKey)
      #expect(action.resolve { _ in nil } == hotKey)
    }
    let defaults = HotKeyAction.allCases.compactMap(\.defaultHotKey)
    #expect(
      defaults.count == expected.count
        + WindowLayoutAction.allCases.filter { $0.defaultHotKey != nil }.count)
    #expect(Set(defaults).count == defaults.count)
    #expect(defaults.allSatisfy { $0.isUsable })
  }

  /// 新默认键让给用户自己设的组合，已保存的旧键和清除状态照常保留；只用内存里的偏好数据。
  @Test(arguments: [
    HotKeyAction.clipboard, .selectionTranslate, .inputTranslate, .screenshotTranslate, .screenshot,
    .recognizeText, .screenRecord, .pinClipboard, .shotHistory,
  ])
  func defaultYieldsToUserBinding(action: HotKeyAction) throws {
    let hotKey = try #require(action.defaultHotKey)
    let hotKeyData = try JSONEncoder().encode(hotKey)
    var stored: [HotKeyAction: Data] = [:]
    #expect(action.resolve { stored[$0] } == hotKey)
    stored[.translateReplace] = hotKeyData
    #expect(action.resolve { stored[$0] } == nil)
    #expect(HotKeyAction.translateReplace.resolve { stored[$0] } == hotKey)
    stored[action] = hotKeyData
    #expect(action.resolve { stored[$0] } == hotKey)
    // 已保存的键优先，包括用户曾明确保存的旧默认键。
    let oldKey = HotKey(keyCode: kVK_ANSI_T, modifiers: optionKey)
    stored[action] = try JSONEncoder().encode(oldKey)
    #expect(action.resolve { stored[$0] } == oldKey)
    stored[action] = Data()
    #expect(action.resolve { stored[$0] } == nil)
    // 被清除的动作不占默认键
    stored = [.translateReplace: Data()]
    #expect(action.resolve { stored[$0] } == hotKey)
  }

  /// 速查表左栏按设置页分类：和设置侧栏同序、通用排最后，钉图归截图、录屏录音归录制、刘海岛归刘海岛插件（2026-11-13）、「设置」归通用。
  /// 搜索跨类找：空格分开的词都要对上（组名 + 说明 + 按键），词全在组名里的整组列出，别的只留对上的行
  @Test func cheatSheetSectionsAndSearch() throws {
    let groups = ShortcutsSheet.groups(enabled: Set(Feature.allCases))
    #expect(
      ShortcutsSheet.sections(groups) == [
        .clipboard, .launcher, .translate, .screenshot, .record, .notes, .reminders, .statusScreen,
        .launchpad, .windowSwitcher, .keepAwake, .appShortcuts, .transcribe, .menuBarTidy, .windowLayout,
        .island, .presentation, .appUninstaller, .general,
      ])
    #expect(groups.first { $0.title.key == "提醒" }?.page == .reminders)
    func page(_ title: String) -> SettingsPage? { groups.first { $0.title.key == title }?.page }
    #expect(page("钉图") == .screenshot && page("截图 · 框选") == .screenshot)
    #expect(page("录音") == .record && page("系统命令") == .launcher)
    #expect(page("刘海岛") == .island && page("主界面") == .general && page("设置") == .general)

    let pin = ShortcutsSheet.matching(groups, query: "钉")
    let pinGroup = try #require(groups.first { $0.title.key == "钉图" })
    #expect(pin.first { $0.title.key == "钉图" }?.entries == pinGroup.entries)
    #expect(pin.first { $0.title.key == "截图 · 出图" }?.entries.map(\.keys) == [["T"]])
    let menu = ShortcutsSheet.matching(groups, query: "剪贴板 ⌘K")
    #expect(menu.map(\.title.key) == ["剪贴板"])
    #expect(menu.first?.globals.isEmpty == true && menu.first?.entries.count == 1)
    #expect(!ShortcutsSheet.matching(groups, query: "esc").isEmpty)
    #expect(ShortcutsSheet.matching(groups, query: "没有这种键").isEmpty)
    #expect(ShortcutsSheet.matching(groups, query: "  ").count == groups.count)
  }

  /// 速查表 sheet 挂在设置窗工具栏下沿：默认内容 600、最小 460，减去约 52 的工具栏后都放得下，窗口再大也只到 520
  @Test func cheatSheetFitsSettingsWindow() {
    #expect(ShortcutsButton.sheetHeight(available: 600 - 52) <= 600 - 52)
    #expect(ShortcutsButton.sheetHeight(available: 460 - 52) <= 460 - 52)
    #expect(ShortcutsButton.sheetHeight(available: 2000) == 520)
  }
}
