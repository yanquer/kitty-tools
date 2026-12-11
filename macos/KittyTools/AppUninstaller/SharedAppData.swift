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

  /// 预览只匹配签名声明的组，以及签名团队和产品命名空间都匹配的历史目录。
  static func files(bundleID: String, signing: Signing, in library: URL) -> [AppUninstaller.File] {
    let team = signing.team.flatMap {
      $0.wholeMatch(of: /[A-Z0-9]{10}/) != nil ? $0.lowercased() : nil
    }
    let declared = Set(
      signing.groups.filter { AppUninstaller.App.bundleIDIsValid($0) }.flatMap { group in
        let id = group.lowercased()
        if let team, !isSharedIdentifier(group) || group.lowercased().hasPrefix("group.") {
          return [id, team + "." + id]
        }
        return [id]
      })
    let bundle = bundleID.lowercased()
    let candidates: Set<String>
    if let team, AppUninstaller.App.bundleIDIsValid(bundleID) {
      let parts = bundle.split(separator: ".")
      let parents =
        parts.count >= 3
        ? (3...parts.count).map {
          parts.prefix($0).joined(separator: ".")
        } : [bundle]
      candidates = Set(parents.map { team + "." + $0 })
    } else {
      candidates = []
    }
    guard !declared.isEmpty || !candidates.isEmpty else { return [] }
    let locations: [(String, AppUninstaller.Kind)] = [
      ("Group Containers", .groupContainer), ("Application Scripts", .groupScripts),
    ]
    return locations.flatMap { directory, kind -> [AppUninstaller.File] in
      let folder = library.appending(path: directory).standardizedFileURL
      guard folder.path == folder.resolvingSymlinksInPath().path,
        let entries = try? FileManager.default.contentsOfDirectory(
          at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
      else { return [] }
      return entries.compactMap { entry -> AppUninstaller.File? in
        let id = entry.lastPathComponent.lowercased()
        guard declared.contains(id) || candidates.contains(id) else { return nil }
        return AppUninstaller.File(
          url: entry.standardizedFileURL, kind: kind, possibleAssociation: !declared.contains(id))
      }.sorted { $0.id < $1.id }
    }
  }
}
