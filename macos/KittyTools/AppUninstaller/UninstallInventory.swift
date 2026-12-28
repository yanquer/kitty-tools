// 扫描应用和独立于应用包的启动项。只读取公共启动目录与 plist 元数据，无需启动或停止服务。

import AppKit
import Foundation
import OSLog

nonisolated struct UninstallInventory: Sendable {
  let apps: [AppUninstaller.App]
  let appGroups: [AppGroup]
  let systemAppGroups: [AppGroup]
  let background: [BackgroundItem]
  let unreadable: [URL]
  let uniqueIDECodes: Set<String>
  var incompleteApps: [String: [URL]] = [:]

  struct AppGroup: Identifiable, Sendable {
    let id: String
    let primary: AppUninstaller.App
    let copies: [AppUninstaller.App]

    /// 搜到代表项时保留全组，按副本路径搜索时只展示命中的副本。
    func matchingCopies(_ key: String) -> [AppUninstaller.App] {
      primary.matches(key) ? copies : copies.filter { $0.matches(key) }
    }
  }

  /// 保存完整的物理路径用于预览、服务归属和共享数据保护，列表另用按 Bundle ID 组织的视图。
  init(apps: [AppUninstaller.App], background: [BackgroundItem], unreadable: [URL]) {
    self.apps = apps
    self.background = background
    self.unreadable = unreadable
    // 同一应用的多个版本共用产品代码；不同应用代码冲突时保留在工具列表。
    var owners: [String: Set<String>] = [:]
    for app in apps {
      if let code = app.ideProductCode, let key = app.bundleKey {
        owners[code, default: []].insert(key)
      }
    }
    uniqueIDECodes = Set(owners.filter { $0.value.count == 1 }.keys)
    let byLocation = Dictionary(grouping: apps, by: \.isSystemApplication)
    appGroups = Self.groupedApps(byLocation[false, default: []])
    systemAppGroups = Self.groupedApps(byLocation[true, default: []], prefix: "system:")
  }

  /// 按同类应用的 Bundle ID 归组，保留每个物理副本和它自己的路径。
  private static func groupedApps(_ apps: [AppUninstaller.App], prefix: String = "") -> [AppGroup] {
    Dictionary(grouping: apps) { app in
      if app.uninstallerDirectory != nil { return "path:" + app.id }
      return app.bundleKey.map { "bundle:" + $0 } ?? "path:" + app.id
    }.compactMap { key, members in
      let ordered = members.sorted { first, second in
        if first.isHidden != second.isHidden { return !first.isHidden }
        if first.hasCanonicalName != second.hasCanonicalName { return first.hasCanonicalName }
        return Self.listOrder(first, second)
      }
      guard let primary = ordered.first else { return nil }
      return AppGroup(id: prefix + key, primary: primary, copies: Array(ordered.dropFirst()))
    }.sorted { Self.listOrder($0.primary, $1.primary) }
  }

  /// 名称一样时仍按路径稳定排序。
  private static func listOrder(_ first: AppUninstaller.App, _ second: AppUninstaller.App) -> Bool {
    let byName = first.name.localizedStandardCompare(second.name)
    return byName == .orderedSame ? first.id < second.id : byName == .orderedAscending
  }

  struct BackgroundItem: Identifiable, Sendable {
    var file: AppUninstaller.File
    let label: String
    let executable: String?
    var appIDs: Set<String> = []
    var shellTarget: String? = nil
    var openedApp: String? = nil
    var emptyConfiguration = false
    var id: String { file.id }
    var targetExecutable: String? { openedApp ?? shellTarget ?? executable }

    /// 明确的服务别名用于展示和归属，更新程序可能由多个 App 共用。
    var knownService: (name: String, bundleID: String?)? {
      switch label.lowercased() {
      case "com.carriez.rustdesk_service": ("RustDesk", "com.carriez.rustdesk")
      case "com.docker.socket", "com.docker.vmnetd": ("Docker Desktop", "com.docker.docker")
      case "com.github.facebook.watchman": ("Watchman", nil)
      case "com.tencent.lemondaemon": (String(localized: "腾讯柠檬"), "com.tencent.lemon")
      case "com.synology.synologydrive": ("Synology Drive", "com.synology.synologydrive")
      case "com.teamviewer.helper": ("TeamViewer", "com.teamviewer.teamviewer")
      case "com.omi.ntfs.helpertool": ("Omi NTFS", nil)
      case "com.west2online.clashx.proxyconfighelper": ("ClashX", "com.west2online.clashx")
      case "com.google.googleupdater.wake", "com.google.googleupdater",
        "com.google.keystone.agent", "com.google.keystone.xpcservice":
        (String(localized: "Google 更新程序"), nil)
      default: nil
      }
    }
  }

  /// 只看本机可写、可浏览卷根下的应用程序目录，跳过网络卷和只读安装镜像。
  private static func volumeRoots() -> [URL] {
    let keys: Set<URLResourceKey> = [
      .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsBrowsableKey,
    ]
    let volumes =
      FileManager.default.mountedVolumeURLs(
        includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
    return volumes.filter { url in
      guard url.deletingLastPathComponent().path == "/Volumes",
        let values = try? url.resourceValues(forKeys: keys)
      else { return false }
      return values.volumeIsLocal == true && values.volumeIsReadOnly == false
        && values.volumeIsBrowsable == true
    }
  }

  /// 只核对常规 macOS 包的主程序；特殊封装、路径越界或读取失败均不据此认定缺失。
  private static func mainProgram(at url: URL) -> (id: String, executable: URL)? {
    guard url.resolvingSymlinksInPath().path == url.path,
      let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any],
      info["CFBundlePackageType"] as? String == "APPL",
      let id = info["CFBundleIdentifier"] as? String, AppUninstaller.App.bundleIDIsValid(id),
      let name = info["CFBundleExecutable"] as? String, !name.isEmpty,
      name != ".", name != "..", !name.contains("/"),
      let plist = AppUninstaller.Identity.status(of: url.appending(path: "Contents/Info.plist")),
      plist.st_mode & S_IFMT == S_IFREG
    else { return nil }
    let executable = url.appending(path: "Contents/MacOS").appending(path: name)
    guard executable.resolvingSymlinksInPath().path == executable.path else { return nil }
    return (id, executable)
  }

  /// 系统登记可比磁盘上的主程序存留更久，扫描和副本保护以当前文件为准。
  static func missingMainProgram(at url: URL) -> Bool {
    let bundle = url.standardizedFileURL
    guard !AppUninstaller.App.isSystemLocation(bundle.path),
      let program = mainProgram(at: bundle),
      UninstallResidues.definitelyMissing(program.executable)
    else { return false }
    return AppCatalog.wrappedBundle(bundle) == nil
  }

  /// 外置卷可能只剩 Info.plist。核对主程序后再决定是否列为安装包，权限错误不当成缺失。
  static func volumeApplications(in volumes: [URL]) -> (
    apps: [LauncherItem], incomplete: [String: [URL]]
  ) {
    var apps: [LauncherItem] = []
    var incomplete: [String: [URL]] = [:]
    for volume in Set(volumes) {
      let folder = volume.appending(path: "Applications").standardizedFileURL
      guard folder.resolvingSymlinksInPath().path == folder.path,
        let entries = try? FileManager.default.contentsOfDirectory(
          at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
      else { continue }
      for entry in entries where entry.pathExtension.lowercased() == "app" {
        let url = entry.standardizedFileURL
        guard let (id, executable) = mainProgram(at: url) else { continue }
        if UninstallResidues.definitelyMissing(executable), AppCatalog.wrappedBundle(url) == nil {
          incomplete[id, default: []].append(url)
        } else if let status = AppUninstaller.Identity.status(of: executable),
          status.st_mode & S_IFMT == S_IFREG,
          FileManager.default.isExecutableFile(atPath: executable.path)
        {
          apps.append(AppCatalog.item(path: url.path))
        }
      }
    }
    return (apps, incomplete)
  }

  /// 预览、残留保护和移动前复核使用同一份应用发现规则。
  static func applicationItems() -> [LauncherItem] {
    discoverApplications().apps
  }

  /// 合并常规目录、外置卷和 Unity Hub 编辑器，避免符号链接和系统登记重复列出同一个包。
  private static func discoverApplications() -> (apps: [LauncherItem], incomplete: [String: [URL]])
  {
    var standard = AppCatalog.applications()
    let external = volumeApplications(in: volumeRoots())
    var seen = Set(standard.map { URL(filePath: $0.target).resolvingSymlinksInPath().path })
    standard += external.apps.filter { seen.insert($0.target).inserted }
    let roots = [URL(filePath: "/Applications"), URL.homeDirectory.appending(path: "Applications")]
    let editors = roots.map { $0.appending(path: "Unity/Hub/Editor") }
    var incomplete = external.incomplete
    var broken = Set(incomplete.values.flatMap { $0.map(\.path) })
    // 同一个包可能同时来自外置卷和系统登记，按实际路径只记录一次。
    func recordIncomplete(_ id: String, _ url: URL) {
      if broken.insert(url.path).inserted { incomplete[id, default: []].append(url) }
    }
    let valid = includingEditors(standard, in: editors).filter { item in
      let url = URL(filePath: item.target)
      guard let id = item.appBundleID, missingMainProgram(at: url) else { return true }
      recordIncomplete(id, url)
      return false
    }
    let items = includingRegisteredApps(
      valid, containers: URL.libraryDirectory.appending(path: "Containers"),
      recordIncomplete: recordIncomplete,
      registered: { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) })
    return (items, incomplete)
  }

  /// 用容器名反查未出现在常规目录的应用，只核对登记路径，不遍历其他卷或个人目录。
  static func includingRegisteredApps(
    _ standard: [LauncherItem], containers: URL,
    recordIncomplete: (String, URL) -> Void = { _, _ in },
    registered: (String) -> [URL]
  ) -> [LauncherItem] {
    guard containers.resolvingSymlinksInPath().path == containers.standardizedFileURL.path,
      let names = try? FileManager.default.contentsOfDirectory(atPath: containers.path)
    else { return standard }
    var items = standard
    let known = Set(standard.compactMap { $0.appBundleID?.lowercased() })
    var seen = Set(standard.map { URL(filePath: $0.target).resolvingSymlinksInPath().path })
    var queries = Set<String>()
    for id in names {
      let key = id.lowercased()
      guard !known.contains(key), !key.hasPrefix("com.apple."),
        !SharedAppData.isSharedIdentifier(id),
        AppUninstaller.App.bundleIDIsValid(id),
        let info = AppUninstaller.Identity.status(of: containers.appending(path: id)),
        info.st_mode & S_IFMT == S_IFDIR
      else { continue }
      queries.insert(id)
      if let owner = AppDataOwnership.synologyOwnerID(for: id), !known.contains(owner.lowercased())
      {
        queries.insert(owner)
      }
    }
    for id in queries {
      let key = id.lowercased()
      for url in registered(id) {
        let candidate = url.standardizedFileURL
        guard candidate.isFileURL, candidate.pathExtension.lowercased() == "app",
          !candidate.pathComponents.dropLast().contains(where: {
            $0.hasPrefix(".") || $0.lowercased().hasSuffix(".app")
          }),
          !seen.contains(candidate.path),
          candidate.resolvingSymlinksInPath().path == candidate.path,
          AppCatalog.bundleID(at: candidate.path)?.lowercased() == key
        else { continue }
        seen.insert(candidate.path)
        if missingMainProgram(at: candidate) {
          recordIncomplete(id, candidate)
          continue
        }
        items.append(AppCatalog.item(path: candidate.path))
      }
    }
    return items
  }

  /// 只检查版本目录下的已知应用包，按真实路径去重，不跟随指向目录外的链接。
  static func includingEditors(_ standard: [LauncherItem], in roots: [URL]) -> [LauncherItem] {
    var items = standard
    var seen = Set(standard.map { URL(filePath: $0.target).resolvingSymlinksInPath().path })
    for root in roots {
      guard root.resolvingSymlinksInPath().path == root.standardizedFileURL.path,
        let versions = try? FileManager.default.contentsOfDirectory(
          at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
      else { continue }
      for version in versions {
        let candidate = version.appending(path: "Unity.app").standardizedFileURL
        guard candidate.resolvingSymlinksInPath().path == candidate.path,
          !seen.contains(candidate.path),
          AppCatalog.bundleID(at: candidate.path)?.lowercased() == "com.unity3d.unityeditor5.x"
        else { continue }
        seen.insert(candidate.path)
        items.append(AppCatalog.item(path: candidate.path))
      }
    }
    return items
  }

  /// Chromium 网页应用单独保留，只有启动器、快捷方式 ID 与包标识一致时才展示来源浏览器。
  static func webAppBrowser(
    for bundleID: String?, info: [String: Any]?, apps: [LauncherItem]
  ) -> String? {
    guard let bundleID, info?["CFBundleExecutable"] as? String == "app_mode_loader",
      let shortcut = info?["CrAppModeShortcutID"] as? String,
      shortcut.wholeMatch(of: /[a-p]{32}/) != nil
    else { return nil }
    let suffix = ".app." + shortcut
    guard bundleID.hasSuffix(suffix) else { return nil }
    let browserID = String(bundleID.dropLast(suffix.count))
    guard AppUninstaller.App.bundleIDIsValid(browserID) else { return nil }
    return apps.first { $0.appBundleID?.caseInsensitiveCompare(browserID) == .orderedSame }?.title
      ?? browserID
  }

  /// 后台列出应用程序目录，以及当前用户与本机的常见启动配置和特权辅助程序。
  @concurrent
  static func scan() async -> Self {
    let ownBundleID = Bundle.main.bundleIdentifier
    let discovery = discoverApplications()
    let apps = discovery.apps.map { item in
      let url = URL(filePath: item.target)
      let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any]
      let hidden = (try? url.resourceValues(forKeys: [.isHiddenKey]))?.isHidden ?? false
      return AppUninstaller.App(
        item: item, ownBundleID: ownBundleID, bundleName: info?["CFBundleName"] as? String,
        version: info?["CFBundleShortVersionString"] as? String, hiddenOnDisk: hidden,
        webAppBrowser: webAppBrowser(for: item.appBundleID, info: info, apps: discovery.apps),
        executableName: info?["CFBundleExecutable"] as? String,
        buildVersion: info?["CFBundleVersion"] as? String)
    }.sorted(by: listOrder)
    let library = URL.libraryDirectory
    let locations = [
      library.appending(path: "LaunchAgents"), URL(filePath: "/Library/LaunchAgents"),
      URL(filePath: "/Library/LaunchDaemons"), URL(filePath: "/Library/PrivilegedHelperTools"),
    ]
    var inventory = scanBackground(apps: apps, locations: locations)
    inventory.incompleteApps = discovery.incomplete
    return inventory
  }

  /// 文件夹缺省可以为空；读取被拒绝时记下对应目录，并继续显示其他结果。
  static func scanBackground(apps: [AppUninstaller.App], locations: [URL]) -> Self {
    var items: [BackgroundItem] = []
    var unreadable: [URL] = []
    for directory in locations {
      let helpers = directory.lastPathComponent == "PrivilegedHelperTools"
      do {
        for url in try FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ) where helpers || url.pathExtension == "plist" {
          let file = AppUninstaller.File(
            url: url.standardizedFileURL, kind: helpers ? .helper : .background)
          let info = helpers ? nil : launchInfo(at: url)
          let name =
            helpers && url.pathExtension != "bundle"
            ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
          let arguments = info?["ProgramArguments"] as? [String] ?? []
          let executable = info?["Program"] as? String ?? arguments.first
          items.append(
            BackgroundItem(
              file: file, label: info?["Label"] as? String ?? name, executable: executable,
              shellTarget: shellTarget(executable: executable, arguments: arguments),
              openedApp: openTarget(executable: executable, arguments: arguments),
              emptyConfiguration: info?.isEmpty == true))
        }
      } catch {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
          continue
        }
        unreadable.append(directory)
        LocalLog.uninstall.error(
          "inventory directory=\(directory.lastPathComponent) domain=\(error.domain) code=\(error.code)"
        )
      }
    }
    let associated = associate(items, with: apps)
    let unmatched = associated.count(where: { $0.appIDs.isEmpty })
    let namedServices = associated.count(where: { $0.knownService != nil })
    let samples = associated.lazy.filter { $0.appIDs.isEmpty }.prefix(3).map(\.label).joined(
      separator: ",")
    let inventory = Self(
      apps: apps,
      background: associated.sorted {
        $0.label.localizedStandardCompare($1.label) == .orderedAscending
      },
      unreadable: unreadable)
    let totalGroups = inventory.appGroups.count + inventory.systemAppGroups.count
    LocalLog.uninstall.notice(
      "inventory groups=\(totalGroups) systemGroups=\(inventory.systemAppGroups.count) copies=\(apps.count - totalGroups) apps=\(apps.count) background=\(associated.count) namedServices=\(namedServices) unlinked=\(unmatched) unreadable=\(unreadable.count) unlinkedSample=\(samples, privacy: .private(mask: .hash))"
    )
    return inventory
  }

  /// 解析常规 plist；忽略符号链接、大文件与非文件节点，以免读到扫描范围之外。
  private static func launchInfo(at url: URL) -> [String: Any]? {
    guard let status = AppUninstaller.Identity.status(of: url),
      status.st_mode & S_IFMT == S_IFREG, status.st_size <= 256 * 1024,
      let data = try? Data(contentsOf: url),
      let info = try? PropertyListSerialization.propertyList(from: data, format: nil)
    else { return nil }
    return info as? [String: Any]
  }

  /// 只读识别 /bin/sh -c 后的单个绝对路径。管道、变量、重定向和复合命令仍只显示 shell。
  private static func shellTarget(executable: String?, arguments: [String]) -> String? {
    guard executable == "/bin/sh", arguments.count == 3, arguments[1] == "-c" else {
      return nil
    }
    let command = arguments[2].trimmingCharacters(in: .whitespaces)
    guard let first = command.first, let last = command.last else { return nil }
    let quoted = (first == "\"" || first == "'") && first == last && command.count > 2
    let path = quoted ? String(command.dropFirst().dropLast()) : command
    let shellSyntax = CharacterSet(charactersIn: #"\"'`$;|&<>*?[](){}!#"#)
    guard path.hasPrefix("/"), path.rangeOfCharacter(from: shellSyntax) == nil,
      path.rangeOfCharacter(from: .controlCharacters) == nil,
      quoted || path.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    else { return nil }
    return path
  }

  /// 识别 open 单独传入的应用包路径；Finder 选项或其他参数组合保持原样。
  private static func openTarget(executable: String?, arguments: [String]) -> String? {
    guard executable == "/usr/bin/open",
      arguments.count == 2 || (arguments.count == 3 && arguments[1] == "-a"),
      let path = arguments.last, path.hasPrefix("/"), path.lowercased().hasSuffix(".app")
    else { return nil }
    return path
  }

  /// 关联配置和辅助程序时沿用首次匹配依据的优先级。
  private enum ServiceMatch: Comparable {
    case unknown, label, alias, declaration, path
  }

  /// 关联包内程序、应用声明的 helper、服务别名和带分隔符的 ID。
  private static func associate(_ items: [BackgroundItem], with apps: [AppUninstaller.App])
    -> [BackgroundItem]
  {
    let metadata = apps.map { app in
      let declared = AppDataOwnership.declaredHelpers(at: app.url)
      return (
        app: app, path: app.url.resolvingSymlinksInPath().standardizedFileURL.path,
        declared: Set(declared.map { $0.lowercased() })
      )
    }
    var evidence = Array(repeating: ServiceMatch.unknown, count: items.count)
    var matched = items.enumerated().map { index, item in
      guard !item.emptyConfiguration else { return item }
      var item = item
      let label = item.label.lowercased()
      let knownBundle = item.knownService?.bundleID
      let alternate = AppDataOwnership.synologyOwnerID(for: label)?.lowercased()
      if let target = item.targetExecutable, target.hasPrefix("/"),
        UninstallResidues.definitelyMissing(URL(filePath: target))
      {
        item.file.missingLaunchTarget = target
      }
      let executable = item.targetExecutable.flatMap {
        $0.hasPrefix("/")
          ? URL(filePath: $0).resolvingSymlinksInPath().standardizedFileURL.path : nil
      }
      // 目标路径能定位到具体包时，不把服务再挂到同 ID 的其他副本。
      if let executable,
        let owner = metadata.first(where: {
          executable == $0.path || executable.hasPrefix($0.path + "/")
        })
      {
        evidence[index] = .path
        item.appIDs.insert(owner.app.id)
        return item
      }
      // 明确声明优先于别名和标签推断。同级保留全部副本，父产品不重复认领子产品的服务。
      let declared = metadata.filter { $0.declared.contains(label) }
      let named = metadata.filter { entry in
        guard let key = entry.app.bundleKey else { return false }
        return key == knownBundle || key == alternate
      }
      if !declared.isEmpty || !named.isEmpty {
        evidence[index] = declared.isEmpty ? .alias : .declaration
        item.appIDs = Set((declared.isEmpty ? named : declared).map { $0.app.id })
        return item
      }
      var longest = 0
      for entry in metadata {
        guard let key = entry.app.bundleKey, key.count >= longest,
          label == key || label.hasPrefix(key + ".") || label.hasPrefix(key + "_")
        else { continue }
        if key.count > longest {
          item.appIDs.removeAll()
          longest = key.count
        }
        evidence[index] = .label
        item.appIDs.insert(entry.app.id)
      }
      return item
    }
    // launchd 的标签与 helper 文件可能不同名，用 Program 的绝对路径双向关联。
    let helpers = matched.indices.filter { matched[$0].file.kind == .helper }
    var references: [Int: [Int]] = [:]
    for index in matched.indices where matched[index].file.kind == .background {
      guard let executable = matched[index].targetExecutable, executable.hasPrefix("/") else {
        continue
      }
      let normalized = URL(filePath: executable).standardizedFileURL.path
      if let helper = helpers.first(where: {
        normalized == matched[$0].id || normalized.hasPrefix(matched[$0].id + "/")
      }) {
        references[helper, default: []].append(index)
      }
    }
    for (helper, configurations) in references {
      // 同一程序可供多个配置使用。保留每份配置自身的依据，不把其他配置的标签反传给它。
      let original = matched[helper].appIDs
      let strongest = configurations.reduce(evidence[helper]) { max($0, evidence[$1]) }
      var owners = evidence[helper] == strongest ? original : Set<String>()
      for index in configurations where evidence[index] == strongest {
        owners.formUnion(matched[index].appIDs)
      }
      matched[helper].appIDs = owners
      for index in configurations {
        if evidence[index] == .unknown {
          matched[index].appIDs = owners
        } else if evidence[index] < evidence[helper] {
          matched[index].appIDs = original
        }
      }
    }
    return matched
  }
}
