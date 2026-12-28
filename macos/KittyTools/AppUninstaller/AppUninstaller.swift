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
    var webAppBrowser: String? = nil
    var linkTarget: URL?
    let uninstallerDirectory: String?
    let ideProductCode: String?

    /// 扫描时记录链接指向的实际包，列表搜索和展示不再重复解析路径。
    init(
      item: LauncherItem, ownBundleID: String?, bundleName: String? = nil, version: String? = nil,
      hiddenOnDisk: Bool = false, webAppBrowser: String? = nil, executableName: String? = nil,
      buildVersion: String? = nil
    ) {
      self.item = item
      self.ownBundleID = ownBundleID
      self.bundleName = bundleName
      self.version = version
      self.hiddenOnDisk = hiddenOnDisk
      self.webAppBrowser = webAppBrowser
      let identifier = item.appBundleID?.lowercased() ?? ""
      if identifier.hasPrefix("com.jetbrains.") || identifier == "com.google.android.studio",
        let match = buildVersion?.wholeMatch(of: /([A-Z]{2,4})-[0-9]{3}(?:[.][0-9]+)+/)
      {
        ideProductCode = match.1.lowercased()
      } else {
        ideProductCode = nil
      }
      let path = URL(filePath: item.target).standardizedFileURL
      let resolved = path.resolvingSymlinksInPath().standardizedFileURL
      linkTarget = resolved.path == path.path ? nil : resolved
      // InstallBuilder 对不同产品重复使用同一个标识，不能由名称或通用标识单独认领产品。
      if item.appBundleID?.lowercased() == "com.installbuilder.appinstaller.uninstall",
        executableName == "installbuilder.sh"
      {
        uninstallerDirectory = resolved.deletingLastPathComponent().lastPathComponent
      } else {
        uninstallerDirectory = nil
      }
    }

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
        || linkTarget.map { Self.isSystemLocation($0.path) } == true
    }

    var canRemove: Bool { linkTarget == nil && canInspectUserData }

    var canInspectUserData: Bool {
      uninstallerDirectory == nil && bundleKey != nil && bundleKey != ownBundleID?.lowercased()
        && !isSystemApplication
    }

    /// APFS 数据卷也可通过挂载路径访问，先还原为正常路径，再判断受保护的目录。
    static func isSystemLocation(_ path: String) -> Bool {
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
      Self.isOlder(version, than: primary.version)
    }

    /// 应用及其助手各自比较同一类版本号，不对非数字版本推断新旧。
    static func isOlder(_ version: String?, than other: String?) -> Bool {
      guard let version, let other else { return false }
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

    /// 只用包名和磁盘上的应用名核对目录，不使用搜索别名或本地化标题。
    var directoryNames: Set<String> {
      Set(
        [bundleName ?? "", url.deletingPathExtension().lastPathComponent].map { $0.lowercased() })
    }

    /// 用名称、拼音、Bundle ID 和包路径匹配已折叠的关键词。
    func matches(_ key: String) -> Bool {
      if uninstallerDirectory != nil, LauncherMatch.fold(String(localized: "卸载器")).contains(key) {
        return true
      }
      return key.isEmpty
        || ([
          name, id, linkTarget?.path ?? "", bundleID ?? "", bundleName ?? "", webAppBrowser ?? "",
        ] + item.names)
        .contains { LauncherMatch.fold($0).contains(key) }
    }

    /// 唯一标识必须能安全地用作单个文件名。
    static func bundleIDIsValid(_ id: String?) -> Bool {
      guard let id else { return false }
      return id.wholeMatch(of: /[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/) != nil
    }
  }

  enum Kind: Sendable {
    case app, incompleteApp, settings, support, cache, container, groupContainer, groupScripts,
      logs, savedState,
      background, helper

    var title: LocalizedStringResource {
      switch self {
      case .app: "主程序"
      case .incompleteApp: "不完整的应用包（缺少主程序）"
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

  /// 每份应用包的内置助手版本可能不同，预览时与已安装的同标识助手逐一核对。
  struct HelperVersions: Sendable {
    let installed: String
    let bundled: String
    var isOlder: Bool { App.isOlder(installed, than: bundled) }

    /// 只读核对两个真实文件或包的元数据，不执行助手，也不跟随包外链接。
    static func read(_ helper: URL, in app: URL) -> Self? {
      let name = helper.lastPathComponent
      let bundled = app.resolvingSymlinksInPath().appending(path: "Contents/Library/LaunchServices")
        .appending(path: name)
      guard Identity(helper) != nil, Identity(bundled) != nil,
        let current = CFBundleCopyInfoDictionaryForURL(helper as CFURL) as? [String: Any],
        let source = CFBundleCopyInfoDictionaryForURL(bundled as CFURL) as? [String: Any],
        let id = current["CFBundleIdentifier"] as? String,
        let sourceID = source["CFBundleIdentifier"] as? String,
        App.bundleIDIsValid(id), id.caseInsensitiveCompare(sourceID) == .orderedSame
      else { return nil }
      // 两边都提供同一个版本字段时才比较，避免把构建号和发布版本混用。
      for key in ["CFBundleShortVersionString", "CFBundleVersion"] {
        if let installed = current[key] as? String, !installed.isEmpty,
          let version = source[key] as? String, !version.isEmpty
        {
          return Self(installed: installed, bundled: version)
        }
      }
      return nil
    }
  }

  /// 多份同标识应用声明同一助手时，只在文件内容唯一匹配时提示具体副本，不推断安装来源。
  private static func matchingHelperCopy(
    _ item: UninstallInventory.BackgroundItem, selected: App, apps: [App]
  ) -> App? {
    let helper = item.file.url
    guard item.appIDs.count > 1, let key = selected.bundleKey,
      let source = Identity.status(of: helper), source.st_mode & S_IFMT == S_IFREG,
      source.st_size > 0, Identity(helper) != nil
    else { return nil }
    let copies = apps.filter { $0.bundleKey == key && item.appIDs.contains($0.id) }
    guard copies.count > 1 else { return nil }
    var match: App?
    for copy in copies {
      let bundled = copy.url.resolvingSymlinksInPath()
        .appending(path: "Contents/Library/LaunchServices").appending(
          path: helper.lastPathComponent)
      guard let candidate = Identity.status(of: bundled), candidate.st_mode & S_IFMT == S_IFREG,
        candidate.st_size == source.st_size, Identity(bundled) != nil,
        FileManager.default.contentsEqual(atPath: helper.path, andPath: bundled.path)
      else { continue }
      if match != nil { return nil }
      match = copy
    }
    return match
  }

  struct File: Identifiable, Sendable {
    let url: URL
    let kind: Kind
    var identity: Identity? = nil
    var possibleAssociation = false
    var wasEmptyDirectory = false
    var preferenceKind: AppDataOwnership.PreferenceKind = .ordinary
    var missingLaunchTarget: String? = nil
    var helperVersions: HelperVersions? = nil
    var matchingHelperApp: App? = nil
    var id: String { url.path }
    var canRemove: Bool {
      identity != nil && kind != .incompleteApp && kind != .groupContainer && kind != .groupScripts
        && (kind == .app || !SharedAppData.protects(url))
    }

    /// 扫描时只取目录项数量，避免逐个打开其他 App 的容器。隐藏文件也计入数量。
    func isEmptyDirectory() -> Bool {
      guard kind != .app, let current = Identity(url), identity == nil || current == identity,
        let info = Identity.status(of: url), info.st_mode & S_IFMT == S_IFDIR
      else { return false }
      var attributes = attrlist()
      attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
      attributes.dirattr = attrgroup_t(ATTR_DIR_ENTRYCOUNT)
      // 返回值由两个 UInt32 构成，分别为缓冲区长度和目录项数。
      var values = [UInt32](repeating: 0, count: 2)
      let status = values.withUnsafeMutableBytes { buffer in
        getattrlist(url.path, &attributes, buffer.baseAddress, buffer.count, UInt32(FSOPT_NOFOLLOW))
      }
      return status == 0 && values[0] == 2 * MemoryLayout<UInt32>.size && values[1] == 0
    }

    /// 移动前打开用户已勾选的空目录，核对身份和目录项；读取失败时保留原目录。
    func confirmedEmptyForRemoval() -> Bool {
      guard let identity else { return false }
      let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return false }
      guard let directory = fdopendir(fd) else {
        close(fd)
        return false
      }
      defer { closedir(directory) }
      var status = stat()
      guard fstat(fd, &status) == 0, status.st_dev == identity.device,
        status.st_ino == identity.inode
      else { return false }
      while true {
        errno = 0
        guard let entry = readdir(directory) else { return errno == 0 }
        let name = entry.pointee.d_name
        let length = entry.pointee.d_namlen
        if length == 1 && name.0 == 46 { continue }
        if length == 2 && name.0 == 46 && name.1 == 46 { continue }
        return false
      }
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
    if app.canInspectUserData, let id = app.bundleID {
      for location in userLocations {
        let path = userLibrary.appending(path: location.directory).appending(
          path: id + location.suffix)
        guard Identity.status(of: path) != nil else { continue }
        var file = File(
          url: path, kind: location.kind,
          identity: shared || !bundle.canRemove ? nil : Identity(path))
        file.wasEmptyDirectory = file.isEmptyDirectory()
        data.append(file)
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
    if let id = app.bundleID {
      let installed = Set(inventory.apps.compactMap(\.bundleKey))
      var previousComponents = Set<String>()
      for (identifier, urls) in inventory.incompleteApps
      where identifier.caseInsensitiveCompare(id) == .orderedSame {
        // 主包重新安装后，残留列表会隐藏该组，旧包内的组件线索跟随旧包转到此处。
        for url in urls {
          data.append(File(url: url, kind: .incompleteApp))
          let ids = SharedAppData.embeddedGroupIDs(in: url, bundleID: id)
          previousComponents.formUnion(ids.map { $0.lowercased() })
        }
      }
      let root = app.url.resolvingSymlinksInPath().standardizedFileURL
      let signing = groupSigning(root)
      let evidence = AppDataOwnership.evidence(at: root, bundleID: id) { url in
        url.path == root.path ? signing : groupSigning(url)
      }
      let groupFiles = SharedAppData.files(
        bundleID: id, signing: signing, declared: evidence.sharedIDs,
        embedded: previousComponents.subtracting(installed), in: userLibrary)
      // 共享声明按标识忽略大小写匹配，优先保留磁盘上的真实名称和只读权限。
      let protectedPaths = Set(groupFiles.map { $0.id.lowercased() })
      data.removeAll { protectedPaths.contains($0.id.lowercased()) }
      data += groupFiles
      // 内嵌程序也可能供多个产品调用。只按完整标识展示，不授予随主程序移除的权限。
      let components = evidence.componentIDs.filter {
        App.bundleIDIsValid($0) && !AppDataOwnership.isAuxiliary($0)
          && !AppDataOwnership.isExcluded($0) && !SharedAppData.isSharedIdentifier($0)
      }.sorted()
      var listed = Set(data.map { $0.id.lowercased() })
      // 已有独立安装包的标识由该包展示，不能只凭助手声明重复认领。
      let related = evidence.relatedIDs.union(UninstallResidues.relatedIdentifiers(for: id))
        .filter { !installed.contains($0.lowercased()) }
      for identifier in components + related.sorted() {
        for location in userLocations {
          let path = userLibrary.appending(path: location.directory)
            .appending(path: identifier + location.suffix)
          guard Identity.status(of: path) != nil, listed.insert(path.path.lowercased()).inserted
          else {
            continue
          }
          var file = File(
            url: path, kind: location.kind,
            possibleAssociation: !evidence.componentIDs.contains(identifier))
          // 共享偏好转入应用预览后仍显示原有类型，识别用的文件身份不交给清理清单。
          if location.kind == .settings && file.possibleAssociation {
            let settings = File(url: path, kind: .settings, identity: Identity(path))
            file.preferenceKind = AppDataOwnership.preferenceKind(settings, identifier: identifier)
          }
          file.wasEmptyDirectory = file.isEmptyDirectory()
          data.append(file)
        }
      }
    }
    if let code = app.ideProductCode, inventory.uniqueIDECodes.contains(code) {
      data += idePreferences(code: code, library: userLibrary)
    }
    SharedAppData.protectPairedScripts(&data)
    data += namedDirectories(for: app, inventory: inventory, library: userLibrary)
    let background = inventory.background.filter { $0.appIDs.contains(app.id) }.map { item in
      var file = item.file
      if file.kind == .helper {
        file.helperVersions = HelperVersions.read(file.url, in: app.url)
        file.matchingHelperApp = matchingHelperCopy(item, selected: app, apps: inventory.apps)
      }
      return file
    }
    LocalLog.uninstall.notice(
      "preview app=\(app.id, privacy: .private(mask: .hash)) userFiles=\(data.count) background=\(background.count) shared=\(shared) movableApp=\(bundle.canRemove)"
    )
    return Preview(app: app, bundle: bundle, data: data, background: background, sharedData: shared)
  }

  /// 只读取匹配产品的顶层偏好，复用 Java 节点核对；不同版本可能共用，禁止随应用删除。
  private static func idePreferences(code: String, library: URL) -> [File] {
    let folder = library.appending(path: "Preferences").standardizedFileURL
    guard folder.resolvingSymlinksInPath().path == folder.path,
      let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
    else { return [] }
    return names.sorted().compactMap { name in
      guard name.hasPrefix("jetbrains." + code + "."), name.hasSuffix(".plist") else { return nil }
      let id = String(name.dropLast(6))
      guard AppDataOwnership.idePreferenceCode(id) == code else { return nil }
      let url = folder.appending(path: name)
      let file = File(url: url, kind: .settings, identity: Identity(url))
      guard AppDataOwnership.preferenceKind(file, identifier: id) == .java else { return nil }
      return File(url: url, kind: .settings, possibleAssociation: true, preferenceKind: .java)
    }
  }

  /// 名称只能提示关联。排除同名产品、标识符和链接，保留目录原始大小写供访达定位。
  private static func namedDirectories(
    for app: App, inventory: UninstallInventory, library: URL
  ) -> [File] {
    guard let key = app.bundleKey, !app.isSystemApplication else { return [] }
    var names = app.directoryNames.filter {
      !$0.isEmpty && !$0.hasPrefix(".") && !App.bundleIDIsValid($0)
        && !["uninstall", "uninstaller", "installer", "helper"].contains($0)
    }
    for other in inventory.apps where other.bundleKey != key {
      names.subtract(other.directoryNames)
    }
    guard !names.isEmpty else { return [] }
    let locations: [(String, Kind)] = [
      ("Application Support", .support), ("Caches", .cache), ("Logs", .logs),
    ]
    var files: [File] = []
    for (directory, kind) in locations {
      let root = library.appending(path: directory).standardizedFileURL
      guard root.path == root.resolvingSymlinksInPath().path,
        let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path)
      else { continue }
      for name in entries where names.contains(name.lowercased()) {
        let url = root.appending(path: name)
        guard let info = Identity.status(of: url), info.st_mode & S_IFMT == S_IFDIR else {
          continue
        }
        var file = File(url: url, kind: kind, possibleAssociation: true)
        file.wasEmptyDirectory = file.isEmptyDirectory()
        files.append(file)
      }
    }
    return files.sorted { $0.id < $1.id }
  }

  /// 检查另一个真实存在的应用副本；符号链接指向同一份时只算一次。
  static func hasOtherCopy(_ app: App, in urls: [URL]) -> Bool {
    guard app.uninstallerDirectory == nil, let key = app.bundleKey else { return false }
    let original = app.url.resolvingSymlinksInPath().path
    return urls.contains { url in
      let path = url.resolvingSymlinksInPath().path
      return path != original && FileManager.default.fileExists(atPath: path)
        && AppCatalog.bundleID(at: path)?.lowercased() == key
        && !UninstallInventory.missingMainProgram(at: url)
    }
  }

  /// 主程序先处理，失败时保留数据。每项移入废纸篓前复核身份，关联数据只处理明确勾选的项目。
  @concurrent
  static func remove(
    _ preview: Preview, selected: Set<String>, registeredCopies: [URL],
    installedApps: @Sendable () -> [LauncherItem] = UninstallInventory.applicationItems,
    recycle: @Sendable (URL) throws -> Void = moveToTrash
  ) async -> Outcome {
    let operation = UUID()
    let data = preview.data.filter { $0.canRemove && selected.contains($0.id) }
    LocalLog.uninstall.notice("trash start id=\(operation) selectedData=\(data.count)")
    var moved: [File] = []
    var failed: [Failure] = []
    let copies =
      data.isEmpty ? [] : installedApps().map { URL(filePath: $0.target) }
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
    LocalLog.uninstall.notice("trash end id=\(operation) moved=\(moved.count) failed=\(failed.count)")
    return Outcome(moved: moved, failed: failed)
  }

  /// 移动单项前核对预览时的文件身份，返回可显示的原始错误。
  static func moveReviewedFile(
    _ item: File, operation: UUID, recycle: @Sendable (URL) throws -> Void
  ) -> String? {
    guard item.canRemove, let expected = item.identity, Identity(item.url) == expected else {
      LocalLog.uninstall.notice(
        "trash changed id=\(operation) item=\(item.id, privacy: .private(mask: .hash))")
      return String(localized: "文件已移动或替换，请重新扫描。")
    }
    if item.kind == .support, SharedAppData.companionContainer(for: item.url) != nil {
      LocalLog.uninstall.notice("trash skipped id=\(operation) reason=sharedScripts")
      return String(localized: "共享数据仅供查看。")
    }
    if item.wasEmptyDirectory && !item.confirmedEmptyForRemoval() {
      LocalLog.uninstall.notice(
        "trash skipped id=\(operation) reason=directoryNoLongerEmpty item=\(item.id, privacy: .private(mask: .hash))"
      )
      return String(localized: "无法确认目录仍为空，请重新扫描。")
    }
    do {
      try recycle(item.url)
      return nil
    } catch {
      let systemError = error as NSError
      LocalLog.uninstall.error(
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
