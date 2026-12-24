// 设置 › 插件 › 应用卸载。查看已安装的应用、疑似残留和未关联的后台项目，移入废纸篓前逐项预览。

import AppKit
import SwiftUI

struct AppUninstallerTab: View {
  private enum Scope: CaseIterable, Identifiable {
    case apps, residues, background
    var id: Self { self }
    var title: LocalizedStringResource {
      switch self {
      case .apps: "已安装的 App"
      case .residues: "疑似残留"
      case .background: "未关联的后台项目"
      }
    }
  }

  /// 只筛选已安装列表，不改变残留扫描使用的完整应用目录。
  enum AppFilter: CaseIterable {
    case nonSystem, all, systemOnly

    var title: LocalizedStringResource {
      switch self {
      case .nonSystem: "非系统应用"
      case .all: "全部应用"
      case .systemOnly: "仅系统应用"
      }
    }
  }

  @State private var inventory: UninstallInventory?
  @State private var scope = Scope.apps
  @State private var query = ""
  @State private var expandedCopies: [String: Bool] = [:]
  @State private var appFilter: AppFilter
  @State private var auxiliaryExpanded: Bool?
  @State private var scanning = false
  @State private var preparing = false
  @State private var preview: AppUninstallSheet.Target?
  @State private var residues: UninstallResidues.Scan?
  @State private var selectedGroups: Set<String> = []
  @State private var pendingCleanup: [UninstallResidues.Group]?
  @State private var cleaning = false
  @State private var cleanupOutcome: AppUninstaller.Outcome?

  /// 截图自检可以直接传入样例，不读本机应用和服务。
  init(
    inventory: UninstallInventory? = nil, showBackground: Bool = false,
    residues: UninstallResidues.Scan? = nil, initialQuery: String = "",
    initialAppFilter: AppFilter = .nonSystem
  ) {
    _inventory = State(initialValue: inventory)
    _appFilter = State(initialValue: initialAppFilter)
    _residues = State(initialValue: residues)
    _query = State(initialValue: initialQuery)
    _scope = State(initialValue: residues != nil ? .residues : showBackground ? .background : .apps)
  }

