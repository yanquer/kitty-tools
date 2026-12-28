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
    var productName: String? = nil
    var containerDisplayName: String? = nil

    /// 只查主标识对应的真实应用容器，不能拿登录助手、扩展或链接的显示名代替产品名。
    func mainContainerName(
      displayName: (String) -> String = FileManager.default.displayName(atPath:)
    ) -> String? {
      let names = Set(
        data.compactMap { file -> String? in
          guard file.kind == .container,
            file.url.lastPathComponent.caseInsensitiveCompare(id) == .orderedSame,
            AppUninstaller.Identity(file.url) != nil,
            let info = AppUninstaller.Identity.status(of: file.url),
            info.st_mode & S_IFMT == S_IFDIR
          else { return nil }
          let name = displayName(file.id).trimmingCharacters(in: .whitespacesAndNewlines)
          guard !name.isEmpty, name.caseInsensitiveCompare(id) != .orderedSame,
            name.rangeOfCharacter(from: .controlCharacters) == nil
          else { return nil }
          return name
        })
      return names.count == 1 ? names.first : nil
    }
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
    systemExtensionIDs: [String] = [],
    groupSigning: @Sendable (URL) -> SharedAppData.Signing? = SharedAppData.signing(at:)
  ) async -> Scan {
    var groups: [String: Group] = [:]
    var unreadable: [URL] = []
    var skippedNames = 0
    var sharedEntries = 0
    var excludedEntries = 0
    let locations = Dictionary(grouping: AppUninstaller.userLocations, by: \.directory)
    // 先核实容器，再允许同名的两段式应用数据进入清单。
    var shortIDs = Set<String>()
    for subfolder in ["Containers"] + locations.keys.filter({ $0 != "Containers" }) {
      guard let rules = locations[subfolder] else { continue }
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
        LocalLog.uninstall.error(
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
        let key = id.lowercased()
        if subfolder == "Containers", fileType == S_IFDIR, id.split(separator: ".").count == 2,
          AppUninstaller.App.bundleIDIsValid(id), !key.hasPrefix("com.apple")
        {
          shortIDs.insert(key)
        }
        let toolPreference =
          rule.kind == .settings && fileType == S_IFREG
          && AppDataOwnership.auxiliaryPreferenceDomains.contains(key)
        guard isCandidate(id) || shortIDs.contains(key) || toolPreference,
          fileType == expected || fileType == S_IFLNK
        else {
          skippedNames += 1
          continue
        }
        let file = AppUninstaller.File(
          url: url, kind: rule.kind, identity: AppUninstaller.Identity(url))
        groups[key, default: Group(id: id)].data.append(file)
      }
      if Task.isCancelled { return Scan(groups: [], unreadable: []) }
    }
    // 缺少主程序的包保留原位置供核对，不作为整包删除的依据。
    for (id, urls) in inventory.incompleteApps
    where isCandidate(id) && !AppDataOwnership.isExcluded(id) {
      groups[id.lowercased(), default: Group(id: id)].data += urls.map {
        AppUninstaller.File(url: $0, kind: .incompleteApp)
      }
    }
    let unlinked = inventory.background.filter { $0.appIDs.isEmpty && !$0.emptyConfiguration }
    for item in unlinked where referencesMissingApp(item, roots: applicationRoots) {
      let label = item.knownService?.bundleID ?? item.label
      let key = label.lowercased()
      if isCandidate(label), prefixes(key, minimum: 2).allSatisfy({ groups[$0] == nil }) {
        groups[key] = Group(id: label)
      }
    }
    for item in unlinked {
      let label = item.knownService?.bundleID ?? item.label
      if let owner = prefixes(label.lowercased(), minimum: 2).first(where: { groups[$0] != nil }) {
        groups[owner]?.background.append(item.file)
      }
    }
    let evidence = AppDataOwnership.installedEvidence(inventory.apps, signing: groupSigning)
    let installed = ActiveIDs(Array(evidence.bundleIDs) + runningIDs + systemExtensionIDs)
    var activeCount = 0
    var queries: [String: Bool] = [:]
    var kept: [Group] = []
    for var group in groups.values {
      if Task.isCancelled { return Scan(groups: [], unreadable: []) }
      // 仅为已有容器佐证的两段式主标识查询登记，不能把普通厂商前缀当成应用。
      var owners = possibleOwnerIDs(group.id)
      if let parent = shortParent(of: group.id), shortIDs.contains(parent.lowercased()),
        let actual = groups[parent.lowercased()]?.id
      {
        owners.append(actual)
      }
      let active =
        evidence.protectsData(group.id) || installed.contains(group.id)
        || owners.contains { id in
          if let result = queries[id] { return result }
          let exists = registered(id)
          queries[id] = exists
          return exists
        }
      if active {
        activeCount += 1
        continue
      }
      let packages = group.data.filter { $0.kind == .incompleteApp }
      if !packages.isEmpty {
        let components = packages.flatMap {
          SharedAppData.embeddedGroupIDs(in: $0.url, bundleID: group.id)
        }.filter { !installed.contains($0) && !evidence.protectsData($0) && !registered($0) }
        group.data += SharedAppData.files(
          bundleID: group.id, signing: nil, declared: [],
          embedded: Set(components.map { $0.lowercased() }), in: userLibrary)
      }
      let originalCount = group.data.count
      group = classifyToolData(group)
      if let code = AppDataOwnership.idePreferenceCode(group.id),
        inventory.uniqueIDECodes.contains(code)
      {
        group.data.removeAll { $0.preferenceKind == .java }
      }
      excludedEntries += originalCount - group.data.count
      guard !group.data.isEmpty || !group.background.isEmpty else { continue }
      kept.append(group)
    }
    // 已确认归属的助手与主包先合并，再按整组是否仅含辅助数据分区。
    let products = mergeByProduct(kept)
    let merged = products.filter { !$0.isAuxiliary }
    let auxiliary = products.filter(\.isAuxiliary)
    let samples = merged.map(\.id).sorted().prefix(3).joined(separator: ",")
    LocalLog.uninstall.notice(
      "residue candidates=\(groups.count) active=\(activeCount) shown=\(merged.count) auxiliary=\(auxiliary.count) excluded=\(excludedEntries) sharedEntries=\(sharedEntries) skippedNamesOrTypes=\(skippedNames) unreadable=\(unreadable.count) shownSample=\(samples, privacy: .private(mask: .hash))"
    )
    return Scan(
      groups: merged, unreadable: unreadable.sorted { $0.path < $1.path },
      auxiliary: auxiliary)
  }

  /// 空偏好字典不能证明 App 归属，工具数据只供查看，保留同组的其他文件。
  private static func classifyToolData(_ group: Group) -> Group {
    var result = group
    let knownTool = AppDataOwnership.isAuxiliary(group.id)
    var readOnly = 0
    result.data = group.data.compactMap { file in
      let kind = AppDataOwnership.preferenceKind(file, identifier: group.id)
      if kind == .empty { return nil }
      var item = file
      item.preferenceKind = kind
      item.wasEmptyDirectory = file.isEmptyDirectory()
      if knownTool || kind != .ordinary {
        item.identity = nil
        readOnly += 1
      }
      return item
    }
    result.isAuxiliary = knownTool || (readOnly > 0 && readOnly == result.data.count)
    SharedAppData.protectPairedScripts(&result.data)
    return result
  }

  /// 只读偏好按已核实的产品代码或完整实例标识归组，不从公共前缀推断宿主。
  private static func auxiliaryGroupID(_ group: Group, in byID: [String: Group]) -> String? {
    guard group.isAuxiliary else { return nil }
    // DataGrip 使用 DB 构建代码。只有主偏好与内部 Java 节点同时存在才关联。
    if AppDataOwnership.idePreferenceCode(group.id) == "db",
      group.background.isEmpty, !group.data.isEmpty,
      group.data.allSatisfy({ $0.preferenceKind == .java }),
      let product = byID["com.jetbrains.datagrip"], product.isAuxiliary,
      product.data.contains(where: { $0.kind == .settings })
    {
      return product.id
    }
    // Amplitude Swift 仅合并同一实例的识别域与存储域。
    let prefix = "com.amplitude.storage.amplitude-swift-"
    let key = group.id.lowercased()
    guard key.hasPrefix(prefix) else { return nil }
    let identify = prefix + "identify-"
    guard key.hasPrefix(identify), group.background.isEmpty,
      group.data.allSatisfy({ $0.kind == .settings })
    else { return group.id }
    let instance = String(key.dropFirst(identify.count))
    guard instance == "default_instance" || instance.wholeMatch(of: /[0-9a-f]+/) != nil
    else { return group.id }
    let matches = [prefix + instance, prefix + "storage-" + instance].compactMap { byID[$0] }
    guard matches.count == 1, let storage = matches.first, storage.isAuxiliary,
      storage.background.isEmpty, storage.data.allSatisfy({ $0.kind == .settings })
    else { return group.id }
    return storage.id
  }

  /// 名称只用于展示和搜索。优先读取同标识包的名称，多个副本名称冲突时保留原标识。
  private static func productName(for group: Group) -> String? {
    let names = Set(
      group.data.compactMap { file -> String? in
        guard file.kind == .incompleteApp,
          let info = CFBundleCopyInfoDictionaryForURL(file.url as CFURL) as? [String: Any],
          let id = info["CFBundleIdentifier"] as? String,
          id.caseInsensitiveCompare(group.id) == .orderedSame
        else { return nil }
        for field in ["CFBundleName", "CFBundleDisplayName"] {
          if let name = info[field] as? String, !name.isEmpty,
            name.rangeOfCharacter(from: .controlCharacters) == nil
          {
            return name
          }
        }
        return nil
      })
    if !names.isEmpty { return names.count == 1 ? names.first : nil }
    // 仅按已核对的完整产品标识查名，不根据厂商或相似后缀猜测。
    switch group.id.lowercased() {
    // App Store 条目 1238379385 和 1633244019，按主包完整标识区分两款日历。
    case "biz.codespark.xcalendarapp.native.ios": return "One Calendar"
    case "com.nanshanbei.gtdcalendar": return String(localized: "轻历")
    // Better365 的 Cleaner 与超级右键专业版分别对应商店条目 1597938160、1550403011。
    case "cn.better365.cleaner": return "Better365 Cleaner"
    case "cn.better365.irightmousepro": return String(localized: "超级右键专业版")
    // 腾讯设计的偏好域沿用 cocraft，来自 ArdotMainWindow 与 tencent_design_app_version 的交叉核对。
    case "com.tencent.cocraft": return String(localized: "腾讯设计 Ardot")
    // 按 Homebrew/homebrew-cask 的 quit 标识和实际数据域精确匹配，不使用其通配删除规则。
    case "com.dwarvesv.minimalbar": return "Hidden Bar"
    case "com.macpaw.zh.cleanmymac4": return String(localized: "CleanMyMac X 中文版")
    case "com.nektony.disk-expert-siii": return "Disk Expert"
    case "com.nektony.funter-siii": return "Funter"
    case "com.nspektor.macos.calendar-366-ii": return "Calendar 366 II"
    case "com.operasoftware.opera": return "Opera"
    case "com.raycast.macos": return "Raycast"
    case "com.tencent.tenvideo": return String(localized: "腾讯视频")
    case "com.youdao.youdaodict": return String(localized: "网易有道词典")
    case "org.cindori.sensei": return "Sensei"
    case "com.galambalazs.neo-noir": return "Dark Night"
    case "com.hezongyidev.bob": return "Bob"
    case "com.knollsoft.rectangle": return "Rectangle"
    case "com.lwouis.alt-tab-macos": return "AltTab"
    case "com.nektony.app-cleaner": return "App Cleaner"
    case "com.nektony.maccleaner-pro": return "MacCleaner Pro"
    case "com.logi.optionsplus": return "Logi Options+"
    case "com.samsung.magician": return "Samsung Magician"
    case "com.surteesstudios.bartender": return "Bartender"
    case "com.teamviewer.teamviewer": return "TeamViewer"
    case "com.west2online.clashx": return "ClashX"
    case "com.west2online.clashxpro": return "ClashX Pro"
    case "io.github.clash-verge-rev.clash-verge-rev": return "Clash Verge Rev"
    case "com.jetbrains.datagrip": return "DataGrip"
    default: return group.containerDisplayName
    }
  }

  /// 按真实父条目或已核对的产品关系归并，保留每个成员的原始路径。
  private static func mergeByProduct(_ groups: [Group]) -> [Group] {
    let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id.lowercased(), $0) })
    var merged: [String: Group] = [:]
    for group in groups {
      let key = group.id.lowercased()
      let owner = auxiliaryGroupID(group, in: byID) ?? productOwner(group.id)
      // 跨分区只按已知产品关系合并，不能仅靠前缀把 Office 独立产品归到共用偏好下。
      let root =
        owner?.lowercased() ?? prefixes(key, minimum: 2).last {
          byID[$0]?.isAuxiliary == group.isAuxiliary
        } ?? key
      var target =
        merged[root]
        ?? Group(
          id: byID[root]?.id ?? owner ?? group.id, isAuxiliary: group.isAuxiliary)
      target.isAuxiliary = target.isAuxiliary && group.isAuxiliary
      target.data += group.data
      target.background += group.background
      merged[root] = target
    }
    return merged.values.map { group in
      var result = group
      result.containerDisplayName = group.mainContainerName()
      result.productName = productName(for: result)
      result.data.sort { $0.id < $1.id }
      result.background.sort { $0.id < $1.id }
      return result
    }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
  }

  /// 删除前再查一次 App 目录、进程和 Launch Services，安装回来的 App 会保留原有数据。
  @concurrent
  static func remove(
    _ group: Group, selected: Set<String>, runningIDs: [String],
    installedEvidence: @Sendable () async -> AppDataOwnership.Evidence = AppDataOwnership
      .installedEvidence,
    registered: @Sendable (String) -> Bool = hasRegisteredApp,
    recycle: @Sendable (URL) throws -> Void = AppUninstaller.moveToTrash
  ) async -> AppUninstaller.Outcome {
    let files = group.data.filter { $0.canRemove && selected.contains($0.id) }
    let operation = UUID()
    LocalLog.uninstall.notice("residue trash start id=\(operation) selected=\(files.count)")
    if SharedAppData.isSharedIdentifier(group.id) {
      LocalLog.uninstall.notice("residue trash blocked id=\(operation) reason=sharedIdentifier")
      let detail = String(localized: "共享数据仅供查看。")
      let requested = group.data.filter { selected.contains($0.id) }
      return .init(moved: [], failed: requested.map { .init(file: $0, detail: detail) })
    }
    let requested = group.data.filter { selected.contains($0.id) }
    guard !requested.isEmpty else { return .init(moved: [], failed: []) }
    var ids: Set<String> = [group.id]
    for file in requested {
      guard let id = dataIdentifier(at: file.url) else { continue }
      ids.insert(id)
      // 旧清单可能只包含独立的扩展组，按原路径重新确认两段式主包容器。
      guard let parent = shortParent(of: id), !ids.contains(parent) else { continue }
      let folder = file.url.deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Containers")
      if folder.resolvingSymlinksInPath().path == folder.path,
        let info = AppUninstaller.Identity.status(of: folder.appending(path: parent)),
        info.st_mode & S_IFMT == S_IFDIR
      {
        ids.insert(parent)
      }
    }
    if group.isAuxiliary
      || ids.contains(where: { AppDataOwnership.isAuxiliary($0) || AppDataOwnership.isExcluded($0) }
      )
      || requested.contains(where: { file in
        guard let id = dataIdentifier(at: file.url) else { return false }
        return AppDataOwnership.preferenceKind(file, identifier: id) != .ordinary
      })
    {
      LocalLog.uninstall.notice("residue trash blocked id=\(operation) reason=nonAppData")
      let detail = String(localized: "这项数据属于工具、系统组件或测试，仅供查看。")
      return .init(moved: [], failed: requested.map { .init(file: $0, detail: detail) })
    }
    let evidence = await installedEvidence()
    let installed = ActiveIDs(Array(evidence.bundleIDs) + runningIDs)
    if ids.contains(where: { id in
      evidence.protectsData(id) || installed.contains(id)
        || possibleOwnerIDs(id).contains(where: registered)
    }) {
      LocalLog.uninstall.notice("residue trash blocked id=\(operation) reason=installedOrRunning")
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
    LocalLog.uninstall.notice(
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

  /// 提取子项的前两段，实际归属还需由同名容器确认。
  private static func shortParent(of id: String) -> String? {
    let parts = id.split(separator: ".", maxSplits: 2)
    return parts.count == 3 ? parts.prefix(2).joined(separator: ".") : nil
  }

  /// 从完整 ID 沿着点分隔符向上查父 ID，直到三个段为止。
  private static func prefixes(_ id: String, minimum: Int = 3) -> [String] {
    let parts = id.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= minimum else { return [] }
    return (minimum...parts.count).reversed().map { parts.prefix($0).joined(separator: ".") }
  }

  /// 两款产品分别核对各代真实标识，不按厂商或通用版本后缀合并。
  private static let cleanerProduct = "com.nektony.MacCleaner-PRO"
  private static let cleanerProducts = [cleanerProduct, "com.nektony.App-Cleaner"]
  private static let cleanerSuffixes = ["-SII", "-SIII"]
  private static let cleanerOwners = Dictionary(
    uniqueKeysWithValues: cleanerProducts.flatMap { product in
      cleanerSuffixes.map { ((product + $0).lowercased(), product) }
    })

  /// 主程序预览和残留分组共用同一份完整标识，保留磁盘中的原始大小写。
  private static let productHelpers: [String: [String]] = [
    cleanerProduct: ["com.nektony.MacCleaner-PRO-Helper", "com.nektony.MacCleanerProCommon"],
    "com.knollsoft.Rectangle": ["com.knollsoft.RectangleLauncher"],
    "com.surteesstudios.Bartender": [
      "com.surteesstudios.BartenderStartAtLoginHelper",
      "com.surteesstudios.Bartender5StartAtLoginHelper",
    ],
    "com.logi.optionsplus": ["com.logi.cp-dev-mgr", "com.logi.optionsplus.logivoice"],
    "com.samsung.magician": ["com.samsung.magiciansvc", "com.samsung.magician.8.0"],
  ]
  private static let helperOwners = Dictionary(
    uniqueKeysWithValues: productHelpers.flatMap { product, helpers in
      helpers.map { ($0.lowercased(), product) }
    })
  private static let loginSuffix = "-LaunchAtLoginHelper"

  /// 已安装的版本也能查看其他版本与已知助手的同名数据，不按厂商前缀搜索。
  static func relatedIdentifiers(for id: String) -> Set<String> {
    guard AppUninstaller.App.bundleIDIsValid(id) else { return [] }
    let product = cleanerOwners[id.lowercased()] ?? id
    var related: Set<String> = [id + loginSuffix]
    if let base = cleanerProducts.first(where: {
      $0.caseInsensitiveCompare(product) == .orderedSame
    }) {
      related.insert(base)
      related.formUnion(cleanerSuffixes.map { base + $0 })
    }
    for (owner, helpers) in productHelpers
    where owner.caseInsensitiveCompare(product) == .orderedSame {
      related.formUnion(helpers)
    }
    return related
  }

  /// 子组件即使缺少父目录，也沿完整点分段继承最近的已知产品关系。
  private static func productOwner(_ id: String) -> String? {
    for candidate in prefixes(id, minimum: 2) {
      if let owner = directProductOwner(candidate) { return owner }
    }
    return nil
  }

  /// 登录助手和独立服务的标识不一定使用主包的点分前缀。仅按核对过的完整名称或标准后缀识别。
  private static func directProductOwner(_ id: String) -> String? {
    let key = id.lowercased()
    if let owner = cleanerOwners[key] ?? helperOwners[key] { return owner }
    guard key.hasSuffix(loginSuffix.lowercased()) else { return nil }
    let owner = String(id.dropLast(loginSuffix.count))
    return AppUninstaller.App.bundleIDIsValid(owner) ? owner : nil
  }

  /// 扫描与移动前都向 Launch Services 核对组件和其主程序，保留原始大小写。
  private static func possibleOwnerIDs(_ id: String) -> [String] {
    var ids = prefixes(id)
    if ids.isEmpty { ids.append(id) }
    if let owner = AppDataOwnership.synologyOwnerID(for: id) { ids.append(owner) }
    if let owner = productOwner(id), !ids.contains(owner) { ids.append(owner) }
    for product in cleanerProducts
    where ids.contains(where: { $0.caseInsensitiveCompare(product) == .orderedSame }) {
      ids += cleanerSuffixes.map { product + $0 }.filter { !ids.contains($0) }
    }
    return ids
  }

  /// 已安装的父、子 ID 也可能共用数据。先建立索引，避免逐项遍历所有组件。
  private struct ActiveIDs {
    let installed: Set<String>
    let ancestors: Set<String>

    init(_ ids: [String]) {
      installed = Set(ids.map { $0.lowercased() })
      let parents = Set(installed.flatMap { UninstallResidues.prefixes($0, minimum: 1) })
      // 只有新版组件在运行时，也保护同一产品的旧版数据。
      ancestors = parents.union(
        parents.compactMap { UninstallResidues.directProductOwner($0)?.lowercased() })
    }

    /// 索引同时查完整 ID、安装项的父 ID 和候选项的父 ID。
    func contains(_ id: String) -> Bool {
      var key = id.lowercased()
      if ancestors.contains(key) || installed.contains(key) { return true }
      if UninstallResidues.possibleOwnerIDs(id).contains(where: { candidate in
        installed.contains(candidate.lowercased())
      }) {
        return true
      }
      if let owner = UninstallResidues.productOwner(key)?.lowercased(), ancestors.contains(owner) {
        return true
      }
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
        && !UninstallInventory.missingMainProgram(at: url)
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
  static func definitelyMissing(_ url: URL) -> Bool {
    url.withUnsafeFileSystemRepresentation { path in
      guard let path else { return false }
      var info = stat()
      return stat(path, &info) == -1 && (errno == ENOENT || errno == ENOTDIR)
    }
  }
}
