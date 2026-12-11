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
    let found = [sidecar(for: media), fallback(for: media, in: dataDirectory)].compactMap { url in
      ours(at: url, for: media).map { (url, $0) }
    }
    guard found.count > 1 else { return found.first }
    let dates = [await modified(found[0].0), await modified(found[1].0)].map { $0 ?? .distantPast }
    return dates[1] > dates[0] ? found[1] : found[0]
  }

  /// 这个位置上是不是 Kitty 为这个文件写的文字稿（标记里的文件名对得上；没记文件名的老格式也算）
  private static func ours(at url: URL, for media: URL) -> Transcript? {
    guard let text = try? String(contentsOf: url, encoding: .utf8),
      let transcript = Transcript(markdown: text),
      transcript.media.isEmpty || transcript.media == media.lastPathComponent
    else { return nil }
    return transcript
  }

  /// 写到旁边，写不进就写到数据目录；返回实际写到的地方。replacing：上次写的那份（重新转、加了总结时原地覆盖）；
  /// 用户把第一行的标记删了、另存成别的编码了，就认不出是自己的，同样不覆盖。avoiding：这一处不碰（setAside 没移走的）。
  /// 录音 / 视频已经不在了（移到废纸篓、删了）不写：不在空了的地方留一份没有主人的 .md
  @concurrent static func write(
    _ markdown: String, for media: URL, dataDirectory: URL, replacing: URL? = nil,
    avoiding: URL? = nil
  )
    async throws -> URL
  {
    guard FileManager.default.fileExists(atPath: media.path) else {
      throw CocoaError(.fileNoSuchFile)
    }
    let data = Data(markdown.utf8)
    var targets = [sidecar(for: media), fallback(for: media, in: dataDirectory)]
    if let replacing, let i = targets.firstIndex(of: replacing) { targets.swapAt(0, i) }
    var lastError: Error?
    for url in targets {
      // 那里已经有别的文件（用户自己的同名笔记，或者 a.mp4 的文字稿占着 a.m4a 的位置）：不覆盖，换下一个地方
      if url == avoiding
        || (FileManager.default.fileExists(atPath: url.path) && ours(at: url, for: media) == nil)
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
  @concurrent static func setAside(_ url: URL, for media: URL) async -> Bool? {
    guard ours(at: url, for: media) != nil else { return nil }
    return (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil
  }

  /// 重新读那一份（别处改过时）：还是 Kitty 为这个文件写的文字稿才算
  @concurrent static func reload(_ url: URL, for media: URL) async -> Transcript? {
    ours(at: url, for: media)
  }

  /// 录音 / 录屏移到废纸篓时：旁边那份是 Kitty 为它写的文字稿就一起移走（用户自己的同名笔记不动）
  @concurrent static func trashSidecar(for media: URL) async {
    let url = sidecar(for: media)
    guard ours(at: url, for: media) != nil else { return }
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
  }

  /// 同卷改名保留 inode。重新挂载后优先用卷 UUID，避免把同名文件当成成品。
  struct RecordingFileIdentity: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: UInt64
    let modified: Date
    let volumeUUID: String?

    @concurrent static func read(_ file: URL) async -> RecordingFileIdentity? {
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
        modified: modified, volumeUUID: uuid)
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
    let data: Data
    do { data = try Data(contentsOf: path) } catch CocoaError.fileReadNoSuchFile { return }
    var delivery = try JSONDecoder().decode(RecordingDelivery.self, from: data)
    delivery.source = source
    delivery.volume = volume
    try await saveRecordingDelivery(delivery, in: directory)
  }

  /// 跨卷移动可能已经复制完整成品，却在删除原文件前中断。核对两边后接着完成同一次移动。
  @concurrent static func finishInterruptedRecordingMove(from source: URL, in directory: URL) async
    -> URL?
  {
    let path = recoveryFile(for: source, kind: "delivery", in: directory)
    guard let data = try? Data(contentsOf: path),
      let delivery = try? JSONDecoder().decode(RecordingDelivery.self, from: data),
      delivery.source.standardizedFileURL == source.standardizedFileURL,
      let expected = delivery.identity,
      let actual = await RecordingFileIdentity.read(source), expected.matches(actual)
    else { return nil }
    let target = await ScreenRecorder.locateRecoverySource(
      delivery.destination, volume: delivery.destinationVolume)
    guard target.availability == .present,
      target.url.standardizedFileURL != source.standardizedFileURL,
      let destination = await RecordingFileIdentity.read(target.url),
      await verifiedDelivery(delivery, at: target.url),
      await RecordingFileIdentity.read(source) == actual,
      await RecordingFileIdentity.read(target.url) == destination
    else { return nil }
    do {
      try FileManager.default.removeItem(at: source)
      return target.url
    } catch {
      Log.record.error("录制原文件待清理：\(error.localizedDescription, privacy: .public)")
      // 成品已经验证。保留原文件和队列，下次仍只补这次移动。
      return target.url
    }
  }

  /// 补做已移动文件的本机交付。每份记录只在字幕和历史登记都成功后清除。
  @concurrent static func finishRecordingDeliveries(
    in directory: URL,
    locating: @Sendable (URL, [String: String]?) async -> ScreenRecorder.RecoverySource =
      ScreenRecorder.locateRecoverySource,
    register: @MainActor @Sendable (URL, Bool) async -> Bool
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
        guard await verifiedDelivery(delivery, at: target.url) else {
          Log.record.notice("录制恢复目标身份未确认，保留交接 id=\(path.lastPathComponent, privacy: .public)")
          continue
        }
        if var draft = try await recoveryDraft(for: delivery.source, in: directory),
          await existing(for: target.url, dataDirectory: directory) == nil
        {
          draft.media = target.url.lastPathComponent
          let language = await TranscribeCenter.languageName(Locale(identifier: draft.locale))
          _ = try await write(
            draft.markdown(
              title: target.url.deletingPathExtension().lastPathComponent, language: language),
            for: target.url, dataDirectory: directory)
        }
        guard await register(target.url, delivery.audio) else { continue }
        try FileManager.default.removeItem(at: path)
        await discardRecoveryDrafts([delivery.source], in: directory)
      } catch {
        Log.storage.error("录制恢复交接保留待重试：\(error.localizedDescription, privacy: .public)")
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
