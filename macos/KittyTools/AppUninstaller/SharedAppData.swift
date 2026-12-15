// macOS 应用组数据的归属：从应用签名读共享组声明，按目录名定位，只供检查。

import Foundation
import Security

nonisolated enum SharedAppData {
  struct Signing: Sendable {
    let team: String?
    let groups: [String]
  }

  /// 用签名声明认领共享组，不依赖应用显示名或可执行文件名。
  static func signing(at url: URL) -> Signing? {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code
    else { return nil }
    var information: CFDictionary?
    guard
      SecCodeCopySigningInformation(
        code, SecCSFlags(rawValue: kSecCSSigningInformation), &information
      ) == errSecSuccess, let values = information as? [String: Any]
    else { return nil }
    let entitlements = values[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
    return Signing(
      team: values[kSecCodeInfoTeamIdentifier as String] as? String,
      groups: entitlements?["com.apple.security.application-groups"] as? [String] ?? [])
  }

  /// Team ID 加命名空间是另一类标识，不能作为独占 Bundle ID 清理。
  static func isSharedIdentifier(_ id: String) -> Bool {
    let key = id.lowercased()
    if key.hasPrefix("group.") || key.hasPrefix("systemgroup.") { return true }
    guard let separator = id.firstIndex(of: ".") else { return false }
    return id[..<separator].wholeMatch(of: /[A-Z0-9]{10}/) != nil
  }

  /// 同时核对所在目录和原始文件名，保护无归属信息的共享文件。
  static func protects(_ url: URL) -> Bool {
    url.deletingLastPathComponent().lastPathComponent == "Group Containers"
      || isSharedIdentifier(url.lastPathComponent)
  }

  /// 旧应用组可能没有团队前缀。只核对同一 Library 下完整同名的真实共享容器。
  static func companionContainer(for script: URL) -> URL? {
    let parent = script.deletingLastPathComponent()
    guard parent.lastPathComponent == "Application Scripts" else { return nil }
    let folder = parent.deletingLastPathComponent().appending(path: "Group Containers")
    let container = folder.appending(path: script.lastPathComponent)
    guard folder.resolvingSymlinksInPath().path == folder.path,
      let info = AppUninstaller.Identity.status(of: container), info.st_mode & S_IFMT == S_IFDIR
    else { return nil }
    return container
  }

  /// 同名只能提示共享关系，保留空目录标记，签名已确认的条目优先。
  static func protectPairedScripts(_ files: inout [AppUninstaller.File]) {
    for index in files.indices where files[index].kind == .support {
      let script = files[index].url
      guard let container = companionContainer(for: script) else { continue }
      var item = AppUninstaller.File(url: script, kind: .groupScripts, possibleAssociation: true)
      item.wasEmptyDirectory = item.isEmptyDirectory()
      files[index] = item
      guard !files.contains(where: { $0.id == container.path }) else { continue }
      var group = AppUninstaller.File(
        url: container, kind: .groupContainer, possibleAssociation: true)
      group.wasEmptyDirectory = group.isEmptyDirectory()
      files.append(group)
    }
  }

  /// 系统目录可能保留同一团队声明的组名，也可能省略签名里的 Team ID。
  static func declaredIdentifiers(_ signing: Signing) -> Set<String> {
    let team = normalizedTeam(signing.team)
    return Set(
      signing.groups.filter { AppUninstaller.App.bundleIDIsValid($0) }.flatMap { group in
        let key = group.lowercased()
        guard let team else { return [key] }
        let prefix = team + "."
        if key.hasPrefix(prefix) {
          let localID = String(key.dropFirst(prefix.count))
          return AppUninstaller.App.bundleIDIsValid(localID) ? [key, localID] : [key]
        }
        if !isSharedIdentifier(group) || key.hasPrefix("group.") { return [key, prefix + key] }
        return [key]
      })
  }

  /// 只接受签名里的标准团队标识。
  private static func normalizedTeam(_ value: String?) -> String? {
    value.flatMap { $0.wholeMatch(of: /[A-Z0-9]{10}/) != nil ? $0.lowercased() : nil }
  }

  /// 不完整包的签名可能缺失。只按包内实际组件的完整标识关联，不推断其他同团队目录。
  static func embeddedGroupIDs(in app: URL, bundleID: String) -> Set<String> {
    let evidence = AppDataOwnership.evidence(at: app, bundleID: bundleID, signing: { _ in nil })
    let prefix = bundleID.lowercased() + "."
    return evidence.componentIDs.filter { id in
      let parts = id.split(separator: ".", maxSplits: 1)
      return parts.count == 2 && normalizedTeam(String(parts[0])) != nil
        && parts[1].lowercased().hasPrefix(prefix) && AppUninstaller.App.bundleIDIsValid(id)
    }
  }

  /// 预览显示已声明的组，以及符合签名或包内组件标识的历史目录。
  static func files(
    bundleID: String, signing: Signing?, declared: Set<String>,
    embedded: Set<String> = [], in library: URL
  ) -> [AppUninstaller.File] {
    let team = normalizedTeam(signing?.team)
    let bundle = bundleID.lowercased()
    let componentPrefix = team.map { $0 + "." + bundle + "." }
    var candidates = Set<String>()
    if let team, AppUninstaller.App.bundleIDIsValid(bundleID) {
      let parts = bundle.split(separator: ".")
      let parents =
        parts.count >= 3
        ? (3...parts.count).map {
          parts.prefix($0).joined(separator: ".")
        } : [bundle]
      candidates = Set(parents.map { team + "." + $0 })
      // 同一产品也可能留下 group. 形式的旧目录。仅在主包签名明确声明团队组时提示关联。
      if signing?.groups.contains(where: { $0.lowercased() == team + "." + bundle }) == true {
        candidates.insert("group." + bundle)
      }
    }
    guard !declared.isEmpty || !candidates.isEmpty || !embedded.isEmpty else { return [] }
    let locations: [(String, AppUninstaller.Kind)] = [
      ("Group Containers", .groupContainer), ("Application Scripts", .groupScripts),
      ("Containers", .container),
    ]
    return locations.flatMap { directory, kind -> [AppUninstaller.File] in
      let folder = library.appending(path: directory).standardizedFileURL
      guard folder.path == folder.resolvingSymlinksInPath().path,
        let entries = try? FileManager.default.contentsOfDirectory(
          at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
      else { return [] }
      return entries.compactMap { entry -> AppUninstaller.File? in
        let id = entry.lastPathComponent.lowercased()
        // 普通容器仍由主包和组件清单处理，只额外展示带团队前缀的子标识。
        let child =
          componentPrefix.map { id.hasPrefix($0) } == true
          && AppUninstaller.App.bundleIDIsValid(id)
        if embedded.contains(id) {
          guard let status = AppUninstaller.Identity.status(of: entry),
            status.st_mode & S_IFMT == S_IFDIR
          else { return nil }
        }
        guard
          embedded.contains(id) || child
            || (kind != .container && (declared.contains(id) || candidates.contains(id)))
        else { return nil }
        var file = AppUninstaller.File(
          url: entry.standardizedFileURL, kind: kind, possibleAssociation: !declared.contains(id))
        file.wasEmptyDirectory = file.isEmptyDirectory()
        return file
      }.sorted { $0.id < $1.id }
    }
  }
}
