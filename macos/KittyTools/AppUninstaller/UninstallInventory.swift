// 扫描应用和独立于应用包的启动项。只读取公共启动目录与 plist 元数据，无需启动或停止服务。

import Foundation
import OSLog

nonisolated struct UninstallInventory: Sendable {
  let apps: [AppUninstaller.App]
  let appGroups: [AppGroup]
  let systemAppGroups: [AppGroup]
  let background: [BackgroundItem]
  let unreadable: [URL]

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
    let byLocation = Dictionary(grouping: apps, by: \.isSystemApplication)
    appGroups = Self.groupedApps(byLocation[false, default: []])
    systemAppGroups = Self.groupedApps(byLocation[true, default: []], prefix: "system:")
  }

  /// 按同类应用的 Bundle ID 归组，保留每个物理副本和它自己的路径。
  private static func groupedApps(_ apps: [AppUninstaller.App], prefix: String = "") -> [AppGroup] {
    Dictionary(grouping: apps) { app in
      app.bundleKey.map { "bundle:" + $0 } ?? "path:" + app.id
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
    let file: AppUninstaller.File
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

  /// 后台列出应用程序目录，以及当前用户与本机的常见启动配置和特权辅助程序。
  @concurrent
  static func scan() async -> Self {
    let ownBundleID = Bundle.main.bundleIdentifier
    let apps = AppCatalog.applications().map { item in
      let url = URL(filePath: item.target)
      let info = CFBundleCopyInfoDictionaryForURL(url as CFURL) as? [String: Any]
      let hidden = (try? url.resourceValues(forKeys: [.isHiddenKey]))?.isHidden ?? false
      return AppUninstaller.App(
        item: item, ownBundleID: ownBundleID, bundleName: info?["CFBundleName"] as? String,
        version: info?["CFBundleShortVersionString"] as? String, hiddenOnDisk: hidden)
    }.sorted(by: listOrder)
    let library = URL.libraryDirectory
    let locations = [
      library.appending(path: "LaunchAgents"), URL(filePath: "/Library/LaunchAgents"),
      URL(filePath: "/Library/LaunchDaemons"), URL(filePath: "/Library/PrivilegedHelperTools"),
    ]
    return scanBackground(apps: apps, locations: locations)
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
        Log.uninstall.error(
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
    Log.uninstall.notice(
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

  /// 关联包内程序、应用声明的 helper、服务别名和带分隔符的 ID。
  private static func associate(_ items: [BackgroundItem], with apps: [AppUninstaller.App])
    -> [BackgroundItem]
  {
    let metadata = apps.map { app in
      let info = CFBundleCopyInfoDictionaryForURL(app.url as CFURL) as? [String: Any]
      let declared = (info?["SMPrivilegedExecutables"] as? [String: String])?.keys.map { $0 } ?? []
      return (
        app: app, path: app.url.resolvingSymlinksInPath().standardizedFileURL.path,
        declared: Set(declared.map { $0.lowercased() })
      )
    }
    var matched = items.map { item in
      var item = item
      let label = item.label.lowercased()
      let knownBundle = item.knownService?.bundleID
      let executable = item.targetExecutable.flatMap {
        $0.hasPrefix("/")
          ? URL(filePath: $0).resolvingSymlinksInPath().standardizedFileURL.path : nil
      }
      for entry in metadata {
        let matchesID =
          entry.app.bundleKey.map {
            label == $0 || label.hasPrefix($0 + ".") || label.hasPrefix($0 + "_")
              || $0 == knownBundle
          } ?? false
        if matchesID || entry.declared.contains(label)
          || executable == entry.path || executable?.hasPrefix(entry.path + "/") == true
        {
          item.appIDs.insert(entry.app.id)
        }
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
        matched[helper].appIDs.formUnion(matched[index].appIDs)
      }
    }
    for (helper, configurations) in references {
      for index in configurations { matched[index].appIDs.formUnion(matched[helper].appIDs) }
    }
    return matched
  }
}
