// 便签同步文件夹的读写（便签未来计划 A1，2026-10-22；文件夹里放什么、一轮该做什么在 NoteSyncFolder，什么时候做在 NoteSyncer）。
// 全在 @concurrent 里（mac-native §3：文件夹可能在卡住的网络盘、没下载完的同步盘上，不能放主线程），只收发 Sendable 的值。
// - 读（read）：标记、每台电脑的 device.json / erased.json / notes/*.md、images/ 的文件名。**每个文件都先看属性再读**：
//   同步盘还没下载到本机的（iCloud 云盘「优化 Mac 存储」挪走的、别的电脑刚写还没下来的：下载状态不是「当前」，或者是
//   旧式的 `.名字.icloud` 占位文件）不读——那个文件这一轮算「读不出来」，顺手请系统去下载（读它会卡到下载完）；太大的不读
//   （便签文件上限 NoteSyncFolder.maxNoteFileBytes，墓碑文件 32 MB，别的 64 KB）。读写都过 NSFileCoordinator（同步盘的
//   守护进程在协调里：不会读到它写了一半的文件）。按「路径 + 文件号 + 改动时间 + 大小」记着上一轮读出来的便签（Cache），
//   没变的不再读、不再解析——几百个文件每轮只读变了的那几个；改动时刻离读的时候不到 2 秒的不记（有的盘时刻只精确到
//   1–2 秒，同一刻里再改一回、大小一样就认不出），读失败的不记（下一轮再读）。标记、自己的 device.json 读不出来要说
//   （Snapshot：开同步时别把没下载完的标记当成没有、新建一个盖掉；一轮里认不出库被退回去了就先不合）。
// - 写（write）：先写临时名再改名（原子写：同步盘不会传上一半的文件；图片尤其——传了一半的那份会被当成「已经有了」）。
//   便签文件、墓碑文件、device.json（名字、第几轮变了才写，**最后写**）、图片两头补齐；要删的删（共用 images/ 里没人
//   引用的图也在这删，第四轮体检 E16，都走 coordinatedDelete）。每一样写不成记下第一个原因，别的照写。文件夹本身不在了
//   就什么都不写（不替它建回来）。
// - 目录在、却列不出来（devices/、某台的 notes/）：这一轮便签那部分算没读清楚（unsettled）——看着像「那台没有便签」，
//   共用的图片会被当成没人引用（E16）。
// - 全局同步的一类一类数据（2026-10-23，SyncRecords）：每台子文件夹里的 `<类别>.json`，读法同上（先看属性、没下载的
//   算读不出来、按文件号 + 时刻 + 大小记着上一轮读出来的），写在 device.json 之前。
// - 每一部分读到的文件的属性（Snapshot.stamps，第三轮体检第 6 批）：执行层拿它和上一轮比，没变的部分跳过；本机自己那几类
//   文件留着原样字节（ownBytes，合完要写的和它一样就不写）；便签文件头里核对过的内容哈希一并给出（Device.hashes）。
// - 标记（inspect / createMarker）：开同步时看这个文件夹是新的、还是已经有库了（有几台电脑、多少条便签：设置页问一句要不要
//   合在一起）；标记**不覆盖**着写（两台同时开、别处刚传来一个：先到的算）。
// 测试在临时目录里真读真写（不是同步盘，没有下载状态）。

import CryptoKit
import Foundation
import os

