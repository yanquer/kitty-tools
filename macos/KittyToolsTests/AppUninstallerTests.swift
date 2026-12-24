// 应用卸载用临时 App 包和临时 Library 验证；执行路径把文件移到同一个临时目录内，不碰系统废纸篓。

import AppKit
import Testing

@testable import KittyTools

struct AppUninstallerTests {
  /// 全选仅影响当前清单的可选文件，支持从部分选择切换，受保护应用和只读组不开放全选。
  @Test @MainActor func toggleAllRelatedFilesRespectsReviewBoundaries() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Editor")
    let urls = try ["", ".Extension", ".Service"].map {
      try fixture.directory("Application Scripts/" + fixture.bundleID + $0)
    }
    let files = urls.map {
      AppUninstaller.File(url: $0, kind: .support, identity: .init($0), wasEmptyDirectory: true)
    }
    let readOnly = AppUninstaller.File(
      url: fixture.library.appending(path: "Shared"), kind: .groupContainer)
    let background = AppUninstaller.File(
      url: fixture.library.appending(path: "Agent"), kind: .background)
    let group = UninstallResidues.Group(
      id: fixture.bundleID, data: files + [readOnly], background: [background])
    let target = AppUninstallSheet.Target.residue(group)
    let other = UninstallResidues.Group(id: "other", data: [files[2]])
    let visible: [UninstallResidues.Group] = [
      .init(id: "aux", data: [files[0]], isAuxiliary: true),
      .init(id: group.id, data: [files[0], readOnly], background: [background]),
      .init(id: "locked", data: [readOnly]),
      .init(id: "service", background: [background]), other,
    ]
    #expect(AppUninstallerTab.cleanableGroups(visible).map(\.id) == [group.id, other.id])
    #expect(AppUninstallerTab.cleanableGroups([other]).map(\.id) == [other.id])
    let all = Set(urls.map(\.path))
    #expect(target.togglingAll([]) == all)
    #expect(target.togglingAll([urls[0].path]) == all)
    #expect(target.togglingAll(all).isEmpty)
    #expect(
      AppUninstallSheet.Target.residue(.init(id: "protected", data: [readOnly])).selectableIDs
        .isEmpty)
    let bundle = AppUninstaller.File(url: app.url, kind: .app, identity: .init(app.url))
    let installed = AppUninstallSheet.Target.app(
      .init(
        app: app, bundle: bundle, data: group.data, background: group.background, sharedData: false)
    )
    #expect(installed.togglingAll([]) == all)
    #expect(installed.togglingAll(all).isEmpty)
    let locked = AppUninstallSheet.Target.app(
      .init(
        app: app, bundle: .init(url: app.url, kind: .app), data: files, background: [],
        sharedData: true))
    #expect(locked.selectableIDs.isEmpty)
  }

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

  /// 同标识的应用副本共用后台助手，但每份清单按自身携带的助手版本比较。
  @Test func helperVersionsUseSelectedCopyAndMatchingIdentifier() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "net.example.agent"
    let info = ["CFBundleIdentifier": id, "CFBundleShortVersionString": "1.1.0"]
    let helper = try fixture.plist("PrivilegedHelperTools/\(id)/Contents/Info.plist", info)
      .deletingLastPathComponent().deletingLastPathComponent()
    let current = try fixture.app("Current", declarations: [id: "anchor apple generic"])
    let old = try fixture.app("Previous", declarations: [id: "anchor apple generic"])
    let wrong = try fixture.app("Mismatch", declarations: [id: "anchor apple generic"])
    let outside = try fixture.app("Linked", declarations: [id: "anchor apple generic"])
    let path = "Contents/Library/LaunchServices/" + id
    for app in [current, old, wrong] {
      let dir = app.url.appending(path: path + "/Contents")
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      var values = info
      if app.id == current.id { values["CFBundleShortVersionString"] = "1.2.1" }
      if app.id == wrong.id { values["CFBundleIdentifier"] = id + ".other" }
      try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        .write(to: dir.appending(path: "Info.plist"))
    }
    let link = outside.url.appending(path: path)
    try FileManager.default.createDirectory(
      at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
    let inventory = UninstallInventory.scanBackground(
      apps: [current, old, wrong, outside], locations: [helper.deletingLastPathComponent()])
    for app in inventory.apps {
      let plan = await AppUninstaller.preview(
        app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
      let row = try #require(plan.background.first)
      #expect(row.id == helper.path && !row.canRemove)
      if app.id == wrong.id || app.id == outside.id {
        #expect(row.helperVersions == nil)
      } else {
        let versions = try #require(row.helperVersions)
        #expect(versions.installed == "1.1.0")
        #expect(versions.bundled == (app.id == current.id ? "1.2.1" : "1.1.0"))
        #expect(versions.isOlder == (app.id == current.id))
      }
    }
    #expect(!AppUninstaller.HelperVersions(installed: "2.0", bundled: "1.1").isOlder)
    #expect(!AppUninstaller.HelperVersions(installed: "beta", bundled: "1.1").isOlder)
  }

  /// 同名同大小但内容不同的助手不能认作同一文件；多份副本均匹配时不指定唯一副本。
  @Test func installedHelperIdentifiesOnlyUniqueMatchingCopy() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let label = "org.example.service"
    let helper = try fixture.file("PrivilegedHelperTools/\(label)")
    var old = try fixture.app("Previous", declarations: [label: "anchor apple generic"])
    old.version = "2.12.12"
    var current = try fixture.app("Current", declarations: [label: "anchor apple generic"])
    current.version = "3.0.22"
    let other = try fixture.app(
      "Other", bundleID: "net.example.other", declarations: [label: "anchor apple generic"])
    let path = "Contents/Library/LaunchServices/" + label
    for app in [current, old, other] {
      let url = app.url.appending(path: path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(app.id == current.id ? [3, 2, 1] : [1, 2, 3]).write(to: url)
    }
    let inventory = UninstallInventory.scanBackground(
      apps: [current, old, other], locations: [helper.deletingLastPathComponent()])
    let plan = await AppUninstaller.preview(
      current, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(plan.background.first?.matchingHelperApp?.id == old.id)
    #expect(plan.background.first?.canRemove == false)
    try Data([1, 2, 3]).write(to: current.url.appending(path: path))
    let ambiguous = await AppUninstaller.preview(
      current, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(ambiguous.background.first?.matchingHelperApp == nil)
  }

  /// 只有构建号的助手同样可以核对，单边提供发布版本时不混比。
  @Test func helperBuildNumbersRequireMatchingFields() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "net.example.helper"
    let info = ["CFBundleIdentifier": id, "CFBundleVersion": "1.3.2"]
    let helper = try fixture.plist("PrivilegedHelperTools/\(id)/Contents/Info.plist", info)
      .deletingLastPathComponent().deletingLastPathComponent()
    for key in ["CFBundleVersion", "CFBundleShortVersionString"] {
      let host = try fixture.directory(key + ".app")
      _ = try fixture.plist(
        "\(key).app/Contents/Library/LaunchServices/\(id)/Contents/Info.plist",
        ["CFBundleIdentifier": id, key: "1.3.10"])
      let pair = AppUninstaller.HelperVersions.read(helper, in: host)
      if key == "CFBundleVersion" {
        #expect(pair?.isOlder == true)
      } else {
        #expect(pair == nil)
      }
    }
  }

  /// 主包声明的特权助手可能使用独立标识。其同名数据不能在后台已归属时仍作为可删残留。
  @Test func declaredHelperDataIsProtectedAcrossInventoryAndRemoval() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let helper = "net.vendor.ExternalHelper"
    let app = try fixture.app(
      "Host", bundleID: "org.example.host", declarations: [helper: "anchor apple generic"])
    let binary = try fixture.file("PrivilegedHelperTools/\(helper)")
    let prefs = try fixture.file("Preferences/\(helper).plist")
    let cache = try fixture.directory("Caches/\(helper)")
    let unrelated = helper + ".Other"
    _ = try fixture.directory("Caches/\(unrelated)")
    let inventory = UninstallInventory.scanBackground(
      apps: [app], locations: [binary.deletingLastPathComponent()])
    let preview = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(preview.background.map(\.id) == [binary.path])
    #expect(Set(preview.data.map(\.id)) == [prefs.path, cache.path])
    #expect(preview.data.allSatisfy { !$0.canRemove && $0.possibleAssociation })
    let independent = try fixture.app("Other", bundleID: helper)
    let both = UninstallInventory(apps: [app, independent], background: [], unreadable: [])
    let hostPlan = await AppUninstaller.preview(
      app, inventory: both, registeredCopies: [], userLibrary: fixture.library)
    #expect(hostPlan.data.isEmpty)
    let independentPlan = await AppUninstaller.preview(
      independent, inventory: both, registeredCopies: [], userLibrary: fixture.library)
    #expect(Set(independentPlan.data.map(\.id)) == [prefs.path, cache.path])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.map(\.id) == [unrelated])
    let stale = UninstallResidues.Group(
      id: helper.lowercased(), data: [.init(url: prefs, kind: .settings, identity: .init(prefs))])
    let result = await UninstallResidues.remove(
      stale, selected: [prefs.path], runningIDs: [],
      installedEvidence: { AppDataOwnership.installedEvidence([app]) },
      registered: { _ in false }, recycle: { _ in Issue.record("不能移动在用助手的偏好") })
    #expect(result.failed.map(\.id) == [prefs.path])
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
      plan, selected: [cache.path, settings.path], registeredCopies: [],
      installedApps: { [app.item] },
      recycle: { url in
        if url.path == app.id { throw CocoaError(.fileWriteNoPermission) }
        Issue.record("主程序失败后不应尝试移动关联文件")
      })
    #expect(rejected.moved.isEmpty)
    #expect(Set(rejected.failed.map(\.id)) == Set([app.id, cache.path, settings.path]))

    let outcome = await AppUninstaller.remove(
      plan, selected: [cache.path, settings.path], registeredCopies: [],
      installedApps: { [app.item] },
      recycle: { url in
        if url.path == settings.path { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.moveItem(
          at: url, to: fixture.trash.appending(path: url.lastPathComponent))
      })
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
    let result = await AppUninstaller.remove(
      plan, selected: [], registeredCopies: [], installedApps: { [app.item] },
      recycle: { _ in
        Issue.record("替换后的包不应移入废纸篓")
      })
    #expect(result.moved.isEmpty && result.failed.map(\.id) == [app.id])
    #expect(!AppUninstaller.App(item: app.item, ownBundleID: app.bundleID).canRemove)
  }

  /// 清单名称必须来自匹配的包或完整产品标识，不改变原分组或权限。
  @Test func residueNamesRequireExactEvidence() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "org.example.legacy"
    let known = "com.galambalazs.Neo-Noir"
    let near = known + "Pro"
    let prefs = try fixture.file("Preferences/\(id).plist")
    _ = try fixture.directory("Application Scripts/\(known)")
    _ = try fixture.directory("Application Scripts/\(near)")
    let info = try fixture.plist(
      "Old.app/Contents/Info.plist",
      ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleName": "Example Suite"])
    var inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    inventory.incompleteApps = [id: [info.deletingLastPathComponent().deletingLastPathComponent()]]
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    let group = try #require(scan.groups.first { $0.id == id })
    #expect(group.productName == "Example Suite")
    #expect(group.data.filter(\.canRemove).map(\.id) == [prefs.path])
    #expect(scan.groups.first { $0.id == known }?.productName == "Dark Night")
    #expect(scan.groups.first { $0.id == near }?.productName == nil)
    #expect(scan.groups.count == 3)
  }

  /// 对照软件目录、厂商页面和本机元数据核验完整标识，近似域和未核实产品保留原名。
  @Test func verifiedResidueNamesKeepProductBoundaries() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let known = [
      "biz.codespark.xcalendarapp.native.ios": "One Calendar",
      "com.nanshanbei.gtdcalendar": String(localized: "轻历"),
      "cn.better365.Cleaner": "Better365 Cleaner",
      "cn.better365.iRightMousePro": String(localized: "超级右键专业版"),
      "com.tencent.cocraft": String(localized: "腾讯设计 Ardot"),
      "com.dwarvesv.minimalbar": "Hidden Bar",
      "com.macpaw.zh.CleanMyMac4": String(localized: "CleanMyMac X 中文版"),
      "com.nektony.Disk-Expert-SIII": "Disk Expert",
      "com.nektony.Funter-SIII": "Funter",
      "com.nspektor.macos.Calendar-366-II": "Calendar 366 II",
      "com.operasoftware.Opera": "Opera",
      "com.raycast.macos": "Raycast",
      "com.tencent.tenvideo": String(localized: "腾讯视频"),
      "com.youdao.YoudaoDict": String(localized: "网易有道词典"),
      "org.cindori.Sensei": "Sensei",
    ]
    let unknown = [
      "biz.codespark.xcalendarapp.native.iosBeta", "com.nanshanbei.gtdcalendarPro",
      "com.operasoftware.OperaAir", "com.tencent.cocraftBeta", "com.nektony.Funter-SIIIPro",
      "cn.better365.CleanerHelper", "cn.better365.iRightMouse", "com.tencent.mac.tdappdesktop",
    ]
    for id in Array(known.keys) + unknown {
      _ = try fixture.directory("Application Scripts/\(id)")
    }
    let scan = await UninstallResidues.scan(
      .init(apps: [], background: [], unreadable: []), runningIDs: [],
      userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.count == known.count + unknown.count)
    for group in scan.groups {
      #expect(group.productName == known[group.id])
      #expect(group.data.count == 1 && group.data.first?.canRemove == true)
    }
  }

  /// 只剩轻历的登录助手时也能按主包查到产品名，保留空脚本原路径。
  @Test func calendarHelperUsesResolvedProductName() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.nanshanbei.gtdcalendar"
    let script = try fixture.directory("Application Scripts/\(id)-LaunchAtLoginHelper")
    let scan = await UninstallResidues.scan(
      .init(apps: [], background: [], unreadable: []), runningIDs: [],
      userLibrary: fixture.library, registered: { _ in false })
    let group = try #require(scan.groups.first)
    #expect(group.id == id)
    #expect(group.productName == String(localized: "轻历"))
    #expect(group.data.map(\.id) == [script.path])
    #expect(group.data.first?.wasEmptyDirectory == true)
  }

  /// 父应用名称优先于助手，原始标识、空名称和符号链接不能提供额外归属依据。
  @Test func containerDisplayNameMustComeFromMatchingDirectory() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.example.calendar"
    let main = try fixture.directory("Containers/\(id)")
    let helper = try fixture.directory("Containers/\(id).LaunchHelper")
    var group = UninstallResidues.Group(id: id, data: [.init(url: helper, kind: .container)])
    #expect(group.mainContainerName(displayName: { _ in "Helper" }) == nil)
    group.data.append(.init(url: main, kind: .container))
    let title = group.mainContainerName { $0 == main.path ? " Calendar " : "Helper" }
    #expect(title == "Calendar")
    #expect(group.mainContainerName(displayName: { _ in id.uppercased() }) == nil)
    #expect(group.mainContainerName(displayName: { _ in "  " }) == nil)
    try FileManager.default.removeItem(at: main)
    try FileManager.default.createSymbolicLink(at: main, withDestinationURL: helper)
    #expect(group.mainContainerName(displayName: { _ in "Helper" }) == nil)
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
      group, selected: selected, runningIDs: [], installedEvidence: { .init() },
      registered: { $0 == id },
      recycle: { _ in Issue.record("重新安装后不应移动任何文件") })
    #expect(blocked.moved.isEmpty && blocked.failed.map(\.id) == [preferences.path])
    let cleared = await UninstallResidues.remove(
      group, selected: [], runningIDs: [], installedEvidence: { .init() },
      registered: { _ in false },
      recycle: { _ in Issue.record("未勾选时不应移动文件") })
    #expect(cleared.moved.isEmpty && cleared.failed.isEmpty)
    let result = await UninstallResidues.remove(
      group, selected: selected, runningIDs: [], installedEvidence: { .init() },
      registered: { _ in false },
      recycle: { url in
        try FileManager.default.moveItem(
          at: url, to: fixture.trash.appending(path: url.lastPathComponent))
      })
    #expect(result.moved.map(\.id) == [preferences.path] && result.failed.isEmpty)
    #expect(FileManager.default.fileExists(atPath: cookies.path))
    #expect(FileManager.default.fileExists(atPath: helper.path))
  }

  @Test @MainActor func residueBatchContinuesAfterFailures() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let groups = try ["first", "blocked", "denied", "last"].map { name in
      let id = "com.example." + name
      let url = try fixture.file("Preferences/\(id).plist")
      return UninstallResidues.Group(
        id: id, data: [.init(url: url, kind: .settings, identity: .init(url))])
    }
    let result = await AppUninstallerTab.cleanGroups(groups) { group, selected in
      await UninstallResidues.remove(
        group, selected: selected, runningIDs: [groups[1].id], installedEvidence: { .init() },
        registered: { _ in false },
        recycle: { url in
          if url == groups[2].data[0].url { throw CocoaError(.fileWriteNoPermission) }
          try FileManager.default.moveItem(
            at: url, to: fixture.trash.appending(path: url.lastPathComponent))
        })
    }
    #expect(result.moved.map(\.id) == [groups[0].data[0].id, groups[3].data[0].id])
    #expect(result.failed.map(\.id) == [groups[1].data[0].id, groups[2].data[0].id])
    #expect(
      result.failed.allSatisfy {
        !$0.detail.isEmpty && FileManager.default.fileExists(atPath: $0.id)
      })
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
    _ = try fixture.file("Application Support/com.docker.install/sample.bin")
      .deletingLastPathComponent()
    _ = try fixture.file("Preferences/com.logi.ghub.plist")
    _ = try fixture.file("Preferences/launchpad.system-gesture.test.synthetic.0.plist")
    _ = try fixture.file("Preferences/org.cups.PrintingPrefs.plist")
    let tool = try fixture.file("Application Support/ai.bloop.vibe-kanban/sample.bin")
      .deletingLastPathComponent()
    _ = try fixture.file("Preferences/cn.better365.iRightMousePro.plist")
    let ext = try fixture.scriptDirectory("cn.better365.iRightMousePro.Extension")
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

  /// 内嵌组件和核实过的别名随主程序展示，但不能由主程序代删共享数据。
  @Test func previewListsEmbeddedDataWithoutClaimingOtherApps() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Docker", bundleID: "com.docker.docker")
    let widget = "com.example.Widget"
    try fixture.component(in: app, at: "Contents/PlugIns/Widget.appex", id: widget)
    try fixture.component(in: app, at: "Contents/Helpers/Widget.app", id: widget)
    try fixture.component(
      in: app, at: "Contents/Helpers/Shared.app", id: "com.google.GoogleUpdater")
    let script = try fixture.directory("Application Scripts/\(widget)")
    let cookie = try fixture.file("HTTPStorages/\(widget).binarycookies")
    let alias = try fixture.directory("Application Support/com.docker.install")
    _ = try fixture.directory("Caches/com.google.GoogleUpdater")
    _ = try fixture.directory("Containers/\(widget).Other")
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in nil })
    #expect(plan.data.count == 3)
    #expect(Set(plan.data.map(\.id)) == [script.path, cookie.path, alias.path])
    #expect(plan.data.allSatisfy { !$0.canRemove })
    #expect(plan.data.first { $0.id == script.path }?.wasEmptyDirectory == true)
  }

  /// 不同厂商把辅助程序放在不同的包内目录，只有真实内嵌的标识参与预览和残留保护。
  @Test func bundledHelpersInAdditionalLocationsStayWithTheirApp() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Suite", bundleID: "org.example.suite")
    let locations = [
      "Components", "SharedSupport", "MacOS", "Resources", "Applications", "Extensions",
      "Library/SecretsEngine",
    ]
    var expected = Set<String>()
    for (index, location) in locations.enumerated() {
      let id = "net.vendor.Service\(index)"
      let name = location == "Extensions" ? "Service.appex" : "Service.app"
      try fixture.component(in: app, at: "Contents/\(location)/\(name)", id: id)
      let file = try fixture.file("Preferences/\(id).plist")
      expected.insert(file.path)
    }
    let other = try fixture.app("External", bundleID: "net.vendor.External")
    try FileManager.default.createSymbolicLink(
      at: app.url.appending(path: "Contents/Components/External.app"),
      withDestinationURL: other.url)
    _ = try fixture.file("Preferences/net.vendor.External.plist")
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let preview = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in nil })
    #expect(Set(preview.data.map(\.id)) == expected)
    #expect(preview.data.allSatisfy { !$0.canRemove })
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library,
      registered: { _ in false }, groupSigning: { _ in nil })
    #expect(scan.groups.map(\.id) == ["net.vendor.External"])
  }

  /// 产品名目录必须完整匹配且归属唯一。同 ID 副本可以共用，异名同包、链接和近似名称不授权清理。
  @Test func nameOnlyDirectoriesAreUniqueReadOnlyAssociations() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    var app = try fixture.app("Visual Studio Code", bundleID: "com.microsoft.VSCode")
    app.bundleName = "Code"
    var copy = try fixture.app("Previous", bundleID: "com.microsoft.VSCode")
    copy.bundleName = "Code"
    let collision = try fixture.app("Code", bundleID: "org.example.another")
    let support = try fixture.directory("Application Support/code")
    let log = try fixture.directory("Logs/Visual Studio Code")
    _ = try fixture.directory("Application Support/Code Helper")
    _ = try fixture.directory("Application Scripts/Code")
    let caches = try fixture.directory("Caches")
    try FileManager.default.createSymbolicLink(
      at: caches.appending(path: "Code"), withDestinationURL: support)
    let inventory = UninstallInventory(apps: [app, copy], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(Set(plan.data.map(\.id)) == [support.path, log.path])
    #expect(
      plan.data.allSatisfy { $0.possibleAssociation && !$0.canRemove && $0.wasEmptyDirectory })
    let ambiguous = UninstallInventory(apps: [app, collision], background: [], unreadable: [])
    let checked = await AppUninstaller.preview(
      app, inventory: ambiguous, registeredCopies: [], userLibrary: fixture.library)
    #expect(checked.data.map(\.id) == [log.path])
  }

  /// VMware 将菜单 App 直接放在 Contents/Library，辅助 App 再嵌在菜单包内。
  @Test func residueScanProtectsApplicationsDirectlyInBundleLibrary() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let fusion = try fixture.app("VMware Fusion", bundleID: "com.vmware.fusion")
    let menu = "com.vmware.fusionApplicationsMenu"
    let helper = menu + ".helper"
    let start = "com.vmware.fusionStartMenu"
    let components = [
      ("Contents/Library/VMware Fusion Applications Menu.app", menu),
      (
        "Contents/Library/VMware Fusion Applications Menu.app/Contents/Frameworks/Menu Helper.app",
        helper
      ),
      ("Contents/Library/VMware Fusion Start Menu.app", start),
    ]
    for (path, id) in components {
      try fixture.component(in: fusion, at: path, id: id)
    }

    // 指向包外的链接不会给 VMware Fusion 认领别的应用。
    let externalID = "com.example.externaltool"
    let external = try fixture.app("External", bundleID: externalID)
    try FileManager.default.createSymbolicLink(
      at: fusion.url.appending(path: "Contents/Library/External.app"),
      withDestinationURL: external.url)

    let menuPreferences = try fixture.file("Preferences/\(menu).plist")
    let helperPreferences = try fixture.file("Preferences/\(helper).plist")
    let startPreferences = try fixture.file("Preferences/\(start).plist")
    _ = try fixture.file("Preferences/\(externalID).plist")

    let inventory = UninstallInventory(apps: [fusion], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library,
      registered: { _ in false }, groupSigning: { _ in nil })
    #expect(scan.groups.map(\.id) == [externalID])

    let evidence = AppDataOwnership.installedEvidence([fusion], signing: { _ in nil })
    #expect(evidence.bundleIDs.isSuperset(of: Set([menu, helper, start].map { $0.lowercased() })))
    #expect(!evidence.bundleIDs.contains(externalID))
    let staleGroups = [(menu, [menuPreferences, helperPreferences]), (start, [startPreferences])]
    for (id, preferences) in staleGroups {
      let selected = Set(preferences.map(\.path))
      let stale = UninstallResidues.Group(
        id: id,
        data: preferences.map {
          .init(url: $0, kind: .settings, identity: .init($0))
        })
      let outcome = await UninstallResidues.remove(
        stale, selected: selected, runningIDs: [], installedEvidence: { evidence },
        registered: { _ in false }, recycle: { _ in Issue.record("不应移动 VMware 菜单组件的偏好") })
      #expect(outcome.moved.isEmpty)
      #expect(Set(outcome.failed.map(\.id)) == selected)
      #expect(preferences.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }
  }

  /// 使用 OpenJDK macOS Preferences 的路径节点结构识别只读偏好，普通应用配置仍是候选。
  @Test func javaPreferencesAreViewOnlyAndStaleSelectionsAreBlocked() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let javaID = "llm.ai.assistant"
    let java = try fixture.plist(
      "Preferences/\(javaID).plist",
      [
        "/llm/ai/assistant/": ["example": "fixture"],
        "/llm/ai/assistant/settings/": ["number": "1"],
      ])
    let other = try fixture.plist(
      "Preferences/org.example.standard.plist",
      [
        "/org/example/standard/": "normal application preference"
      ])
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library,
      registered: { _ in false }, groupSigning: { _ in nil })
    #expect(scan.groups.flatMap(\.data).map(\.id) == [other.path])
    #expect(scan.auxiliary.map(\.id) == [javaID])
    #expect(scan.auxiliary.first?.data.first?.preferenceKind == .java)
    #expect(scan.auxiliary.first?.data.first?.canRemove == false)

    let old = UninstallResidues.Group(
      id: javaID, data: [.init(url: java, kind: .settings, identity: .init(java))])
    let result = await UninstallResidues.remove(
      old, selected: [java.path], runningIDs: [], installedEvidence: { .init() },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动 Java 偏好") })
    #expect(result.moved.isEmpty && result.failed.map(\.id) == [java.path])
  }

  /// LaunchAtLogin-Legacy 的后缀是明确定义的，能归并已有父项，也能保护已安装父应用。
  @Test func legacyLoginHelperFollowsOnlyItsMatchingParent() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let base = "com.hezongyidev.Bob"
    let helperID = base + "-LaunchAtLoginHelper"
    let main = try fixture.scriptDirectory(base)
    let helper = try fixture.scriptDirectory(helperID)
    _ = try fixture.scriptDirectory("\(helperID)Pro")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let merged = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(Set(merged.groups.map(\.id)) == [base, helperID + "Pro"])
    #expect(
      Set(merged.groups.first { $0.id == base }?.data.map(\.id) ?? []) == [main.path, helper.path])
    let protected = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { $0 == base })
    #expect(protected.groups.map(\.id) == [helperID + "Pro"])

    let old = UninstallResidues.Group(
      id: helperID, data: [.init(url: helper, kind: .support, identity: .init(helper))])
    let result = await UninstallResidues.remove(
      old, selected: [helper.path], runningIDs: [], installedEvidence: { .init(bundleIDs: [base]) },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动已安装应用的登录助手数据") })
    #expect(result.moved.isEmpty && result.failed.map(\.id) == [helper.path])
  }

  /// 外置卷只核对卷根的 Applications，空壳包仅供定位，主程序恢复后保护同标识数据。
  @Test func volumeAppsRequireTheirDeclaredExecutable() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let root = try fixture.directory("Volume")
    let executable = "Volume/Applications/Client.app/Contents/MacOS/Client"
    let id = "org.example.client"
    let info = [
      "CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Client",
    ]
    _ = try fixture.plist("Volume/Applications/Client.app/Contents/Info.plist", info)
    _ = try fixture.plist("Volume/Backup/Other.app/Contents/Info.plist", info)
    _ = try fixture.plist(
      "Volume/Applications/Invalid.app/Contents/Info.plist",
      info.merging(["CFBundleExecutable": "../outside"]) { _, new in new })
    let bundle = root.appending(path: "Applications/Client.app")
    try FileManager.default.createSymbolicLink(
      at: root.appending(path: "Applications/Alias.app"), withDestinationURL: bundle)
    let prefs = try fixture.file("Preferences/\(id).plist")
    let partial = UninstallInventory.volumeApplications(in: [root, root])
    #expect(partial.apps.isEmpty)
    #expect(partial.incomplete[id]?.map(\.path) == [bundle.path])
    var inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    inventory.incompleteApps = partial.incomplete
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    let group = try #require(scan.groups.first { $0.id == id })
    #expect(group.data.filter { $0.kind == .incompleteApp }.map(\.id) == [bundle.path])
    #expect(group.data.filter(\.canRemove).map(\.id) == [prefs.path])
    let binary = try fixture.file(executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    let restored = UninstallInventory.volumeApplications(in: [root, root])
    #expect(restored.incomplete.isEmpty)
    #expect(restored.apps.map(\.target) == [bundle.path])
    let app = AppUninstaller.App(item: try #require(restored.apps.first), ownBundleID: nil)
    let result = await UninstallResidues.remove(
      group, selected: [prefs.path], runningIDs: [],
      installedEvidence: { AppDataOwnership.installedEvidence([app]) },
      registered: { _ in false }, recycle: { _ in Issue.record("主程序恢复后应保留关联数据") })
    #expect(result.failed.map(\.id) == [prefs.path])
  }

  /// 不完整包内的带团队前缀组件仅按真实标识提示关联，不能依靠前缀认领同厂产品或其他助手。
  @Test func incompleteAppKeepsExactEmbeddedHelperDataReadOnly() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.tencent.WeWorkMac"
    let app = try fixture.app("WeCom", bundleID: id)
    let helper = "88L2Q4487U." + id + ".IPCHelper"
    let sibling = "88L2Q4487U." + id + "Pro.IPCHelper"
    try fixture.component(in: app, at: "Contents/Library/LoginItems/Helper.app", id: helper)
    try fixture.component(in: app, at: "Contents/Library/LoginItems/Other.app", id: sibling)
    let container = try fixture.directory("Containers/\(helper)")
    let scripts = try fixture.directory("Application Scripts/\(helper)")
    _ = try fixture.directory("Containers/\(sibling)")
    _ = try fixture.directory("Containers/\(helper).Other")
    let prefs = try fixture.file("Preferences/\(id).plist")
    var inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    inventory.incompleteApps = [id: [app.url]]
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.map(\.id) == [id])
    let group = try #require(scan.groups.first)
    let related = group.data.filter(\.possibleAssociation)
    #expect(Set(related.map(\.id)) == [container.path, scripts.path])
    #expect(related.allSatisfy { $0.wasEmptyDirectory && !$0.canRemove })
    #expect(group.data.filter(\.canRemove).map(\.id) == [prefs.path])
    #expect(group.data.count == 4)
    let active = await UninstallResidues.scan(
      inventory, runningIDs: [helper], userLibrary: fixture.library, registered: { _ in false })
    #expect(active.groups.flatMap(\.data).allSatisfy { !$0.possibleAssociation })
    #expect(active.groups.flatMap(\.data).filter(\.canRemove).map(\.id) == [prefs.path])
  }

  /// 重新安装同一产品后，旧包的组件路径应随旧包转入已安装清单，不能消失或变成可清理项。
  @Test func installedCopyRetainsIncompleteHelperContext() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.tencent.WeWorkMac"
    let old = try fixture.app("Previous", bundleID: id)
    let current = try fixture.app("Current", bundleID: id)
    let helper = "88L2Q4487U." + id + ".IPCHelper"
    try fixture.component(in: old, at: "Contents/Library/LoginItems/Helper.app", id: helper)
    let scripts = try fixture.directory("Application Scripts/\(helper)")
    let container = try fixture.directory("Containers/\(helper)")
    _ = try fixture.directory("Containers/\(helper).Other")
    var inventory = UninstallInventory(apps: [current], background: [], unreadable: [])
    inventory.incompleteApps = [id: [old.url]]
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
    let plan = await AppUninstaller.preview(
      current, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "ABCD123456", groups: []) })
    #expect(Set(plan.data.map(\.id)) == [old.id, scripts.path, container.path])
    #expect(plan.data.filter(\.possibleAssociation).count == 2)
    #expect(plan.data.allSatisfy { !$0.canRemove })
    let signed = await AppUninstaller.preview(
      current, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "ABCD123456", groups: [helper]) })
    #expect(signed.data.filter { $0.id == scripts.path }.count == 1)
    #expect(signed.data.first { $0.id == scripts.path }?.possibleAssociation == false)
  }

  /// 主程序缺失时旧登记不是可用副本，恢复主程序后重新保护同标识数据。
  @Test func registeredCopyRequiresItsDeclaredExecutable() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "org.example.registered"
    let current = try fixture.app("Current", bundleID: id)
    let info = [
      "CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Client",
    ]
    _ = try fixture.plist("External/Client.app/Contents/Info.plist", info)
    let external = fixture.library.appending(path: "External/Client.app")
    let container = try fixture.directory("Containers/\(id)")
    let roots = container.deletingLastPathComponent()
    var partial: [URL] = []
    let broken = UninstallInventory.includingRegisteredApps(
      [], containers: roots, recordIncomplete: { _, url in partial.append(url) },
      registered: { _ in [external, external] })
    #expect(partial.map(\.path) == [external.path])
    #expect(broken.isEmpty)
    #expect(!AppUninstaller.hasOtherCopy(current, in: [external]))
    let binary = try fixture.file("External/Client.app/Contents/MacOS/Client")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    let restored = UninstallInventory.includingRegisteredApps([], containers: roots) { _ in
      [external]
    }
    #expect(restored.map(\.target) == [external.path])
    #expect(AppUninstaller.hasOtherCopy(current, in: [external]))
  }

  /// 常规目录之外的应用必须与容器标识一致，过期路径、内嵌包和重复记录不能进入列表。
  @Test func registeredContainerOwnersMustMatchRealTopLevelApps() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "org.p0deje.Maccy"
    let external = try fixture.app("Maccy", bundleID: id)
    let other = try fixture.app("Other", bundleID: "com.example.other")
    let nested = other.url.appending(path: "Contents/Helpers/Maccy.app")
    try fixture.component(in: other, at: "Contents/Helpers/Maccy.app", id: id)
    let directory = try fixture.directory("Containers/\(id)")
    _ = try fixture.directory("Containers/com.example.other")
    let items = UninstallInventory.includingRegisteredApps(
      [other.item], containers: directory.deletingLastPathComponent()
    ) { query in
      #expect(query == id)
      return [
        other.url, nested, fixture.root.appending(path: "Missing.app"), external.url, external.url,
      ]
    }
    #expect(items.map(\.target) == [other.id, external.id])
  }

  /// 标准目录只扫一层，Unity Hub 版本目录内的编辑器也要参与识别及同包保护。
  @Test func discoversHubEditorsWithoutDuplicatingOrFollowingExternalLinks() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let editors = fixture.root.appending(path: "Unity/Hub/Editor")
    let original = try fixture.app("Unity", bundleID: "com.unity3d.UnityEditor5.x")
    let external = try fixture.app("External", bundleID: "com.unity3d.UnityEditor5.x")
    let path = editors.appending(path: "6000.3.23f1/Unity.app")
    try FileManager.default.createDirectory(
      at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: original.url, to: path)
    let other = editors.appending(path: "Other/Unity.app")
    try FileManager.default.createDirectory(
      at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: other, withDestinationURL: external.url)
    let items = UninstallInventory.includingEditors([original.item], in: [editors, editors])
    #expect(items.map(\.target) == [original.id, path.path])
    #expect(AppUninstaller.hasOtherCopy(original, in: items.map { URL(filePath: $0.target) }))
  }

  /// 深层框架、JBR 和按架构分发的资源包应保护真实组件，不能认领相邻目录中的独立产品。
  @Test func deepHelpersRequireRealPackagesWithinTheirHost() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let wechat = try fixture.app("WeChat", bundleID: "com.tencent.xinWeChat")
    let ide = try fixture.app("GoLand", bundleID: "com.jetbrains.goland")
    let harness = try fixture.app("Harness", bundleID: "com.deepseek.dsh")
    let base = "Contents/Resources/app.asar.unpacked/dsh/node_modules/@deepseek-ai"
    let binary =
      base + "/dsh-cua-macos/native/bin/darwin-arm64/" + String(repeating: "a", count: 64)
    let cases = [
      (
        wechat,
        "Contents/MacOS/WeChatAppEx.app/Contents/Frameworks/WeChatAppEx Framework.framework/Versions/C/Helpers/WeApp.app",
        "com.tencent.flue.WeApp"
      ),
      (
        ide, "Contents/jbr/Contents/Frameworks/cef_server.app/Contents/Frameworks/Helper.app",
        "com.jetbrains.cefserver.helper.gpu"
      ),
      (harness, binary + "/DSH Computer Use.app", "com.deepseek.harness.computer-use"),
      (
        harness, base + "/libreoffice-kit-darwin-arm64/program/LibreOfficeDev.app",
        "org.libreoffice.script"
      ),
    ]
    let inventory = UninstallInventory(
      apps: [wechat, ide, harness], background: [], unreadable: [])
    for (app, path, id) in cases {
      try fixture.component(in: app, at: path, id: id)
      let cache = try fixture.directory("Caches/\(id)")
      let plan = await AppUninstaller.preview(
        app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
        groupSigning: { _ in nil })
      let item = try #require(plan.data.first { $0.id == cache.path })
      #expect(!item.canRemove)
      #expect(item.possibleAssociation == (id == "org.libreoffice.script"))
    }
    let unrelated = "org.example.other"
    try fixture.component(in: harness, at: binary + "/Other.app", id: unrelated)
    _ = try fixture.directory("Caches/\(unrelated)")
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library,
      registered: { _ in false }, groupSigning: { _ in nil })
    #expect(scan.groups.map(\.id) == [unrelated])
  }

  /// 启动程序的路径、可执行性和标识都要匹配，同名 OpenJDK 和包外链接不算 JBR。
  @Test func bundledJavaIdentityRequiresLocalExecutable() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let root = try fixture.directory("IDE.app")
    let id = "com.jetbrains.jbr.java"
    let path = try fixture.file("IDE.app/Contents/jbr/Contents/Home/bin/java")
    #expect(AppDataOwnership.bundledJBRIdentifier(in: root, identifier: { _ in id }) == nil)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
    let found = AppDataOwnership.bundledJBRIdentifier(in: root) { $0 == path.path ? id : nil }
    #expect(found == id)
    let openJDK = AppDataOwnership.bundledJBRIdentifier(in: root) { _ in "net.java.openjdk.java" }
    #expect(openJDK == nil)
    let outside = fixture.root.appending(path: "java")
    try FileManager.default.moveItem(at: path, to: outside)
    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: outside)
    #expect(AppDataOwnership.bundledJBRIdentifier(in: root, identifier: { _ in id }) == nil)
  }

  /// 新旧 JBR 渲染器按实际包分别匹配，不能分给没有该组件的 IDE。
  @Test func sharedRendererSettingsFollowOnlyBundledRenderers() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let host = try fixture.app("IDE", bundleID: "com.jetbrains.goland")
    let other = try fixture.app("Toolbox", bundleID: "com.jetbrains.toolbox")
    let inventory = UninstallInventory(apps: [host, other], background: [], unreadable: [])
    var paths = Set<String>()
    for id in ["org.jcef.jcef.helper.renderer", "com.jetbrains.cefserver.helper.renderer"] {
      try fixture.component(in: host, at: "Contents/jbr/Contents/Frameworks/\(id).app", id: id)
      paths.insert(try fixture.file("Preferences/\(id).plist").path)
    }
    let preview = await AppUninstaller.preview(
      host, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(Set(preview.data.map(\.id)) == paths)
    #expect(preview.data.allSatisfy { $0.possibleAssociation && !$0.canRemove })
    let unrelated = await AppUninstaller.preview(
      other, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(unrelated.data.isEmpty)
  }

  /// Xcode 模拟器及扩展按内嵌包归属；开发工具共用的 Python 仅提示可能关联。
  @Test func xcodeDeveloperToolsStayReadOnlyAndRequireEmbeddedPackages() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let host = try fixture.app("Xcode", bundleID: "com.apple.dt.Xcode")
    let inventory = UninstallInventory(apps: [host], background: [], unreadable: [])
    let simulator = "Contents/Developer/Applications/Simulator.app"
    let simID = "com.apple.iphonesimulator"
    let share = simID + ".ShareExtension"
    let python =
      "Contents/Developer/Library/Frameworks/Python3.framework/Versions/Current/Resources/Python.app"
    let simPrefs = try fixture.file("Preferences/\(simID).plist")
    let container = try fixture.directory("Containers/\(share)")
    let scripts = try fixture.directory("Application Scripts/\(share)")
    let pythonPrefs = try fixture.file("Preferences/com.apple.python3.plist")
    _ = try fixture.directory("Caches/com.apple.python3.Other")
    let before = await AppUninstaller.preview(
      host, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(before.data.isEmpty)
    try fixture.component(in: host, at: simulator, id: simID)
    try fixture.component(in: host, at: simulator + "/Contents/PlugIns/Share.appex", id: share)
    try fixture.component(in: host, at: python, id: "com.apple.python3")
    let plan = await AppUninstaller.preview(
      host, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(
      Set(plan.data.map(\.id)) == [simPrefs.path, container.path, scripts.path, pythonPrefs.path])
    #expect(plan.data.filter(\.possibleAssociation).map(\.id) == [pythonPrefs.path])
    #expect(plan.data.allSatisfy { !$0.canRemove })
    let pythonURL = host.url.appending(path: python)
    let outside = try fixture.app("External Python", bundleID: "com.apple.python3")
    try FileManager.default.removeItem(at: pythonURL)
    try FileManager.default.createSymbolicLink(at: pythonURL, withDestinationURL: outside.url)
    let redirected = await AppUninstaller.preview(
      host, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(!redirected.data.contains { $0.id == pythonPrefs.path })
  }

  /// ChatGPT 在资源子目录内携带服务和客户端，只识别实际存在的包，不推断同前缀的其他产品。
  @Test func computerUseServiceAndClientFollowHost() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let host = try fixture.app("ChatGPT", bundleID: "com.openai.codex")
    let service = "com.openai.sky.CUAService"
    let location = "Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app"
    let inventory = UninstallInventory(apps: [host], background: [], unreadable: [])
    var paths = Set<String>()
    for id in [service, service + ".cli"] {
      paths.insert(try fixture.file("Preferences/\(id).plist").path)
      paths.insert(try fixture.directory("Caches/\(id)").path)
      paths.insert(try fixture.directory("HTTPStorages/\(id)").path)
      paths.insert(try fixture.file("HTTPStorages/\(id).binarycookies").path)
    }
    let sibling = "com.openai.sky.Other"
    _ = try fixture.directory("Caches/\(sibling)")
    let before = await AppUninstaller.preview(
      host, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(before.data.isEmpty)
    try fixture.component(in: host, at: location, id: service)
    try fixture.component(
      in: host, at: location + "/Contents/SharedSupport/SkyComputerUseClient.app",
      id: service + ".cli")
    let preview = await AppUninstaller.preview(
      host, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(Set(preview.data.map(\.id)) == paths)
    #expect(preview.data.count == 8)
    #expect(preview.data.allSatisfy { !$0.canRemove })
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.map(\.id) == [sibling])
    let evidence = AppDataOwnership.installedEvidence([host])
    #expect(evidence.bundleIDs.contains(service.lowercased() + ".cli"))
  }

  /// 本机安装的 Unity Editor 和 ChatGPT，数据目录名都不同于当前包的标识。
  @Test func installedProductsProtectDifferentDataIdentifiers() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let unity = try fixture.app("Unity", bundleID: "com.unity3d.UnityEditor5.x")
    let chat = try fixture.app("ChatGPT", bundleID: "com.openai.codex")
    let cache = try fixture.directory("Caches/com.unity3d.UnityEditor")
    let support = try fixture.file("Application Support/com.openai.chat/sample.bin")
      .deletingLastPathComponent()
    let similar = try fixture.file("Application Support/com.openai.chat.sibling/sample.bin")
      .deletingLastPathComponent()
    let inventory = UninstallInventory(apps: [unity, chat], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.flatMap(\.data).map(\.id) == [similar.path])
    for (app, path) in [(unity, cache), (chat, support)] {
      let plan = await AppUninstaller.preview(
        app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
      #expect(plan.data.map(\.id) == [path.path])
      #expect(plan.data.first?.canRemove == false)
      let stale = UninstallResidues.Group(
        id: path.lastPathComponent, data: [.init(url: path, kind: .support, identity: .init(path))])
      let result = await UninstallResidues.remove(
        stale, selected: [path.path], runningIDs: [],
        installedEvidence: { AppDataOwnership.installedEvidence([app]) },
        registered: { _ in false }, recycle: { _ in Issue.record("不应移动仍有关联的产品数据") })
      #expect(result.failed.map(\.id) == [path.path] && result.moved.isEmpty)
    }
  }

  /// Homebrew 安装的 JADX 使用 io.github.skylot.jadx，空偏好字典无法作为 App 安装记录。
  @Test func commandLineToolAndEmptyPreferenceStayOutOfRemovableGroups() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let cache = try fixture.directory("Caches/io.github.skylot.jadx")
    let support = try fixture.file("Application Support/io.github.skylot.jadx/sample.bin")
      .deletingLastPathComponent()
    let empty = try fixture.plist("Preferences/CQ.Review.example.plist", [:])
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
    #expect(Set(scan.auxiliary.flatMap(\.data).map(\.id)) == [cache.path, support.path])
    #expect(scan.auxiliary.flatMap(\.data).allSatisfy { !$0.canRemove })
    for path in [cache, empty] {
      let row = AppUninstaller.File(
        url: path, kind: path == empty ? .settings : .cache, identity: .init(path))
      let stale = UninstallResidues.Group(
        id: path.deletingPathExtension().lastPathComponent, data: [row])
      let result = await UninstallResidues.remove(
        stale, selected: [path.path], runningIDs: [], installedEvidence: { .init() },
        registered: { _ in false }, recycle: { _ in Issue.record("不应移动工具或空偏好项") })
      #expect(result.moved.isEmpty && result.failed.map(\.id) == [path.path])
    }
  }

  /// 本机的窗口偏好、Unity 项目和播放器偏好都不能单独证明卸载。
  @Test func recognizesWindowOnlyAndUnityPreferencesWithoutHidingAppSettings() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let examples: [(String, [String: Any])] = [
      ("com.jetbrains.AppCode", ["NSWindowAllowsImplicitFullScreen": true]),
      (
        "com.jetbrains.datagrip",
        [
          "NSWindowAllowsImplicitFullScreen": true, "NSNavPanelExpandedSizeForOpenMode": true,
          "NSWindow Frame NSNavPanelAutosaveName": "0 0 10 10",
          "NSOSPLastRootDirectory": Data([1]), "NSNavLastUserSetHideExtensionButtonState": false,
        ]
      ),
      (
        "unity.DefaultCompany.example",
        ["UnityGraphicsQuality": 2, "unity.cloud_userid": "fixture"]
      ),
      ("com.example.--------", ["UnitySelectMonitor": 0, "unity.player_session_count": 1]),
    ]
    for (id, entries) in examples {
      _ = try fixture.plist("Preferences/\(id).plist", entries)
    }
    let mixed = try fixture.plist(
      "Preferences/com.jetbrains.Other.plist",
      [
        "NSWindowAllowsImplicitFullScreen": true, "editorFont": "example",
      ])
    let ordinary = try fixture.plist(
      "Preferences/org.example.Game.plist",
      [
        "UnityGraphicsQuality": 2, "saveSlot": 1,
      ])
    let hidden = try fixture.file("Application Support/org.example.withdata/.hidden")
    _ = try fixture.directory("Application Support/com.example.emptyfolder")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(
      Set(scan.groups.flatMap(\.data).map(\.id)) == [
        mixed.path, ordinary.path, hidden.deletingLastPathComponent().path,
        fixture.library.appending(path: "Application Support/com.example.emptyfolder").path,
      ])
    #expect(Set(scan.auxiliary.map(\.id)) == Set(examples.map { $0.0 }))
    #expect(scan.auxiliary.flatMap(\.data).allSatisfy { !$0.canRemove })
    for (id, _) in examples {
      let url = fixture.library.appending(path: "Preferences/\(id).plist")
      let stale = UninstallResidues.Group(
        id: id, data: [.init(url: url, kind: .settings, identity: .init(url))])
      let outcome = await UninstallResidues.remove(
        stale, selected: [url.path], runningIDs: [], installedEvidence: { .init() },
        registered: { _ in false }, recycle: { _ in Issue.record("不应移动组件或窗口偏好") })
      #expect(outcome.moved.isEmpty && outcome.failed.map(\.id) == [url.path])
    }
  }

  /// Unity 运行时偏好与空目录同组时，只有偏好显示来源且仅供查看。
  @Test func mixedPreferencesKeepTheirSourceAndPermissions() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.example.--------"
    let folder = try fixture.directory("Application Support/\(id)")
    let prefs = try fixture.plist(
      "Preferences/\(id).plist", ["UnitySelectMonitor": 0, "unity.player_session_count": 1])
    _ = try fixture.plist(
      "Preferences/org.example.Window.plist", ["NSNavLastUserSetHideExtensionButtonState": true])
    let scan = await UninstallResidues.scan(
      .init(apps: [], background: [], unreadable: []), runningIDs: [],
      userLibrary: fixture.library, registered: { _ in false })
    let group = try #require(scan.groups.first { $0.id == id })
    #expect(group.data.first { $0.id == prefs.path }?.preferenceKind == .unity)
    #expect(group.data.first { $0.id == folder.path }?.preferenceKind == .ordinary)
    #expect(group.data.filter(\.canRemove).map(\.id) == [folder.path])
    #expect(scan.auxiliary.first?.data.first?.preferenceKind == .windowState)
  }

  /// 同一产品的助手偏好与主包缓存只出现在一张清单中，逐项保留原有权限。
  @Test func readOnlyHelperAndProductCacheStayTogether() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.knollsoft.Rectangle"
    let prefs = try fixture.plist(
      "Preferences/\(id)Launcher.plist", ["NSWindowAllowsImplicitFullScreen": true])
    let cache = try fixture.directory("Caches/\(id)")
    let scan = await UninstallResidues.scan(
      .init(apps: [], background: [], unreadable: []), runningIDs: [],
      userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.auxiliary.isEmpty)
    #expect(scan.groups.map(\.id) == [id])
    let group = try #require(scan.groups.first)
    #expect(group.data.first { $0.id == prefs.path }?.preferenceKind == .windowState)
    #expect(group.data.filter(\.canRemove).map(\.id) == [cache.path])
    let outcome = await UninstallResidues.remove(
      group, selected: [cache.path], runningIDs: [], installedEvidence: { .init() },
      registered: { _ in false },
      recycle: { url in
        try FileManager.default.moveItem(at: url, to: fixture.trash.appending(path: id))
      })
    #expect(outcome.moved.map(\.id) == [cache.path])
    #expect(FileManager.default.fileExists(atPath: prefs.path))
  }

  /// 带下划线的公共组件偏好只认完整域名，不把系统、近似名称和同名目录放进可清理项。
  @Test func knownUnderscorePreferenceDomainsAreViewOnly() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let domains = [
      "com.Breakpad.crash_report_sender", "com.revenuecat.user_defaults",
      "com.amplitude.storage.amplitude-swift-identify-default_instance",
      "com.amplitude.storage.amplitude-swift-storage-default_instance",
    ]
    var expected = Set<String>()
    for id in domains {
      let url = try fixture.plist("Preferences/\(id).plist", ["state": 1])
      expected.insert(url.path)
      _ = try fixture.directory("Caches/\(id)")
      _ = try fixture.plist("Preferences/\(id)Other.plist", ["state": 1])
    }
    _ = try fixture.plist("Preferences/com.apple.Image_Capture.plist", ["state": 1])
    _ = try fixture.plist("Preferences/org.other.user_defaults.plist", ["state": 1])
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
    #expect(Set(scan.auxiliary.flatMap(\.data).map(\.id)) == expected)
    #expect(scan.auxiliary.flatMap(\.data).allSatisfy { !$0.canRemove })
    for id in domains {
      let url = fixture.library.appending(path: "Preferences/\(id).plist")
      let stale = UninstallResidues.Group(
        id: id, data: [.init(url: url, kind: .settings, identity: .init(url))])
      let outcome = await UninstallResidues.remove(
        stale, selected: [url.path], runningIDs: [], installedEvidence: { .init() },
        registered: { _ in false }, recycle: { _ in Issue.record("不能清理公共组件偏好") })
      #expect(outcome.failed.map(\.id) == [url.path])
    }
  }

  /// 同一实例的 Amplitude 存储与识别偏好共用清单，其他实例、无配对和多候选保留原组。
  @Test func amplitudePreferencesRequireUniqueMatchingStorage() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let prefix = "com.amplitude.storage.amplitude-swift-"
    let pairs = [
      ("storage-default_instance", "identify-default_instance"),
      ("abc123", "identify-abc123"),
    ]
    let separate = ["identify-abc1234", "feed", "storage-feed", "identify-feed"]
    _ = try fixture.plist("Preferences/com.amplitude.storage.plist", ["state": 1])
    for suffix in pairs.flatMap({ [$0.0, $0.1] }) + separate {
      _ = try fixture.plist("Preferences/\(prefix)\(suffix).plist", ["state": 1])
    }
    let scan = await UninstallResidues.scan(
      .init(apps: [], background: [], unreadable: []), runningIDs: [],
      userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
    #expect(scan.auxiliary.count == pairs.count + separate.count + 1)
    for (storage, identify) in pairs {
      let group = try #require(scan.auxiliary.first { $0.id == prefix + storage })
      #expect(
        Set(group.data.map { $0.url.lastPathComponent }) == [
          prefix + storage + ".plist", prefix + identify + ".plist",
        ])
      #expect(group.data.allSatisfy { !$0.canRemove })
    }
    for suffix in separate {
      #expect(scan.auxiliary.first { $0.id == prefix + suffix }?.data.count == 1)
    }
  }

  /// Java 域、文件名和已安装 IDE 的产品代码需一致，不用版本号推断独占归属。
  @Test func idePreferencesRequireMatchingProductAndJavaPath() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let host = try fixture.app("RustRover", bundleID: "com.jetbrains.rustrover")
    let other = try fixture.app("GoLand", bundleID: "com.jetbrains.goland")
    let rr = AppUninstaller.App(item: host.item, ownBundleID: nil, buildVersion: "RR-251.29188.74")
    let go = AppUninstaller.App(item: other.item, ownBundleID: nil, buildVersion: "GO-251.1")
    var expected = Set<String>()
    for suffix in ["251", "261", "csat"] {
      let file = try fixture.plist(
        "Preferences/jetbrains.rr.\(suffix).plist", ["/jetbrains/rr/\(suffix)/": ["state": 1]])
      expected.insert(file.path)
    }
    _ = try fixture.plist(
      "Preferences/jetbrains.rr.252.plist", ["/jetbrains/go/252/": ["state": 1]])
    _ = try fixture.plist(
      "Preferences/jetbrains.db.251.plist", ["/jetbrains/db/251/": ["state": 1]])
    let inventory = UninstallInventory(apps: [rr, go], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      rr, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(Set(plan.data.map(\.id)) == expected)
    #expect(
      plan.data.allSatisfy { $0.preferenceKind == .java && $0.possibleAssociation && !$0.canRemove }
    )
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
    #expect(Set(scan.auxiliary.map(\.id)) == ["jetbrains.rr.252", "jetbrains.db.251"])
    let conflict = AppUninstaller.App(item: other.item, ownBundleID: nil, buildVersion: "RR-261.1")
    let ambiguous = UninstallInventory(apps: [rr, conflict], background: [], unreadable: [])
    let blocked = await AppUninstaller.preview(
      rr, inventory: ambiguous, registeredCopies: [], userLibrary: fixture.library)
    #expect(blocked.data.isEmpty)
  }

  /// 已无安装包时，只有 DataGrip 自身的只读偏好和匹配的 DB 节点才能组成一组。
  @Test func dataGripUsesVerifiedJavaPreferenceDomains() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.jetbrains.datagrip"
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let build = try fixture.plist(
      "Preferences/jetbrains.db.251.plist", ["/jetbrains/db/251/": ["key": 1]])
    let feedback = try fixture.plist(
      "Preferences/jetbrains.db.csat.plist", ["/jetbrains/db/csat/": ["key": 1]])
    let first = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(!first.auxiliary.contains { $0.id == id })
    let prefs = try fixture.plist(
      "Preferences/\(id).plist", ["NSWindowAllowsImplicitFullScreen": true])
    _ = try fixture.plist("Preferences/jetbrains.db.252.plist", ["/jetbrains/go/252/": ["key": 1]])
    _ = try fixture.plist(
      "Preferences/jetbrains.dbx.251.plist", ["/jetbrains/dbx/251/": ["key": 1]])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
    #expect(Set(scan.auxiliary.map(\.id)) == [id, "jetbrains.db.252", "jetbrains.dbx.251"])
    let group = try #require(scan.auxiliary.first { $0.id == id })
    #expect(Set(group.data.map(\.id)) == [prefs.path, build.path, feedback.path])
    #expect(group.data.filter { $0.preferenceKind == .java }.count == 2)
    #expect(group.data.allSatisfy { !$0.canRemove })
  }

  /// Microsoft 365 多个产品使用同一个偏好域，只保护共用域，保留其他产品的独立条目。
  @Test func officeSuitePreferencesAreNotAnIndividualApp() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let office = try fixture.plist(
      "Preferences/com.microsoft.office.plist",
      ["OfficeExperiencesAnalyzingContentPreference": true])
    let standalone = try fixture.file("Preferences/com.microsoft.office.other.plist")
    let scan = await UninstallResidues.scan(
      UninstallInventory(apps: [], background: [], unreadable: []), runningIDs: [],
      userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.flatMap(\.data).map(\.id) == [standalone.path])
    #expect(scan.auxiliary.flatMap(\.data).map(\.id) == [office.path])
    #expect(scan.auxiliary.first?.data.first?.canRemove == false)
  }

  /// 只有空目录的应用也要可见。混合清单只移动勾选的空目录，并保护预览后新写入的内容。
  @Test func emptyFoldersAreReviewableAndRecheckedBeforeMoving() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "cn.better365.iRightMousePro"
    let scripts = try fixture.directory("Application Scripts/\(id)")
    let support = try fixture.directory("Application Support/\(id)")
    let standalone = try fixture.directory(
      "Application Scripts/biz.codespark.xcalendarapp.native.ios")
    let prefs = try fixture.file("Preferences/\(id).plist")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(
      Set(scan.groups.flatMap(\.data).map(\.id)) == [
        scripts.path, support.path, standalone.path, prefs.path,
      ])
    let group = try #require(scan.groups.first { $0.id == id })
    let emptyFiles = scan.groups.flatMap(\.data).filter { $0.wasEmptyDirectory }
    #expect(Set(emptyFiles.map(\.id)) == [scripts.path, support.path, standalone.path])
    #expect(emptyFiles.allSatisfy { $0.canRemove })
    let added = try fixture.file("Application Scripts/\(id)/.hidden")
    let result = await UninstallResidues.remove(
      group, selected: [scripts.path, support.path], runningIDs: [],
      installedEvidence: { .init() }, registered: { _ in false },
      recycle: { url in
        try FileManager.default.moveItem(
          at: url, to: fixture.trash.appending(path: url.lastPathComponent))
      })
    #expect(result.moved.map(\.id) == [support.path])
    #expect(result.failed.map(\.id) == [scripts.path])
    #expect(FileManager.default.fileExists(atPath: added.path))
    #expect(FileManager.default.fileExists(atPath: prefs.path))
    #expect(FileManager.default.fileExists(atPath: standalone.path))
  }

  /// 卸载预览中的空缓存也要有标记，取消勾选的目录保留原位。
  @Test func appPreviewRechecksEmptyCacheAfterConfirmation() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Editor")
    let id = try #require(app.bundleID)
    let cache = try fixture.directory("Caches/\(id)")
    let support = try fixture.directory("Application Support/\(id)")
    _ = try fixture.file("Application Support/\(id)/.hidden")
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(plan.data.filter { $0.wasEmptyDirectory }.map(\.id) == [cache.path])
    let written = try fixture.file("Caches/\(id)/new-data")
    let outcome = await AppUninstaller.remove(
      plan, selected: [cache.path], registeredCopies: [], installedApps: { [app.item] },
      recycle: {
        url in
        try FileManager.default.moveItem(
          at: url, to: fixture.trash.appending(path: url.lastPathComponent))
      })
    #expect(outcome.moved.map(\.id) == [app.id])
    #expect(outcome.failed.map(\.id) == [cache.path])
    #expect(FileManager.default.fileExists(atPath: written.path))
    #expect(FileManager.default.fileExists(atPath: support.path))
  }

  /// 服务标签同时命中父产品和独立子产品时，优先使用明确声明，再取最具体的标识。
  @Test func serviceOwnershipUsesDeclarationBeforeLongestBundleID() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let base = "com.example.editor"
    let label = base + ".studio.sync"
    let child = try fixture.app("Studio", bundleID: base + ".studio")
    let parent = try fixture.app("Editor", bundleID: base)
    let owner = try fixture.app(
      "Declared", bundleID: "net.example.host", declarations: [label: "anchor apple generic"])
    _ = try fixture.plist("LaunchAgents/service.plist", ["Label": label])
    let roots = [fixture.library.appending(path: "LaunchAgents")]
    let inferred = UninstallInventory.scanBackground(apps: [child, parent], locations: roots)
    #expect(inferred.background.first?.appIDs == [child.id])
    let declared = UninstallInventory.scanBackground(
      apps: [parent, child, owner], locations: roots)
    #expect(declared.background.first?.appIDs == [owner.id])
  }

  /// 配置与特权程序双向关联时，弱标签不能覆盖程序声明，也不能让共用程序的配置互相认领。
  @Test func helperLinksPreserveSpecificOwners() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let declared = "net.example.shared"
    let host = try fixture.app(
      "Host", bundleID: "org.example.host", declarations: [declared: "anchor apple generic"])
    let other = try fixture.app("Other", bundleID: "org.example.other")
    let helper = try fixture.file("PrivilegedHelperTools/\(declared)")
    let misleading = try fixture.plist(
      "LaunchDaemons/other.plist", ["Label": "org.example.other.old", "Program": helper.path])
    let common = try fixture.file("PrivilegedHelperTools/net.example.common")
    let first = try fixture.plist(
      "LaunchDaemons/first.plist", ["Label": "org.example.host.a", "Program": common.path])
    let second = try fixture.plist(
      "LaunchDaemons/second.plist", ["Label": "org.example.other.b", "Program": common.path])
    let inventory = UninstallInventory.scanBackground(
      apps: [other, host],
      locations: [helper.deletingLastPathComponent(), first.deletingLastPathComponent()])
    let byPath = Dictionary(uniqueKeysWithValues: inventory.background.map { ($0.id, $0.appIDs) })
    #expect(byPath[helper.path] == [host.id])
    #expect(byPath[misleading.path] == [host.id])
    #expect(byPath[common.path] == [host.id, other.id])
    #expect(byPath[first.path] == [host.id])
    #expect(byPath[second.path] == [other.id])
    let preview = await AppUninstaller.preview(
      other, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(Set(preview.background.map(\.id)) == [common.path, second.path])
  }

  /// 无归属线索的启动项应沿用辅助程序最终归属，不再使用已被明确声明排除的标签。
  @Test func unknownAgentUsesResolvedHelperOwner() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let label = "net.example.bootstrap"
    let owner = try fixture.app(
      "Current", bundleID: "org.example.current", declarations: [label: "anchor apple generic"])
    let legacy = try fixture.app("Legacy", bundleID: "org.example.legacy")
    let helper = try fixture.file("PrivilegedHelperTools/org.example.legacy.helper")
    let agent = try fixture.plist(
      "LaunchAgents/start.plist", ["Label": label, "Program": helper.path])
    _ = try fixture.plist(
      "LaunchAgents/check.plist", ["Label": "net.example.check", "Program": helper.path])
    let inventory = UninstallInventory.scanBackground(
      apps: [legacy, owner],
      locations: [agent.deletingLastPathComponent(), helper.deletingLastPathComponent()])
    #expect(inventory.background.count == 3)
    #expect(inventory.background.allSatisfy { $0.appIDs == [owner.id] })
  }

  /// 重新安装后，残留扫描排除的旧版本与登录助手数据应转入主程序预览，保留原路径和只读权限。
  @Test func installedPreviewRetainsKnownProductAliases() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let cases = [
      ("Cleaner", "com.nektony.App-Cleaner-SIII", "com.nektony.App-Cleaner-SII"),
      ("Suite", "com.nektony.MacCleaner-PRO-SII", "com.nektony.MacCleanerProCommon"),
      ("Rectangle", "com.knollsoft.Rectangle", "com.knollsoft.RectangleLauncher"),
      ("Bob", "com.hezongyidev.Bob", "com.hezongyidev.Bob-LaunchAtLoginHelper"),
    ]
    for (name, id, related) in cases {
      let app = try fixture.app(name, bundleID: id)
      let url = try fixture.file("Preferences/\(related).plist")
      _ = try fixture.file("Preferences/\(related)Pro.plist")
      let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
      let scan = await UninstallResidues.scan(
        inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
      #expect(!scan.groups.flatMap(\.data).contains { $0.id == url.path })
      let plan = await AppUninstaller.preview(
        app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
      #expect(plan.data.map(\.id) == [url.path])
      #expect(plan.data.first?.possibleAssociation == true)
      #expect(plan.data.first?.canRemove == false)
    }
  }

  /// 两个相同 ID 的副本共存时，服务明确引用的包优先于标签推断。
  @Test func exactServiceTargetWinsOverDuplicateBundleIDs() throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let current = try fixture.app("Editor")
    let backup = try fixture.app(".Editor-backup")
    let label = fixture.bundleID + ".helper"
    _ = try fixture.plist(
      "LaunchAgents/\(label).plist",
      [
        "Label": label, "Program": current.id + "/Contents/MacOS/Editor",
      ])
    let inventory = UninstallInventory.scanBackground(
      apps: [current, backup], locations: [fixture.library.appending(path: "LaunchAgents")])
    #expect(inventory.background.first?.appIDs == [current.id])
  }

  /// MacCleaner Pro 的共用偏好与助手属于同一产品，App Cleaner 是另一款产品。
  @Test func suiteHelpersMatchAcrossVersionsWithoutClaimingOtherApps() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let main = "com.nektony.MacCleaner-PRO-SIII"
    let helper = "com.nektony.MacCleaner-PRO-Helper"
    let common = "com.nektony.MacCleanerProCommon"
    let other = "com.nektony.App-Cleaner"
    for id in [helper, common, other + "-SII"] { _ = try fixture.file("Preferences/\(id).plist") }
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.count == 2)
    #expect(scan.groups.first { $0.id == "com.nektony.MacCleaner-PRO" }?.data.count == 2)
    let active = await UninstallResidues.scan(
      inventory, runningIDs: ["com.nektony.MacCleaner-PRO-SII"], userLibrary: fixture.library,
      registered: { _ in false })
    #expect(active.groups.map(\.id) == [other])
    let external = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { $0 == main })
    #expect(external.groups.map(\.id) == [other])
  }

  /// App Cleaner 两代数据合并展示，另一代仍在运行或重新安装时保护原路径。
  @Test func appCleanerVersionsShareOwnership() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let product = "com.nektony.App-Cleaner"
    let old = product + "-SII"
    let new = product + "-SIII"
    let prefs = try fixture.file("Preferences/\(old).plist")
    let scripts = try fixture.directory("Application Scripts/\(new)")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.map(\.id) == [product])
    let group = try #require(scan.groups.first { $0.id == product })
    #expect(Set(group.data.map(\.id)) == [prefs.path, scripts.path])
    #expect(group.data.first { $0.id == scripts.path }?.wasEmptyDirectory == true)
    let active = await UninstallResidues.scan(
      inventory, runningIDs: [new], userLibrary: fixture.library, registered: { _ in false })
    #expect(active.groups.isEmpty)
    let result = await UninstallResidues.remove(
      group, selected: [scripts.path], runningIDs: [], installedEvidence: { .init() },
      registered: { $0 == old }, recycle: { _ in Issue.record("旧版仍在使用") })
    #expect(result.failed.count == 1)
  }

  /// 以本机登录项登记和已知产品的辅助程序标识验证归组，避免合并同厂的其他产品。
  @Test func productHelpersShareTheOwnersGroupAndProtection() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let products = [
      ("com.knollsoft.Rectangle", ["com.knollsoft.Rectangle", "com.knollsoft.RectangleLauncher"]),
      (
        "com.surteesstudios.Bartender",
        [
          "com.surteesstudios.Bartender",
          "com.surteesstudios.BartenderStartAtLoginHelper",
          "com.surteesstudios.Bartender5StartAtLoginHelper",
        ]
      ),
      ("com.logi.optionsplus", ["com.logi.cp-dev-mgr", "com.logi.optionsplus.logivoice"]),
      ("com.samsung.magician", ["com.samsung.magician.8.0", "com.samsung.magiciansvc"]),
    ]
    for (_, identifiers) in products {
      for id in identifiers { _ = try fixture.file("Preferences/\(id).plist") }
    }
    let unrelated = "com.knollsoft.RectangleLauncherPro"
    _ = try fixture.file("Preferences/\(unrelated).plist")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.count == products.count + 1)
    for (owner, identifiers) in products {
      let group = try #require(scan.groups.first { $0.id == owner })
      #expect(
        Set(group.data.map { $0.url.lastPathComponent }) == Set(identifiers.map { $0 + ".plist" }))
      #expect(group.data.allSatisfy { $0.canRemove })
    }
    let filtered = await UninstallResidues.scan(
      inventory, runningIDs: products.map { $0.0 }, userLibrary: fixture.library,
      registered: { _ in false })
    #expect(filtered.groups.map(\.id) == [unrelated])
  }

  /// 即使只剩助手或旧版本的下级组件，也按完整分段核对主程序及其他版本。
  @Test func nestedHelperDataUsesProductOwnership() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let product = "com.nektony.App-Cleaner"
    let child = product + "-SII.FinderSync"
    let current = product + "-SIII"
    let script = try fixture.directory("Application Scripts/\(child)")
    let prefs = try fixture.file("Preferences/\(current).plist")
    let unrelated = product + "-SIIPro.FinderSync"
    _ = try fixture.directory("Containers/\(unrelated)")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(Set(scan.groups.map(\.id)) == [product, unrelated])
    let group = try #require(scan.groups.first { $0.id == product })
    #expect(Set(group.data.map(\.id)) == [script.path, prefs.path])
    let installed = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { $0 == current })
    #expect(installed.groups.map(\.id) == [unrelated])
    let running = await UninstallResidues.scan(
      inventory, runningIDs: [current + ".Helper"], userLibrary: fixture.library,
      registered: { _ in false })
    #expect(running.groups.map(\.id) == [unrelated])
  }

  /// 应用在标准目录之外重新登记后，即使旧清单只有助手也要阻止移动。
  @Test func staleHelperRechecksLaunchServicesOwner() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    for (helper, owner) in [
      ("com.knollsoft.RectangleLauncher", "com.knollsoft.Rectangle"),
      ("com.knollsoft.RectangleLauncher.Widget", "com.knollsoft.Rectangle"),
      ("com.example.Editor-LaunchAtLoginHelper.Agent", "com.example.Editor"),
      ("com.nektony.App-Cleaner-SII.FinderSync", "com.nektony.App-Cleaner-SIII"),
      ("com.example.Editor-LaunchAtLoginHelper", "com.example.Editor"),
    ] {
      let path = try fixture.scriptDirectory(helper)
      let identity = try #require(AppUninstaller.Identity(path))
      let stale = UninstallResidues.Group(
        id: helper, data: [.init(url: path, kind: .support, identity: identity)])
      let result = await UninstallResidues.remove(
        stale, selected: [path.path], runningIDs: [], installedEvidence: { .init() },
        registered: { $0 == owner }, recycle: { _ in Issue.record("已重新登记的主程序仍需保护助手数据") })
      #expect(result.moved.isEmpty && result.failed.map(\.id) == [path.path])
    }
  }

  /// Keystone 的空占位文件只留在后台核对，其偏好属于更新组件。
  @Test func emptyBackgroundConfigurationDoesNotClaimOwnershipOrJoinResidues() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.google.Keystone.Agent"
    let agent = try fixture.plist("LaunchAgents/\(id).plist", [:])
    let prefs = try fixture.plist("Preferences/\(id).plist", ["checkInterval": 1800])
    let app = try fixture.app("Example", bundleID: id)
    let locations = [fixture.library.appending(path: "LaunchAgents")]
    let installed = UninstallInventory.scanBackground(apps: [app], locations: locations)
    #expect(installed.background.first?.emptyConfiguration == true)
    #expect(installed.background.first?.appIDs.isEmpty == true)
    let inventory = UninstallInventory.scanBackground(apps: [], locations: locations)
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
    #expect(scan.auxiliary.first?.data.map(\.id) == [prefs.path])
    #expect(scan.auxiliary.first?.background.isEmpty == true)
    #expect(inventory.background.first?.id == agent.path)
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
      stale, selected: [cache.path], runningIDs: [], installedEvidence: { .init() },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动工具数据") })
    #expect(blocked.failed.map(\.id) == [cache.path] && blocked.moved.isEmpty)

    let childID = "org.example.orchard.Extension"
    let child = try fixture.scriptDirectory(childID)
    let childIdentity = try #require(AppUninstaller.Identity(child))
    let group = UninstallResidues.Group(
      id: "org.example.orchard",
      data: [.init(url: child, kind: .support, identity: childIdentity)])
    let protected = await UninstallResidues.remove(
      group, selected: [child.path], runningIDs: [],
      installedEvidence: { .init(bundleIDs: [childID]) },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动已安装组件的数据") })
    #expect(protected.failed.map(\.id) == [child.path] && protected.moved.isEmpty)
  }

  /// Synology Drive 的主包沿用 CloudStationUI，启动配置、访达扩展与历史清单都要核对主包。
  @Test func synologyFinderDataFollowsCloudStationOwner() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let owner = "com.synology.CloudStationUI"
    let app = try fixture.app("SynologyDrive", bundleID: owner)
    let id = "com.synology.SynologyDrive.FinderHelper"
    let script = try fixture.directory("Application Scripts/\(id)")
    let container = try fixture.directory("Containers/\(id).FinderSync")
    _ = try fixture.directory("Containers/com.synology.Other")
    let discovered = UninstallInventory.includingRegisteredApps(
      [], containers: container.deletingLastPathComponent()
    ) { $0 == owner ? [app.url] : [] }
    #expect(discovered.map(\.target) == [app.id])
    let label = "com.synology.SynologyDrive"
    let target = fixture.root.appending(path: "Synology Drive Client.app").path
    let agent = try fixture.plist(
      "LaunchAgents/\(label).plist",
      ["Label": label, "ProgramArguments": ["/usr/bin/open", target]])
    let inventory = UninstallInventory.scanBackground(
      apps: [app], locations: [agent.deletingLastPathComponent()])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(plan.background.map(\.id) == [agent.path])
    #expect(plan.background.first?.missingLaunchTarget == target)
    #expect(Set(plan.data.map(\.id)) == [script.path, container.path])
    #expect(plan.data.allSatisfy { !$0.canRemove })
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.map(\.id) == ["com.synology.Other"])
    let stale = UninstallResidues.Group(
      id: id, data: [.init(url: script, kind: .support, identity: .init(script))])
    let result = await UninstallResidues.remove(
      stale, selected: [script.path], runningIDs: [], installedEvidence: { .init() },
      registered: { $0 == owner }, recycle: { _ in Issue.record("应保护已登记的 Synology Drive") })
    #expect(result.failed.count == 1)
  }

  /// 两段式标识须有真实容器，不能将普通目录或测试域当成应用。
  @Test func shortBundleIDsNeedContainerEvidence() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "minhnh.WallCal"
    let container = try fixture.directory("Containers/\(id)")
    let script = try fixture.directory("Application Scripts/\(id)")
    _ = try fixture.directory("Application Scripts/unknown.Tool")
    _ = try fixture.directory("Caches/io.sentry")
    _ = try fixture.file("Preferences/CQTests.test.plist")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.map(\.id) == [id])
    #expect(Set(scan.groups.flatMap(\.data).map(\.id)) == [container.path, script.path])
    let active = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { $0 == id })
    #expect(active.groups.isEmpty)
  }

  /// 有真实容器的两段式主包也能归并扩展和启动项，重新登记后保护子项。
  @Test func shortBundleOwnerIncludesExtensionsAndAgents() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "minhnh.WallCal"
    let container = try fixture.directory("Containers/\(id)")
    let widget = try fixture.directory("Application Scripts/\(id).Widget")
    let sibling = "minhnh.WallCalPro.Widget"
    _ = try fixture.directory("Application Scripts/\(sibling)")
    let agent = try fixture.plist(
      "LaunchAgents/calendar.plist",
      ["Label": id + ".Agent", "Program": fixture.root.appending(path: "Calendar.app").path])
    let inventory = UninstallInventory.scanBackground(
      apps: [], locations: [agent.deletingLastPathComponent()])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false },
      applicationRoots: [fixture.root.path])
    #expect(Set(scan.groups.map(\.id)) == [id, sibling])
    let group = try #require(scan.groups.first { $0.id == id })
    #expect(Set(group.data.map(\.id)) == [container.path, widget.path])
    #expect(group.background.map(\.id) == [agent.path])
    let active = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { $0 == id },
      applicationRoots: [fixture.root.path])
    #expect(active.groups.map(\.id) == [sibling])
    let stale = UninstallResidues.Group(
      id: id + ".Widget", data: [.init(url: widget, kind: .support, identity: .init(widget))])
    let result = await UninstallResidues.remove(
      stale, selected: [widget.path], runningIDs: [], installedEvidence: { .init() },
      registered: { $0 == id }, recycle: { _ in Issue.record("不能移动已重新登记应用的扩展数据") })
    #expect(result.failed.map(\.id) == [widget.path])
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

  /// 磁盘上的共享脚本名与包标识大小写不同时，也只能出现一次并保持只读。
  @Test func signedScriptWinsOverDifferentlyCasedBundlePath() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("Sample", bundleID: "com.example.Sample")
    let script = try fixture.directory("Application Scripts/com.example.sample")
    let container = try fixture.directory("Group Containers/com.example.sample")
    _ = try fixture.file("Group Containers/com.example.sample/.hidden")
    let plan = await AppUninstaller.preview(
      app, inventory: .init(apps: [app], background: [], unreadable: []),
      registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "ABCDE12345", groups: ["ABCDE12345.com.example.Sample"]) })
    #expect(plan.data.count == 2)
    #expect(plan.data.allSatisfy { !$0.canRemove && !$0.possibleAssociation })
    #expect(plan.data.filter(\.wasEmptyDirectory).map(\.id) == [script.path])
    #expect(plan.data.first { $0.id == container.path }?.wasEmptyDirectory == false)
  }

  /// 主包的团队共享组还有 group. 前缀的同名目录时，只提示可能关联，不能扩展到同厂其他产品。
  @Test func alternateGroupPrefixRequiresSignedProductMatch() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.baidu.netdisk"
    let app = try fixture.app("BaiduNetdisk", bundleID: id)
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let signed = try fixture.directory("Group Containers/LKD5676Y5W.\(id)")
    let group = try fixture.directory("Group Containers/group.\(id)")
    let script = try fixture.directory("Application Scripts/group.\(id)")
    _ = try fixture.directory("Containers/group.\(id)")
    _ = try fixture.directory("Group Containers/group.\(id).other")
    _ = try fixture.directory("Application Scripts/group.com.baidu.netdiskPro")
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "LKD5676Y5W", groups: ["LKD5676Y5W." + id]) })
    #expect(Set(plan.data.filter(\.possibleAssociation).map(\.id)) == [group.path, script.path])
    #expect(plan.data.filter { !$0.possibleAssociation }.map(\.id) == [signed.path])
    #expect(plan.data.allSatisfy { !$0.canRemove && $0.wasEmptyDirectory })
    let noDeclaration = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "LKD5676Y5W", groups: []) })
    #expect(noDeclaration.data.map(\.id) == [signed.path])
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
    #expect(warpPlan.data.allSatisfy { $0.wasEmptyDirectory })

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

  /// Downie 的扩展声明带 Team ID，磁盘上的组目录则可能省去这一段。
  @Test func extensionSigningProtectsUnprefixedGroupData() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let downie = try fixture.app("Downie 4", bundleID: "com.charliemonroe.Downie-4")
    try fixture.component(
      in: downie, at: "Contents/PlugIns/Downie Extension.appex",
      id: "com.charliemonroe.Downie-4-Downie-Extension")
    let groupName = "com.charliemonroe.Downie.Safari"
    let scripts = try fixture.scriptDirectory(groupName)
    let container = try fixture.directory("Group Containers/\(groupName)")
    let sibling = groupName + ".OtherApp"
    _ = try fixture.scriptDirectory(sibling)
    let inventory = UninstallInventory(apps: [downie], background: [], unreadable: [])
    let signing: @Sendable (URL) -> SharedAppData.Signing? = { url in
      guard url.pathExtension == "appex" else { return nil }
      return .init(team: "D43XN356JM", groups: ["D43XN356JM." + groupName])
    }

    let plan = await AppUninstaller.preview(
      downie, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: signing)
    #expect(Set(plan.data.map(\.id)) == [scripts.path, container.path])
    #expect(plan.data.allSatisfy { !$0.canRemove && !$0.possibleAssociation })

    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false },
      groupSigning: signing)
    #expect(scan.groups.map(\.id) == [sibling])

    let stale = UninstallResidues.Group(
      id: groupName, data: [.init(url: scripts, kind: .support, identity: .init(scripts))])
    let blocked = await UninstallResidues.remove(
      stale, selected: [scripts.path], runningIDs: [],
      installedEvidence: { AppDataOwnership.installedEvidence([downie], signing: signing) },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动已声明的共享脚本") })
    #expect(blocked.moved.isEmpty && blocked.failed.map(\.id) == [scripts.path])
  }

  /// 新夸克与独立网盘的标识不同，关联只保护已核对的旧 ID。
  @Test func installedQuarkShowsOlderCloudDriveDataAsReadOnly() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let quark = try fixture.app("Quark", bundleID: "com.quark.desktop")
    let legacy = "com.alibaba.quark.clouddrive"
    let support = try fixture.file("Application Support/\(legacy)/sample.bin")
      .deletingLastPathComponent()
    let preferences = try fixture.file("Preferences/\(legacy).plist")
    let renderer = try fixture.file("Preferences/\(legacy).helper.Renderer.plist")
    let unrelated = legacy + ".OtherTool"
    _ = try fixture.file("Preferences/\(unrelated).plist")
    let inventory = UninstallInventory(apps: [quark], background: [], unreadable: [])

    let plan = await AppUninstaller.preview(
      quark, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in nil })
    #expect(Set(plan.data.map(\.id)) == [support.path, preferences.path, renderer.path])
    #expect(plan.data.allSatisfy { !$0.canRemove && $0.possibleAssociation })
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false },
      groupSigning: { _ in nil })
    #expect(scan.groups.map(\.id) == [unrelated])

    let stale = UninstallResidues.Group(
      id: legacy, data: [.init(url: support, kind: .support, identity: .init(support))])
    let blocked = await UninstallResidues.remove(
      stale, selected: [support.path], runningIDs: [],
      installedEvidence: { AppDataOwnership.installedEvidence([quark], signing: { _ in nil }) },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动可能仍与夸克关联的目录") })
    #expect(blocked.moved.isEmpty && blocked.failed.map(\.id) == [support.path])
  }

  /// 带团队前缀的组件目录只有在团队、主包和分段边界都匹配时才供核对。
  @Test func signedComponentDirectoriesRequireExactTeamAndProduct() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let app = try fixture.app("WeChat", bundleID: "com.tencent.xinWeChat")
    let id = "5A4RE8SF68.com.tencent.xinWeChat.IPCHelper"
    let script = try fixture.directory("Application Scripts/\(id)")
    let container = try fixture.directory("Containers/\(id)")
    _ = try fixture.directory("Group Containers/5A4RE8SF68.com.tencent.xinWeChatPro.IPCHelper")
    _ = try fixture.directory("Application Scripts/88L2Q4487U.com.tencent.xinWeChat.IPCHelper")
    let inventory = UninstallInventory(apps: [app], background: [], unreadable: [])
    let plan = await AppUninstaller.preview(
      app, inventory: inventory, registeredCopies: [], userLibrary: fixture.library,
      groupSigning: { _ in .init(team: "5A4RE8SF68", groups: []) })
    #expect(Set(plan.data.map(\.id)) == [script.path, container.path])
    #expect(plan.data.allSatisfy { !$0.canRemove && $0.possibleAssociation })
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

  /// 无团队前缀的同名共享容器保护脚本，独立的支持目录和相似名称不受影响。
  @Test func matchingGroupContainerProtectsScriptsAcrossPreviews() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "io.github.clash-verge-rev.clash-verge-rev"
    let script = try fixture.directory("Application Scripts/\(id)")
    let support = try fixture.directory("Application Support/\(id)")
    _ = try fixture.directory("Group Containers/\(id).other")
    let inventory = UninstallInventory(apps: [], background: [], unreadable: [])
    let initial = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    let stale = try #require(initial.groups.first { $0.id == id })
    #expect(stale.data.first { $0.id == script.path }?.canRemove == true)
    let container = try fixture.directory("Group Containers/\(id)")
    let outcome = await UninstallResidues.remove(
      stale, selected: [script.path], runningIDs: [], installedEvidence: { .init() },
      registered: { _ in false }, recycle: { _ in Issue.record("不能移动共享脚本") })
    #expect(outcome.failed.map(\.id) == [script.path])
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    let group = try #require(scan.groups.first { $0.id == id })
    #expect(group.data.filter(\.canRemove).map(\.id) == [support.path])
    let app = try fixture.app("Clash Verge", bundleID: id)
    let plan = await AppUninstaller.preview(
      app, inventory: .init(apps: [app], background: [], unreadable: []),
      registeredCopies: [], userLibrary: fixture.library, groupSigning: { _ in nil })
    for files in [group.data, plan.data] {
      let related = files.filter(\.possibleAssociation)
      #expect(related.count == 2)
      #expect(Set(related.map(\.id)) == [script.path, container.path])
      #expect(related.allSatisfy { !$0.canRemove && $0.wasEmptyDirectory })
    }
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
      group, selected: [scripts.path], runningIDs: [], installedEvidence: { .init() },
      registered: { _ in false }, recycle: { _ in Issue.record("不应移动共享脚本") })
    #expect(result.moved.isEmpty && result.failed.map(\.id) == [scripts.path])
    #expect(FileManager.default.fileExists(atPath: scripts.path))
  }

  /// InstallBuilder 的通用标识不能把两个产品目录的卸载器合并为同一个应用。
  @Test func productUninstallersStaySeparateAcrossInstallFolders() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let id = "com.installbuilder.appinstaller.uninstall"
    var tools: [AppUninstaller.App] = []
    for folder in ["Editor", "Studio"] {
      let plist = try fixture.plist(
        "\(folder)/uninstall.app/Contents/Info.plist",
        [
          "CFBundleIdentifier": id, "CFBundleExecutable": "installbuilder.sh",
          "CFBundleName": "uninstall", "CFBundlePackageType": "APPL",
        ])
      let url = plist.deletingLastPathComponent().deletingLastPathComponent()
      tools.append(
        .init(
          item: AppCatalog.item(path: url.path), ownBundleID: nil, bundleName: "uninstall",
          executableName: "installbuilder.sh"))
    }
    let inventory = UninstallInventory(apps: tools, background: [], unreadable: [])
    #expect(inventory.appGroups.count == 2)
    #expect(inventory.appGroups.allSatisfy { $0.copies.isEmpty })
    let tool = try #require(tools.first)
    #expect(tool.uninstallerDirectory == "Editor")
    #expect(tool.matches(LauncherMatch.fold(String(localized: "卸载器"))))
    #expect(
      AppUninstaller.App(item: tool.item, ownBundleID: nil, executableName: "other").canRemove)
    let plan = await AppUninstaller.preview(
      tool, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(!plan.sharedData && !plan.bundle.canRemove)
    let ordinary = try fixture.app("Uninstall", bundleID: "org.example.uninstall")
    #expect(ordinary.canRemove)
  }

  /// 入口是符号链接时仍可核对真实应用的偏好，但入口、目标和数据都不能从链接清单删除。
  @Test func linkedApplicationIsViewOnlyAndProtectsItsData() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let actual = try fixture.app("Navigator", bundleID: "com.example.navigator")
    let link = fixture.root.appending(path: "Applications/Entry.app")
    try FileManager.default.createDirectory(
      at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: actual.url)
    let entry = AppUninstaller.App(item: AppCatalog.item(path: link.path), ownBundleID: nil)
    let preferences = try fixture.file("Preferences/com.example.navigator.plist")
    let inventory = UninstallInventory(apps: [entry], background: [], unreadable: [])
    #expect(!entry.canRemove && !entry.isSystemApplication)
    #expect(entry.matches(LauncherMatch.fold(actual.id)))
    let plan = await AppUninstaller.preview(
      entry, inventory: inventory, registeredCopies: [actual.url], userLibrary: fixture.library)
    #expect(!plan.sharedData && !plan.bundle.canRemove)
    #expect(plan.data.map(\.id) == [preferences.path])
    #expect(plan.data.allSatisfy { !$0.canRemove })
    let scan = await UninstallResidues.scan(
      inventory, runningIDs: [], userLibrary: fixture.library, registered: { _ in false })
    #expect(scan.groups.isEmpty)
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

  /// 应用范围与搜索共同生效；隐藏系统项不影响完整目录，也不改变副本和只读规则。
  @Test @MainActor func installedAppFilterRespectsSearchAndSystemProtection() {
    let installed = listedApp("Stats", version: "3.0.22")
    let old = listedApp(".Stats-previous", version: "2.12.12")
    let system = AppUninstaller.App(
      item: .init(
        kind: .app, target: "/System/Applications/Calculator.app", title: "Calculator",
        subtitle: "", appBundleID: "com.apple.calculator"), ownBundleID: nil)
    let inventory = UninstallInventory(
      apps: [installed, old, system], background: [], unreadable: [])
    let normal = AppUninstallerTab.filteredGroups(inventory, filter: .nonSystem, matching: "")
    #expect(normal.installed.count == 1 && normal.system.isEmpty)
    let all = AppUninstallerTab.filteredGroups(inventory, filter: .all, matching: "")
    #expect(all.installed.count == 1 && all.system.count == 1)
    #expect(all.installed.first?.copies.first?.id == old.id)
    #expect(all.system.first?.group.primary.canRemove == false)
    let key = LauncherMatch.fold("Calculator")
    let hidden = AppUninstallerTab.filteredGroups(inventory, filter: .nonSystem, matching: key)
    #expect(hidden.installed.isEmpty && hidden.system.isEmpty)
    let only = AppUninstallerTab.filteredGroups(inventory, filter: .systemOnly, matching: key)
    #expect(only.installed.isEmpty && only.system.first?.group.primary.id == system.id)
    let previous = AppUninstallerTab.filteredGroups(inventory, filter: .all, matching: "previous")
    #expect(previous.installed.first?.openForSearch == true && previous.system.isEmpty)
    let excluded = AppUninstallerTab.filteredGroups(
      inventory, filter: .systemOnly, matching: "stats")
    #expect(excluded.installed.isEmpty && excluded.system.isEmpty)
    #expect(inventory.apps.count == 3)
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

  /// 网页应用可按来源浏览器搜索，独立预览不能顺带勾选浏览器配置。
  @Test func webAppBrowserUsesVerifiedShortcutMetadata() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanup() }
    let host = try fixture.app("Browser", bundleID: "com.example.browser")
    let shortcut = "dkkohaldfdkeohnijckjbaeehfpjfnnh"
    let id = "com.example.browser.app." + shortcut
    var web = try fixture.app("Notebook", bundleID: id)
    let info = ["CFBundleExecutable": "app_mode_loader", "CrAppModeShortcutID": shortcut]
    web.webAppBrowser = UninstallInventory.webAppBrowser(for: id, info: info, apps: [host.item])
    #expect(web.webAppBrowser == host.name)
    #expect(web.matches(LauncherMatch.fold(host.name)))
    #expect(UninstallInventory.webAppBrowser(for: id + "x", info: info, apps: [host.item]) == nil)
    #expect(UninstallInventory.webAppBrowser(for: id, info: [:], apps: [host.item]) == nil)
    #expect(UninstallInventory.webAppBrowser(for: id, info: info, apps: []) == host.bundleID)
    _ = try fixture.file("Preferences/com.example.browser.plist")
    let prefs = try fixture.file("Preferences/\(id).plist")
    let inventory = UninstallInventory(apps: [host, web], background: [], unreadable: [])
    #expect(inventory.appGroups.count == 2)
    let plan = await AppUninstaller.preview(
      web, inventory: inventory, registeredCopies: [], userLibrary: fixture.library)
    #expect(plan.bundle.id == web.id)
    #expect(plan.data.filter(\.canRemove).map(\.id) == [prefs.path])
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

    /// 归属测试需要实际内容，避免因空目录筛选而绕过待测的匹配逻辑。
    func scriptDirectory(_ id: String) throws -> URL {
      try file("Application Scripts/\(id)/sample.txt").deletingLastPathComponent()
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
