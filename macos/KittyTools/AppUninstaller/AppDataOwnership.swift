// 卸载数据的保护依据：已安装应用的内嵌组件、系统登记的扩展，以及独立工具和测试偏好。

import Darwin
import Foundation
import OSLog

nonisolated enum AppDataOwnership {
  /// 遍历应用包的标准组件位置，包括直接放在 Contents/Library 下的内嵌包。
  private static let componentDirectories = [
    "Contents/PlugIns", "Contents/XPCServices", "Contents/Library", "Contents/Library/LoginItems",
    "Contents/Library/SystemExtensions", "Contents/Library/LaunchServices",
    "Contents/Library/Helpers", "Contents/Helpers", "Contents/Frameworks",
    "PlugIns", "XPCServices", "Frameworks",
  ]

  /// 这些目录还包含素材和工具，只查直接放在其中的应用与扩展包。
  private static let helperDirectories = [
    "Contents/Components", "Contents/SharedSupport", "Contents/MacOS", "Contents/Resources",
    "Contents/Applications", "Contents/Extensions", "Contents/Library/SecretsEngine",
  ]

  private static let bundleTypes: Set<String> = [
    "app", "appex", "xpc", "systemextension", "dext", "bundle", "framework",
  ]
  private static let frameworkFolders: Set<String> = [
    "Versions", "Helpers", "XPCServices", "PlugIns", "Frameworks", "Contents",
  ]

  /// Synology Drive 的签名主包仍沿用 CloudStationUI，访达与启动项使用另一套标识。
  static let synologyOwner = "com.synology.CloudStationUI"
  private static let synologyHelpers = [
    "com.synology.SynologyDrive.FinderHelper", "com.synology.SynologyDrive.FinderHelper.FinderSync",
  ]

  /// 只匹配已核对的服务和组件，避免认领同厂商的其他产品。
  static func synologyOwnerID(for id: String) -> String? {
    switch id.lowercased() {
    case "com.synology.synologydrive", "com.synology.cloudstationui.fileprovider":
      return synologyOwner
    default:
      return synologyHelpers.contains { $0.caseInsensitiveCompare(id) == .orderedSame }
        ? synologyOwner : nil
    }
  }

  /// 已核对的产品别名，不能用宽泛的供应商前缀替代。
  private static let aliases: [String: [String]] = [
    synologyOwner.lowercased(): synologyHelpers,
    "com.parallels.desktop.appstore": ["com.parallels.desktop.appstore.prlctl"],
    "com.docker.docker": ["com.docker.install"],
    "com.drbuho.disktool.buhontfs": ["com.drbuho.buhontfs.statusbarmenu.pidlock"],
    "com.tencent.lemon": ["com.tencent.LemonUpdate"],
  ]

  struct Evidence: Sendable {
    var bundleIDs: Set<String> = []
    /// 预览按组件原始大小写定位，通用框架只参与残留保护。
    var componentIDs: Set<String> = []
    var sharedIDs: Set<String> = []
    var relatedIDs: Set<String> = []

    /// 多个已安装应用的证据各自保留，只有真实包标识参与父子匹配。
    mutating func merge(_ other: Evidence) {
      bundleIDs.formUnion(other.bundleIDs)
      componentIDs.formUnion(other.componentIDs)
      sharedIDs.formUnion(other.sharedIDs)
      relatedIDs.formUnion(other.relatedIDs)
    }

    /// 共享组、特权助手和旧版产品别名只按完整 ID 核对。
    func protectsData(_ id: String) -> Bool {
      let key = id.lowercased()
      return sharedIDs.contains(key) || relatedIDs.contains { $0.lowercased() == key }
    }
  }

  /// 后台项目和数据清单共用主包声明的助手标识，保留磁盘查找所需的大小写。
  static func declaredHelpers(at app: URL) -> [String] {
    let info = CFBundleCopyInfoDictionaryForURL(app as CFURL) as? [String: Any]
    return (info?["SMPrivilegedExecutables"] as? [String: String])?.keys.map { $0 } ?? []
  }

  /// 已核实的跨版本或跨平台数据标识，归到当前应用下仅供核对。
  static func historicalIdentifiers(for bundleID: String?) -> [String] {
    switch bundleID?.lowercased() {
    case "com.quark.desktop":
      ["com.alibaba.quark.clouddrive", "com.alibaba.quark.clouddrive.helper.Renderer"]
    case "com.openai.codex": ["com.openai.chat"]
    case "com.unity3d.unityeditor5.x": ["com.unity3d.UnityEditor"]
    default: []
    }
  }

  /// Harness 的两种架构共用组件标识。只检查指定目录和版本摘要，不递归扫描依赖树。
  private static func harnessTools(in root: URL) -> (services: [URL], related: Set<String>) {
    let base = root.appending(
      path: "Contents/Resources/app.asar.unpacked/dsh/node_modules/@deepseek-ai")
    var services: [URL] = []
    var related = Set<String>()
    for arch in ["darwin-arm64", "darwin-x64"] {
      let office = base.appending(path: "libreoffice-kit-\(arch)/program/LibreOfficeDev.app")
      if office.resolvingSymlinksInPath().path == office.path,
        let id = AppCatalog.bundleID(at: office.path), id.lowercased() == "org.libreoffice.script"
      {
        // 独立的 LibreOffice 也可能使用该标识，不能当成宿主独占数据。
        related.insert(id)
      }
      let bin = base.appending(path: "dsh-cua-macos/native/bin/\(arch)")
      guard bin.resolvingSymlinksInPath().path == bin.path,
        let versions = try? FileManager.default.contentsOfDirectory(atPath: bin.path)
      else { continue }
      for version in versions where version.wholeMatch(of: /[a-fA-F0-9]{64}/) != nil {
        let service = bin.appending(path: version).appending(path: "DSH Computer Use.app")
        if service.resolvingSymlinksInPath().path == service.path,
          AppCatalog.bundleID(at: service.path)?.lowercased() == "com.deepseek.harness.computer-use"
        {
          services.append(service)
        }
      }
    }
    return (services, related)
  }

  /// JBR 目录也可能装的是其他 OpenJDK，按包内 Java 启动程序自己的完整标识核对。
  static func bundledJBRIdentifier(
    in root: URL, identifier: (String) -> String? = AppCatalog.bundleID(at:)
  ) -> String? {
    let java = root.appending(path: "Contents/jbr/Contents/Home/bin/java")
    guard java.resolvingSymlinksInPath().path == java.path,
      let status = AppUninstaller.Identity.status(of: java), status.st_mode & S_IFMT == S_IFREG,
      FileManager.default.isExecutableFile(atPath: java.path),
      let id = identifier(java.path), id.lowercased() == "com.jetbrains.jbr.java"
    else { return nil }
    return id
  }

  /// 读取已安装 App 的包标识、组件和签名共享组，不把共享组当作 App 命名空间。
  static func evidence(
    at app: URL, bundleID: String?,
    signing: @Sendable (URL) -> SharedAppData.Signing? = SharedAppData.signing(at:)
  ) -> Evidence {
    var found = Evidence(
      bundleIDs: Set(bundleID.map { [$0.lowercased()] } ?? []),
      relatedIDs: Set(historicalIdentifiers(for: bundleID)))
    found.relatedIDs.formUnion(
      declaredHelpers(at: app).filter {
        AppUninstaller.App.bundleIDIsValid($0) && !isAuxiliary($0) && !isExcluded($0)
          && !SharedAppData.isSharedIdentifier($0)
      })
    var visited: Set<String> = []
    let root = app.resolvingSymlinksInPath().standardizedFileURL
    if let bundleID, let names = aliases[bundleID.lowercased()] {
      found.bundleIDs.formUnion(names.map { $0.lowercased() })
      found.componentIDs.formUnion(names)
    }

    func walk(_ url: URL, depth: Int, helpersOnly: Bool = false) {
      var directory: ObjCBool = false
      guard depth > 0, FileManager.default.fileExists(atPath: url.path, isDirectory: &directory),
        directory.boolValue
      else { return }
      let real = url.resolvingSymlinksInPath().standardizedFileURL
      guard real.path == root.path || real.path.hasPrefix(root.path + "/"),
        visited.insert(real.path).inserted
      else { return }
      let kind = real.pathExtension.lowercased()
      if bundleTypes.contains(kind) {
        if let id = AppCatalog.bundleID(at: real.path) {
          found.bundleIDs.insert(id.lowercased())
          if kind != "framework", kind != "bundle", id.lowercased() != bundleID?.lowercased() {
            found.componentIDs.insert(id)
          }
        }
        if kind != "framework", kind != "bundle", let code = signing(real) {
          found.sharedIDs.formUnion(SharedAppData.declaredIdentifiers(code))
        }
        for folder in componentDirectories { walk(real.appending(path: folder), depth: depth - 1) }
        if kind == "app" {
          for folder in helperDirectories {
            walk(real.appending(path: folder), depth: depth - 1, helpersOnly: true)
          }
        }
        if kind == "framework" { walk(real.appending(path: "Versions"), depth: depth - 1) }
      } else {
        guard
          let entries = try? FileManager.default.contentsOfDirectory(
            at: real, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        else { return }
        let versionRoot = real.lastPathComponent == "Versions"
        for entry in entries {
          if helpersOnly {
            let kind = entry.pathExtension.lowercased()
            guard kind == "app" || kind == "appex" else { continue }
          }
          if bundleTypes.contains(entry.pathExtension.lowercased()) || versionRoot
            || frameworkFolders.contains(entry.lastPathComponent)
          {
            walk(entry, depth: depth - 1)
          }
        }
      }
    }

    // 微信小程序的助手位于内嵌应用的 Framework/Versions/<版本>/Helpers 下。
    walk(root, depth: 9)
    if bundleID?.lowercased().hasPrefix("com.jetbrains.") == true {
      walk(root.appending(path: "Contents/jbr/Contents/Frameworks"), depth: 6, helpersOnly: true)
      // 多款 IDE 共用同一渲染器偏好，只有实际携带该组件的产品才显示可能关联。
      let renderers = found.componentIDs.filter {
        ["org.jcef.jcef.helper.renderer", "com.jetbrains.cefserver.helper.renderer"].contains(
          $0.lowercased())
      }
      found.componentIDs.subtract(renderers)
      found.relatedIDs.formUnion(renderers)
      if let java = bundledJBRIdentifier(in: root) { found.relatedIDs.insert(java) }
    }
    if bundleID?.lowercased() == "com.deepseek.dsh" {
      let tools = harnessTools(in: root)
      found.relatedIDs.formUnion(tools.related)
      for service in tools.services { walk(service, depth: 7) }
    }
    if bundleID?.lowercased() == "com.apple.dt.xcode" {
      // 模拟器及其扩展位于开发工具目录，不递归扫描 SDK 或项目模板。
      walk(root.appending(path: "Contents/Developer/Applications"), depth: 6, helpersOnly: true)
      // Current 可指向包内具体版本。命令行工具也提供同标识的 Python，只提示可能关联。
      let python = root.appending(
        path:
          "Contents/Developer/Library/Frameworks/Python3.framework/Versions/Current/Resources/Python.app"
      ).resolvingSymlinksInPath().standardizedFileURL
      if python.path.hasPrefix(root.path + "/"),
        let id = AppCatalog.bundleID(at: python.path), id.lowercased() == "com.apple.python3"
      {
        found.relatedIDs.insert(id)
      }
    }
    // ChatGPT 的服务包位于资源依赖目录深处。只核对这个固定位置，客户端复用 SharedSupport 扫描。
    if bundleID?.lowercased() == "com.openai.codex" {
      let service = root.appending(
        path: "Contents/Resources/cua_node/lib/node_modules/@oai/sky/Codex Computer Use.app")
      if service.resolvingSymlinksInPath().path == service.path,
        AppCatalog.bundleID(at: service.path)?.lowercased() == "com.openai.sky.cuaservice"
      {
        walk(service, depth: 7)
      }
    }
    if let wrapped = AppCatalog.wrappedBundle(root) { walk(wrapped, depth: 7) }
    return found
  }

  /// 读取系统扩展登记。应用主程序消失后，扩展仍可能在系统里启用。
  static func systemExtensionIDs() async -> [String] {
    do {
      let result = try await Subprocess.run(
        "/usr/bin/systemextensionsctl", ["list"], captures: true, timeout: .seconds(4),
        quality: .utility, stopsOnCancel: true, outputLimit: 64 * 1024)
      if result.status == 0 && !result.overflowed {
        return registeredExtensions(in: result.output)
      }
      LocalLog.uninstall.error(
        "system extension list failed status=\(result.status) signaled=\(result.signaled) overflow=\(result.overflowed)"
      )
    } catch {
      let failure = error as NSError
      LocalLog.uninstall.error(
        "system extension list error domain=\(failure.domain) code=\(failure.code)")
    }
    return []
  }

  /// 每条扩展登记的 Team ID 后面是 Bundle ID，列格式中启用标志可能为空。
  static func registeredExtensions(in listing: String) -> [String] {
    listing.split(whereSeparator: \.isNewline).compactMap { line in
      let columns = line.split(whereSeparator: \.isWhitespace)
      guard let team = columns.firstIndex(where: { $0.wholeMatch(of: /[A-Z0-9]{10}/) != nil }),
        team + 1 < columns.count
      else { return nil }
      let id = String(columns[team + 1])
      return AppUninstaller.App.bundleIDIsValid(id) ? id.lowercased() : nil
    }
  }

  /// 扫描和预览复用相同的应用与组件归属证据。
  static func installedEvidence(
    _ apps: [AppUninstaller.App],
    signing: @Sendable (URL) -> SharedAppData.Signing? = SharedAppData.signing(at:)
  ) -> Evidence {
    apps.reduce(into: Evidence()) { result, app in
      result.merge(evidence(at: app.url, bundleID: app.bundleID, signing: signing))
    }
  }

  /// 移动前重新读取应用、组件签名和系统扩展登记。
  @concurrent
  static func installedEvidence() async -> Evidence {
    var result = UninstallInventory.applicationItems().reduce(into: Evidence()) { result, app in
      result.merge(evidence(at: URL(filePath: app.target), bundleID: app.appBundleID))
    }
    result.bundleIDs.formUnion(await systemExtensionIDs())
    return result
  }

  /// 测试域和系统打印偏好不属于卸载残留。
  static func isExcluded(_ id: String) -> Bool {
    let key = id.lowercased()
    return key.hasPrefix("launchpad.system-gesture.test.")
      || key.hasPrefix("org.cups.")
  }

  enum PreferenceKind: Sendable {
    case ordinary, empty, java, windowState, unity

    /// 文件格式能确认偏好类型，不能据此推断具体项目或独占归属。
    var title: LocalizedStringResource? {
      switch self {
      case .java: "Java 偏好设置"
      case .windowState: "窗口状态偏好"
      case .unity: "Unity 运行时偏好"
      case .ordinary, .empty: nil
      }
    }
  }

  /// IDE 的 Java 偏好域仅接受完整产品代码和三位构建分支或反馈域。
  static func idePreferenceCode(_ id: String) -> String? {
    guard let match = id.wholeMatch(of: /jetbrains[.]([a-z]{2,4})[.](?:[0-9]{3}|csat)/) else {
      return nil
    }
    return String(match.1)
  }

  /// AppKit 自动保存的窗口与文件面板字段。含有应用自定义字段时保留普通偏好分类。
  private static let windowStateKeys: Set<String> = [
    "NSWindowAllowsImplicitFullScreen", "NSNavPanelExpandedSizeForOpenMode",
    "NSOSPLastRootDirectory", "NSNavLastUserSetHideExtensionButtonState",
    "NSWindow Frame NSNavPanelAutosaveName",
  ]

  /// macOS 的 Java Preferences 用斜杠路径作为顶层键，值是对应的节点字典。
  /// 只检查已识别为偏好的小文件，日志不记录字段或内容。
  static func preferenceKind(_ file: AppUninstaller.File, identifier: String) -> PreferenceKind {
    let limit = 256 * 1024
    guard file.kind == .settings, file.canRemove, let identity = file.identity,
      AppUninstaller.Identity(file.url) == identity
    else { return .ordinary }
    let fd = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return .ordinary }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var status = stat()
    guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
      status.st_dev == identity.device, status.st_ino == identity.inode,
      status.st_size <= limit, let data = try? handle.read(upToCount: limit + 1),
      data.count <= limit,
      let entries = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else { return .ordinary }
    if entries.isEmpty { return .empty }
    if windowStateKeys.isSuperset(of: entries.keys) { return .windowState }
    // macOS 上 Unity 的编辑器运行和独立播放器都能产生项目偏好，不能据此推断用户卸载过 App。
    if (entries["UnitySelectMonitor"] != nil && entries["unity.player_session_count"] != nil)
      || (identifier.lowercased().hasPrefix("unity.")
        && entries["UnityGraphicsQuality"] != nil && entries["unity.cloud_userid"] != nil)
    {
      return .unity
    }
    let prefix = "/" + identifier.replacing(".", with: "/") + "/"
    let java = entries.allSatisfy {
      $0.key.hasPrefix(prefix) && $0.key.hasSuffix("/") && $0.value is [String: Any]
    }
    return java ? .java : .ordinary
  }

  /// 这些偏好域包含下划线，不是常规 Bundle ID。只按完整名称识别，不扩展到其他文件。
  static let auxiliaryPreferenceDomains: Set<String> = [
    "com.breakpad.crash_report_sender", "com.revenuecat.user_defaults",
    "com.amplitude.storage.amplitude-swift-identify-default_instance",
    "com.amplitude.storage.amplitude-swift-storage-default_instance",
  ]

  /// 已核对的命令行工具、SDK 和运行组件只在单独的只读区域展示。
  static func isAuxiliary(_ id: String) -> Bool {
    let key = id.lowercased()
    // Microsoft 365 共用偏好域，不能把所有 office.* 子产品一并归到这里。
    if key == "com.microsoft.office" || auxiliaryPreferenceDomains.contains(key) { return true }
    return [
      "ai.bloop.vibe-kanban", "com.amplitude.storage", "com.android.emulator",
      "com.bugsnag.bugsnag", "com.charcoaldesign.swiftformat", "com.google.googleupdater",
      "com.google.keystone", "com.hackemist.sdimagecache",
      "com.jetbrains.jbr.java", "com.logi.ghub", "com.plausiblelabs.crashreporter",
      "com.qtproject.designer",
      "dev.biomejs.biome", "io.github.skylot.jadx", "jetbrains", "main.kts.compiled.cache",
      "org.jcef",
      "org.rust-lang.miri", "org.swift.swiftpm",
    ].contains { key == $0 || key.hasPrefix($0 + ".") }
  }
}