  var body: some View {
    Form {
      Section {
        Picker("查看", selection: $scope) {
          ForEach(Scope.allCases) { Text(plain: $0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        HStack(spacing: 8) {
          TextField("搜索名称或标识符", text: $query, prompt: Text("搜索名称或标识符"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
          if !query.isEmpty {
            Button {
              query = ""
            } label: {
              Label("清除搜索", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
          }
          if scope == .apps {
            Picker("应用范围", selection: $appFilter) {
              ForEach(AppFilter.allCases, id: \.self) { Text(plain: $0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(Text("应用范围"))
          }
          if cleaning {
            ProgressView().controlSize(.small).accessibilityLabel(Text("正在移到废纸篓…"))
          } else if scanning || preparing {
            ProgressView().controlSize(.small).accessibilityLabel(Text("正在扫描…"))
          }
          Button {
            Task { await reload() }
          } label: {
            Label("重新扫描", systemImage: "arrow.clockwise")
          }
          .disabled(scanning || preparing)
        }
      }
      if let inventory {
        switch scope {
        case .apps: applications(inventory)
        case .residues:
          if let residues { residueList(residues) } else { ProgressView("正在扫描…") }
        case .background: background(inventory)
        }
      } else {
        ProgressView("正在扫描…")
      }
      PluginAboutSection(plugin: .appUninstaller)
    }
    .formStyle(.grouped)
    .disabled(cleaning)
    .task {
      if inventory == nil { await reload() }
    }
    .onChange(of: query) {
      expandedCopies.removeAll()
      auxiliaryExpanded = nil
      selectedGroups.removeAll()
    }
    .onChange(of: appFilter) { expandedCopies.removeAll() }
    .onChange(of: scope) { _, mode in
      selectedGroups.removeAll()
      if mode == .residues, residues == nil { Task { await reload() } }
    }
    .confirmationDialog(
      cleanupTitle,
      isPresented: Binding(
        get: { pendingCleanup != nil },
        set: { if !$0 { pendingCleanup = nil } }),
      titleVisibility: .visible, presenting: pendingCleanup
    ) { groups in
      Button("移到废纸篓", role: .destructive) {
        guard !cleaning, !scanning, !preparing, Feature.appUninstaller.isOn else { return }
        cleaning = true
        Task { await cleanResidues(groups) }
      }
      Button("取消", role: .cancel) {}
    } message: { groups in
      let count = groups.reduce(0) { $0 + AppUninstallSheet.Target.residue($1).selectableIDs.count }
      Text("将移动 \(count) 项。仅查看的文件和后台组件会保留。")
    }
    .sheet(item: $preview) { preview in
      AppUninstallSheet(target: preview) { Task { await reload() } }
    }
    .sheet(
      isPresented: Binding(
        get: { cleanupOutcome != nil },
        set: { if !$0 { cleanupOutcome = nil } })
    ) {
      if let cleanupOutcome {
        VStack(spacing: 0) {
          Text("清理结果").font(.title2.bold()).padding()
          Form { AppUninstallSheet.result(cleanupOutcome) }.formStyle(.grouped)
          Button("完成") { self.cleanupOutcome = nil }
            .keyboardShortcut(.defaultAction).padding()
        }
        .frame(width: 620, height: 510)
      }
    }
  }

  private var cleanupTitle: Text {
    if let groups = pendingCleanup, groups.count == 1, let group = groups.first {
      return Text("清理「\(group.productName ?? group.id)」的残留？")
    }
    return Text("清理所选 \(pendingCleanup?.count ?? 0) 组残留？")
  }

  /// 选中全部应用时两组直接展开，系统应用始终只提供定位。
  private func applications(_ inventory: UninstallInventory) -> some View {
    let visible = Self.filteredGroups(inventory, filter: appFilter, matching: searchKey)
    return Group {
      if visible.installed.isEmpty && visible.system.isEmpty {
        Section {
          if inventory.apps.isEmpty {
            Text("应用程序目录中没有找到 App。")
          } else if searchKey.isEmpty {
            Text("当前范围内没有应用。")
          } else {
            Text("没有符合搜索条件的 App。")
          }
        }
      }
      if !visible.installed.isEmpty {
        Section {
          appRows(visible.installed, in: inventory)
        } header: {
          if appFilter == .all { groupHeader("非系统应用", count: visible.installed.count) }
        }
      }
      if !visible.system.isEmpty {
        Section {
          appRows(visible.system, in: inventory, system: true)
        } header: {
          groupHeader("系统应用", count: visible.system.count)
        }
      }
    }
  }

  /// 数量使用当前搜索命中的应用组，同一应用的旧副本不重复计数。
  private func groupHeader(_ title: LocalizedStringResource, count: Int) -> some View {
    HStack(spacing: 8) {
      Text(plain: title)
      Text("\(count) 项").font(.caption).foregroundStyle(.secondary)
    }
  }

  typealias VisibleAppGroup = (
    group: UninstallInventory.AppGroup, copies: [AppUninstaller.App], openForSearch: Bool
  )

  /// 在选定范围内搜索，切换范围时复用已扫描数据和当前关键词。
  static func filteredGroups(
    _ inventory: UninstallInventory, filter: AppFilter, matching key: String
  ) -> (installed: [VisibleAppGroup], system: [VisibleAppGroup]) {
    let installed = filter == .systemOnly ? [] : visibleGroups(inventory.appGroups, matching: key)
    let system = filter == .nonSystem ? [] : visibleGroups(inventory.systemAppGroups, matching: key)
    return (installed, system)
  }

  /// 搜到副本时展开该组，按名称或路径只保留匹配的组。
  private static func visibleGroups(
    _ groups: [UninstallInventory.AppGroup], matching key: String
  ) -> [VisibleAppGroup] {
    groups.compactMap { group in
      let copies = group.matchingCopies(key)
      let matchesPrimary = group.primary.matches(key)
      return matchesPrimary || !copies.isEmpty ? (group, copies, !matchesPrimary) : nil
    }
  }

  /// 同一个 Bundle ID 在同一类别内只占一组，每个副本保留自己的路径。
  private func appRows(
    _ visible: [VisibleAppGroup], in inventory: UninstallInventory, system: Bool = false
  ) -> some View {
    ForEach(visible, id: \.group.id) { group, copies, openForSearch in
      VStack(alignment: .leading, spacing: 8) {
        appRow(
          group.primary, in: inventory,
          title: group.primary.isHidden ? group.primary.bundleName : nil, system: system)
        if !copies.isEmpty {
          DisclosureGroup(
            isExpanded: Binding(
              get: { expandedCopies[group.id] ?? openForSearch },
              set: { expandedCopies[group.id] = $0 })
          ) {
            VStack(alignment: .leading, spacing: 8) {
              ForEach(copies) { copy in
                appRow(
                  copy, in: inventory, older: copy.isOlder(than: group.primary), system: system)
              }
            }
            .padding(.top, 7)
          } label: {
            Text("\(copies.count) 个其他副本")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          .padding(.leading, 36)
        }
      }
    }
  }

  /// 每行操作都绑定自己的应用路径，代表项不会替其他副本执行卸载。
  private func appRow(
    _ app: AppUninstaller.App, in inventory: UninstallInventory, title: String? = nil,
    older: Bool = false, system: Bool = false
  ) -> some View {
    HStack(spacing: 8) {
      UninstallAppIcon(path: app.id, size: 28)
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: title ?? app.name).lineLimit(1).truncationMode(.middle)
        if let version = app.version, !version.isEmpty {
          HStack(spacing: 6) {
            Text("版本 \(version)")
            if older { Text("旧版本") }
          }
          .font(.caption)
          .foregroundStyle(.secondary)
        }
        if let folder = app.uninstallerDirectory {
          Text("卸载器 · \(folder)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        if let browser = app.webAppBrowser {
          Text("网页应用 · \(browser)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        if let destination = app.linkTarget {
          UninstallLinkedPaths(link: app.url, destination: destination)
        } else {
          UninstallPath(url: app.url)
        }
      }
      Spacer(minLength: 8)
      if system {
        Text("仅查看").font(.caption).foregroundStyle(.secondary)
      } else {
        Button("查看清单…") {
          Task { await prepare(app, in: inventory) }
        }
        .disabled(scanning || preparing)
        .accessibilityLabel(Text("查看「\(app.name)」的清单"))
      }
      if app.linkTarget == nil { UninstallRevealButton(url: app.url) }
    }
  }

  /// 只从当前搜索结果生成清理范围，沿用详情页的文件保护规则。
  static func cleanableGroups(_ visible: [UninstallResidues.Group]) -> [UninstallResidues.Group] {
    visible.filter { !AppUninstallSheet.Target.residue($0).selectableIDs.isEmpty }
  }

  /// 疑似残留与只供核对的工具及组件数据分开显示。
  private func residueList(_ scan: UninstallResidues.Scan) -> some View {
    let visible = scan.groups.filter(matchesResidue)
    let auxiliary = scan.auxiliary.filter(matchesResidue)
    let eligible = Self.cleanableGroups(visible)
    let chosen = eligible.filter { selectedGroups.contains($0.id) }
    return Group {
      Section {
        if !visible.isEmpty || auxiliary.isEmpty {
          Text("这些文件未匹配到已安装的 App。请先核对来源，再选择要移到废纸篓的文件。")
            .foregroundStyle(.secondary)
        }
        if !scan.unreadable.isEmpty {
          Text("部分残留扫描目录无法读取。").foregroundStyle(Style.danger)
          ForEach(scan.unreadable, id: \.path) { UninstallPath(url: $0) }
        }
        if visible.isEmpty && auxiliary.isEmpty {
          if scan.groups.isEmpty {
            if scan.unreadable.isEmpty {
              Text("未发现疑似残留。")
            } else {
              Text("在可读取的目录中未发现疑似残留。")
            }
          } else {
            Text("没有符合搜索条件的残留。")
          }
        }
        if !eligible.isEmpty {
          HStack(spacing: 8) {
            Button {
              selectedGroups = chosen.count == eligible.count ? [] : Set(eligible.map(\.id))
            } label: {
              if chosen.count == eligible.count { Text("取消全选") } else { Text("全选") }
            }
            Text("已选 \(chosen.count) 组").foregroundStyle(.secondary)
            Spacer()
            Button("清理所选…") { pendingCleanup = chosen }
              .disabled(chosen.isEmpty)
          }
          .disabled(scanning || preparing)
        }
        ForEach(visible) { group in residueRow(group) }
      }
      if !auxiliary.isEmpty {
        Section {
          DisclosureGroup(
            isExpanded: Binding(
              get: { auxiliaryExpanded ?? !searchKey.isEmpty },
              set: { auxiliaryExpanded = $0 })
          ) {
            VStack(alignment: .leading, spacing: 12) {
              ForEach(auxiliary) { group in residueRow(group) }
            }
            .padding(.top, 7)
          } label: {
            Text("工具与组件数据")
          }
        }
      }
    }
  }

  /// 混合清单保留各类偏好的名称，不把同组其他目录也判为偏好。
  private func preferenceTitles(_ group: UninstallResidues.Group) -> [String] {
    Set(group.data.compactMap { $0.preferenceKind.title.map { String(localized: $0) } }).sorted()
  }

  /// 搜索组名与原始文件名，合并后的子组件仍可单独找到。
  private func matchesResidue(_ group: UninstallResidues.Group) -> Bool {
    matches(
      [group.id, group.productName ?? "", group.containerDisplayName ?? ""] + group.data.map(\.id)
        + group.background.map(\.id)
        + preferenceTitles(group))
  }

  /// 同一批确认后读取一次安装证据，逐组复核运行状态、应用登记和文件身份。
  private func cleanResidues(_ groups: [UninstallResidues.Group]) async {
    defer { cleaning = false }
    guard Feature.appUninstaller.isOn else { return }
    let evidence = await AppDataOwnership.installedEvidence()
    cleanupOutcome = await Self.cleanGroups(groups) { group, selected in
      let runningIDs = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        .compactMap(\.bundleIdentifier)
      return await UninstallResidues.remove(
        group, selected: selected, runningIDs: runningIDs, installedEvidence: { evidence })
    }
    await reload()
  }

  /// 每组独立执行，保留前面各组的成功和失败项，最后统一展示。
  static func cleanGroups(
    _ groups: [UninstallResidues.Group],
    remove: (UninstallResidues.Group, Set<String>) async -> AppUninstaller.Outcome
  ) async -> AppUninstaller.Outcome {
    var moved: [AppUninstaller.File] = []
    var failed: [AppUninstaller.Failure] = []
    for group in groups {
      let selected = AppUninstallSheet.Target.residue(group).selectableIDs
      guard !selected.isEmpty else { continue }
      let result = await remove(group, selected)
      moved += result.moved
      failed += result.failed
    }
    return .init(moved: moved, failed: failed)
  }

  /// 每组显示独立清单，辅助数据沿用只读行和访达定位。
  private func residueRow(_ group: UninstallResidues.Group) -> some View {
    let target = AppUninstallSheet.Target.residue(group)
    let canClean = !target.selectableIDs.isEmpty
    return HStack(spacing: 8) {
      if canClean {
        Toggle(
          isOn: Binding(
            get: { selectedGroups.contains(group.id) },
            set: { checked in
              if checked {
                selectedGroups.insert(group.id)
              } else {
                selectedGroups.remove(group.id)
              }
            })
        ) {
          Text(verbatim: group.productName ?? group.id)
        }
        .labelsHidden().toggleStyle(.checkbox).disabled(scanning || preparing)
      }
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: group.productName ?? group.id).lineLimit(1).truncationMode(.middle)
        if group.productName != nil {
          Text(verbatim: group.id).font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle).help(group.id)
        }
        HStack(spacing: 6) {
          Text("\(group.data.count + group.background.count) 项")
          ForEach(preferenceTitles(group), id: \.self) { title in
            Text(verbatim: title).lineLimit(1)
          }
          if group.background.isEmpty && !group.data.isEmpty
            && group.data.allSatisfy({ $0.wasEmptyDirectory })
          {
            Text("仅空目录")
          }
        }
        .foregroundStyle(.secondary).font(.caption)
      }
      Spacer(minLength: 8)
      if !canClean { Text("仅查看").font(.caption).foregroundStyle(.secondary) }
      Button("查看清单…") { preview = target }
        .disabled(scanning)
        .accessibilityLabel(Text("查看「\(group.productName ?? group.id)」的清单"))
      if canClean {
        Button("清理…") { pendingCleanup = [group] }
          .disabled(scanning || preparing)
          .accessibilityLabel(Text("清理「\(group.productName ?? group.id)」的残留"))
      }
    }
  }

  /// 同一个服务标签的 plist 和辅助程序显示为一组，两处路径都可在访达定位。
  private func background(_ inventory: UninstallInventory) -> some View {
    let unknown = inventory.background.filter { $0.appIDs.isEmpty }
    let visible = unknown.filter {
      matches([
        $0.knownService?.name ?? "", $0.label, $0.id, $0.executable ?? "",
        $0.targetExecutable ?? "",
      ])
    }
    let services = Dictionary(grouping: visible) { $0.label.lowercased() }
    let labels = services.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    return Section {
      Text("尚未关联到已安装 App 的服务，包括独立工具和共用更新程序。")
        .foregroundStyle(.secondary)
      if !inventory.unreadable.isEmpty {
        Text("部分启动目录无法读取。").foregroundStyle(Style.danger)
        ForEach(inventory.unreadable, id: \.path) { url in UninstallPath(url: url) }
      }
      if visible.isEmpty {
        if unknown.isEmpty { Text("未发现未关联的后台项目。") } else { Text("没有符合搜索条件的后台项目。") }
      }
      ForEach(labels, id: \.self) { key in
        if let items = services[key], let first = items.first {
          VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: first.knownService?.name ?? first.label).lineLimit(1)
            if first.knownService != nil {
              Text(verbatim: first.label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            ForEach(items) { item in backgroundLocation(item) }
          }
        }
      }
    }
  }

  /// 保留程序路径的核对入口，空的占位配置也标明状态。
  private func backgroundLocation(_ item: UninstallInventory.BackgroundItem) -> some View {
    HStack(spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        UninstallPath(url: item.file.url)
        if item.emptyConfiguration {
          Text("空配置").font(.caption).foregroundStyle(.secondary)
        }
        if item.file.missingLaunchTarget != nil {
          Text("启动目标缺失").font(.caption).foregroundStyle(Style.danger)
        }
        if let executable = item.targetExecutable {
          Text(verbatim: executable)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(executable)
        }
      }
      Spacer(minLength: 8)
      UninstallRevealButton(url: item.file.url)
    }
  }

  /// 中英文关键词共用启动器的文本折叠，路径和标识符也接受子串匹配。
  private var searchKey: String {
    LauncherMatch.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// 残留和后台列表同样按折叠后的关键词匹配。
  private func matches(_ fields: [String]) -> Bool {
    let key = searchKey
    return key.isEmpty || fields.contains { LauncherMatch.fold($0).contains(key) }
  }

  /// 刷新列表并保留当前筛选条件。
  @MainActor private func reload() async {
    guard !scanning else { return }
    selectedGroups.removeAll()
    scanning = true
    defer { scanning = false }
    let latest = await UninstallInventory.scan()
    guard !Task.isCancelled else { return }
    inventory = latest
    if scope == .residues {
      let runningIDs = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        .compactMap(\.bundleIdentifier)
      let systemExtensions = await AppDataOwnership.systemExtensionIDs()
      let latestResidues = await UninstallResidues.scan(
        latest, runningIDs: runningIDs, systemExtensionIDs: systemExtensions)
      if !Task.isCancelled { residues = latestResidues }
    } else {
      residues = nil
    }
  }

  /// 除了目录中已扫描到的 App，也让 Launch Services 提供其它安装位置的同 ID 副本。
  @MainActor private func prepare(_ app: AppUninstaller.App, in inventory: UninstallInventory) async
  {
    guard !preparing, !scanning else { return }
    preparing = true
    defer { preparing = false }
    let copies =
      app.bundleID.map(NSWorkspace.shared.urlsForApplications(withBundleIdentifier:)) ?? []
    let plan = await AppUninstaller.preview(app, inventory: inventory, registeredCopies: copies)
    if !Task.isCancelled { preview = .app(plan) }
  }
}

/// 用户确认的卸载清单，同一张表单里展示实际执行结果。
struct AppUninstallSheet: View {
  enum Target: Identifiable {
    case app(AppUninstaller.Preview)
    case residue(UninstallResidues.Group)

    var id: String {
      switch self {
      case .app(let preview): preview.id
      case .residue(let group): group.id
      }
    }

    var files: [AppUninstaller.File] {
      switch self {
      case .app(let preview): preview.data
      case .residue(let group): group.data
      }
    }

    /// 全选和单行复选框共用同一范围，不包含主程序、后台组件和仅查看项。
    var selectableIDs: Set<String> {
      if case .app(let preview) = self, !preview.bundle.canRemove { return [] }
      if case .residue(let group) = self, group.isAuxiliary { return [] }
      return Set(files.filter(\.canRemove).map(\.id))
    }

    /// 部分选中时选满，再次点击才清空。
    func togglingAll(_ selected: Set<String>) -> Set<String> {
      let ids = selectableIDs
      return ids == selected ? [] : ids
    }

    var background: [AppUninstaller.File] {
      switch self {
      case .app(let preview): preview.background
      case .residue(let group): group.background
      }
    }
  }

  let target: Target
  private let selectableIDs: Set<String>
  let finished: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var selected: Set<String>
  @State private var removing = false
  @State private var isRunning = false
  @State private var outcome: AppUninstaller.Outcome?

  /// 关联数据默认不勾选；主程序只在最后的确认按钮按下后移动。
  init(
    target: Target, selected: Set<String> = [], finished: @escaping () -> Void = {}
  ) {
    self.target = target
    self.finished = finished
    selectableIDs = target.selectableIDs
    _selected = State(initialValue: selected.intersection(selectableIDs))
  }

  private var bundle: AppUninstaller.File? {
    if case .app(let preview) = target { return preview.bundle }
    return nil
  }

  private var moveCount: Int {
    (bundle?.canRemove == true ? 1 : 0) + selected.count
  }

  private var hasRemovableItems: Bool {
    bundle?.canRemove ?? !selectableIDs.isEmpty
  }

  var body: some View {
    VStack(spacing: 0) {
      header

      Form {
        if let outcome {
          Self.result(outcome)
        } else {
          contents
        }
      }
      .formStyle(.grouped)
      .disabled(removing)

      Hairline()
      HStack(spacing: 8) {
        if removing {
          ProgressView().controlSize(.small)
          Text("正在移到废纸篓…").foregroundStyle(.secondary)
        } else if outcome == nil, moveCount > 0 {
          Text("将移动 \(moveCount) 项").foregroundStyle(.secondary)
        }
        Spacer()
        if outcome != nil || !hasRemovableItems {
          Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
        } else {
          Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(removing)
          DangerButton("移到废纸篓") { Task { await remove() } }
            .disabled(removing || moveCount == 0)
        }
      }
      .padding(16)
    }
    .frame(width: 620, height: 510)
    .interactiveDismissDisabled(removing)
    .alert("请先退出这个 App", isPresented: $isRunning) {
      Button("好", role: .cancel) {}
    } message: {
      Text("退出后再移到废纸篓。")
    }
  }

  /// 主程序使用 App 图标，疑似残留按实际 Bundle ID 显示。
  private var header: some View {
    HStack(spacing: 12) {
      switch target {
      case .app(let preview):
        UninstallAppIcon(path: preview.app.id, size: 40)
        VStack(alignment: .leading, spacing: 3) {
          Text(verbatim: preview.app.name)
            .font(.title2.weight(.semibold)).lineLimit(1).accessibilityAddTraits(.isHeader)
          if let folder = preview.app.uninstallerDirectory {
            Text("卸载器 · \(folder)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
          }
          if let browser = preview.app.webAppBrowser {
            Text("网页应用 · \(browser)").font(.callout).foregroundStyle(.secondary).lineLimit(1)
          }
          HStack(spacing: 8) {
            if let id = preview.app.bundleID { Text(verbatim: id).lineLimit(1) }
            if let version = preview.app.version, !version.isEmpty {
              Text("版本 \(version)").lineLimit(1)
            }
          }
          .font(.callout)
          .foregroundStyle(.secondary)
        }
      case .residue(let group):
        VStack(alignment: .leading, spacing: 3) {
          if let name = group.productName {
            Text(verbatim: name).font(.title2.weight(.semibold)).lineLimit(1)
              .accessibilityAddTraits(.isHeader)
          }
          if group.isAuxiliary {
            Text("工具与组件数据").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
          } else {
            Text("疑似残留").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
          }
          Text(verbatim: group.id)
            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
      }
      Spacer()
    }
    .padding(16)
  }

  /// 主程序、可选数据和供检查的后台组件各有明确状态。
  private var contents: some View {
    Group {
      if let bundle {
        Section("主程序") {
          if case .app(let preview) = target, let destination = preview.app.linkTarget {
            UninstallLinkedPaths(link: bundle.url, destination: destination)
            Text("符号链接和目标应用仅供查看。").font(.caption).foregroundStyle(.secondary)
          } else {
            HStack(spacing: 8) {
              UninstallPath(url: bundle.url)
              Spacer(minLength: 8)
              if case .app(let preview) = target, preview.app.uninstallerDirectory != nil {
                Text("仅查看").foregroundStyle(.secondary).font(.caption)
              } else if bundle.canRemove {
                Text("将移到废纸篓").foregroundStyle(.secondary).font(.caption)
              } else {
                Text("这个应用无法从此处卸载。").foregroundStyle(.secondary).font(.caption)
              }
              UninstallRevealButton(url: bundle.url)
            }
          }
        }
      }
      if !target.files.isEmpty {
        Section {
          if case .app(let preview) = target, preview.sharedData {
            Text("另一份同标识符的应用可能还在使用这些数据。").foregroundStyle(.secondary)
          }
          ForEach(target.files) { file in
            fileRow(file, selectable: selectableIDs.contains(file.id))
          }
        } header: {
          HStack {
            Text("关联文件")
            Spacer()
            if !selectableIDs.isEmpty {
              Button {
                selected = target.togglingAll(selected)
              } label: {
                if selected == selectableIDs { Text("取消全选") } else { Text("全选") }
              }
              .buttonStyle(.borderless)
            }
          }
        }
      }
      if !target.background.isEmpty {
        Section("后台组件") {
          Text("启动配置和特权辅助程序需要单独处理。可用原厂卸载器，或在访达中检查文件。")
            .foregroundStyle(.secondary)
          ForEach(target.background) { fileRow($0) }
        }
      }
    }
  }

  /// 每个文件显示路径及访达入口。共享和受保护项提供查看操作。
  private func fileRow(_ file: AppUninstaller.File, selectable: Bool = false) -> some View {
    HStack(spacing: 8) {
      if selectable {
        Toggle(
          isOn: Binding(
            get: { selected.contains(file.id) },
            set: { value in
              if value { selected.insert(file.id) } else { selected.remove(file.id) }
            })
        ) {
          fileDescription(file)
        }
        .toggleStyle(.checkbox)
      } else {
        fileDescription(file)
      }
      Spacer(minLength: 8)
      if !selectable {
        Text("仅查看").foregroundStyle(.secondary).font(.caption)
      }
      UninstallRevealButton(url: file.url)
    }
  }

  /// 长路径显示尾部和根目录，悬停或旁白读出完整路径。
  private func fileDescription(_ file: AppUninstaller.File) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack(spacing: 6) {
        Text(plain: file.preferenceKind.title ?? file.kind.title)
        if file.wasEmptyDirectory { Text("空目录").foregroundStyle(.secondary).font(.caption) }
        if file.possibleAssociation {
          Text("可能关联").foregroundStyle(.secondary).font(.caption)
        }
      }
      if let versions = file.helperVersions {
        HStack(spacing: 6) {
          Text("已安装 \(versions.installed) · 应用内 \(versions.bundled)")
          if versions.isOlder { Text("旧版本") }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      }
      if let copy = file.matchingHelperApp, let version = copy.version, !version.isEmpty {
        Text("与应用版本 \(version) 内的助手文件一致")
          .font(.caption).foregroundStyle(.secondary).help(copy.id)
      }
      UninstallPath(url: file.url)
      if let target = file.missingLaunchTarget {
        Text("启动目标缺失").font(.caption).foregroundStyle(Style.danger)
        UninstallPath(url: URL(filePath: target))
      }
    }
  }

  /// 显示移动成功的项目数、逐项失败原因和原位置。
  fileprivate static func result(_ outcome: AppUninstaller.Outcome) -> some View {
    Group {
      Section {
        if outcome.moved.isEmpty {
          Text("没有项目移到废纸篓。")
        } else {
          Text("已将 \(outcome.moved.count) 项移到废纸篓")
        }
      }
      if !outcome.failed.isEmpty {
        Section("仍在原处或未能确认") {
          ForEach(outcome.failed) { failure in
            HStack(spacing: 8) {
              VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: failure.detail)
                UninstallPath(url: failure.file.url)
              }
              Spacer(minLength: 8)
              UninstallRevealButton(url: failure.file.url)
            }
          }
        }
      }
    }
  }

  /// 仅用户确认后执行。应用卸载要求先退出，残留清理会重新核对安装状态。
  @MainActor private func remove() async {
    guard !removing, hasRemovableItems, moveCount > 0, Feature.appUninstaller.isOn else { return }
    let workspace = NSWorkspace.shared
    let running = workspace.runningApplications.filter { !$0.isTerminated }
    if case .app(let preview) = target,
      running.contains(where: {
        preview.app.matchesRunningCopy(bundleID: $0.bundleIdentifier, bundleURL: $0.bundleURL)
      })
    {
      isRunning = true
      return
    }
    removing = true
    switch target {
    case .app(let preview):
      let copies =
        preview.app.bundleID.map(workspace.urlsForApplications(withBundleIdentifier:)) ?? []
      outcome = await AppUninstaller.remove(preview, selected: selected, registeredCopies: copies)
    case .residue(let group):
      outcome = await UninstallResidues.remove(
        group, selected: selected, runningIDs: running.compactMap(\.bundleIdentifier))
    }
    removing = false
    finished()
  }
}

/// 同启动器共用路径图标，失效项和截图样例用通用应用图标。
private struct UninstallAppIcon: View {
  let path: String
  let size: CGFloat

  var body: some View {
    Group {
      if let icon = LauncherIcons.icon(for: path) {
        Image(nsImage: icon).resizable()
      } else {
        Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
      }
    }
    .aspectRatio(contentMode: .fit)
    .frame(width: size, height: size)
    .accessibilityHidden(true)
  }
}

/// 同时显示入口和真实位置，分别定位到访达中的两个对象。
private struct UninstallLinkedPaths: View {
  let link: URL
  let destination: URL

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      row("符号链接", url: link)
      row("实际位置", url: destination)
    }
    .buttonStyle(.borderless)
  }

  /// 路径过长时保留两端，定位按钮明确对应当前行。
  private func row(_ title: LocalizedStringResource, url: URL) -> some View {
    HStack(spacing: 6) {
      Text(plain: title).font(.caption).fixedSize()
      UninstallPath(url: url)
      Spacer(minLength: 4)
      UninstallRevealButton(url: url)
    }
  }
}

/// 路径的显示与可读提示共用一份。
private struct UninstallPath: View {
  let url: URL

  var body: some View {
    Text(verbatim: (url.path as NSString).abbreviatingWithTildeInPath)
      .font(.caption)
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .truncationMode(.middle)
      .help(url.path)
      .accessibilityLabel(Text(verbatim: url.path))
  }
}

/// 在访达中定位文件；文件已经移动时打开仍存在的父目录。
private struct UninstallRevealButton: View {
  let url: URL

  var body: some View {
    Button(action: reveal) {
      Label("在访达中显示", systemImage: "folder").labelStyle(.iconOnly)
    }
    .help("在访达中显示")
    .accessibilityHint(Text(verbatim: url.path))
  }

  /// 文件存在时选中它，否则打开原处最近的现存目录。
  private func reveal() {
    if AppUninstaller.Identity.status(of: url) != nil {
      NSWorkspace.shared.activateFileViewerSelecting([url])
      return
    }
    var folder = url.deletingLastPathComponent()
    while folder.path != "/", !FileManager.default.fileExists(atPath: folder.path) {
      folder.deleteLastPathComponent()
    }
    NSWorkspace.shared.open(folder)
  }
}