nonisolated enum NoteSyncDisk {
  /// 自动管理的 iCloud 云盘目录及本机用于识别账户变更的摘要。
  struct ICloudLocation: Sendable {
    var folder: URL
    var account: String
  }

  /// 非沙盒主应用在普通 iCloud 云盘中管理固定目录，兼容个人开发团队签名。
  @concurrent static func iCloudLocation() async throws -> ICloudLocation {
    let manager = FileManager.default
    guard let identity = manager.ubiquityIdentityToken else { throw ICloudFailure.signedOut }
    let bytes = try NSKeyedArchiver.archivedData(
      withRootObject: identity, requiringSecureCoding: false)
    let account = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    let bundle = Bundle.main.bundleIdentifier ?? "com.yy.kitty-tools.native"
    let folder = try prepareICloudFolder(in: iCloudDrive, bundle: bundle)
    return ICloudLocation(folder: folder, account: account)
  }

  /// 普通云盘根目录的 macOS 位置，仅构造路径，不读取其中内容。
  /// ponytail: 使用 macOS 现行云盘路径；系统调整位置时更新定位规则，根目录缺失时明确失败。
  static var iCloudDrive: URL {
    FileManager.default.homeDirectoryForCurrentUser.appending(
      path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
  }

  /// 只在已经存在的 iCloud 云盘中创建应用子目录，根目录缺失或无权限时明确失败。
  static func prepareICloudFolder(in root: URL, bundle: String) throws -> URL {
    let attributes = try root.resourceValues(forKeys: [.isDirectoryKey])
    guard attributes.isDirectory == true else { throw ICloudFailure.unavailable }
    let name = bundle.hasSuffix(".dev") ? "Kitty Tools Dev 同步" : "Kitty Tools 同步"
    let folder = root.appending(path: name, directoryHint: .isDirectory)
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    } catch {
      let failure = error as NSError
      guard failure.domain == NSCocoaErrorDomain,
        failure.code == CocoaError.fileWriteFileExists.rawValue,
        try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
      else { throw error }
    }
    return folder
  }

  /// 按首轮写入的位置进行探测，根目录可写不代表设备、便签和共享图片目录也可写。
  @concurrent static func checkWritableICloudFolder(
    _ folder: URL, library: String, device: String, syncsNotes: Bool, includesImages: Bool,
    kinds: [SyncRecords.Kind]
  ) async throws {
    let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isWritableKey])
    guard values.isDirectory == true, values.isWritable == true, isDeviceName(device) else {
      throw ICloudFailure.unavailable
    }
    let mine = folder.appending(path: NoteSyncFolder.devicesName).appending(path: device)
    let notes = mine.appending(path: NoteSyncFolder.notesName)
    var directories = [mine, notes]
    if includesImages { directories.append(folder.appending(path: NoteSyncFolder.imagesName)) }
    for directory in directories {
      try Task.checkCancellation()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let probe = directory.appending(path: ".kitty-write-check-\(UUID().uuidString)")
      do {
        try coordinatedWrite(Data([0]), to: probe)
        try coordinatedDelete(probe)
      } catch {
        try? coordinatedDelete(probe)
        throw error
      }
    }
    try Task.checkCancellation()
    let info = mine.appending(path: NoteSyncFolder.deviceInfoName)
    switch small(info, as: NoteSyncFolder.DeviceInfo.self) {
    case .read: break
    case .absent where !FileManager.default.fileExists(atPath: info.path): break
    case .absent, .unreadable: throw ICloudFailure.deviceInfoUnreadable
    }
    let marker = folder.appending(path: NoteSyncFolder.markerName)
    guard case .read(let current) = small(marker, as: NoteSyncFolder.Marker.self),
      current.library == library, current.format <= NoteSyncFolder.format
    else { throw ICloudFailure.libraryChanged }
    if syncsNotes { try checkICloudTombstones(in: folder) }
    try checkICloudRecordFiles(in: folder, device: device, kinds: kinds)
  }

  /// 复用首轮的墓碑格式和大小约束。目标未读齐时，继续沿用原来的同步连接。
  private static func checkICloudTombstones(in folder: URL) throws {
    let devices = folder.appending(path: NoteSyncFolder.devicesName)
    guard let names = entries(devices) else { throw ICloudFailure.unavailable }
    for name in names where isDeviceName(name) {
      try Task.checkCancellation()
      let file = devices.appending(path: name).appending(path: NoteSyncFolder.erasedName)
      switch state(of: file, limit: maxErasedBytes) {
      case .absent where !FileManager.default.fileExists(atPath: file.path): continue
      case .here:
        if let bytes = coordinatedRead(file) {
          switch NoteSyncFolder.tombstones(from: bytes) {
          case .read: continue
          case .newer: throw ICloudFailure.newerTombstones
          case .unreadable: break
          }
        }
      default: break
      }
      Log.storage.error("icloud-sync switch could not read erased.json device=\(name, privacy: .public)")
      throw ICloudFailure.unreadableTombstones
    }
  }

  /// 先按首轮读取规则检查启用的明文类别。其他设备的未下载、损坏或新版记录先挡住切换。
  private static func checkICloudRecordFiles(
    in folder: URL, device: String, kinds: [SyncRecords.Kind]
  ) throws {
    guard !kinds.isEmpty else { return }
    let devices = folder.appending(path: NoteSyncFolder.devicesName)
    guard let names = entries(devices) else { throw ICloudFailure.unavailable }
    for name in names where isDeviceName(name) {
      let peer = devices.appending(path: name)
      guard isDirectory(peer) else { continue }
      for kind in kinds {
        try Task.checkCancellation()
        let file = peer.appending(path: kind.fileName)
        let read: SyncRecords.Read
        switch state(of: file, limit: maxErasedBytes) {
        case .absent where !FileManager.default.fileExists(atPath: file.path): continue
        case .here:
          read = coordinatedRead(file).map { SyncRecords.file(from: $0, kind: kind) } ?? .unreadable
        default: read = .unreadable
        }
        switch read {
        case .read: continue
        case .unreadable where name == device: continue
        case .unreadable, .newer:
          Log.storage.error(
            "icloud-sync record preflight failed device=\(name, privacy: .public) kind=\(kind.rawValue, privacy: .public) result=\(String(describing: read), privacy: .public)")
          if case .newer = read { throw ICloudFailure.newerRecords(kind) }
          throw ICloudFailure.unreadableRecords(kind)
        }
      }
    }
  }

  /// 系统账户或云盘目录不可用时给出准确的操作入口，保留真实失败状态。
  enum ICloudFailure: LocalizedError {
    case signedOut, unavailable, accountChanged, deviceInfoUnreadable, libraryChanged
    case unreadableTombstones, newerTombstones
    case unreadableRecords(SyncRecords.Kind), newerRecords(SyncRecords.Kind)

    var errorDescription: String? {
      switch self {
      case .signedOut: "iCloud 账户不可用，请在系统设置中登录 Apple 账户并开启 iCloud 云盘"
      case .unavailable: "无法访问 iCloud 云盘目录，请检查系统中的云盘状态和访问权限"
      case .accountChanged: "Apple 账户已变更，iCloud 同步已暂停，请关闭后重新开启以使用当前账户"
      case .deviceInfoUnreadable:
        String(localized: "无法读取 iCloud 上本机的设备记录，请检查云盘同步状态后重试")
      case .libraryChanged:
        String(localized: "iCloud 同步库已变化，请重试")
      case .unreadableTombstones:
        String(localized: "无法读取 iCloud 上的便签删除记录，请检查云盘同步状态后重试")
      case .newerTombstones:
        String(localized: "iCloud 上的便签删除记录由更新版本写入，请先更新 Kitty Tools")
      case .unreadableRecords(let kind):
        String(localized: "无法读取 iCloud 上的「\(kind.title)」记录，请检查云盘同步状态后重试")
      case .newerRecords(let kind):
        String(localized: "iCloud 上的「\(kind.title)」记录由更新版本写入，请先更新 Kitty Tools")
      }
    }
  }
  /// 墓碑文件、别的小文件最大多少
  static let maxErasedBytes = 32 << 20
  static let maxSmallBytes = 64 << 10

  /// 上一轮读出来的便签文件：路径 → 文件号、改动时间、大小、读出来的便签（解不出来是 nil）
  struct Cache: Sendable {
    struct Entry: Sendable {
      var file: UInt64?
      var modified: Date
      var size: Int
      var note: Note?
      /// 文件头里核对过的内容哈希
      var hash: String?
    }
    var files: [String: Entry] = [:]
    /// 一类一类数据的文件：路径 → 同上，读出来的是整份（SyncRecords.file）
    struct KindEntry: Sendable {
      var file: UInt64?
      var modified: Date
      var size: Int
      var read: SyncRecords.Read
      /// 原样的字节（只留本机自己的：合完要写的和它一样就不写）
      var bytes: Data?
      /// 解锁会话变化后不能复用旧的密钥明文缓存。
      var secretAccessID: UUID?
    }
    var kinds: [String: KindEntry] = [:]
    /// 近期已核对过的发布文件属性和摘要，避免每轮重读大附件。
    var publicationFiles: [String: (stamp: Stamp, digest: String)] = [:]
  }

  /// 一个文件的属性（路径、文件号、改动时间、大小；同读缓存认「没变」的那几样）
  struct Stamp: Equatable, Sendable {
    var path: String
    var file: UInt64?
    var modified: Date
    var size: Int
    /// 发布轮次提供的内容指纹，可识别保持 inode、大小、时间的更新。
    var digest: String?

    /// 路径按字节比（String 的 == 碰上中文的文件夹名要按 Unicode 等价慢慢比，一轮要比上万个）
    static func == (a: Stamp, b: Stamp) -> Bool {
      a.file == b.file && a.modified == b.modified && a.size == b.size && a.digest == b.digest
        && SyncRecords.sameBytes(a.path, b.path)
    }
  }

  /// 一台别的电脑：叫什么、它的文件最后一次变的时刻（设置页列出来）
  struct Peer: Equatable, Sendable {
    var id: String
    var name: String?
    var seen: Date?
  }

  /// 读一遍的结果
  struct Snapshot: Sendable {
    /// 文件夹不在（没登录 iCloud、移动硬盘没插、被删了）
    var missing = false
    var folder = NoteSyncFolder.Folder()
    /// 标记有、但读不出来（还在下载、写坏了）——folder.marker 是 nil，可不是「没有标记」
    var markerUnreadable = false
    var deviceListingComplete = true
    /// device.json 有、但读不出来的电脑（编号）
    var unreadableInfo: Set<String> = []
    /// 云盘可能先传到便签、墓碑或类别，设备记录读到以前这些数据不参与合并。
    var pendingCloudDevices: Set<String> = []
    var cache = Cache()
    /// 一类一类数据：类别 → 电脑编号 → 那台的那份（没有这个文件的不在里面）
    var kinds: [SyncRecords.Kind: [String: SyncRecords.Read]] = [:]
    var peers: [Peer] = []
    /// 这一轮请系统去下载了几个（状态行说「还在下载」）
    var downloading = 0
    /// 每一部分（便签 NoteSyncFolder.notesPart、每一类的类别名）读到的文件的属性，按读的先后：便签是各台的 device.json、
    /// erased.json、notes/*.md，一类是各台的 `<类别>.json`。和上一轮一样就是读到的一样（NoteSyncer 据此跳过没变的部分）
    var stamps: [String: [Stamp]] = [:]
    /// 有文件没下载完、读不出来、刚改过（离读的时候不到 2 秒，同读缓存）的部分：这几部分这一轮不能跳过
    var unsettled: Set<String> = []
    /// 本机自己那几类文件的原样字节（device 给了才有）
    var ownBytes: [SyncRecords.Kind: Data] = [:]
    /// 加密文件解密或认证失败的具体原因，执行层与设置页据此停止这一类。
    var secretProblem: (any Error)?
  }

  // MARK: 读

  /// kinds：这一轮要合的几类（每台子文件夹里读它们的 `<类别>.json`）；device：本机的电脑编号（留下自己那几类的原样字节）
  @concurrent static func read(
    folder root: URL, cache old: Cache, kinds: [SyncRecords.Kind] = [], device me: String? = nil,
    secretAccess: SecretSyncCipher.Access? = nil, waitsForDeviceInfo: Bool = false,
    localEpoch: Int? = nil, noteListing: @Sendable (URL) -> [String]? = entries
  ) async -> Snapshot {
    var snapshot = Snapshot()
    guard isDirectory(root) else {
      snapshot.missing = true
      return snapshot
    }
    let waitsForDeviceInfo =
      waitsForDeviceInfo
      || (try? root.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
    let notesPart = NoteSyncFolder.notesPart
    /// 记下一部分的一个文件；刚改过的不算数（同读缓存：时刻只精确到 1–2 秒的盘上，同一刻里再改一回认不出）
    func stamp(_ part: String, _ url: URL, _ attributes: Attributes) {
      guard Date.now.timeIntervalSince(attributes.modified) > 2 else {
        snapshot.unsettled.insert(part)
        return
      }
      snapshot.stamps[part, default: []].append(
        Stamp(
          path: url.path, file: attributes.file, modified: attributes.modified,
          size: attributes.size, digest: snapshot.cache.publicationFiles[url.path]?.digest))
    }
    switch small(root.appending(path: NoteSyncFolder.markerName), as: NoteSyncFolder.Marker.self) {
    case .absent: break
    case .unreadable: snapshot.markerUnreadable = true
    case .read(let marker): snapshot.folder.marker = marker
    }
    let devices = root.appending(path: NoteSyncFolder.devicesName)
    let deviceNames = entries(devices)
    if deviceNames == nil {
      snapshot.deviceListingComplete = false
      snapshot.unsettled.insert(notesPart)
    }
    for name in deviceNames ?? [] where isDeviceName(name) {
      let folder = devices.appending(path: name)
      guard isDirectory(folder) else { continue }
      var device = NoteSyncFolder.Device()
      var seen: Date?
      var verifiedInfo: NoteSyncFolder.DeviceInfo?
      var verifiedPaths: Set<String>?
      let info = folder.appending(path: NoteSyncFolder.deviceInfoName)
      switch small(info, as: NoteSyncFolder.DeviceInfo.self) {
      case .absent:
        if waitsForDeviceInfo {
          let controls =
            name == me
            && [iCloudReceipt, iCloudManifest].contains { file in
              FileMoves.occupied(folder.appending(path: file))
                || FileMoves.occupied(folder.appending(path: ".\(file).icloud"))
            }
          if name != me || controls {
            if controls || hasDevicePayload(folder) { snapshot.pendingCloudDevices.insert(name) }
            // 预检先创建空设备目录；本机有发布控制文件时仍须等设备记录。
            continue
          }
        }
      case .unreadable:
        snapshot.unreadableInfo.insert(name)
        snapshot.unsettled.insert(notesPart)
        if waitsForDeviceInfo {
          snapshot.pendingCloudDevices.insert(name)
          if case .notHere = state(of: info, limit: maxSmallBytes) { snapshot.downloading += 1 }
          continue
        }
      case .read(let described):
        // 本机先记轮次再写文件。若上一次普通写入中断，本机可用已提交账本修复；对端仍等待。
        let repairsOwnPublication = name == me && (localEpoch ?? 0) > (described.epoch ?? 0)
        if waitsForDeviceInfo,
          !repairsOwnPublication,
          !hasCurrentCloudDeviceRecord(
            described, in: folder, root: root, old: old, cache: &snapshot.cache,
            verifiedPaths: &verifiedPaths)
        {
          snapshot.pendingCloudDevices.insert(name)
          continue
        }
        device.name = described.name
        device.epoch = described.epoch
        device.publication = described.publication
        if waitsForDeviceInfo, described.publication != nil, !repairsOwnPublication {
          verifiedInfo = described
        }
      }
      if let attributes = attributes(info) {
        seen = attributes.modified
        stamp(notesPart, info, attributes)
      }
      /// 受保护设备验证过的内容发生变化时，不能复用同文件属性的旧解析。
      func reusable(_ url: URL) -> Bool {
        guard verifiedInfo != nil else { return true }
        guard let verified = snapshot.cache.publicationFiles[url.path] else { return false }
        return old.publicationFiles[url.path]?.digest == verified.digest
      }
      var publicationChanged = false
      func checkUnavailable(_ path: String) {
        if verifiedPaths?.contains(path) == true { publicationChanged = true }
      }
      /// 从校验到读取之间文件可能又变化，解析前核对本次读取的字节。
      func verifiedBytes(_ data: Data?, at url: URL) -> Data? {
        guard verifiedInfo != nil else { return data }
        if let data, let expected = snapshot.cache.publicationFiles[url.path],
          publicationDigest(data) == expected.digest
        {
          return data
        }
        publicationChanged = true
        return nil
      }
      let erased = folder.appending(path: NoteSyncFolder.erasedName)
      switch state(of: erased, limit: maxErasedBytes) {
      case .absent:
        checkUnavailable(NoteSyncFolder.erasedName)
        device.erased = .read([:])
      case .notHere:
        checkUnavailable(NoteSyncFolder.erasedName)
        device.erased = .unreadable
        snapshot.downloading += 1
      case .tooLarge:
        checkUnavailable(NoteSyncFolder.erasedName)
        device.erased = .unreadable
      case .here(let attributes):
        seen = max(seen ?? attributes.modified, attributes.modified)
        stamp(notesPart, erased, attributes)
        device.erased =
          verifiedBytes(coordinatedRead(erased), at: erased).map(NoteSyncFolder.tombstones(from:))
          ?? .unreadable
      }
      if device.erased == .unreadable || device.erased == .newer {
        snapshot.unsettled.insert(notesPart)
      }
      let notesName = NoteSyncFolder.notesName
      let notes = folder.appending(path: notesName)
      let files = noteListing(notes)
      if files == nil { snapshot.unsettled.insert(notesPart) }
      if let verifiedPaths {
        let listed = Set(
          (files ?? []).filter { NoteSyncFolder.noteID(ofFileNamed: $0) != nil }
            .map { "\(notesName)/\($0)" })
        if files == nil || listed != verifiedPaths.filter({ $0.hasPrefix("\(notesName)/") }) {
          publicationChanged = true
        }
      }
      for file in files ?? [] {
        // 旧式的占位文件（`.名字.icloud`）：那一条还没下载
        if file.hasPrefix("."), file.hasSuffix(".icloud") {
          let real = String(file.dropFirst().dropLast(".icloud".count))
          if let id = NoteSyncFolder.noteID(ofFileNamed: real) {
            device.unreadable.insert(id)
            startDownloading(notes.appending(path: real))
            snapshot.downloading += 1
            snapshot.unsettled.insert(notesPart)
          }
          continue
        }
        guard let id = NoteSyncFolder.noteID(ofFileNamed: file) else { continue }
        let url = notes.appending(path: file)
        switch state(of: url, limit: NoteSyncFolder.maxNoteFileBytes) {
        case .absent:
          checkUnavailable("\(notesName)/\(file)")
          continue
        case .notHere:
          checkUnavailable("\(notesName)/\(file)")
          device.unreadable.insert(id)
          snapshot.downloading += 1
          snapshot.unsettled.insert(notesPart)
        case .tooLarge:
          checkUnavailable("\(notesName)/\(file)")
          device.unreadable.insert(id)
          snapshot.unsettled.insert(notesPart)
        case .here(let attributes):
          if attributes.modified > (seen ?? .distantPast) { seen = attributes.modified }
          var entry: Cache.Entry?
          if let cached = old.files[url.path], cached.file == attributes.file,
            cached.modified == attributes.modified, cached.size == attributes.size, reusable(url)
          {
            entry = cached
          } else if let data = verifiedBytes(coordinatedRead(url), at: url) {
            let parsed = String(data: data, encoding: .utf8).flatMap {
              NoteSyncFolder.parse($0, fileID: id)
            }
            entry = Cache.Entry(
              file: attributes.file, modified: attributes.modified, size: attributes.size,
              note: parsed?.note, hash: parsed?.hash)
          }
          if let entry, Date.now.timeIntervalSince(attributes.modified) > 2 {
            snapshot.cache.files[url.path] = entry
          }
          if let note = entry?.note {
            device.notes[id] = note
            device.hashes[id] = entry?.hash
            stamp(notesPart, url, attributes)
          } else {
            device.unreadable.insert(id)
            snapshot.unsettled.insert(notesPart)
          }
        }
      }
      for kind in kinds {
        let part = kind.rawValue
        let url = folder.appending(path: kind.fileName)
        switch state(of: url, limit: maxErasedBytes) {
        case .absent:
          checkUnavailable(kind.fileName)
          continue
        case .notHere:
          checkUnavailable(kind.fileName)
          snapshot.kinds[kind, default: [:]][name] = .unreadable
          snapshot.downloading += 1
          snapshot.unsettled.insert(part)
        case .tooLarge:
          checkUnavailable(kind.fileName)
          snapshot.kinds[kind, default: [:]][name] = .unreadable
          snapshot.unsettled.insert(part)
        case .here(let attributes):
          if attributes.modified > (seen ?? .distantPast) { seen = attributes.modified }
          var entry: Cache.KindEntry?
          if let cached = old.kinds[url.path], cached.file == attributes.file,
            cached.modified == attributes.modified, cached.size == attributes.size,
            name != me || cached.bytes != nil,
            kind != .secrets || cached.secretAccessID == secretAccess?.id,
            reusable(url)
          {
            entry = cached
          } else {
            do {
              let bytes: Data
              do {
                bytes = try coordinatedReadChecked(url)
              } catch {
                checkUnavailable(kind.fileName)
                throw error
              }
              guard let data = verifiedBytes(bytes, at: url) else {
                throw CocoaError(.fileReadUnknown)
              }
              let plain: Data
              if kind == .secrets {
                guard let secretAccess else { throw SecretSyncCipher.Failure.disabled }
                plain = try secretAccess.open(data, device: name)
              } else {
                plain = data
              }
              entry = Cache.KindEntry(
                file: attributes.file, modified: attributes.modified, size: attributes.size,
                read: SyncRecords.file(from: plain, kind: kind), bytes: name == me ? plain : nil,
                secretAccessID: kind == .secrets ? secretAccess?.id : nil)
            } catch {
              if kind == .secrets { snapshot.secretProblem = error }
            }
          }
          if let entry, Date.now.timeIntervalSince(attributes.modified) > 2 {
            snapshot.cache.kinds[url.path] = entry
          }
          let read = entry?.read ?? .unreadable
          snapshot.kinds[kind, default: [:]][name] = read
          if name == me, let bytes = entry?.bytes { snapshot.ownBytes[kind] = bytes }
          if case .read = read {
            stamp(part, url, attributes)
          } else {
            snapshot.unsettled.insert(part)
          }
        }
      }
      // 读各文件期间也可能收到另一轮，交给合并之前再核对这一份发布。
      if let verifiedInfo {
        let checked = snapshot.cache
        var finalPaths: Set<String>?
        guard !publicationChanged,
          case .read(let current) = small(info, as: NoteSyncFolder.DeviceInfo.self),
          current == verifiedInfo,
          hasCurrentCloudDeviceRecord(
            current, in: folder, root: root, old: checked, cache: &snapshot.cache,
            verifiedPaths: &finalPaths),
          finalPaths == verifiedPaths
        else {
          for kind in kinds {
            snapshot.kinds[kind]?[name] = nil
            if name == me { snapshot.ownBytes[kind] = nil }
          }
          snapshot.pendingCloudDevices.insert(name)
          continue
        }
      }
      snapshot.folder.devices[name] = device
      snapshot.peers.append(Peer(id: name, name: device.name, seen: seen))
    }
    snapshot.folder.images = Set(
      listing(root.appending(path: NoteSyncFolder.imagesName)).filter {
        NoteImageStore.identifier(ofFileNamed: $0) != nil
      })
    return snapshot
  }

  /// 只识别同步数据和占位文件。能列出的空目录可能是另一台设备的写入探测。
  private static func hasDevicePayload(_ folder: URL) -> Bool {
    guard let files = entries(folder),
      let notes = entries(folder.appending(path: NoteSyncFolder.notesName))
    else { return true }
    let kinds = Set(
      SyncRecords.Kind.allCases.map(\.fileName)
        + [NoteSyncFolder.erasedName, iCloudReceipt, iCloudManifest])
    return files.contains { kinds.contains(downloadedName($0)) }
      || notes.contains { NoteSyncFolder.noteID(ofFileNamed: downloadedName($0)) != nil }
  }

  /// 旧式云盘占位文件的名称还原为对应的正常文件名。
  private static func downloadedName(_ name: String) -> String {
    name.hasPrefix(".") && name.hasSuffix(".icloud")
      ? String(name.dropFirst().dropLast(".icloud".count)) : name
  }

  /// 切换目录必须同时收到设备记录、发布清单、完整内容和附件。
  private static func hasCurrentCloudDeviceRecord(
    _ info: NoteSyncFolder.DeviceInfo, in folder: URL, root: URL, old: Cache, cache: inout Cache,
    verifiedPaths: inout Set<String>?
  ) -> Bool {
    let receipt = folder.appending(path: iCloudReceipt)
    switch state(of: receipt, limit: maxSmallBytes) {
    case .absent: return info.publication == nil
    case .notHere, .tooLarge: return false
    case .here:
      guard let data = coordinatedRead(receipt), let published = decodeICloudReceipt(data) else {
        return false
      }
      guard let epoch = published.epoch else { return info.publication == nil }
      guard (info.epoch ?? 0) >= epoch else { return false }
      // 旧端会把格式 2 的设备文件写回格式 1，即使只改设置、轮次未增加。
      if published.deviceFormat == NoteSyncFolder.DeviceInfo.publicationFormat,
        info.format == NoteSyncFolder.format, info.publication == nil
      {
        return true
      }
      if (info.epoch ?? 0) > epoch, info.publication == nil { return true }
      guard let digest = published.manifestDigest else { return info.publication == nil }
      guard info.publication == published.id,
        let data = publicationBytes(folder.appending(path: iCloudManifest), limit: maxErasedBytes),
        publicationDigest(data) == digest,
        let manifest = try? JSONDecoder().decode(ICloudManifest.self, from: data),
        let paths = publicationPaths(in: folder), paths == Set(manifest.files.keys)
      else { return false }
      var complete = true
      for (path, digest) in manifest.files
      where
        !matchesPublicationFile(
          folder.appending(path: path), digest: digest, old: old, cache: &cache)
      {
        complete = false
      }
      let shared = root.appending(path: NoteSyncFolder.imagesName)
      for (name, digest) in manifest.images {
        guard NoteImageStore.identifier(ofFileNamed: name) != nil,
          matchesPublicationFile(
            shared.appending(path: name), digest: digest, old: old, cache: &cache)
        else { complete = false; continue }
      }
      if complete { verifiedPaths = paths }
      return complete
    }
  }

  /// 清单包含当前设备目录实际管理的数据。旧文件仍可见时也要等待它消失。
  private static func publicationPaths(in folder: URL) -> Set<String>? {
    let notesName = NoteSyncFolder.notesName
    guard let root = entries(folder), let notes = entries(folder.appending(path: notesName))
    else { return nil }
    let kinds = Set(SyncRecords.Kind.allCases.map(\.fileName) + [NoteSyncFolder.erasedName])
    return Set(root.map(downloadedName).filter(kinds.contains))
      .union(
        notes.map(downloadedName).filter { NoteSyncFolder.noteID(ofFileNamed: $0) != nil }
          .map { "\(notesName)/\($0)" })
  }

  /// 文件未下载时沿用系统下载请求，读取的字节有与原数据相同的体积限制。
  private static func publicationBytes(_ url: URL, limit: Int) -> Data? {
    guard case .here = state(of: url, limit: limit) else { return nil }
    return coordinatedRead(url)
  }

  /// 按文件属性复用已验证的摘要，文件变化或未下载时重新核对。
  private static func matchesPublicationFile(
    _ url: URL, digest: String, old: Cache, cache: inout Cache
  ) -> Bool {
    guard case .here(let attributes) = state(of: url, limit: maxErasedBytes) else { return false }
    let stamp = Stamp(
      path: url.path, file: attributes.file, modified: attributes.modified, size: attributes.size)
    let stable = Date.now.timeIntervalSince(attributes.modified) > 2 && attributes.file != nil
    let previous = old.publicationFiles[url.path]
    if !(stable && previous?.stamp == stamp && previous?.digest == digest) {
      guard let data = coordinatedRead(url), publicationDigest(data) == digest else { return false }
    }
    cache.publicationFiles[url.path] = (stamp, digest)
    return true
  }

  /// 与具体文件格式无关的完整内容摘要。
  private static func publicationDigest(_ data: Data) -> String {
    Signing.hex(SHA256.hash(data: data))
  }

  /// 电脑编号（子文件夹名）像不像：字母数字和减号，1–64 个
  static func isDeviceName(_ name: String) -> Bool {
    (1...64).contains(name.count)
      && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
  }

  /// 一个文件现在是什么状态
  private enum FileState {
    case absent
    /// 同步盘里有、本机还没下载（已经请系统去下载了）
    case notHere
    case tooLarge
    case here(Attributes)
  }

  private struct Attributes {
    /// 文件号（inode：原子写、同步盘换进新的一版都会变）
    var file: UInt64?
    var modified: Date
    var size: Int
  }

  private static func state(of url: URL, limit: Int) -> FileState {
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isUbiquitousItemKey,
      .ubiquitousItemDownloadingStatusKey, .fileIdentifierKey,
    ]
    guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else {
      // 旧式的占位文件（`.名字.icloud`）：文件有，还没下载
      let placeholder = url.deletingLastPathComponent().appending(
        path: ".\(url.lastPathComponent).icloud")
      guard FileManager.default.fileExists(atPath: placeholder.path) else { return .absent }
      startDownloading(url)
      return .notHere
    }
    if values.isUbiquitousItem == true, let status = values.ubiquitousItemDownloadingStatus,
      status != .current
    {
      startDownloading(url)
      return .notHere
    }
    let size = values.fileSize ?? 0
    guard size <= limit else { return .tooLarge }
    return .here(
      Attributes(
        file: values.fileIdentifier, modified: values.contentModificationDate ?? .distantPast,
        size: size))
  }

  private static func attributes(_ url: URL) -> Attributes? {
    guard case .here(let attributes) = state(of: url, limit: .max) else { return nil }
    return attributes
  }

  private static func startDownloading(_ url: URL) {
    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
  }

  /// 一个小 JSON 文件（标记、device.json）读成什么样：不在 / 有但读不出来（还在下载、太大、写坏了）/ 读到了
  private enum Small<Value> {
    case absent
    case unreadable
    case read(Value)
  }

  private static func small<Value: Decodable>(_ url: URL, as _: Value.Type) -> Small<Value> {
    switch state(of: url, limit: maxSmallBytes) {
    case .absent: return .absent
    case .notHere, .tooLarge: return .unreadable
    case .here:
      guard let data = coordinatedRead(url),
        let value = try? JSONDecoder().decode(Value.self, from: data)
      else { return .unreadable }
      return .read(value)
    }
  }

  private static func listing(_ folder: URL) -> [String] {
    entries(folder) ?? []
  }

  /// 列一个目录（排好序）：不在是空的；在、却列不出来（没权限、读到一半出错）是 nil
  private static func entries(_ folder: URL) -> [String]? {
    do {
      return try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    } catch {
      return isDirectory(folder) ? nil : []
    }
  }

  private static func isDirectory(_ url: URL) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
      && isDirectory.boolValue
  }

  /// 协调着读一个文件（同步盘的守护进程在写它时等它写完）
  private static func coordinatedRead(_ url: URL) -> Data? {
    try? coordinatedReadChecked(url)
  }

  /// 保留文件读取和协调的原始错误，密钥同步不能把权限失败归为正常空结果。
  private static func coordinatedReadChecked(_ url: URL) throws -> Data {
    var data: Data?
    var failure: Error?
    var error: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      readingItemAt: url, options: .withoutChanges, error: &error
    ) { target in
      do { data = try Data(contentsOf: target) } catch { failure = error }
    }
    if let failure = failure ?? error { throw failure }
    guard let data else { throw CocoaError(.fileReadUnknown) }
    return data
  }

  // MARK: 写

  /// 写一遍的结果
  struct Written: Sendable {
    /// 写成了的便签（编号）、删掉了的、拿下来的图片、从共用的 images/ 里删掉了的（文件名）
    var wrote: Set<String> = []
    var deleted: Set<String> = []
    var downloaded: [NoteImages.Image] = []
    var deletedImages: Set<String> = []
    /// 第一个没写成的原因
    var problem: String?
  }

  /// 切换库先写到设备列表不会枚举的临时目录，原设备目录保留到发布时。
  @concurrent static func stageICloudDevice(
    _ plan: NoteSyncFolder.Publish, folder root: URL, id: UUID, device: String, name: String,
    epoch: Int, images: URL?, kinds: [SyncRecords.Kind: Data],
    secretAccess: SecretSyncCipher.Access?
  ) async throws -> Written {
    let manager = FileManager.default
    let devices = root.appending(path: NoteSyncFolder.devicesName)
    let stage = iCloudStage(in: devices, id: id)
    let current = devices.appending(path: device)
    guard isDirectory(devices), isDeviceName(device) else { throw ICloudFailure.unavailable }
    var keep = false
    defer { if !keep { removeICloudStage(stage) } }
    if FileMoves.occupied(current) {
      guard try current.resourceValues(forKeys: [.isWritableKey]).isWritable == true else {
        throw CocoaError(.fileWriteNoPermission)
      }
      var problem: NSError?
      var copyFailure: Error?
      NSFileCoordinator(filePresenter: nil).coordinate(
        readingItemAt: current, options: [], error: &problem
      ) {
        do { try manager.copyItem(at: $0, to: stage) } catch { copyFailure = error }
      }
      if let error = copyFailure ?? problem { throw error }
    } else {
      try manager.createDirectory(at: stage, withIntermediateDirectories: false)
    }
    let written = await write(
      plan, folder: root, device: device, name: name, epoch: epoch, images: images,
      kinds: kinds, secretAccess: secretAccess, stagingDevice: stage, publication: id)
    keep = written.problem == nil
    return written
  }

  /// 交接已记录后原子发布。重启看见相同的收据时不再交换两份目录。
  @concurrent static func publishICloudDevice(
    folder root: URL, library: String, device: String, id: UUID
  ) async throws {
    let marker = root.appending(path: NoteSyncFolder.markerName)
    guard isDeviceName(device),
      case .read(let current) = small(marker, as: NoteSyncFolder.Marker.self),
      current.library == library, current.format <= NoteSyncFolder.format
    else { throw ICloudFailure.libraryChanged }
    let devices = root.appending(path: NoteSyncFolder.devicesName)
    var coordinationError: NSError?
    var failure: Error?
    var published = false
    NSFileCoordinator(filePresenter: nil).coordinate(
      writingItemAt: devices, options: [], error: &coordinationError
    ) {
      let target = $0.appending(path: device)
      let stage = iCloudStage(in: $0, id: id)
      let targetReceipt = target.appending(path: iCloudReceipt)
      if (try? Data(contentsOf: targetReceipt)).flatMap(decodeICloudReceipt)?.id == id {
        published = true
        removeICloudStage(stage)
        return
      }
      do {
        try Task.checkCancellation()
        guard
          try decodeICloudReceipt(Data(contentsOf: stage.appending(path: iCloudReceipt)))?.id == id
        else {
          throw ICloudFailure.unavailable
        }
        try publishICloudImages(from: stage, in: root)
        try FileMoves.publishDirectory(stage, at: target, replacing: FileMoves.occupied(target))
        published = true
        removeICloudStage(stage)
      } catch { failure = error }
    }
    if !published { throw failure ?? coordinationError ?? CocoaError(.fileWriteUnknown) }
  }

  /// 试写失败或用户切走后清除本轮暂存目录。
  @discardableResult @concurrent static func discardICloudStage(folder: URL, id: UUID) async -> Bool
  {
    let devices = folder.appending(path: NoteSyncFolder.devicesName)
    guard isDirectory(devices) else { return false }
    return removeICloudStage(iCloudStage(in: devices, id: id))
  }

  private static let iCloudReceipt = ".kitty-cutover"
  private static let iCloudManifest = ".kitty-cutover-files"
  private static let stagedImages = ".kitty-images"

  /// 发布标记里同时保存交接身份和对应设备轮次。
  private struct ICloudReceipt: Codable {
    let id: UUID
    let epoch: Int?
    var manifestDigest: String?
    var deviceFormat: Int?
  }

  /// 发布时已经写完的设备数据和对应附件。路径仅取同步协议已知文件。
  private struct ICloudManifest: Codable {
    var files: [String: String] = [:]
    var images: [String: String] = [:]
  }

  /// 在发布之前核对暂存数据，并列出便签引用的已知附件。
  private static func prepareICloudManifest(
    in stage: URL, root: URL, uploads: [NoteImages.Image]
  ) throws -> ICloudManifest {
    guard let paths = publicationPaths(in: stage) else { throw ICloudFailure.unavailable }
    var manifest = ICloudManifest()
    // 以前已经交付的附件在暂时不可见时也属于这一轮。原本就缺失的引用仍按旧格式处理。
    let priorManifest = stage.appending(path: iCloudManifest)
    let previous = publicationBytes(priorManifest, limit: maxErasedBytes)
      .flatMap { try? JSONDecoder().decode(ICloudManifest.self, from: $0) }
    let info = stage.appending(path: NoteSyncFolder.deviceInfoName)
    if previous == nil, case .read(let device) = small(info, as: NoteSyncFolder.DeviceInfo.self),
      device.publication != nil
    {
      throw ICloudFailure.unavailable
    }
    let knownImages = previous?.images ?? [:]
    let uploaded = Set(uploads.map { "\($0.id.uuidString).\($0.ext)" })
    var images = uploaded
    let staged = stage.appending(path: stagedImages)
    let shared = root.appending(path: NoteSyncFolder.imagesName)
    for path in paths {
      guard let data = publicationBytes(stage.appending(path: path), limit: maxErasedBytes)
      else { throw ICloudFailure.unavailable }
      manifest.files[path] = publicationDigest(data)
      if path.hasPrefix(NoteSyncFolder.notesName + "/"),
        let note = String(data: data, encoding: .utf8)
      {
        images.formUnion(
          NoteImages.matches(in: note as NSString).map {
            "\($0.image.id.uuidString).\($0.image.ext)"
          })
      }
    }
    for name in images {
      let stagedFile = staged.appending(path: name)
      let sharedFile = shared.appending(path: name)
      if let data = publicationBytes(stagedFile, limit: NoteImageStore.maxFileBytes)
        ?? publicationBytes(sharedFile, limit: NoteImageStore.maxFileBytes)
      {
        manifest.images[name] = publicationDigest(data)
      } else if uploaded.contains(name) || knownImages[name] != nil
        || FileMoves.occupied(sharedFile)
        || FileMoves.occupied(shared.appending(path: ".\(name).icloud"))
      {
        throw ICloudFailure.unavailable
      }
    }
    return manifest
  }

  /// 文件先到、清单和收据其次、设备记录最后。切换与后续受保护轮次使用同一发布规则。
  private static func writeICloudManifest(
    id: UUID, epoch: Int, in folder: URL, root: URL, uploads: [NoteImages.Image]
  ) throws {
    let manifest = try prepareICloudManifest(in: folder, root: root, uploads: uploads)
    let data = try NoteSyncFolder.encoder.encode(manifest)
    guard data.count <= maxErasedBytes else { throw ICloudFailure.unavailable }
    try coordinatedWrite(data, to: folder.appending(path: iCloudManifest))
    let receipt = ICloudReceipt(
      id: id, epoch: epoch, manifestDigest: publicationDigest(data),
      deviceFormat: NoteSyncFolder.DeviceInfo.publicationFormat)
    try coordinatedWrite(
      try JSONEncoder().encode(receipt), to: folder.appending(path: iCloudReceipt))
  }

  /// 旧版纯 UUID 收据仍可用于重启确认。
  private static func decodeICloudReceipt(_ data: Data) -> ICloudReceipt? {
    if let current = try? JSONDecoder().decode(ICloudReceipt.self, from: data) { return current }
    return String(data: data, encoding: .utf8).flatMap(UUID.init(uuidString:)).map {
      ICloudReceipt(id: $0, epoch: nil)
    }
  }

  /// 点开头的目录名在新旧版本的同步读取中均不会成为设备。
  private static func iCloudStage(in devices: URL, id: UUID) -> URL {
    devices.appending(path: ".kitty-cutover-\(id.uuidString)")
  }

  /// 附图先按不可覆盖的名称落下，设备目录发布后便签才会引用它们。
  private static func publishICloudImages(from stage: URL, in root: URL) throws {
    let images = stage.appending(path: stagedImages)
    guard isDirectory(images) else { return }
    let shared = root.appending(path: NoteSyncFolder.imagesName)
    let manager = FileManager.default
    try manager.createDirectory(at: shared, withIntermediateDirectories: true)
    for entry in try manager.contentsOfDirectory(at: images, includingPropertiesForKeys: nil) {
      let name = entry.lastPathComponent
      guard NoteImageStore.identifier(ofFileNamed: name) != nil else { continue }
      try copy(entry, to: shared.appending(path: name))
    }
    try manager.removeItem(at: images)
  }

  /// 目录清理可独立失败，记录原因且不撤销已发布的设备文件。
  @discardableResult private static func removeICloudStage(_ stage: URL) -> Bool {
    do {
      try FileManager.default.removeItem(at: stage)
      return true
    } catch CocoaError.fileNoSuchFile {
      return true
    } catch {
      Log.storage.error(
        "iCloud 暂存目录待清理 id=\(stage.lastPathComponent, privacy: .public)：\(error.localizedDescription, privacy: .public)"
      )
      return false
    }
  }

  /// 照 NoteSyncFolder.publish 的计划写：便签文件、要删的、墓碑文件、图片两头补齐，**最后**是 device.json（名字、epoch
  /// 变了才写：前面的都写成了它才是这一轮的，NoteSyncer）。images 是本机的图片目录
  /// kinds：一类一类数据里要（重）写的那几份（编好的文件内容，SyncRecords.data），写在 device.json 之前
  @concurrent static func write(
    _ plan: NoteSyncFolder.Publish, folder root: URL, device: String, name: String,
    epoch: Int, images: URL?, kinds: [SyncRecords.Kind: Data] = [:],
    secretAccess: SecretSyncCipher.Access? = nil, stagingDevice: URL? = nil,
    publication: UUID? = nil
  ) async -> Written {
    var result = Written()
    func note(_ error: Error) {
      if result.problem == nil { result.problem = error.localizedDescription }
    }
    // 读完到写之间文件夹没了（拔了盘、被删了）：不替它建回来（建回来的空文件夹下一轮是「不是那个文件夹」）
    guard isDirectory(root) else {
      result.problem = String(localized: "同步文件夹不在了")
      return result
    }
    let mine =
      stagingDevice ?? root.appending(path: NoteSyncFolder.devicesName).appending(path: device)
    let notes = mine.appending(path: NoteSyncFolder.notesName)
    do {
      try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    } catch {
      note(error)
      return result
    }
    for item in plan.writes {
      let url = notes.appending(path: NoteSyncFolder.fileName(of: item.id))
      do {
        try coordinatedWrite(Data(NoteSyncFolder.text(of: item).utf8), to: url)
        result.wrote.insert(item.id)
      } catch {
        note(error)
      }
    }
    for id in plan.deletes {
      let url = notes.appending(path: NoteSyncFolder.fileName(of: id))
      do {
        try coordinatedDelete(url)
        result.deleted.insert(id)
      } catch {
        note(error)
      }
    }
    if let erased = plan.erased {
      do {
        try coordinatedWrite(
          NoteSyncFolder.data(of: erased), to: mine.appending(path: NoteSyncFolder.erasedName))
      } catch {
        note(error)
      }
    }
    let shared = root.appending(path: NoteSyncFolder.imagesName)
    let uploadFolder = stagingDevice?.appending(path: stagedImages) ?? shared
    if let images, !plan.uploads.isEmpty || !plan.downloads.isEmpty {
      for image in plan.uploads {
        let name = "\(image.id.uuidString).\(image.ext)"
        do {
          try FileManager.default.createDirectory(
            at: uploadFolder, withIntermediateDirectories: true)
          try copy(images.appending(path: name), to: uploadFolder.appending(path: name))
        } catch {
          note(error)
        }
      }
      for image in plan.downloads {
        let name = "\(image.id.uuidString).\(image.ext)"
        let source = shared.appending(path: name)
        guard case .here = state(of: source, limit: NoteImageStore.maxFileBytes) else { continue }
        do {
          try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
          try copy(source, to: images.appending(path: name))
          result.downloaded.append(image)
        } catch {
          note(error)
        }
      }
    }
    // 共用的 images/ 里没人引用的（E16，NoteSyncFolder.imagePurge 定的）：协调着删（同步盘的守护进程在写它时等它写完）。
    // 删不成不算这一轮出错（不写进 problem、不让整轮停）：只记日志，账上还记着，下一轮再删
    for name in plan.imageDeletes where NoteImageStore.identifier(ofFileNamed: name) != nil {
      do {
        try coordinatedDelete(shared.appending(path: name))
        result.deletedImages.insert(name)
      } catch {
        Log.storage.error(
          "同步文件夹里一张没人引用的便签图片没删成：\(error.localizedDescription, privacy: .public)")
      }
    }
    for (kind, data) in kinds.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
      do {
        let bytes: Data
        if kind == .secrets {
          guard let secretAccess else { throw SecretSyncCipher.Failure.disabled }
          bytes = try secretAccess.seal(data, device: device)
        } else {
          bytes = data
        }
        try coordinatedWrite(bytes, to: mine.appending(path: kind.fileName))
      } catch {
        if kind == .secrets {
          Log.storage.error(
            "secret-sync write failed stage=encrypt-or-write device=\(device, privacy: .public) type=\(String(reflecting: type(of: error)), privacy: .public) reason=\(error.localizedDescription, privacy: .public)"
          )
        }
        note(error)
      }
    }
    guard result.problem == nil else { return result }
    let info = mine.appending(path: NoteSyncFolder.deviceInfoName)
    var described = NoteSyncFolder.DeviceInfo(name: name, epoch: epoch, publication: publication)
    if let publication {
      do {
        try writeICloudManifest(id: publication, epoch: epoch, in: mine, root: root, uploads: plan.uploads)
        described.format = NoteSyncFolder.DeviceInfo.publicationFormat
      } catch {
        note(error)
        return result
      }
    }
    if case .read(let current) = small(info, as: NoteSyncFolder.DeviceInfo.self) {
      // 周期轮次未前进时，不能因刷新设备名而丢掉仍在使用的切换清单。
      if publication == nil, current.epoch == epoch {
        described.publication = current.publication
        described.format = current.format
      }
      if current == described { return result }
    }
    if let data = try? NoteSyncFolder.encoder.encode(described) {
      do { try coordinatedWrite(data, to: info) } catch { note(error) }
    }
    return result
  }

  /// 协调着、原子地写一个文件（先写临时名再改名：Data.write(.atomic)）
  private static func coordinatedWrite(_ data: Data, to url: URL) throws {
    var failure: Error?
    var error: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      writingItemAt: url, options: .forReplacing, error: &error
    ) { target in
      do { try data.write(to: target, options: .atomic) } catch { failure = error }
    }
    if let failure = failure ?? error { throw failure }
  }

  private static func coordinatedDelete(_ url: URL) throws {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    var failure: Error?
    var error: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      writingItemAt: url, options: .forDeleting, error: &error
    ) { target in
      do { try FileManager.default.removeItem(at: target) } catch { failure = error }
    }
    if let failure = failure ?? error { throw failure }
  }

  /// 拷一张图：先拷成同目录里的临时名，再改成正式的名字（目标已经有了就不动：同名就是同一张——改名时撞上别处刚放好的
  /// 也算成了）。ponytail: 拷到一半整个 App 崩了，临时文件（点开头，读的时候不认）留在共用的 images/ 里，要清再加
  private static func copy(_ source: URL, to target: URL) throws {
    guard !FileManager.default.fileExists(atPath: target.path) else { return }
    let temporary = target.deletingLastPathComponent().appending(
      path: ".\(UUID().uuidString).partial")
    var failure: Error?
    var error: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      readingItemAt: source, options: .withoutChanges, writingItemAt: target,
      options: .forReplacing, error: &error
    ) { from, to in
      do {
        try FileManager.default.copyItem(at: from, to: temporary)
        try FileManager.default.moveItem(at: temporary, to: to)
      } catch {
        try? FileManager.default.removeItem(at: temporary)
        if !FileManager.default.fileExists(atPath: to.path) { failure = error }
      }
    }
    if let failure = failure ?? error { throw failure }
  }

  // MARK: 标记

  /// 读取加密密钥编号前先认同步库，未下载或缺失的配置不能冒充首次启用。
  @concurrent static func secretConfiguration(
    in root: URL, library: String
  ) async throws -> SecretSyncCipher.Configuration? {
    guard
      case .read(let marker) = small(
        root.appending(path: NoteSyncFolder.markerName), as: NoteSyncFolder.Marker.self),
      marker.library == library, marker.format <= NoteSyncFolder.format
    else { throw SecretSyncCipher.Failure.downloading }
    let url = root.appending(path: SecretSyncCipher.configurationName)
    switch state(of: url, limit: maxSmallBytes) {
    case .absent:
      guard !FileManager.default.fileExists(atPath: url.path) else {
        throw SecretSyncCipher.Failure.invalid
      }
      let devices = root.appending(path: NoteSyncFolder.devicesName)
      guard let names = entries(devices) else { throw SecretSyncCipher.Failure.downloading }
      for name in names where isDeviceName(name) {
        let file = devices.appending(path: name).appending(path: SyncRecords.Kind.secrets.fileName)
        if case .absent = state(of: file, limit: SecretSyncCipher.maxBytes * 2) { continue }
        throw SecretSyncCipher.Failure.missing
      }
      return nil
    case .notHere: throw SecretSyncCipher.Failure.downloading
    case .tooLarge: throw SecretSyncCipher.Failure.tooLarge
    case .here:
      let contents = try coordinatedReadChecked(url)
      guard let configuration = try? JSONDecoder().decode(SecretSyncCipher.Configuration.self, from: contents)
      else { throw SecretSyncCipher.Failure.invalid }
      guard configuration.format == 1 else { throw SecretSyncCipher.Failure.newer }
      return configuration
    }
  }

  /// 首次启用以不覆盖方式落盘，保留并发创建和文件系统的原始错误。
  @concurrent static func createSecretConfiguration(
    _ configuration: SecretSyncCipher.Configuration, in root: URL, library: String
  ) async throws {
    guard
      case .read(let marker) = small(
        root.appending(path: NoteSyncFolder.markerName), as: NoteSyncFolder.Marker.self),
      marker.library == library
    else { throw SecretSyncCipher.Failure.downloading }
    let data = try SyncRecords.encoder.encode(configuration)
    var failure: Error?
    var coordination: NSError?
    NSFileCoordinator(filePresenter: nil).coordinate(
      writingItemAt: root.appending(path: SecretSyncCipher.configurationName), options: [],
      error: &coordination
    ) { target in
      do { try data.write(to: target, options: .withoutOverwriting) } catch { failure = error }
    }
    if let error = failure ?? coordination { throw error }
  }

  /// 选了一个文件夹，开同步之前看一眼：有没有标记（已经有库了）、有几台别的电脑、多少条便签
  struct Inspection: Equatable, Sendable {
    var exists = false
    var marker: NoteSyncFolder.Marker?
    /// 标记有、但读不出来（还在下载、写坏了）：不能当成新文件夹
    var markerUnreadable = false
    /// 别的电脑几台、它们一共多少条便签（按编号去重：每台的子文件夹里都是全套，含最近删除里的）
    var devices = 0
    var notes = 0
    /// 除了点开头的（.DS_Store 这些）什么都没有：旧式的 iCloud 占位（`.名字.icloud`）是还没下载的文件，不算空
    var empty = true
  }

  @concurrent static func inspect(folder root: URL, device: String) async -> Inspection {
    var result = Inspection(exists: isDirectory(root))
    guard result.exists else { return result }
    result.empty = listing(root).allSatisfy { $0.hasPrefix(".") && !$0.hasSuffix(".icloud") }
    switch small(root.appending(path: NoteSyncFolder.markerName), as: NoteSyncFolder.Marker.self) {
    case .absent: break
    case .unreadable: result.markerUnreadable = true
    case .read(let marker): result.marker = marker
    }
    let devices = root.appending(path: NoteSyncFolder.devicesName)
    var ids: Set<String> = []
    for name in listing(devices) where isDeviceName(name) && name != device {
      result.devices += 1
      for file in listing(devices.appending(path: name).appending(path: NoteSyncFolder.notesName)) {
        // 旧式占位 `.编号.md.icloud` 也算一条
        let real =
          file.hasPrefix(".") && file.hasSuffix(".icloud")
          ? String(file.dropFirst().dropLast(".icloud".count)) : file
        if let id = NoteSyncFolder.noteID(ofFileNamed: real) { ids.insert(id) }
      }
    }
    result.notes = ids.count
    return result
  }

  /// 新的库：在文件夹根上写标记。**不覆盖**：已经有了（别处刚写了一个、刚传下来）就不写、返回原因（标记几十个字节，
  /// 在协调里一次写完，不用先写临时名）
  @concurrent static func createMarker(in root: URL, library: String) async -> String? {
    var failure: Error?
    var error: NSError?
    do {
      let data = try NoteSyncFolder.encoder.encode(NoteSyncFolder.Marker(library: library))
      NSFileCoordinator(filePresenter: nil).coordinate(
        writingItemAt: root.appending(path: NoteSyncFolder.markerName), options: [], error: &error
      ) { target in
        do { try data.write(to: target, options: .withoutOverwriting) } catch { failure = error }
      }
    } catch {
      failure = error
    }
    return (failure ?? error)?.localizedDescription
  }

  /// 这台电脑在设置里叫什么（「电脑名称」）
  @concurrent static func computerName() async -> String {
    Host.current().localizedName ?? "Mac"
  }
}
