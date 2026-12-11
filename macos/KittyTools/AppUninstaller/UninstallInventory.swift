// 扫描应用和独立于应用包的启动项。只读取公共启动目录与 plist 元数据，无需启动或停止服务。

import Foundation
import OSLog

nonisolated struct UninstallInventory: Sendable {
  let apps: [AppUninstaller.App]
  let background: [BackgroundItem]
  let unreadable: [URL]

  struct BackgroundItem: Identifiable, Sendable {
    let file: AppUninstaller.File
    let label: String
    let executable: String?
    var appIDs: Set<String> = []
    var id: String { file.id }
  }

  /// 后台列出应用程序目录，以及当前用户与本机的常见启动配置和特权辅助程序。
  @concurrent
  static func scan() async -> Self {
    let ownBundleID = Bundle.main.bundleIdentifier
    let apps = AppCatalog.applications()
      .map { AppUninstaller.App(item: $0, ownBundleID: ownBundleID) }
      .sorted {
        let byName = $0.name.localizedStandardCompare($1.name)
        return byName == .orderedSame ? $0.id < $1.id : byName == .orderedAscending
      }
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
          items.append(
            BackgroundItem(
              file: file, label: info?["Label"] as? String ?? name,
              executable: info?["Program"] as? String
                ?? (info?["ProgramArguments"] as? [String])?.first))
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
    let samples = associated.lazy.filter { $0.appIDs.isEmpty }.prefix(3).map(\.label).joined(
      separator: ",")
    Log.uninstall.notice(
      "inventory apps=\(apps.count) background=\(associated.count) unlinked=\(unmatched) unreadable=\(unreadable.count) unlinkedSample=\(samples, privacy: .private(mask: .hash))"
    )
    return Self(
      apps: apps,
      background: associated.sorted {
        $0.label.localizedStandardCompare($1.label) == .orderedAscending
      },
      unreadable: unreadable)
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

  /// 优先认包内可执行路径与明确声明的 helper；其他仅按点分隔的 ID 匹配。多个 App 命中时全部展示。
  private static func associate(_ items: [BackgroundItem], with apps: [AppUninstaller.App])
    -> [BackgroundItem]
  {
    let metadata = apps.map { app in
      let info = CFBundleCopyInfoDictionaryForURL(app.url as CFURL) as? [String: Any]
      let declared = (info?["SMPrivilegedExecutables"] as? [String: String])?.keys.map { $0 } ?? []
      return (app: app, path: app.url.resolvingSymlinksInPath().path, declared: Set(declared))
    }
    var matched = items.map { item in
      var item = item
      let executable = item.executable.flatMap {
        $0.hasPrefix("/") ? URL(filePath: $0).standardizedFileURL.path : nil
      }
      for entry in metadata {
        let matchesID =
          entry.app.bundleID.map { item.label == $0 || item.label.hasPrefix($0 + ".") } ?? false
        if matchesID || entry.declared.contains(item.label)
          || executable?.hasPrefix(entry.path + "/") == true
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
      guard let executable = matched[index].executable, executable.hasPrefix("/") else { continue }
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
