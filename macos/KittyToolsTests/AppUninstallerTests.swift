// 应用卸载用临时 App 包和临时 Library 验证；执行路径把文件移到同一个临时目录内，不碰系统废纸篓。

import AppKit
import Testing

@testable import KittyTools

struct AppUninstallerTests {
  /// 已安装 App、登录配置、系统 helper、残留和相似名字应保留各自的归属。
  @Test func inventoryLinksBackgroundUsingBundleMetadataAndProgram() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Editor", declarations: ["net.editor.helper": "anchor apple generic"])
    let id = try #require(app.bundleID)
    let userAgent = try fixture.plist(
      "LaunchAgents/com.example.editor.plist",
      ["Label": id, "ProgramArguments": [app.id + "/Contents/MacOS/Editor"]])
    let helper = try fixture.file("PrivilegedHelperTools/net.editor.helper")
    let daemon = try fixture.plist(
      "LaunchDaemons/com.shared.bootstrap.plist",
      ["Label": "com.shared.bootstrap", "Program": helper.path])
    let unrelated = try fixture.plist(
      "LaunchDaemons/com.example.editorOther.plist", ["Label": "com.example.editorOther"])
    let orphan = try fixture.plist(
      "LaunchDaemons/party.mihomo.helper.plist", ["Label": "party.mihomo.helper"])
    let orphanHelper = try fixture.file("PrivilegedHelperTools/party.mihomo.helper")
    let locations = ["LaunchAgents", "LaunchDaemons", "PrivilegedHelperTools", "Missing"]
      .map { fixture.library.appending(path: $0) }
    let inventory = UninstallInventory.scanBackground(apps: [app], locations: locations)
    #expect(inventory.unreadable.isEmpty)
    #expect(
      Set(inventory.background.filter { $0.appIDs == [app.id] }.map(\.id))
        == Set([userAgent.path, helper.path, daemon.path]))
    #expect(
      Set(inventory.background.filter { $0.appIDs.isEmpty }.map(\.id))
        == Set([unrelated.path, orphan.path, orphanHelper.path]))
    let preview = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(preview.background.count == 3)
    #expect(preview.background.allSatisfy { !$0.canRemove })
  }

  /// 精确匹配用户文件；相似 ID、共享数据和符号链接都不能进废纸篓。
  @Test func previewOnlySelectsExactUnsharedFiles() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Editor")
    let id = try #require(app.bundleID)
    let preferences = try fixture.file("Preferences/\(id).plist")
    let other = try fixture.file("Caches/\(id).other")
    let link = fixture.library.appending(path: "Caches/\(id)")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [app.url], userLibrary: fixture.library)
    #expect(plan.bundle.canRemove)
    #expect(Set(plan.data.map(\.id)) == [preferences.path, link.path])
    #expect(plan.data.filter(\.canRemove).map(\.id) == [preferences.path])

    let duplicate = try fixture.app("Editor Copy")
    let shared = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [duplicate.url], userLibrary: fixture.library)
    #expect(shared.sharedData)
    #expect(shared.data.allSatisfy { !$0.canRemove })
  }

  /// 主程序失败时保留关联文件；关联文件失败时报告局部结果，未勾选的文件保持原位。
  @Test func removalKeepsUnselectedFilesAndReportsPartialFailures() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Editor")
    let id = try #require(app.bundleID)
    let cache = try fixture.file("Caches/\(id)")
    let settings = try fixture.file("Preferences/\(id).plist")
    let keep = try fixture.file("Logs/\(id)")
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    let rejected = await AppUninstaller.remove(
      plan, selected: [cache.path, settings.path], registeredCopies: []
    ) { url in
      if url.path == app.id { throw CocoaError(.fileWriteNoPermission) }
      Issue.record("主程序失败后不应尝试移动关联文件")
    }
    #expect(rejected.moved.isEmpty)
    #expect(Set(rejected.failed.map(\.id)) == Set([app.id, cache.path, settings.path]))

    let outcome = await AppUninstaller.remove(
      plan, selected: [cache.path, settings.path], registeredCopies: []
    ) { url in
      if url.path == settings.path { throw CocoaError(.fileWriteNoPermission) }
      try FileManager.default.moveItem(
        at: url, to: fixture.trash.appending(path: url.lastPathComponent))
    }
    #expect(outcome.moved.map(\.id) == [app.id, cache.path])
    #expect(outcome.failed.map(\.id) == [settings.path])
    #expect(!FileManager.default.fileExists(atPath: app.id))
    #expect(FileManager.default.fileExists(atPath: settings.path))
    #expect(FileManager.default.fileExists(atPath: keep.path))
  }

  /// 预览后的替换不能越过授权，运行中的 Kitty Tools 也不能作为卸载目标。
  @Test func replacementAndCurrentAppAreProtected() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Editor")
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    try FileManager.default.moveItem(at: app.url, to: fixture.trash.appending(path: "Original.app"))
    _ = try fixture.app("Editor")
    let result = await AppUninstaller.remove(plan, selected: [], registeredCopies: []) { _ in
      Issue.record("替换后的包不应移入废纸篓")
    }
    #expect(result.moved.isEmpty && result.failed.map(\.id) == [app.id])
    #expect(!AppUninstaller.App(item: app.item, ownBundleID: app.bundleID).canRemove)
  }

  /// 已卸载应用的设置、缓存和后台任务按 ID 合并，系统、共享和在用应用排除。
  @Test func residualScanGroupsFilesAndExcludesActiveOwners() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Installed Editor")
    let active = try #require(app.bundleID)
    let old = "com.example.oldeditor"
    let preferences = try fixture.file("Preferences/\(old).plist")
    let cookies = try fixture.file("HTTPStorages/\(old).binarycookies")
    let cache = fixture.library.appending(path: "Caches/\(old)")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let alias = fixture.library.appending(path: "Caches/\(old).addon")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: cache)
    let helper = try fixture.file("PrivilegedHelperTools/\(old).helper")
    let missing = try fixture.plist(
      "LaunchAgents/org.example.removed.plist",
      [
        "Label": "org.example.removed",
        "Program": fixture.root.path + "/Removed.app/Contents/MacOS/Removed",
      ])
    let unrelated = try fixture.plist(
      "LaunchAgents/org.example.cli.plist",
      ["Label": "org.example.cli", "Program": "/usr/bin/true"])
    for id in [
      active.lowercased(), active + ".child", "org.example.running", "org.example.external",
      "org.example.external.helper", "com.apple.system-test", "group.example.shared", "Readme",
    ] {
      _ = try fixture.file("Preferences/\(id).plist")
    }
    let locations = ["LaunchAgents", "PrivilegedHelperTools"].map {
      fixture.library.appending(path: $0)
    }
    let inventory = UninstallInventory.scanBackground(apps: [app], locations: locations)
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: ["org.example.running"], userLibrary: fixture.library,
      registered: { $0 == "org.example.external" }, applicationRoots: [fixture.root.path])
    let groups = Dictionary(uniqueKeysWithValues: scan.groups.map { ($0.id, $0) })
    #expect(scan.unreadable.isEmpty)
    #expect(Set(groups.keys) == [old, "org.example.removed"])
    #expect(
      Set(groups[old]?.data.map(\.id) ?? [])
        == Set([preferences.path, cookies.path, cache.path, alias.path]))
    #expect(groups[old]?.background.map(\.id) == [helper.path])
    #expect(groups[old]?.data.first { $0.id == alias.path }?.canRemove == false)
    #expect(groups["org.example.removed"]?.background.map(\.id) == [missing.path])
    #expect(!scan.groups.flatMap(\.background).contains { $0.id == unrelated.path })
    let allActive = await UninstallResidues.scan(
      inventory, runningIDs: ["org.example.running", old, "org.example.removed"],
      userLibrary: fixture.library,
      registered: { $0 == "org.example.external" }, applicationRoots: [fixture.root.path])
    #expect(allActive.groups.isEmpty && allActive.unreadable.isEmpty)
  }

  /// 残留清理只移动勾选的数据，App 重新安装后阻断移动，后台文件仅供定位。
  @Test func residualCleanupRechecksOwnershipAndSelectedFiles() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.example.removed"
    let preferences = try fixture.file("Preferences/\(id).plist")
    let cookies = try fixture.file("HTTPStorages/\(id).binarycookies")
    let helper = try fixture.file("PrivilegedHelperTools/\(id).helper")
    let group = UninstallResidues.Group(
      id: id,
      data: [
        .init(url: preferences, kind: .settings, identity: .init(preferences)),
        .init(url: cookies, kind: .cache, identity: .init(cookies)),
      ], background: [.init(url: helper, kind: .helper, identity: .init(helper))])
    let selected: Set<String> = [preferences.path, helper.path]
    let blocked = await UninstallResidues.remove(
      group, selected: selected, runningIDs: [], installedIDs: { [] }, registered: { $0 == id },
      recycle: { _ in Issue.record("重新安装后不应移动任何文件") })
    #expect(blocked.moved.isEmpty && blocked.failed.map(\.id) == [preferences.path])
    let cleared = await UninstallResidues.remove(
      group, selected: [], runningIDs: [], installedIDs: { [] }, registered: { _ in false },
      recycle: { _ in Issue.record("未勾选时不应移动文件") })
    #expect(cleared.moved.isEmpty && cleared.failed.isEmpty)
    let result = await UninstallResidues.remove(
      group, selected: selected, runningIDs: [], installedIDs: { [] }, registered: { _ in false },
      recycle: { url in
        try FileManager.default.moveItem(
          at: url, to: fixture.trash.appending(path: url.lastPathComponent))
      })
    #expect(result.moved.map(\.id) == [preferences.path] && result.failed.isEmpty)
    #expect(FileManager.default.fileExists(atPath: cookies.path))
    #expect(FileManager.default.fileExists(atPath: helper.path))
  }

  /// Downie、Docker 和已登记的 Logitech 驱动样例不会被当成可清理残留。
  @Test func residueScanProtectsEmbeddedAppsRegisteredDriversAndNonAppData() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let downie = try fixture.app("Downie 4", bundleID: "com.charliemonroe.Downie-4")
    let embedded = "com.charliemonroe.Downie-4-Downie-Extension"
    try fixture.component(in: downie, at: "Contents/PlugIns/Downie Extension.appex", id: embedded)
    let docker = try fixture.app("Docker", bundleID: "com.docker.docker")
    _ = try fixture.directory("Containers/\(embedded)")
    _ = try fixture.directory("Application Support/com.docker.install")
    _ = try fixture.file("Preferences/com.logi.ghub.plist")
    _ = try fixture.file("Preferences/launchpad.system-gesture.test.synthetic.0.plist")
    _ = try fixture.file("Preferences/org.cups.PrintingPrefs.plist")
    let tool = try fixture.directory("Application Support/ai.bloop.vibe-kanban")
    _ = try fixture.file("Preferences/cn.better365.iRightMousePro.plist")
    let ext = try fixture.directory("Application Scripts/cn.better365.iRightMousePro.Extension")
    _ = try fixture.file("Preferences/cn.better365.Cleaner.plist")
    let extensions = AppDataOwnership.registeredExtensions(
      in: """
        --- com.apple.system_extension.driver_extension
        * * QED4VVPZWA com.logi.ghub.audiooverride (1.1.12/1.1.12) Logitech Blue Voice Extension [activated enabled]
        * * QED4VVPZWA com.logi.ghub.hidfilter (1.1.12/1.1.12) Logitech G HUB HID Driver Extension [activated enabled]
        """)
    #expect(Set(extensions) == ["com.logi.ghub.audiooverride", "com.logi.ghub.hidfilter"])
    let inventory = UninstallInventory(apps: [downie, docker], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false },
      systemExtensionIDs: extensions)
    #expect(Set(scan.groups.map(\.id)) == ["cn.better365.iRightMousePro", "cn.better365.Cleaner"])
    #expect(
      scan.groups.first { $0.id == "cn.better365.iRightMousePro" }?.data.map(\.id).contains(
        ext.path) == true)
    #expect(scan.auxiliary.map(\.id) == ["ai.bloop.vibe-kanban"])
    #expect(scan.auxiliary.first?.data.first?.id == tool.path)
    #expect(scan.auxiliary.first?.data.first?.canRemove == false)
  }

  /// 旧清单即使曾把工具缓存标为可删，确认时也必须回绝。
  @Test func removalRechecksAuxiliaryDataAndComponents() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let cacheID = "org.swift.swiftpm"
    let cache = try fixture.directory("Caches/\(cacheID)")
    let identity = try #require(AppUninstaller.Identity(cache))
    let stale = UninstallResidues.Group(
      id: cacheID, data: [.init(url: cache, kind: .cache, identity: identity)])
    let blocked = await UninstallResidues.remove(
      stale, selected: [cache.path], runningIDs: [], installedIDs: { [] },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动工具数据") })
    #expect(blocked.failed.map(\.id) == [cache.path] && blocked.moved.isEmpty)

    let childID = "org.example.orchard.Extension"
    let child = try fixture.directory("Application Scripts/\(childID)")
    let childIdentity = try #require(AppUninstaller.Identity(child))
    let group = UninstallResidues.Group(
      id: "org.example.orchard",
      data: [.init(url: child, kind: .support, identity: childIdentity)])
    let protected = await UninstallResidues.remove(
      group, selected: [child.path], runningIDs: [], installedIDs: { [childID] },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动已安装组件的数据") })
    #expect(protected.failed.map(\.id) == [child.path] && protected.moved.isEmpty)
  }

  /// 按核实的服务别名识别柠檬，并认出 open 指向已缺失的 Synology App。
  @Test func backgroundIdentifiesLemonAndMissingOpenTarget() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let lemon = try fixture.app("Tencent Lemon", bundleID: "com.tencent.Lemon")
    let daemon = try fixture.plist(
      "LaunchDaemons/com.tencent.Lemon.plist",
      [
        "Label": "com.tencent.LemonDaemon",
        "Program": "/Library/Application Support/Lemon/LemonDaemon",
      ])
    let missing = fixture.root.appending(path: "Synology Drive Client.app").path
    let synology = try fixture.plist(
      "LaunchAgents/com.synology.SynologyDrive.plist",
      [
        "Label": "com.synology.SynologyDrive", "ProgramArguments": ["/usr/bin/open", missing],
      ])
    let empty = try fixture.plist("LaunchAgents/com.google.keystone.agent.plist", [:])
    let dirs = ["LaunchAgents", "LaunchDaemons"].map { fixture.library.appending(path: $0) }
    let inventory = UninstallInventory.scanBackground(apps: [lemon], locations: dirs)
    #expect(inventory.background.first { $0.id == daemon.path }?.appIDs == [lemon.id])
    #expect(inventory.background.first { $0.id == synology.path }?.openedApp == missing)
    #expect(inventory.background.first { $0.id == empty.path }?.emptyConfiguration == true)
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false },
      applicationRoots: [fixture.root.path])
    #expect(
      scan.groups.first { $0.id == "com.synology.synologydrive" }?.background.map(\.id) == [
        synology.path
      ])
  }

  /// 对照本机启动配置，RustDesk 的 shell 目标和 Docker 的 socket 别名归到正确的 App。
  @Test func servicesResolveWrappedTargetsAndProductAliases() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let rust = try fixture.app("RustDesk", bundleID: "com.carriez.rustdesk")
    let docker = try fixture.app("Docker", bundleID: "com.docker.docker")
    let chrome = try fixture.app("Google Chrome", bundleID: "com.google.Chrome")
    let rustLabel = "com.carriez.RustDesk_service"
    let agent = try fixture.plist(
      "LaunchDaemons/\(rustLabel).plist",
      [
        "Label": rustLabel,
        "ProgramArguments": ["/bin/sh", "-c", rust.id + "/Contents/MacOS/service"],
      ])
    let socket = try fixture.plist(
      "LaunchDaemons/com.docker.socket.plist",
      [
        "Label": "com.docker.socket", "Program": "/bin/ln",
        "ProgramArguments": [
          "/bin/ln", "-s", "-f", "/Users/demo/.docker/run/docker.sock", "/var/run/docker.sock",
        ],
      ])
    let independent = try fixture.plist(
      "LaunchAgents/watchman.plist",
      [
        "Label": "com.github.facebook.watchman",
        "ProgramArguments": ["/opt/homebrew/bin/watchman", "--foreground"],
      ])
    let updater = try fixture.plist(
      "LaunchAgents/google.plist",
      [
        "Label": "com.google.GoogleUpdater.wake",
        "ProgramArguments": [
          "/Users/demo/Library/Application Support/Google/GoogleUpdater/Current/GoogleUpdater.app/Contents/MacOS/GoogleUpdater",
          "--wake-all",
        ],
      ])
    let nearAlias = try fixture.plist(
      "LaunchAgents/near.plist",
      [
        "Label": "com.docker.sockets", "Program": "/bin/ln",
      ])
    let locations = ["LaunchAgents", "LaunchDaemons"].map { fixture.library.appending(path: $0) }
    let inventory = UninstallInventory.scanBackground(
      apps: [rust, docker, chrome], locations: locations)
    let byPath = Dictionary(uniqueKeysWithValues: inventory.background.map { ($0.id, $0) })

    #expect(byPath[agent.path]?.appIDs == [rust.id])
    #expect(byPath[agent.path]?.targetExecutable == rust.id + "/Contents/MacOS/service")
    #expect(byPath[socket.path]?.appIDs == [docker.id])
    #expect(byPath[nearAlias.path]?.appIDs.isEmpty == true)
    #expect(byPath[independent.path]?.knownService?.name == "Watchman")
    #expect(byPath[independent.path]?.appIDs.isEmpty == true)
    #expect(byPath[updater.path]?.knownService != nil)
    #expect(byPath[updater.path]?.appIDs.isEmpty == true)

    let plan = await AppUninstaller.preview(
      docker, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(plan.background.map(\.id) == [socket.path])
    #expect(plan.background.allSatisfy { !$0.canRemove })
  }

  /// 单个带引号的绝对路径可以核对，复合命令和相似 ID 不能借此归属。
  @Test func shellCommandsAreOnlyAssociatedForSingleExecutablePaths() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Editor Utility")
    let executable = app.id + "/Contents/MacOS/helper"
    let valid = try fixture.plist(
      "LaunchAgents/good.plist",
      [
        "Label": "net.example.good", "ProgramArguments": ["/bin/sh", "-c", "\"\(executable)\""],
      ])
    let complex = try fixture.plist(
      "LaunchAgents/complex.plist",
      [
        "Label": "net.example.complex",
        "ProgramArguments": ["/bin/sh", "-c", "\"\(executable)\"; /usr/bin/true"],
      ])
    let sibling = try fixture.plist(
      "LaunchAgents/sibling.plist",
      [
        "Label": fixture.bundleID + "Other_service", "Program": "/bin/sh",
      ])
    let inventory = UninstallInventory.scanBackground(
      apps: [app], locations: [fixture.library.appending(path: "LaunchAgents")])
    let byPath = Dictionary(uniqueKeysWithValues: inventory.background.map { ($0.id, $0) })
    #expect(byPath[valid.path]?.appIDs == [app.id])
    #expect(byPath[complex.path]?.targetExecutable == "/bin/sh")
    #expect(byPath[complex.path]?.appIDs.isEmpty == true)
    #expect(byPath[sibling.path]?.appIDs.isEmpty == true)
  }

  /// Warp Stable 和 ChatGPT 的应用组名与主程序 ID 不同，按签名声明放回清单并保护共享数据。
  @Test func signedGroupsBelongToTheirInstalledApp() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let warp = try fixture.app("Warp", bundleID: "dev.warp.Warp-Stable")
    let chat = try fixture.app("ChatGPT", bundleID: "com.openai.codex")
    let warpID = "2BBY89MBSN.dev.warp"
    let chatID = "2DC432GLL2.com.openai.sky.CUAService"
    let scripts = try fixture.directory("Application Scripts/\(warpID)")
    let container = try fixture.directory("Group Containers/\(warpID)")
    let chatScripts = try fixture.directory("Application Scripts/\(chatID)")
    _ = try fixture.directory("Application Scripts/4K6FWZU8C4.group.cn.better365")
    let old = try fixture.file("Preferences/org.example.removed.plist")
    let inventory = UninstallInventory(apps: [warp, chat], background: [], unreadable: [])

    let warpPlan = await AppUninstaller.preview(
      warp, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "2BBY89MBSN", groups: [warpID]) })
    #expect(Set(warpPlan.data.map(\.id)) == [scripts.path, container.path])
    #expect(warpPlan.data.allSatisfy { !$0.canRemove && !$0.possibleAssociation })

    let chatPlan = await AppUninstaller.preview(
      chat, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "2DC432GLL2", groups: [chatID]) })
    #expect(chatPlan.data.map(\.id) == [chatScripts.path])
    #expect(chatPlan.data.allSatisfy { !$0.canRemove })

    let residuals = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(residuals.groups.map(\.id) == ["org.example.removed"])
    #expect(residuals.groups.flatMap(\.data).map(\.id) == [old.path])
  }

  /// Parallels 的历史父 ID 要同时匹配 Team ID，并和签名声明的组区分。
  @Test func olderSignedProductNamespaceIsAReadOnlyPossibleMatch() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let appID = "com.parallels.desktop.appstore"
    let app = try fixture.app("Parallels Desktop", bundleID: appID)
    let declared = "4C6364ACXT.com.parallels.desktop.appstore"
    let old = try fixture.directory("Application Scripts/4C6364ACXT.com.parallels.Desktop")
    let exact = try fixture.directory("Application Scripts/\(declared)")
    _ = try fixture.directory("Application Scripts/4K6FWZU8C4.com.parallels.Desktop")
    _ = try fixture.directory("Application Scripts/4C6364ACXT.com.parallels.Other")
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "4C6364ACXT", groups: [declared]) })
    #expect(plan.data.filter(\.possibleAssociation).map(\.id) == [old.path])
    #expect(plan.data.filter { !$0.possibleAssociation }.map(\.id) == [exact.path])
    #expect(plan.data.allSatisfy { !$0.canRemove })
  }

  /// 即使有上一版生成的、带文件身份的旧清单，团队共享脚本也不能移动。
  @Test func staleResiduePreviewCannotMoveSharedData() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "2BBY89MBSN.dev.warp"
    let scripts = try fixture.directory("Application Scripts/\(id)")
    let identity = try #require(AppUninstaller.Identity(scripts))
    let file = AppUninstaller.File(url: scripts, kind: .support, identity: identity)
    let group = UninstallResidues.Group(id: id, data: [file])
    #expect(!file.canRemove)
    let result = await UninstallResidues.remove(
      group, selected: [scripts.path], runningIDs: [], installedIDs: { [] },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动共享脚本") })
    #expect(result.moved.isEmpty && result.failed.map(\.id) == [scripts.path])
    #expect(FileManager.default.fileExists(atPath: scripts.path))
  }

  /// 系统应用的链接与副本走各自路径，单独安装的 Apple 应用仍可卸载。
  @Test func separatesProtectedSystemAppsFromIndependentlyInstalledApps() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let system = URL(filePath: "/System/Applications/Calculator.app")
    let alias = fixture.root.appending(path: "Calculator Alias.app")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: system)
    let calculatorID = "com.apple.calculator"
    let builtIn = AppUninstaller.App(
      item: .init(
        kind: .app, target: alias.path, title: "Calculator", subtitle: "", appBundleID: calculatorID
      ),
      ownBundleID: nil)
    let copy = try fixture.app("Calculator Copy", bundleID: calculatorID)
    let pages = try fixture.app("Pages", bundleID: "com.apple.iWork.Pages")
    let dataVolume = AppUninstaller.App(
      item: .init(
        kind: .app, target: "/System/Volumes/Data/Applications/Synthetic Pages.app",
        title: "Synthetic Pages", subtitle: "", appBundleID: "com.apple.iWork.Pages"),
      ownBundleID: nil)
    let appleSupport = AppUninstaller.App(
      item: .init(
        kind: .app, target: "/Library/Apple/System Helper.app",
        title: "System Helper", subtitle: "", appBundleID: "org.example.systemhelper"),
      ownBundleID: nil)
    let inventory = UninstallInventory(
      apps: [builtIn, copy, pages, dataVolume, appleSupport], background: [], unreadable: [])
    #expect(builtIn.isSystemApplication && !builtIn.canRemove)
    #expect(appleSupport.isSystemApplication && !appleSupport.canRemove)
    #expect(pages.canRemove && !pages.isSystemApplication)
    #expect(dataVolume.canRemove && !dataVolume.isSystemApplication)
    #expect(inventory.systemAppGroups.count == 2)
    #expect(
      inventory.appGroups.first { $0.primary.bundleID == calculatorID }?.primary.id == copy.id)
    #expect(
      inventory.systemAppGroups.first { $0.primary.bundleID == calculatorID }?.primary.id
        == builtIn.id)
    #expect(
      Set(inventory.appGroups.map(\.id)).isDisjoint(with: Set(inventory.systemAppGroups.map(\.id))))
    let plan = await AppUninstaller.preview(
      builtIn, inventory: inventory, registeredCopies: [copy.url], userLibrary: fixture.library)
    #expect(!plan.bundle.canRemove)
  }

  /// 隐藏的历史包和正常安装按 Bundle ID 归入一组，仍能用原路径搜到指定副本。
  @Test func groupsHiddenCopiesUnderTheirInstalledApplication() {
    let installed = listedApp("Stats", version: "3.0.22")
    let first = listedApp(".Stats-yq-before-compact-mini", version: "3.0.17")
    let other = listedApp(".Stats-yq-before-network-spacing-fix", version: "3.0.17")
    let previous = listedApp(".Stats-yq-previous", version: "2.12.12")
    let unrelated = listedApp("Stats Copy", version: "7.0", id: "org.example.stats")
    let noID = listedApp("Stats Import", version: nil, id: nil)
    let inventory = UninstallInventory(
      apps: [first, previous, other, installed, unrelated, noID], background: [], unreadable: [])

    #expect(inventory.apps.count == 6)
    #expect(inventory.appGroups.count == 3)
    let group = inventory.appGroups.first { $0.primary.id == installed.id }
    #expect(group?.copies.map(\.id) == [first.id, other.id, previous.id])
    #expect(group?.copies.allSatisfy { $0.isOlder(than: installed) } == true)
    let search = LauncherMatch.fold(previous.id)
    #expect(!installed.matches(search))
    #expect(group?.matchingCopies(search).map(\.id) == [previous.id])
    #expect(group?.matchingCopies("stats").count == 3)
  }

  /// 版本比较按数字段进行，运行中的当前包只保护自己的物理路径。
  @Test func copyVersionAndRunningIdentityAreIndependent() {
    let installed = listedApp("Stats", version: "3.0.22")
    let old = listedApp(".Stats-old", version: "3.0.9")
    #expect(old.isOlder(than: installed))
    #expect(!listedApp(".Stats-same", version: "3.0.22.0").isOlder(than: installed))
    #expect(!listedApp(".Stats-beta", version: "3.0.1-beta").isOlder(than: installed))
    #expect(!listedApp(".Stats-unknown", version: nil).isOlder(than: installed))
    #expect(!old.matchesRunningCopy(bundleID: installed.bundleID, bundleURL: installed.url))
    #expect(old.matchesRunningCopy(bundleID: installed.bundleID, bundleURL: old.url))
    #expect(old.matchesRunningCopy(bundleID: installed.bundleID, bundleURL: nil))
    #expect(!old.matchesRunningCopy(bundleID: nil, bundleURL: nil))
  }

  /// 从已知元数据构造目录条目，测试不读本机安装。
  private func listedApp(
    _ name: String, version: String?, id: String? = "eu.exelban.Stats"
  ) -> AppUninstaller.App {
    .init(
      item: LauncherItem(
        kind: .app, target: "/Applications/\(name).app", title: name, subtitle: "", appBundleID: id),
      ownBundleID: nil, bundleName: "Stats", version: version)
  }

  /// 验证菜单栏、主界面、启动器跟着插件开关。
  @Test @MainActor func entryPointsFollowThePlugin() {
    var state = LauncherItem.ActionState()
    for enabled in [false, true] {
      state.features = enabled ? [.appUninstaller] : []
      #expect(
        HotKeyAction.visibleSections(enabled: state.features).flatMap(\.actions).contains(
          .appUninstaller) == enabled)
      #expect(StatusMenuLayout.entries(state).contains(.action(.appUninstaller)) == enabled)
      #expect(
        Home.sections(state: state, keys: [:]).flatMap(\.tiles).contains {
          $0.target == .action(.appUninstaller)
        } == enabled)
      #expect(
        LauncherItem.actions(state, caching: false).contains {
          $0.target == LauncherItem.actionID(.appUninstaller)
        } == enabled)
    }
  }

  /// 所有样例只写入本测试自己的临时目录。
  nonisolated private struct Fixture: Sendable {
    let root: URL
    let bundleID: String
    var library: URL { root.appending(path: "Library") }
    var trash: URL { root.appending(path: "Trash") }

    init() throws {
      let identifier = UUID().uuidString
      root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appending(path: "kitty-uninstall-test-\(identifier)")
      bundleID = "com.example.editor.\(identifier)"
      try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
    }

    /// 收走本次创建的测试目录。
    func cleanup() { try? FileManager.default.removeItem(at: root) }

    /// 建一个带可识别 Info.plist 的合成 App。
    func app(
      _ name: String, bundleID customID: String? = nil, declarations: [String: String] = [:]
    ) throws -> AppUninstaller.App {
      let url = root.appending(path: name + ".app")
      let contents = url.appending(path: "Contents")
      try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
      try writePlist(
        [
          "CFBundleIdentifier": customID ?? bundleID, "CFBundlePackageType": "APPL",
          "SMPrivilegedExecutables": declarations,
        ],
        at: contents.appending(path: "Info.plist"))
      return AppUninstaller.App(item: AppCatalog.item(path: url.path), ownBundleID: nil)
    }

    /// 创建应用内嵌组件，保留组件自己的 Bundle ID。
    func component(in app: AppUninstaller.App, at path: String, id: String) throws {
      let contents = app.url.appending(path: path).appending(path: "Contents")
      try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
      try writePlist(
        ["CFBundleIdentifier": id, "CFBundlePackageType": "XPC!"],
        at: contents.appending(path: "Info.plist"))
    }

    /// 创建模拟的 Library 容器或脚本目录。
    func directory(_ relativePath: String) throws -> URL {
      let url = library.appending(path: relativePath)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      return url
    }

    /// 写入可辨别的合成内容。
    func file(_ relativePath: String) throws -> URL {
      let url = library.appending(path: relativePath)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1, 2, 3]).write(to: url)
      return url
    }

    /// 设置测试启动配置的元数据。
    func plist(_ relativePath: String, _ values: [String: Any]) throws -> URL {
      let url = try file(relativePath)
      try writePlist(values, at: url)
      return url
    }

    /// 使用系统 plist 序列化，与扫描端使用的格式一致。
    private func writePlist(_ values: [String: Any], at url: URL) throws {
      try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(
        to: url)
    }
  }
}
