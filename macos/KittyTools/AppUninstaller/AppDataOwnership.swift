// 卸载数据的保护依据：已安装应用的内嵌组件、系统登记的扩展，以及独立工具和测试偏好。

import Foundation
import OSLog

nonisolated enum AppDataOwnership {
  /// 仅遍历应用包的标准组件目录，不递归扫描 Resources、外部卷或用户资料。
  private static let componentDirectories = [
    "Contents/PlugIns", "Contents/XPCServices", "Contents/Library/LoginItems",
    "Contents/Library/SystemExtensions", "Contents/Library/LaunchServices",
    "Contents/Library/Helpers", "Contents/Helpers", "Contents/Frameworks",
    "PlugIns", "XPCServices", "Frameworks",
  ]

  private static let bundleTypes: Set<String> = [
    "app", "appex", "xpc", "systemextension", "dext", "bundle", "framework",
  ]
  private static let frameworkFolders: Set<String> = [
    "Versions", "Helpers", "XPCServices", "PlugIns", "Frameworks", "Contents",
  ]

  /// 已核对的产品别名，不能用宽泛的供应商前缀替代。
  private static let aliases: [String: [String]] = [
    "com.docker.docker": ["com.docker.install"],
    "com.drbuho.disktool.buhontfs": ["com.drbuho.buhontfs.statusbarmenu.pidlock"],
    "com.tencent.lemon": ["com.tencent.lemonupdate"],
  ]

  /// 取一个已安装 App 的真实组件 ID，包含移动版包装内的 App 和嵌套 helper。
  static func identifiers(at app: URL, bundleID: String?) -> Set<String> {
    var found = Set(bundleID.map { [$0.lowercased()] } ?? [])
    var visited: Set<String> = []
    let root = app.resolvingSymlinksInPath().standardizedFileURL
    if let bundleID { found.formUnion(aliases[bundleID.lowercased()] ?? []) }

    func walk(_ url: URL, depth: Int) {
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
        if let id = AppCatalog.bundleID(at: real.path) { found.insert(id.lowercased()) }
        for folder in componentDirectories { walk(real.appending(path: folder), depth: depth - 1) }
        if kind == "framework" { walk(real.appending(path: "Versions"), depth: depth - 1) }
      } else {
        guard
          let entries = try? FileManager.default.contentsOfDirectory(
            at: real, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        else { return }
        let versionRoot = real.lastPathComponent == "Versions"
        for entry in entries {
          if bundleTypes.contains(entry.pathExtension.lowercased()) || versionRoot
            || frameworkFolders.contains(entry.lastPathComponent)
          {
            walk(entry, depth: depth - 1)
          }
        }
      }
    }

    walk(root, depth: 7)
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
      Log.uninstall.error(
        "system extension list failed status=\(result.status) signaled=\(result.signaled) overflow=\(result.overflowed)"
      )
    } catch {
      let failure = error as NSError
      Log.uninstall.error(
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

  /// 执行前重新读入应用、组件与系统扩展，在扫描和清理两端使用同一保护依据。
  @concurrent
  static func installedIdentifiers() async -> [String] {
    let apps = AppCatalog.applications()
    let components = apps.flatMap { app in
      identifiers(at: URL(filePath: app.target), bundleID: app.appBundleID)
    }
    return components + (await systemExtensionIDs())
  }

  /// 测试域和系统打印偏好不属于卸载残留。
  static func isExcluded(_ id: String) -> Bool {
    let key = id.lowercased()
    return key.hasPrefix("launchpad.system-gesture.test.")
      || key.hasPrefix("org.cups.")
  }

  /// 已核对的命令行工具、SDK 和运行组件只在单独的只读区域展示。
  static func isAuxiliary(_ id: String) -> Bool {
    let key = id.lowercased()
    return [
      "ai.bloop.vibe-kanban", "com.amplitude.storage", "com.android.emulator",
      "com.bugsnag.bugsnag", "com.charcoaldesign.swiftformat", "com.hackemist.sdimagecache",
      "com.jetbrains.jbr.java", "com.logi.ghub", "com.plausiblelabs.crashreporter",
      "com.qtproject.designer",
      "dev.biomejs.biome", "jetbrains", "main.kts.compiled.cache", "org.jcef",
      "org.rust-lang.miri", "org.swift.swiftpm",
    ].contains { key == $0 || key.hasPrefix($0 + ".") }
  }
}
