// 按 Bundle ID 识别可能由已卸载 App 留下的文件。只看已知目录的顶层条目，不递归读取应用数据。

import AppKit
import Darwin
import Foundation
import OSLog

nonisolated enum UninstallResidues {
  struct Group: Identifiable, Sendable {
    let id: String
    var data: [AppUninstaller.File] = []
    var background: [AppUninstaller.File] = []
    var isAuxiliary = false
  }

  struct Scan: Sendable {
    let groups: [Group]
    let unreadable: [URL]
    var auxiliary: [Group] = []
  }

  /// 过滤 App 目录、正在运行的 App 和 Launch Services 仍指向有效 App 包的标识符。
  @concurrent
  static func scan(
    _ inventory: UninstallInventory, runningIDs: [String], userLibrary: URL = .libraryDirectory,
    registered: @Sendable (String) -> Bool = hasRegisteredApp,
    applicationRoots: [String] = AppCatalog.directories,
    systemExtensionIDs: [String] = []
  ) async -> Scan {
    var groups: [String: Group] = [:]
    var unreadable: [URL] = []
    var skippedNames = 0
    var sharedEntries = 0
    var excludedEntries = 0
    let locations = Dictionary(grouping: AppUninstaller.userLocations, by: \.directory)
    for (subfolder, rules) in locations {
      let directory = userLibrary.appending(path: subfolder).standardizedFileURL
      let entries: [URL]
      do {
        guard directory.path == directory.resolvingSymlinksInPath().path else {
          unreadable.append(directory)
          continue
        }
        entries = try FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
      } catch {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
          continue
        }
        unreadable.append(directory)
        Log.uninstall.error(
          "residue directory=\(subfolder) domain=\(error.domain) code=\(error.code)")
        continue
      }
      for entry in entries {
        let url = entry.standardizedFileURL
        let name = url.lastPathComponent
        let specific = rules.first { !$0.suffix.isEmpty && name.hasSuffix($0.suffix) }
        guard let rule = specific ?? rules.first(where: { $0.suffix.isEmpty }),
          let status = AppUninstaller.Identity.status(of: url)
        else {
          skippedNames += 1
          continue
        }
        let id = String(name.dropLast(rule.suffix.count))
        if AppDataOwnership.isExcluded(id) {
          excludedEntries += 1
          continue
        }
        if SharedAppData.isSharedIdentifier(id) {
          sharedEntries += 1
          continue
        }
        let fileType = status.st_mode & S_IFMT
        let expected = rule.suffix.isEmpty || rule.suffix == ".savedState" ? S_IFDIR : S_IFREG
        guard isCandidate(id), fileType == expected || fileType == S_IFLNK else {
          skippedNames += 1
          continue
        }
        let key = id.lowercased()
        let file = AppUninstaller.File(
          url: url, kind: rule.kind, identity: AppUninstaller.Identity(url))
        groups[key, default: Group(id: id)].data.append(file)
      }
      if Task.isCancelled { return Scan(groups: [], unreadable: []) }
    }
    let unlinked = inventory.background.filter { $0.appIDs.isEmpty }
    for item in unlinked where referencesMissingApp(item, roots: applicationRoots) {
      let label = item.knownService?.bundleID ?? item.label
      let key = label.lowercased()
      if isCandidate(label), prefixes(key).allSatisfy({ groups[$0] == nil }) {
        groups[key] = Group(id: label)
      }
    }
    for item in unlinked {
      let label = item.knownService?.bundleID ?? item.label
      if let owner = prefixes(label.lowercased()).first(where: { groups[$0] != nil }) {
        groups[owner]?.background.append(item.file)
      }
    }
    let installed = ActiveIDs(
      inventory.apps.flatMap { app in
        AppDataOwnership.identifiers(at: app.url, bundleID: app.bundleID)
      } + runningIDs + systemExtensionIDs)
    var queries: [String: Bool] = [:]
    var kept: [Group] = []
    var auxiliary: [Group] = []
    for var group in groups.values {
      if Task.isCancelled { return Scan(groups: [], unreadable: []) }
      let active =
        installed.contains(group.id)
        || prefixes(group.id).contains { id in
          if let result = queries[id] { return result }
          let exists = registered(id)
          queries[id] = exists
          return exists
        }
      guard !active else { continue }
      if AppDataOwnership.isAuxiliary(group.id) {
        group.isAuxiliary = true
        group.data = group.data.map { file in
          var file = file
          file.identity = nil
          return file
        }
        auxiliary.append(group)
      } else {
        kept.append(group)
      }
    }
    let merged = mergeByProduct(kept)
    let samples = merged.map(\.id).sorted().prefix(3).joined(separator: ",")
    Log.uninstall.notice(
      "residue candidates=\(groups.count) active=\(groups.count - kept.count - auxiliary.count) shown=\(merged.count) auxiliary=\(auxiliary.count) excluded=\(excludedEntries) sharedEntries=\(sharedEntries) skippedNamesOrTypes=\(skippedNames) unreadable=\(unreadable.count) shownSample=\(samples, privacy: .private(mask: .hash))"
    )
    return Scan(
      groups: merged, unreadable: unreadable.sorted { $0.path < $1.path },
      auxiliary: mergeByProduct(auxiliary))
  }

  /// 只在确实找到父标识符时归并子组件，兄弟 App 不按供应商归并。
  private static func mergeByProduct(_ groups: [Group]) -> [Group] {
    let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id.lowercased(), $0) })
    var merged: [String: Group] = [:]
    for group in groups {
      let key = group.id.lowercased()
      let root = prefixes(key).last(where: { byID[$0] != nil }) ?? key
      var target =
        merged[root] ?? Group(id: byID[root]?.id ?? group.id, isAuxiliary: group.isAuxiliary)
      target.data += group.data
      target.background += group.background
      merged[root] = target
    }
    return merged.values.map { group in
      var result = group
      result.data.sort { $0.id < $1.id }
      result.background.sort { $0.id < $1.id }
      return result
    }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
  }

  /// 删除前再查一次 App 目录、进程和 Launch Services，安装回来的 App 会保留原有数据。
  @concurrent
  static func remove(
    _ group: Group, selected: Set<String>, runningIDs: [String],
    installedIDs: @Sendable () async -> [String] = AppDataOwnership.installedIdentifiers,
    registered: @Sendable (String) -> Bool = hasRegisteredApp,
    recycle: @Sendable (URL) throws -> Void = AppUninstaller.moveToTrash
  ) async -> AppUninstaller.Outcome {
    let files = group.data.filter { $0.canRemove && selected.contains($0.id) }
    let operation = UUID()
    Log.uninstall.notice("residue trash start id=\(operation) selected=\(files.count)")
    if SharedAppData.isSharedIdentifier(group.id) {
      Log.uninstall.notice("residue trash blocked id=\(operation) reason=sharedIdentifier")
      let detail = String(localized: "共享数据仅供查看。")
      let requested = group.data.filter { selected.contains($0.id) }
      return .init(moved: [], failed: requested.map { .init(file: $0, detail: detail) })
    }
    let requested = group.data.filter { selected.contains($0.id) }
    guard !requested.isEmpty else { return .init(moved: [], failed: []) }
    let ids = Set([group.id] + requested.compactMap { dataIdentifier(at: $0.url) })
    if group.isAuxiliary
      || ids.contains(where: { AppDataOwnership.isAuxiliary($0) || AppDataOwnership.isExcluded($0) }
      )
    {
      Log.uninstall.notice("residue trash blocked id=\(operation) reason=nonAppData")
      let detail = String(localized: "这项数据属于工具、系统组件或测试，仅供查看。")
      return .init(moved: [], failed: requested.map { .init(file: $0, detail: detail) })
    }
    let installed = ActiveIDs(await installedIDs() + runningIDs)
    if ids.contains(where: { id in
      installed.contains(id) || prefixes(id).contains(where: registered)
    }) {
      Log.uninstall.notice("residue trash blocked id=\(operation) reason=installedOrRunning")
      let detail = String(localized: "检测到可能仍在使用这些文件的 App，请重新扫描。")
      return .init(moved: [], failed: files.map { .init(file: $0, detail: detail) })
    }
    var moved: [AppUninstaller.File] = []
    var failed: [AppUninstaller.Failure] = []
    for file in files {
      if let detail = AppUninstaller.moveReviewedFile(file, operation: operation, recycle: recycle)
      {
        failed.append(.init(file: file, detail: detail))
      } else {
        moved.append(file)
      }
    }
    Log.uninstall.notice(
      "residue trash end id=\(operation) moved=\(moved.count) failed=\(failed.count)")
    return .init(moved: moved, failed: failed)
  }

  /// 从勾选路径还原原始 ID，合并清单里的子项也要独立核对。
  private static func dataIdentifier(at url: URL) -> String? {
    let directory = url.deletingLastPathComponent().lastPathComponent
    let name = url.lastPathComponent
    let rules = AppUninstaller.userLocations.filter { $0.directory == directory }
    let rule =
      rules.first { !$0.suffix.isEmpty && name.hasSuffix($0.suffix) }
      ?? rules.first { $0.suffix.isEmpty }
    return rule.map { String(name.dropLast($0.suffix.count)) }
  }

  /// 只认反向域名形式的标识符，Apple 系统 ID 和共享容器的命名空间不当作候选。
  private static func isCandidate(_ id: String) -> Bool {
    guard id.utf8.count <= 255, prefixes(id).count > 0, AppUninstaller.App.bundleIDIsValid(id)
    else { return false }
    return !id.lowercased().hasPrefix("com.apple.") && !SharedAppData.isSharedIdentifier(id)
  }

  /// 从完整 ID 沿着点分隔符向上查父 ID，直到三个段为止。
  private static func prefixes(_ id: String, minimum: Int = 3) -> [String] {
    let parts = id.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= minimum else { return [] }
    return (minimum...parts.count).reversed().map { parts.prefix($0).joined(separator: ".") }
  }

  /// 已安装的父、子 ID 也可能共用数据。先建立索引，避免逐项遍历所有组件。
  private struct ActiveIDs {
    let installed: Set<String>
    let ancestors: Set<String>

    init(_ ids: [String]) {
      installed = Set(ids.map { $0.lowercased() })
      ancestors = Set(installed.flatMap { UninstallResidues.prefixes($0, minimum: 1) })
    }

    /// 索引同时查完整 ID、安装项的父 ID 和候选项的父 ID。
    func contains(_ id: String) -> Bool {
      var key = id.lowercased()
      if ancestors.contains(key) || installed.contains(key) { return true }
      while let separator = key.lastIndex(of: ".") {
        key = String(key[..<separator])
        if installed.contains(key) { return true }
      }
      return false
    }
  }

  /// Launch Services 的旧记录只在原位置仍有匹配的包、或位置无法确认时才拦截。
  private static func hasRegisteredApp(_ id: String) -> Bool {
    NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id).contains { url in
      guard let actual = AppCatalog.bundleID(at: url.path) else {
        return !definitelyMissing(url)
      }
      return actual.caseInsensitiveCompare(id) == .orderedSame
    }
  }

  /// 启动项直接指向应用目录下已不存在的 App 时，可以独立进入疑似残留。
  private static func referencesMissingApp(
    _ item: UninstallInventory.BackgroundItem, roots: [String]
  ) -> Bool {
    guard let executable = item.targetExecutable, executable.hasPrefix("/") else { return false }
    let path: String
    if let package = executable.range(of: ".app/", options: .caseInsensitive) {
      path = String(executable[..<package.upperBound].dropLast())
    } else if executable.lowercased().hasSuffix(".app") {
      path = executable
    } else {
      return false
    }
    let url = URL(filePath: path).standardizedFileURL
    return roots.contains { url.path.hasPrefix($0 + "/") } && definitelyMissing(url)
  }

  /// 只把 ENOENT 和 ENOTDIR 算作文件缺失，权限错误保留未知状态。
  private static func definitelyMissing(_ url: URL) -> Bool {
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return false }
      var info = stat()
      return stat(path, &info) == -1 && (errno == ENOENT || errno == ENOTDIR)
    }
  }
}
