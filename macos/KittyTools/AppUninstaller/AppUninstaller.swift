// 应用卸载的清单与执行。应用目录跟启动器共用；文件按 Bundle ID 和启动配置识别，只有预览中明确勾选的项目才进废纸篓。

import Darwin
import Foundation
import OSLog

nonisolated enum AppUninstaller {
  struct App: Identifiable, Sendable {
    let item: LauncherItem
    let ownBundleID: String?
    var bundleName: String? = nil
    var version: String? = nil
    var hiddenOnDisk = false
    var id: String { item.target }
    var name: String { item.title }
    var url: URL { URL(filePath: id, directoryHint: .notDirectory) }
    var bundleID: String? { item.appBundleID }
    var bundleKey: String? {
      Self.bundleIDIsValid(bundleID) ? bundleID?.lowercased() : nil
    }
    var isHidden: Bool { hiddenOnDisk || url.pathComponents.contains { $0.hasPrefix(".") } }
    var hasCanonicalName: Bool {
      let stem = url.deletingPathExtension().lastPathComponent
      return bundleName?.caseInsensitiveCompare(stem) == .orderedSame
    }
    /// 系统卷与受保护的 Apple 目录都算系统应用。应用程序目录里的 Safari 可能是指向系统卷的链接。
    var isSystemApplication: Bool {
      Self.isSystemLocation(url.standardizedFileURL.path)
        || Self.isSystemLocation(url.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    var canRemove: Bool {
      bundleKey != nil && bundleKey != ownBundleID?.lowercased() && !isSystemApplication
    }

    /// APFS 数据卷也可通过挂载路径访问，先还原为正常路径，再判断受保护的目录。
    private static func isSystemLocation(_ path: String) -> Bool {
      let dataVolume = "/System/Volumes/Data"
      let location =
        path.hasPrefix(dataVolume + "/") ? String(path.dropFirst(dataVolume.count)) : path
      return location.hasPrefix("/System/") || location.hasPrefix("/Library/Apple/")
        || location.hasPrefix("/private/preboot/Cryptexes/")
    }

    /// 找运行中的具体包；系统未返回路径时按 ID 保守拦截。
    func matchesRunningCopy(bundleID: String?, bundleURL: URL?) -> Bool {
      if let bundleURL {
        return bundleURL.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
      }
      return bundleKey != nil && bundleKey == bundleID?.lowercased()
    }

    /// 只有能按数字段比较的版本才标记为旧版本，保留所有原始版本号供显示。
    func isOlder(than primary: App) -> Bool {
      guard let version, let other = primary.version else { return false }
      let left = version.split(separator: ".", omittingEmptySubsequences: false)
      let right = other.split(separator: ".", omittingEmptySubsequences: false)
      let a = left.compactMap {
        $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) ? Int($0) : nil
      }
      let b = right.compactMap {
        $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) ? Int($0) : nil
      }
      guard !a.isEmpty, !b.isEmpty, a.count == left.count, b.count == right.count else {
        return false
      }
      for index in 0..<max(a.count, b.count) {
        let x = index < a.count ? a[index] : 0
        let y = index < b.count ? b[index] : 0
        if x != y { return x < y }
      }
      return false
    }

    /// 用名称、拼音、Bundle ID 和包路径匹配已折叠的关键词。
    func matches(_ key: String) -> Bool {
      key.isEmpty
        || ([name, id, bundleID ?? "", bundleName ?? ""] + item.names)
          .contains { LauncherMatch.fold($0).contains(key) }
    }

    /// 唯一标识必须能安全地用作单个文件名。
    static func bundleIDIsValid(_ id: String?) -> Bool {
      guard let id else { return false }
      return id.wholeMatch(of: /[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/) != nil
    }
  }

  enum Kind: Sendable {
    case app, settings, support, cache, container, groupContainer, groupScripts, logs, savedState,
      background, helper

    var title: LocalizedStringResource {
      switch self {
      case .app: "主程序"
      case .settings: "偏好设置文件"
      case .support: "应用支持文件"
      case .cache: "缓存文件"
      case .container: "应用容器"
      case .groupContainer: "共享容器"
      case .groupScripts: "共享应用脚本"
      case .logs: "日志文件"
      case .savedState: "窗口状态"
      case .background: "启动配置"
      case .helper: "特权辅助程序"
      }
    }
  }

  struct File: Identifiable, Sendable {
    let url: URL
    let kind: Kind
    var identity: Identity? = nil
    var possibleAssociation = false
    var id: String { url.path }
    var canRemove: Bool {
      identity != nil && kind != .groupContainer && kind != .groupScripts
        && (kind == .app || !SharedAppData.protects(url))
    }
  }

  /// 用设备、节点和创建时间比对预览过的文件；拒绝符号链接本身以及经过链接的路径。
  struct Identity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanos: Int

    init?(_ url: URL) {
      let path = url.standardizedFileURL.path
      guard path == url.path, path == url.resolvingSymlinksInPath().path,
        let observed = Self.status(of: url), observed.st_mode & S_IFMT != S_IFLNK
      else { return nil }
      device = observed.st_dev
      inode = observed.st_ino
      birthSeconds = observed.st_birthtimespec.tv_sec
      birthNanos = observed.st_birthtimespec.tv_nsec
    }

    /// 直接检查原路径，避免跟随末级符号链接。
    static func status(of url: URL) -> stat? {
      var info = stat()
      return url.withUnsafeFileSystemRepresentation { path in
        guard let path, lstat(path, &info) == 0 else { return nil }
        return info
      }
    }
  }

  struct Preview: Identifiable, Sendable {
    let app: App
    let bundle: File
    let data: [File]
    let background: [File]
    let sharedData: Bool
    var id: String { app.id }
  }

  struct Failure: Identifiable, Sendable {
    let file: File
    let detail: String
    var id: String { file.id }
  }

  struct Outcome: Sendable {
    let moved: [File]
    let failed: [Failure]
  }

  /// 在预览和执行时共同使用的文件类别；只拼接 Bundle ID 对应的确切名称。
  static let userLocations: [(directory: String, suffix: String, kind: Kind)] = [
    ("Preferences", ".plist", .settings),
    ("Application Support", "", .support),
    ("Caches", "", .cache),
    ("Containers", "", .container),
    ("Logs", "", .logs),
    ("HTTPStorages", "", .cache),
    ("HTTPStorages", ".binarycookies", .cache),
    ("WebKit", "", .support),
    ("Saved Application State", ".savedState", .savedState),
    ("Application Scripts", "", .support),
  ]

  /// 检查一个应用的主程序和已知位置。另一份同 ID 应用存在时，数据仍可查看。
  @concurrent
  static func preview(
    _ app: App, inventory: UninstallInventory, registeredCopies: [URL],
    userLibrary: URL = .libraryDirectory,
    groupSigning: @Sendable (URL) -> SharedAppData.Signing? = SharedAppData.signing(at:)
  ) async -> Preview {
    let shared = hasOtherCopy(app, in: registeredCopies + inventory.apps.map(\.url))
    let bundle = File(url: app.url, kind: .app, identity: app.canRemove ? Identity(app.url) : nil)
    var data: [File] = []
    if app.canRemove, let id = app.bundleID {
      for location in userLocations {
        let path = userLibrary.appending(path: location.directory).appending(
          path: id + location.suffix)
        guard Identity.status(of: path) != nil else { continue }
        data.append(File(url: path, kind: location.kind, identity: shared ? nil : Identity(path)))
      }
      // 这两个位置常由多个组件共享。只显示确切的 Bundle ID，交给用户核查。
      for directory in ["Application Support", "Preferences"] {
        let name = directory == "Preferences" ? id + ".plist" : id
        let path = URL(filePath: "/Library").appending(path: directory).appending(path: name)
        if userLibrary.path == URL.libraryDirectory.path, Identity.status(of: path) != nil {
          data.append(File(url: path, kind: .support))
        }
      }
    }
    if let id = app.bundleID, let signing = groupSigning(app.url) {
      let groupFiles = SharedAppData.files(bundleID: id, signing: signing, in: userLibrary)
      let protectedPaths = Set(groupFiles.map(\.id))
      data.removeAll { protectedPaths.contains($0.id) }
      data += groupFiles
    }
    let background = inventory.background.filter { $0.appIDs.contains(app.id) }.map(\.file)
    Log.uninstall.notice(
      "preview app=\(app.id, privacy: .private(mask: .hash)) userFiles=\(data.count) background=\(background.count) shared=\(shared) movableApp=\(bundle.canRemove)"
    )
    return Preview(app: app, bundle: bundle, data: data, background: background, sharedData: shared)
  }

  /// 检查另一个真实存在的应用副本；符号链接指向同一份时只算一次。
  static func hasOtherCopy(_ app: App, in urls: [URL]) -> Bool {
    guard let key = app.bundleKey else { return false }
    let original = app.url.resolvingSymlinksInPath().path
    return urls.contains { url in
      let path = url.resolvingSymlinksInPath().path
      return path != original && FileManager.default.fileExists(atPath: path)
        && AppCatalog.bundleID(at: path)?.lowercased() == key
    }
  }

  /// 主程序先处理，失败时保留数据。每项移入废纸篓前复核身份，关联数据只处理明确勾选的项目。
  @concurrent
  static func remove(
    _ preview: Preview, selected: Set<String>, registeredCopies: [URL],
    recycle: @Sendable (URL) throws -> Void = moveToTrash
  ) async -> Outcome {
    let operation = UUID()
    let data = preview.data.filter { $0.canRemove && selected.contains($0.id) }
    Log.uninstall.notice("trash start id=\(operation) selectedData=\(data.count)")
    var moved: [File] = []
    var failed: [Failure] = []
    let copies = data.isEmpty ? [] : AppCatalog.applications().map { URL(filePath: $0.target) }
    let shared = !data.isEmpty && hasOtherCopy(preview.app, in: registeredCopies + copies)
    let files = [preview.bundle] + data
    for item in files {
      let failure: String?
      if item.kind == .app
        && (!preview.app.canRemove || AppCatalog.bundleID(at: item.id) != preview.app.bundleID)
      {
        failure = String(localized: "应用已变更，请重新扫描。")
      } else if item.kind != .app && shared {
        failure = String(localized: "另一份应用正在共用这些数据。")
      } else {
        failure = moveReviewedFile(item, operation: operation, recycle: recycle)
        if failure == nil { moved.append(item) }
      }
      if let failure {
        failed.append(Failure(file: item, detail: failure))
        if item.kind == .app {
          failed += data.map { Failure(file: $0, detail: String(localized: "主程序尚未移到废纸篓。")) }
          break
        }
      }
    }
    Log.uninstall.notice("trash end id=\(operation) moved=\(moved.count) failed=\(failed.count)")
    return Outcome(moved: moved, failed: failed)
  }

  /// 移动单项前核对预览时的文件身份，返回可显示的原始错误。
  static func moveReviewedFile(
    _ item: File, operation: UUID, recycle: @Sendable (URL) throws -> Void
  ) -> String? {
    guard item.canRemove, let expected = item.identity, Identity(item.url) == expected else {
      Log.uninstall.notice(
        "trash changed id=\(operation) item=\(item.id, privacy: .private(mask: .hash))")
      return String(localized: "文件已移动或替换，请重新扫描。")
    }
    do {
      try recycle(item.url)
      return nil
    } catch {
      let systemError = error as NSError
      Log.uninstall.error(
        "trash error id=\(operation) item=\(item.id, privacy: .private(mask: .hash)) domain=\(systemError.domain) code=\(systemError.code)"
      )
      return error.localizedDescription
    }
  }

  /// 使用系统废纸篓，在后台执行；系统拒绝时把原始错误交给结果页。
  static func moveToTrash(_ url: URL) throws {
    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
  }
}
