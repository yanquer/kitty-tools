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
    #expect(Set(groups.keys) == [old, old + ".addon", "org.example.removed"])
    #expect(
      Set(groups[old]?.data.map(\.id) ?? []) == Set([preferences.path, cookies.path, cache.path]))
    #expect(groups[old]?.background.map(\.id) == [helper.path])
    #expect(groups[old + ".addon"]?.data.first?.canRemove == false)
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
    func app(_ name: String, declarations: [String: String] = [:]) throws -> AppUninstaller.App {
      let url = root.appending(path: name + ".app")
      let contents = url.appending(path: "Contents")
      try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
      try writePlist(
        [
          "CFBundleIdentifier": bundleID, "CFBundlePackageType": "APPL",
          "SMPrivilegedExecutables": declarations,
        ],
        at: contents.appending(path: "Info.plist"))
      return AppUninstaller.App(item: AppCatalog.item(path: url.path), ownBundleID: nil)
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
