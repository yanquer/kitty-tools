// 文字稿存在哪（插件「转文字」，拍板 T7）：录音 / 视频旁边一个同名 .md（访达里看得见、别的 App 能打开、启动器能搜到；
// 再点「转文字」直接打开上次的）。那个文件夹写不进（只读的盘、没下载完的云盘、没权限）就存进数据目录的 transcripts/，
// 文件名带原路径的哈希、不和同名文件撞。读写在主线程外（mac-native §3 @concurrent 第 5 类：文件可能在卡住的网络盘上），
// 只收发 URL 和字符串。路径怎么算是纯函数，配单测 TranscriptTests。

import CryptoKit
import Foundation
import OSLog

nonisolated enum TranscriptFiles {
  /// 录音旁边的那份：同一个文件夹、同名、扩展名换成 .md
  static func sidecar(for media: URL) -> URL {
    media.deletingPathExtension().appendingPathExtension("md")
  }

  /// 写不进旁边时存的地方：<数据目录>/transcripts/<文件名>-<原路径哈希前 8 位>.md
  static func fallback(for media: URL, in directory: URL) -> URL {
    let digest = SHA256.hash(data: Data(media.standardizedFileURL.path.utf8))
    let tag = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    return directory.appending(path: "transcripts", directoryHint: .isDirectory)
      .appending(path: "\(media.deletingPathExtension().lastPathComponent)-\(tag).md")
  }

  /// 已经转过的那份（旁边的、数据目录里的，都有时取改得更晚的——旁边那份动不了时新的存在数据目录里，一样晚取旁边的）：
  /// 读得出来、是 Kitty 为这个文件写的才算
  @concurrent static func existing(for media: URL, dataDirectory: URL) async -> (URL, Transcript)? {
    let identity = RecordingFileIdentity.readNow(media)
    return existing(
      for: media, in: dataDirectory, key: identity?.associationKey, lineage: identity?.lineageKey,
      allowsLegacy: true)
  }

  /// 身份绑定稿优先，普通入口仍可读未被录制恢复接管的旧格式。
  private static func existing(
    for media: URL, in directory: URL, key: String?, lineage: String? = nil, allowsLegacy: Bool
  ) -> (URL, Transcript)? {
    let oldURLs = [sidecar(for: media), fallback(for: media, in: directory)]
    func newest(_ urls: [URL], legacy: Bool) -> (URL, Transcript)? {
      var best: (url: URL, transcript: Transcript, date: Date)?
      for url in urls {
        guard let transcript = ours(at: url, for: media, key: key, acceptsLegacy: legacy) else { continue }
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if best == nil || date > best!.date { best = (url, transcript, date) }
      }
      return best.map { ($0.url, $0.transcript) }
    }
    if let key {
      if let bound = newest(oldURLs + [identifiedTranscript(key, in: directory)], legacy: false) {
        return bound
      }
      if hasRecoveredMarker(key: key, lineage: lineage, in: directory) { return nil }
    }
    return allowsLegacy ? newest(oldURLs, legacy: true) : nil
  }

  /// 已绑定的文字稿要求身份相同，旧稿只在允许的入口按原文件名解释。
  private static func ours(at url: URL, for media: URL, key: String?, acceptsLegacy: Bool)
    -> Transcript?
  {
    guard let text = try? String(contentsOf: url, encoding: .utf8),
      let transcript = Transcript(markdown: text)
    else { return nil }
    if let bound = transcript.mediaKey { return bound == key ? transcript : nil }
    return acceptsLegacy
      && (transcript.media.isEmpty || transcript.media == media.lastPathComponent)
      ? transcript : nil
  }

  /// 同名原件被替换或无法写入旁边时，使用独立于路径的身份地址。
  private static func identifiedTranscript(_ key: String, in directory: URL) -> URL {
    directory.appending(path: "transcripts").appending(path: "media-\(key).md")
  }

  /// 某个恢复成品即使没有字幕，也不能因同名的旧稿而被判为已经转写。
  private static func recoveredMediaMarker(_ key: String, in directory: URL) -> URL {
    identifiedTranscript(key, in: directory).appendingPathExtension("recovered")
  }

  /// 找回的媒体即使原地修剪，也不应接回同名的无身份旧稿。
  private static func hasRecoveredMarker(key: String, lineage: String?, in directory: URL) -> Bool {
    let manager = FileManager.default
    return manager.fileExists(atPath: recoveredMediaMarker(key, in: directory).path)
      || (lineage.map {
        manager.fileExists(atPath: recoveredMediaMarker("lineage-\($0)", in: directory).path)
      } ?? false)
  }

  /// 写到旁边，写不进就写到数据目录；返回实际写到的地方。replacing：上次写的那份（重新转、加了总结时原地覆盖）；
  /// 用户把第一行的标记删了、另存成别的编码了，就认不出是自己的，同样不覆盖。avoiding：这一处不碰（setAside 没移走的）。
  /// 录音 / 视频已经不在了（移到废纸篓、删了）不写：不在空了的地方留一份没有主人的 .md
  @concurrent static func write(
    _ markdown: String, for media: URL, dataDirectory: URL, replacing: URL? = nil,
    avoiding: URL? = nil,
    recoveryKey: String? = nil, expectedRevision: String? = nil
  )
    async throws -> URL
  {
    guard FileManager.default.fileExists(atPath: media.path) else {
      throw CocoaError(.fileNoSuchFile)
    }
    let identity = RecordingFileIdentity.readNow(media)
    let key = identity?.associationKey
    guard recoveryKey == nil || recoveryKey == key, expectedRevision == nil || expectedRevision == key
    else { throw CocoaError(.fileReadUnknown) }
    if let header = markdown.prefix(while: { !$0.isNewline }).firstMatch(
      of: #/ mediaKey=([^\s]+)/#),
      String(header.output.1) != key
    {
      throw CocoaError(.fileReadUnknown)
    }
    let allowsLegacy =
      recoveryKey == nil
      && (key.map {
        !hasRecoveredMarker(key: $0, lineage: identity?.lineageKey, in: dataDirectory)
      } ?? true)
    let data = Data(binding(markdown, to: key).utf8)
    var targets = [sidecar(for: media)]
    if allowsLegacy { targets.append(fallback(for: media, in: dataDirectory)) }
    if let key { targets.append(identifiedTranscript(key, in: dataDirectory)) }
    if let replacing, let i = targets.firstIndex(of: replacing) { targets.swapAt(0, i) }
    var lastError: Error?
    for url in targets {
      // 那里已经有别的文件（用户自己的同名笔记，或者 a.mp4 的文字稿占着 a.m4a 的位置）：不覆盖，换下一个地方
      if url == avoiding || (FileManager.default.fileExists(atPath: url.path) &&
        ours(at: url, for: media, key: key, acceptsLegacy: allowsLegacy) == nil)
      {
        continue
      }
      do {
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
      } catch {
        lastError = error
      }
    }
    throw lastError ?? CocoaError(.fileWriteUnknown)
  }

  /// 只更新第一行的身份字段，保留手改的正文、总结与其他 Markdown 格式。
  private static func binding(_ markdown: String, to key: String?) -> String {
    guard let key, let end = markdown.firstIndex(of: "\n"), markdown.hasPrefix(Transcript.marker),
      let close = markdown[..<end].range(of: " -->", options: .backwards)
    else { return markdown }
    let header = markdown[..<close.lowerBound].replacingOccurrences(
      of: #" mediaKey=[^\s]+"#, with: "", options: .regularExpression)
    return header + " mediaKey=\(key)" + markdown[close.lowerBound...]
  }

  /// 文件的修改时间（不在了是 nil）
  @concurrent static func modified(_ url: URL) async -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
  }

  /// 那份 .md 在上次读写之后又被别处存过（纯函数，配单测）。差不到两秒的不算：有的盘（exFAT、网络盘）记的时刻是取整的
  static func editedElsewhere(modified: Date?, known: Date?) -> Bool {
    guard let modified else { return false }  // 不在了
    guard let known else { return true }
    return abs(modified.timeIntervalSince(known)) >= 2
  }

  /// 大模型跑着的几分钟里（或者重新转之前）那份又在别处存过：不盖它，移到废纸篓。返回移走没有——
  /// 移不走（网络盘没有废纸篓）是 false，那里不能写；认不出是自己的是 nil：不用移，write 本来就不碰它
  @concurrent static func setAside(_ url: URL, for media: URL, expectedRevision: String? = nil) async -> Bool? {
    let key = RecordingFileIdentity.readNow(media)?.associationKey
    guard expectedRevision == nil || key == expectedRevision,
      ours(at: url, for: media, key: key, acceptsLegacy: true) != nil else { return nil }
    return (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil
  }

  /// 重新读那一份（别处改过时）：还是 Kitty 为这个文件写的文字稿才算
  @concurrent static func reload(
    _ url: URL, for media: URL, expectedRevision: String
  ) async -> Transcript? {
    guard RecordingFileIdentity.readNow(media)?.associationKey == expectedRevision,
      let transcript = ours(at: url, for: media, key: expectedRevision, acceptsLegacy: true),
      RecordingFileIdentity.readNow(media)?.associationKey == expectedRevision
    else { return nil }
    return transcript
  }

  /// 录音 / 录屏移到废纸篓时：旁边那份是 Kitty 为它写的文字稿就一起移走（用户自己的同名笔记不动）
  @concurrent static func trashSidecar(
    for media: URL, identity: RecordingFileIdentity?,
    dataDirectory: URL = AppDelegate.supportDirectory
  ) async {
    let url = sidecar(for: media)
    let key = identity?.associationKey
    let allowsLegacy =
      key.map {
        !hasRecoveredMarker(key: $0, lineage: identity?.lineageKey, in: dataDirectory)
      } ?? false
    guard ours(at: url, for: media, key: key, acceptsLegacy: allowsLegacy) != nil else { return }
    try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
  }

  /// 导出（文字、字幕）：用户在存储面板里选的地方
  @concurrent static func export(_ text: String, to url: URL) async throws {
    try Data(text.utf8).write(to: url, options: .atomic)
  }
}

nonisolated extension TranscriptFiles {
  /// 已保存媒体的交接记录，使字幕与历史登记可在重启后继续。
  struct RecordingDelivery: Codable, Sendable {
    var source: URL
    let destination: URL
    var volume: [String: String]?
    let audio: Bool
    var moved = false
    var identity: RecordingFileIdentity?
    var digest: String?
    var destinationVolume: [String: String]?
    /// 异常结束的不可播放分段只保全文件，不登记成可播放媒体。
    var unplayable: Bool?
  }

  /// 同卷改名保留 inode。重新挂载后优先用卷 UUID，避免把同名文件当成成品。
  struct RecordingFileIdentity: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: UInt64
    let modified: Date
    let volumeUUID: String?
    /// 旧票据没有创建时间，仍按原格式做精确身份核验。
    var created: Date?

    @concurrent static func read(_ file: URL) async -> RecordingFileIdentity? {
      readNow(file)
    }

    /// 文件动作校验使用与恢复交接相同的卷、节点和修改状态。
    static func readNow(_ file: URL) -> RecordingFileIdentity? {
      guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
        attrs[.type] as? FileAttributeType == .typeRegular,
        let device = attrs[.systemNumber] as? NSNumber,
        let inode = attrs[.systemFileNumber] as? NSNumber,
        let size = attrs[.size] as? NSNumber,
        let modified = attrs[.modificationDate] as? Date
      else { return nil }
      let uuid = try? file.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
      return .init(
        device: device.uint64Value, inode: inode.uint64Value, size: size.uint64Value,
        modified: modified, volumeUUID: uuid, created: attrs[.creationDate] as? Date)
    }

    /// 持久关联键不包含路径，同卷改名或改变挂载点仍是同一份媒体。
    var associationKey: String {
      let raw =
        "\(volumeUUID ?? String(device)):\(inode):\(size):\(modified.timeIntervalSinceReferenceDate.bitPattern)"
      return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 历史打开使用文件节点和创建时间。字幕与恢复票据继续区分媒体的内容版本。
    var lineageKey: String? {
      guard let created else { return nil }
      let raw = "\(volumeUUID ?? String(device)):\(inode):\(created.timeIntervalSinceReferenceDate.bitPattern)"
      return Signing.hex(SHA256.hash(data: Data(raw.utf8)))
    }

    /// 同一个卷和文件节点，且内容大小与修改时间没有变化。
    func matches(_ other: Self) -> Bool {
      let sameVolume = volumeUUID.map { $0 == other.volumeUUID } ?? (device == other.device)
      return sameVolume && inode == other.inode && size == other.size && modified == other.modified
    }
  }

  /// 录制工作文件的恢复材料独立于原媒体卷。
  private static func recoveryFile(for media: URL, kind: String, in directory: URL) -> URL {
    let hash = SHA256.hash(data: Data(media.standardizedFileURL.path.utf8))
    let name = hash.map { String(format: "%02x", $0) }.joined()
    return directory.appending(path: "recording-recovery", directoryHint: .isDirectory)
      .appending(path: name + "." + kind)
  }

  /// 原子落下字幕或交接记录。
  private static func saveRecoveryRecord(_ value: some Encodable, at path: URL) throws {
    try FileManager.default.createDirectory(
      at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(value).write(to: path, options: .atomic)
  }

  /// 暂存按分段切过的字幕，包含逐字时间。
  @concurrent static func saveRecoveryDraft(_ value: Transcript, for media: URL, in directory: URL)
    async throws
  {
    try saveRecoveryRecord(value, at: recoveryFile(for: media, kind: "draft", in: directory))
  }

  /// 无草稿时照常恢复媒体。读取失败时保留原文件供下次重试。
  @concurrent static func recoveryDraft(for media: URL, in directory: URL) async throws -> Transcript? {
    let file = recoveryFile(for: media, kind: "draft", in: directory)
    do {
      return try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: file))
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    }
  }

  /// 合成前先把所有草稿移到成品的时间轴上，方便拼成单文件后续跑。
  @concurrent static func mergeRecoveryDrafts(
    _ parts: [URL], starts: [Double], to output: URL, in directory: URL
  ) async throws {
    var drafts: [(Transcript, Double)] = []
    for (media, start) in zip(parts, starts) {
      if let draft = try await recoveryDraft(for: media, in: directory) { drafts.append((draft, start)) }
    }
    guard var combined = drafts.first?.0 else { return }
    combined.media = output.lastPathComponent
    combined.duration = drafts.map { $0.0.duration + $0.1 }.max() ?? 0
    combined.segments = drafts.flatMap { draft, start in
      draft.segments.map { original in
        var segment = original
        segment.start += start
        segment.end += start
        let shift: (Transcript.Word) -> Transcript.Word = { word in
          Transcript.Word(start: word.start + start, end: word.end + start, text: word.text)
        }
        segment.words = original.words.map(shift)
        segment.originalWords = original.originalWords.map(shift)
        return segment
      }
    }
    try await saveRecoveryDraft(combined, for: output, in: directory)
  }

  /// 编完合并稿或交付成功后，只释放对应的旧草稿。
  @concurrent static func discardRecoveryDrafts(_ parts: [URL], in directory: URL) async {
    for part in parts {
      let path = recoveryFile(for: part, kind: "draft", in: directory)
      try? FileManager.default.removeItem(at: path)
    }
  }

  /// 移文件之前记下目标。恢复时即使进程退出，也可以继续字幕和历史交接。
  @concurrent static func saveRecordingDelivery(_ value: RecordingDelivery, in directory: URL)
    async throws
  {
    try saveRecoveryRecord(value, at: recoveryFile(for: value.source, kind: "delivery", in: directory))
  }

  /// moveItem 明确失败且原文件还在时，取消尚未兑现的交接。
  @concurrent static func discardRecordingDelivery(for source: URL, in directory: URL) async {
    try? FileManager.default.removeItem(at: recoveryFile(for: source, kind: "delivery", in: directory))
  }

  /// 原卷改挂载点时，复制交接票据到新的源路径。队列更新后再清除原票据。
  @concurrent static func relocateRecordingDelivery(
    from old: URL, to source: URL, volume: [String: String]?, in directory: URL
  ) async throws {
    let path = recoveryFile(for: old, kind: "delivery", in: directory)
    let relocated = recoveryFile(for: source, kind: "delivery", in: directory)
    if FileManager.default.fileExists(atPath: relocated.path) { return }
    let data: Data
    do { data = try Data(contentsOf: path) } catch CocoaError.fileReadNoSuchFile { return }
    var delivery = try JSONDecoder().decode(RecordingDelivery.self, from: data)
    delivery.source = source
    delivery.volume = volume
    try await saveRecordingDelivery(delivery, in: directory)
  }

  /// 普通录制和待转 GIF 共用重挂载后的恢复材料迁移。
  @concurrent static func relocateRecordingRecovery(
    from old: URL, to source: URL, volume: [String: String]?, in directory: URL
  ) async throws {
    if try await recoveryDraft(for: source, in: directory) == nil {
      try await mergeRecoveryDrafts([old], starts: [0], to: source, in: directory)
    }
    try await relocateRecordingDelivery(from: old, to: source, volume: volume, in: directory)
  }

  /// 只有缺少票据才可以按新任务挑选保存路径。尚不能确认的交接必须保留。
  enum RecordingMoveState: Sendable {
    case new, copied(URL), deferred
  }

  /// 在同卷发布 GIF 前记下隐藏成品的身份。改名后可在重启时确认用户已经拿到的文件。
  private struct GIFPublication: Codable, Sendable {
    let sourceRevision: String
    let staging: URL
    let destination: URL
    let destinationVolume: [String: String]?
    let identity: RecordingFileIdentity
  }

  @concurrent static func prepareGIFPublication(
    source: URL, revision: String, staging: URL, destination: URL, in directory: URL
  ) async throws {
    guard let identity = RecordingFileIdentity.readNow(staging) else {
      throw CocoaError(.fileReadUnknown)
    }
    let volume = await ScreenRecorder.recoveryVolume(for: destination.deletingLastPathComponent())
    try saveRecoveryRecord(
      GIFPublication(
        sourceRevision: revision, staging: staging, destination: destination,
        destinationVolume: volume, identity: identity),
      at: recoveryFile(for: source, kind: "gif-delivery", in: directory))
  }

  /// 唯一确认未发布时才允许原片进入 MP4 回退。未确认的目标继续等候。
  enum GIFPublicationState: Sendable {
    case notPublished, pending, finished
  }

  @concurrent static func finishGIFPublication(
    for job: URL, in directory: URL,
    locateSource: @Sendable () async -> ScreenRecorder.RecoverySource,
    locating: @Sendable (URL, [String: String]?) async -> ScreenRecorder.RecoverySource,
    removing: @Sendable (URL) throws -> Void,
    register: (@MainActor @Sendable (URL, RecordingFileIdentity) async -> Bool)?
  ) async -> GIFPublicationState {
    let path = recoveryFile(for: job, kind: "gif-delivery", in: directory)
    let publication: GIFPublication
    do {
      publication = try JSONDecoder().decode(GIFPublication.self, from: Data(contentsOf: path))
    } catch CocoaError.fileReadNoSuchFile {
      return .notPublished
    } catch {
      LocalLog.record.error("GIF 发布票据暂不可读：\(error.localizedDescription, privacy: .public)")
      return .pending
    }
    do {
      let target = await locating(publication.destination, publication.destinationVolume)
      switch target.availability {
      case .unavailable: return .pending
      case .missing:
        let staging = await locating(publication.staging, publication.destinationVolume)
        if let identity = RecordingFileIdentity.readNow(staging.url),
          staging.availability == .present,
          publication.identity.matches(identity)
        {
          return .notPublished
        }
        return .pending
      case .present: break
      }
      guard let identity = RecordingFileIdentity.readNow(target.url),
        publication.identity.matches(identity), let register,
        await register(target.url, identity)
      else { return .pending }
      let source = await locateSource()
      guard source.availability != .unavailable,
        RecordingFileIdentity.readNow(target.url) == identity
      else { return .pending }
      if source.availability == .present,
        RecordingFileIdentity.readNow(source.url)?.associationKey == publication.sourceRevision
      {
        guard source.url != target.url else { return .pending }
        do { try removing(source.url) } catch CocoaError.fileNoSuchFile { return .finished }
      }
      return .finished
    } catch {
      LocalLog.record.error("GIF 发布交接待重试：\(error.localizedDescription, privacy: .public)")
      return .pending
    }
  }

  /// 启动清理不能先抹去尚在核对的 GIF 暂存成品。
  @concurrent static func pendingGIFStaging(_ jobs: [URL], in directory: URL) async -> Set<String> {
    Set(
      jobs.compactMap { job in
        let path = recoveryFile(for: job, kind: "gif-delivery", in: directory)
        guard let bytes = try? Data(contentsOf: path),
          let ticket = try? JSONDecoder().decode(GIFPublication.self, from: bytes)
        else { return nil }
        return ticket.staging.path
      })
  }

  @concurrent static func discardGIFPublication(for job: URL, in directory: URL) async {
    let path = recoveryFile(for: job, kind: "gif-delivery", in: directory)
    do {
      try FileManager.default.removeItem(at: path)
    } catch CocoaError.fileNoSuchFile {
      return
    } catch {
      LocalLog.record.error("GIF 发布票据待清理：\(error.localizedDescription, privacy: .public)")
    }
  }

  /// 依据原票据继续同一次移动，源被替换或成品卷离线时等待。
  @concurrent static func reconcileRecordingMove(from source: URL, in directory: URL) async
    -> RecordingMoveState
  {
    let path = recoveryFile(for: source, kind: "delivery", in: directory)
    var delivery: RecordingDelivery
    do {
      delivery = try JSONDecoder().decode(RecordingDelivery.self, from: Data(contentsOf: path))
    } catch CocoaError.fileReadNoSuchFile {
      return .new
    } catch {
      LocalLog.record.error(
        "录制恢复票据无法读取 id=\(path.lastPathComponent, privacy: .public)：\(error.localizedDescription, privacy: .public)"
      )
      return .deferred
    }
    guard delivery.source.standardizedFileURL == source.standardizedFileURL,
      let expected = delivery.identity, let actual = await RecordingFileIdentity.read(source),
      expected.matches(actual)
    else {
      LocalLog.record.notice("录制恢复源身份未确认 id=\(path.lastPathComponent, privacy: .public)")
      return .deferred
    }
    let target = await ScreenRecorder.locateRecoverySource(
      delivery.destination, volume: delivery.destinationVolume)
    guard target.url.standardizedFileURL != source.standardizedFileURL else { return .deferred }
    if target.availability == .missing, !delivery.moved {
      guard await RecordingFileIdentity.read(source) == actual else { return .deferred }
      do {
        try FileManager.default.moveItem(at: source, to: target.url)
        delivery.moved = true
        try await saveRecordingDelivery(delivery, in: directory)
      } catch {
        LocalLog.record.error(
          "录制原目标移动待重试 id=\(path.lastPathComponent, privacy: .public)：\(error.localizedDescription, privacy: .public)"
        )
        return .deferred
      }
      return .copied(target.url)
    }
    guard target.availability == .present,
      let destination = await RecordingFileIdentity.read(target.url),
      await verifiedDelivery(delivery, at: target.url),
      await RecordingFileIdentity.read(source) == actual,
      await RecordingFileIdentity.read(target.url) == destination
    else {
      LocalLog.record.notice("录制恢复等待原目标 id=\(path.lastPathComponent, privacy: .public)")
      return .deferred
    }
    do {
      try FileManager.default.removeItem(at: source)
      return .copied(target.url)
    } catch {
      LocalLog.record.error("录制原文件待清理：\(error.localizedDescription, privacy: .public)")
      // 成品已经验证。保留原文件和队列，下次仍只补这次移动。
      return .copied(target.url)
    }
  }

  /// 补做已移动文件的本机交付。每份记录只在字幕和历史登记都成功后清除。
  @concurrent static func finishRecordingDeliveries(
    in directory: URL,
    locating: @Sendable (URL, [String: String]?) async -> ScreenRecorder.RecoverySource =
      ScreenRecorder.locateRecoverySource,
    register: @MainActor @Sendable (URL, Bool, RecordingFileIdentity) async -> Bool
  ) async {
    let root = directory.appending(path: "recording-recovery", directoryHint: .isDirectory)
    guard let files = try? FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: nil)
    else { return }
    for path in files where path.pathExtension == "delivery" {
      do {
        let delivery = try JSONDecoder().decode(RecordingDelivery.self, from: Data(contentsOf: path))
        let target = await locating(delivery.destination, delivery.destinationVolume)
        guard target.availability == .present else { continue }
        if !delivery.moved,
          await locating(delivery.source, delivery.volume).availability != .missing
        {
          continue
        }
        guard let identity = await RecordingFileIdentity.read(target.url),
          await verifiedDelivery(delivery, at: target.url),
          await RecordingFileIdentity.read(target.url) == identity
        else {
          LocalLog.record.notice("录制恢复目标身份未确认，保留交接 id=\(path.lastPathComponent, privacy: .public)")
          continue
        }
        if delivery.unplayable == true {
          try FileManager.default.removeItem(at: path)
          await discardRecoveryDrafts([delivery.source], in: directory)
          continue
        }
        let key = identity.associationKey
        if var draft = try await recoveryDraft(for: delivery.source, in: directory),
          existing(for: target.url, in: directory, key: key, allowsLegacy: false) == nil
        {
          draft.media = target.url.lastPathComponent
          let language = await TranscribeCenter.languageName(Locale(identifier: draft.locale))
          _ = try await write(
            draft.markdown(
              title: target.url.deletingPathExtension().lastPathComponent, language: language),
            for: target.url, dataDirectory: directory, recoveryKey: key)
        }
        let markerKey = identity.lineageKey.map { "lineage-\($0)" } ?? key
        let marker = recoveredMediaMarker(markerKey, in: directory)
        if !FileManager.default.fileExists(atPath: marker.path) {
          try FileManager.default.createDirectory(
            at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
          try Data().write(to: marker, options: .atomic)
        }
        guard await RecordingFileIdentity.read(target.url) == identity else { continue }
        guard await register(target.url, delivery.audio, identity) else { continue }
        try FileManager.default.removeItem(at: path)
        await discardRecoveryDrafts([delivery.source], in: directory)
      } catch {
        LocalLog.storage.error("录制恢复交接保留待重试：\(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// 移动后核对身份。跨卷拷贝会换 inode，未确认交接时用预先保存的摘要。
  @concurrent private static func verifiedDelivery(_ delivery: RecordingDelivery, at file: URL) async -> Bool {
    // 旧格式的移动完成标记无法证明目标路径当前的文件仍是原录制。
    guard let expected = delivery.identity else { return false }
    guard let actual = await RecordingFileIdentity.read(file) else { return false }
    if expected.matches(actual) { return true }
    guard let digest = delivery.digest, expected.size == actual.size,
      await FileHash.digest(of: file, kind: .sha256) == digest
    else { return false }
    return await RecordingFileIdentity.read(file) == actual
  }

}
