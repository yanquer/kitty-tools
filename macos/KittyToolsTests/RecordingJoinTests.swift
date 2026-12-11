// 录制分段拼接（issue #48）：起点和时间戳换算的纯函数；用 AVAssetWriter 合成和系统录制同形状的几段（H.264 + AAC，
// 画面只在变化时有帧，所以画面不动的结尾视频轨比音轨短）真拼一遍，看成品没有空洞、接缝准、声音连续；格式不一样的拒绝；
// 暂停过的录屏闪退后先拼再挪；结果岛说分成了几段。都在临时目录里，几秒
import AVFoundation
import Testing

@testable import KittyTools

struct RecordingJoinTests {
  /// 每段的起点和视频样本挪多少：起点是前几段时长的累加，挪 = 起点 +（播放时间 − 媒体时间）；几段的编码器各自重排，
  /// 下一段第一个解码时间排不下时整段往后推到刚好排得下（多一个 1/600 s），后面各段跟着推
  @Test func layoutKeepsDecodeOrder() {
    // 整数毫秒构造（CMTime(seconds:) 自己会把 2.05 × 6000 取整成 12299）
    func time(_ seconds: Double) -> CMTime {
      CMTime(value: CMTimeValue((seconds * 1000).rounded()) * 6, timescale: 6000)
    }
    func near(_ one: CMTime, _ other: Double) -> Bool { abs(one.seconds - other) < 1e-6 }
    // 没有视频的几段：起点就是累加
    let plain = RecordingJoin.layout([
      .init(duration: time(1)), .init(duration: time(1.5)), .init(duration: time(1)),
    ])
    #expect(plain.map(\.start.seconds) == [0, 1, 2.5])
    #expect(plain.map(\.shift.seconds) == [0, 1, 2.5])
    #expect(RecordingJoin.layout([]).isEmpty)
    // 媒体时间从 0.1 s 起映射到播放时间 0（H.264 重排）：样本往前挪那么多，再加这一段的起点
    func mapping(_ media: Double) -> CMTimeMapping {
      CMTimeMapping(
        source: CMTimeRange(start: time(media), duration: time(1)),
        target: CMTimeRange(start: .zero, duration: time(1)))
    }
    let mapped = RecordingJoin.layout([
      .init(
        duration: time(2), mapping: mapping(0.1), firstDecode: time(0), lastDecode: time(1.9)),
      .init(
        duration: time(1), mapping: mapping(0.1), firstDecode: time(0), lastDecode: time(0.9)),
    ])
    #expect(near(mapped[1].start, 2) && near(mapped[1].shift, 2 - 0.1))
    // 实录那种：第一段最后一个解码时间挪完是 2.05 − 0.08 = 1.97，第二段第一个是 0.05 + 2 − 0.13 = 1.92，排不下：
    // 第二段整体往后推 0.05 + 1/600，第三段跟着推
    let pushed = RecordingJoin.layout([
      .init(
        duration: time(2), mapping: mapping(0.08), firstDecode: time(0), lastDecode: time(2.05)),
      .init(
        duration: time(1.6), mapping: mapping(0.13), firstDecode: time(0.05), lastDecode: time(1.6)
      ),
      .init(duration: time(1)),
    ])
    let push = 0.05 + 1.0 / 600
    #expect(near(pushed[1].start, 2 + push) && near(pushed[1].shift, 2 - 0.13 + push))
    #expect(near(pushed[2].start, 3.6 + push))
    #expect(near(RecordingJoin.shift(start: time(1), mapping: nil), 1))
  }

  /// 暂停中锁屏、睡眠、显示器睡眠不结束录制（拍板 Q2），别的照常收尾
  @Test func pausedKeepsThroughLockAndSleep() {
    #expect(ScreenRecorder.keepsPaused(.locked))
    #expect(ScreenRecorder.keepsPaused(.sleep))
    #expect(ScreenRecorder.keepsPaused(.displaySleep))
    #expect(!ScreenRecorder.keepsPaused(.user))
    #expect(!ScreenRecorder.keepsPaused(.screenChanged))
    #expect(!ScreenRecorder.keepsPaused(.discarded))
    #expect(!ScreenRecorder.keepsPaused(.lowDisk))
  }

  /// 三段：红 1.0 s（画面到 0.6 s）、绿 0.8 s、蓝 1.0 s（画面到 0.5 s）。拼完 2.8 s，视频、声音都只有一个编辑段；
  /// 每 50 ms 取一帧都取得到（画面不动那截停在上一帧，不是空洞），1.0 s 前红、1.0–1.8 s 绿、之后蓝；声音解码出来 2.8 s
  @Test func joinsWithoutGaps() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let parts = [
      try await Self.segment(in: folder, seconds: 1.0, videoUntil: 0.6, color: (220, 30, 30)),
      try await Self.segment(in: folder, seconds: 0.8, videoUntil: 0.8, color: (30, 200, 30)),
      try await Self.segment(in: folder, seconds: 1.0, videoUntil: 0.5, color: (30, 30, 220)),
    ]
    let target = folder.appending(path: "joined.mp4")
    #expect(await RecordingJoin.join(parts, to: target))
    let asset = AVURLAsset(url: target)
    #expect(abs(try await asset.load(.duration).seconds - 2.8) < 0.01)
    let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    #expect(try await video.load(.segments).count == 1)
    #expect(try await audio.load(.segments).count == 1)
    let videoEnd = try await video.load(.timeRange).end.seconds
    #expect(abs(videoEnd - 2.3) < 0.05)
    var seen: [String] = []
    for time in stride(from: 0.025, to: videoEnd, by: 0.05) {
      let color = await Self.color(target, at: time)
      let expected = time < 1.0 ? "红" : time < 1.8 ? "绿" : "蓝"
      #expect(color == expected, "\(time) s 是\(color)")
      seen.append(color)
    }
    #expect(Set(seen) == ["红", "绿", "蓝"])
    #expect(abs(try await Self.decodedSeconds(target) - 2.8) < 0.03)
    // 存盘名按开录时刻：成品的创建时间是第一段的
    let created = { (url: URL) in try url.resourceValues(forKeys: [.creationDateKey]).creationDate }
    #expect(try created(target) == created(parts[0]))
  }

  /// 几段的视频格式不一样：不拼、不留半个文件，各段原样留着（调用方分开存）
  @Test func joinRefusesMismatchedFormats() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let parts = [
      try await Self.segment(in: folder, seconds: 0.5, videoUntil: 0.5, color: (220, 30, 30)),
      try await Self.segment(
        in: folder, seconds: 0.5, videoUntil: 0.5, color: (30, 30, 220), width: 160, height: 96),
    ]
    let target = folder.appending(path: "joined.mp4")
    #expect(!(await RecordingJoin.join(parts, to: target)))
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(parts.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
  }

  /// 暂停过的录屏闪退了：「进行中」记着所有段，下次启动先拼成一个再挪进保存目录，各段删掉、记录删掉
  @Test func recoverJoinsParts() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = folder.appending(path: "saved")
    try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
    let suite = "kitty-test-recover-parts-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let parts = [
      try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (220, 30, 30)),
      try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.3, color: (30, 30, 220)),
    ]
    defaults.set(parts[0].path, forKey: Prefs.screenRecordingInProgress)
    defaults.set(parts.map(\.path), forKey: Prefs.screenRecordingParts)
    let found = try #require(await ScreenRecorder.recover(into: saved, defaults: defaults))
    #expect(found.title == "上次录屏没有正常结束，已保存")
    #expect("\(found.tone)" == "info")
    let files = try FileManager.default.contentsOfDirectory(atPath: saved.path)
    #expect(files.count == 1 && files[0].hasPrefix("录屏 ") && files[0].hasSuffix(".mp4"))
    let duration = try await AVURLAsset(url: saved.appending(path: files[0])).load(.duration)
    #expect(abs(duration.seconds - 1.2) < 0.01)
    #expect(!parts.contains { FileManager.default.fileExists(atPath: $0.path) })
    #expect(defaults.string(forKey: Prefs.screenRecordingInProgress) == nil)
    #expect(defaults.object(forKey: Prefs.screenRecordingParts) == nil)
  }

  /// 未完成的 GIF 和后来开始的录制都能从各自的记录恢复。
  @Test func newRecordingDoesNotOverwritePendingGIFRecovery() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = folder.appending(path: "saved")
    try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
    let suite = "kitty-gif-recovery-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (220, 30, 30))
    let second = try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (30, 30, 220))
    await ScreenRecorder.rememberPendingGIF(first, defaults: defaults)
    await ScreenRecorder.rememberPendingGIF(first, defaults: defaults)
    defaults.set(second.path, forKey: Prefs.screenRecordingInProgress)
    #expect(await ScreenRecorder.recover(into: saved, defaults: defaults) != nil)
    #expect(defaults.stringArray(forKey: ScreenRecorder.pendingGIFKey) == [first.path])
    let pending = ScreenRecorder.pendingGIFSources(defaults: defaults)
    // 用现有的非挂载目录模拟挂载点退回系统卷，恢复不能就此删除记录。
    defaults.set([first.path: ["root": folder.path]], forKey: ScreenRecorder.pendingGIFVolumesKey)
    #expect((await ScreenRecorder.recoverPendingGIFs(pending, into: saved, defaults: defaults)).isEmpty)
    #expect(ScreenRecorder.pendingGIFSources(defaults: defaults) == pending)
    await ScreenRecorder.rememberPendingGIF(first, defaults: defaults)
    #expect((await ScreenRecorder.recoverPendingGIFs(pending, into: saved, defaults: defaults)).count == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path).count == 2)
    #expect(defaults.object(forKey: ScreenRecorder.pendingGIFKey) == nil)
    #expect(defaults.object(forKey: ScreenRecorder.pendingGIFVolumesKey) == nil)
  }

  /// 拼不成、各段分开存时结果岛说一声（正常停也是警告）
  @Test func interruptedRecoveryRetainsSourceUntilSaveSucceeds() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appending(path: "saved")
    let suite = "kitty-record-recovery-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let video = try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (220, 30, 30))
    defaults.set(video.path, forKey: Prefs.screenRecordingInProgress)
    let old = ScreenRecorder.stageInterruptedRecordings(defaults: defaults, medium: .screen)
    #expect(defaults.string(forKey: Prefs.screenRecordingInProgress) == nil)
    let later = folder.appending(path: "later.mp4")
    defaults.set(later.path, forKey: Prefs.screenRecordingInProgress)
    let blocked = await ScreenRecorder.recoverRecordings(old, into: destination, defaults: defaults, medium: .screen)
    #expect(blocked.first?.tone == .warning && FileManager.default.fileExists(atPath: video.path))
    #expect(defaults.string(forKey: Prefs.screenRecordingInProgress) == later.path)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let saved = await ScreenRecorder.recoverRecordings(old, into: destination, defaults: defaults, medium: .screen)
    #expect(saved.first?.tone == .info && !FileManager.default.fileExists(atPath: video.path))
    #expect(defaults.string(forKey: Prefs.screenRecordingInProgress) == later.path)
    #expect(await ScreenRecorder.recoverRecordings(old, into: destination, defaults: defaults, medium: .screen).isEmpty)
  }

  /// 兼容旧版没有卷信息的记录，启动时看不到 /Volumes 下的 NAS 不能丢掉恢复组。
  @Test func interruptedRecoveryKeepsUnmountedVolumeInQueue() async throws {
    let suite = "kitty-record-offline-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let video = "/Volumes/kitty-offline-\(UUID())/test.mp4"
    defaults.set(video, forKey: Prefs.audioRecordingInProgress)
    let old = ScreenRecorder.stageInterruptedRecordings(defaults: defaults, medium: .audio)
    #expect(old == [video])
    let notices = await ScreenRecorder.recoverRecordings(
      old, into: FileManager.default.temporaryDirectory, defaults: defaults, medium: .audio)
    #expect(notices.isEmpty)
    #expect(ScreenRecorder.stageInterruptedRecordings(defaults: defaults, medium: .audio) == old)
  }

  /// 恢复先确认记录中的源卷，挂载点下仍有可播放文件也不能当成原录像。
  @Test func interruptedRecoveryWaitsForRecordedVolume() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = folder.appending(path: "saved")
    try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
    let suite = "kitty-record-volume-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let video = try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (220, 30, 30))
    let progress = Prefs.screenRecordingInProgress
    let volumes = progress + ".volumes"
    defaults.set(video.path, forKey: progress)
    defaults.set([video.path: ["root": folder.path]], forKey: volumes)
    #expect(
      await ScreenRecorder.recordingResumePaths(
        [video], directory: saved, defaults: defaults, medium: .screen) == nil)
    let queued = ScreenRecorder.stageInterruptedRecordings(defaults: defaults, medium: .screen)
    let result = await ScreenRecorder.recoverRecordings(queued, into: saved, defaults: defaults, medium: .screen)
    #expect(result.isEmpty)
    #expect(FileManager.default.fileExists(atPath: video.path))
    #expect(ScreenRecorder.pendingRecordingRecovery(defaults: defaults, medium: .screen) == queued)
    try #require(FileManager.default.fileExists(atPath: video.path))
    let actual = try video.resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey])
    let mount = try #require(actual.volume)
    var identity = ["root": mount.standardizedFileURL.path]
    identity["uuid"] = UUID().uuidString
    defaults.set([video.path: identity], forKey: volumes)
    #expect(
      await ScreenRecorder.recordingResumePaths(
        [video], directory: saved, defaults: defaults, medium: .screen) == nil)
    #expect(await ScreenRecorder.recoverRecordings(queued, into: saved, defaults: defaults, medium: .screen).isEmpty)
    #expect(FileManager.default.fileExists(atPath: video.path))
    identity["uuid"] = actual.volumeUUIDString
    defaults.set([video.path: identity], forKey: volumes)
    #expect(
      await ScreenRecorder.recordingResumePaths(
        [video], directory: saved, defaults: defaults, medium: .screen)?.parts == [video])
    let recovered = await ScreenRecorder.recoverRecordings(queued, into: saved, defaults: defaults, medium: .screen)
    #expect(recovered.first?.tone == .info)
    #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path).count == 1)
    #expect(ScreenRecorder.pendingRecordingRecovery(defaults: defaults, medium: .screen).isEmpty)
    #expect(defaults.object(forKey: volumes) == nil)
  }

  /// 目标目录离线后，恢复合并两段字幕，并在历史保存失败时保留交接记录。
  @Test func recoveredRecordingKeepsJoinedTranscriptAndRetriesHistory() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let output = folder.appending(path: "chosen-volume")
    let data = folder.appending(path: "app-data")
    let suite = "kitty-recover-delivery-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let files = [
      try await Self.segment(in: folder, seconds: 1.2, videoUntil: 1.2, color: (220, 30, 30)),
      try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (30, 30, 220)),
    ]
    for (index, file) in files.enumerated() {
      let draft = Transcript(
        locale: "en_US", segments: [.init(start: 0.1, end: 0.3, text: "part-\(index)")],
        duration: index == 0 ? 1.2 : 0.6, created: .now, summary: nil)
      try await TranscriptFiles.saveRecoveryDraft(draft, for: file, in: data)
    }
    defaults.set(output.path, forKey: Prefs.screenshotSaveDirectory)
    defaults.set(files[0].path, forKey: Prefs.screenRecordingInProgress)
    defaults.set(files.map(\.path), forKey: Prefs.screenRecordingParts)
    let ids = ScreenRecorder.stageInterruptedRecordings(defaults: defaults, medium: .screen)
    let directory = ScreenshotOutput.recoveryDirectory(in: defaults)
    #expect(directory.path == output.path)
    _ = await ScreenRecorder.recoverRecordings(
      ids, into: directory, defaults: defaults, medium: .screen, dataDirectory: data)
    #expect(ScreenRecorder.pendingRecordingRecovery(defaults: defaults, medium: .screen) == ids)
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    let notices = await ScreenRecorder.recoverRecordings(
      ids, into: directory, defaults: defaults, medium: .screen, dataDirectory: data)
    let notice = try #require(notices.first)
    let saved = output.appending(path: notice.detail)
    #expect(FileManager.default.fileExists(atPath: saved.path))
    await TranscriptFiles.finishRecordingDeliveries(in: data) { file, audio in
      #expect(file == saved && !audio)
      return false
    }
    let transcript = try #require(await TranscriptFiles.existing(for: saved, dataDirectory: data)?.1)
    #expect(transcript.segments.map(\.text) == ["part-0", "part-1"])
    // Markdown 沿用整秒时间戳，第二段必须落在首段之后。
    #expect(transcript.segments.last.map { $0.start >= 1 } == true)
    await TranscriptFiles.finishRecordingDeliveries(in: data) { file, audio in
      #expect(file == saved && !audio)
      return true
    }
    await TranscriptFiles.finishRecordingDeliveries(in: data) { _, _ in
      Issue.record("已完成的恢复重复登记历史")
      return true
    }
  }

  /// 未确认的移动遇到同名目标时，不能把录制的字幕和历史发给另一个文件。
  @Test func unverifiedRecoveryDeliveryDoesNotPublishToUnrelatedFile() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appending(path: "taken.mp4")
    let source = folder.appending(path: "no-longer-visible.mp4")
    try Data("unrelated".utf8).write(to: target)
    let draft = Transcript(
      locale: "en_US", segments: [.init(start: 0, end: 1, text: "original")],
      duration: 1, created: .now, summary: nil)
    try await TranscriptFiles.saveRecoveryDraft(draft, for: source, in: folder)
    try await TranscriptFiles.saveRecordingDelivery(
      .init(source: source, destination: target, volume: nil, audio: false), in: folder)
    await TranscriptFiles.finishRecordingDeliveries(in: folder) { _, _ in
      Issue.record("无证据证明目标属于原录制，却登记了历史")
      return true
    }
    #expect(await TranscriptFiles.existing(for: target, dataDirectory: folder) == nil)
    #expect(try await TranscriptFiles.recoveryDraft(for: source, in: folder) == draft)
  }

  /// 实际文件移动完成但还没记成功时，通过 inode 或跨卷摘要补交付。
  @Test(arguments: [false, true])
  func recoveryDeliveryVerifiesInterruptedMove(useDigest: Bool) async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appending(path: "source.mp4")
    let target = folder.appending(path: "target.mp4")
    try Data("original bytes".utf8).write(to: source)
    let original = try #require(await TranscriptFiles.RecordingFileIdentity.read(source))
    let identity = useDigest ? TranscriptFiles.RecordingFileIdentity(
      device: original.device, inode: original.inode ^ 1, size: original.size,
      modified: original.modified, volumeUUID: original.volumeUUID) : original
    let digest = useDigest ? await FileHash.digest(of: source, kind: .sha256) : nil
    try await TranscriptFiles.saveRecordingDelivery(
      .init(source: source, destination: target, volume: nil, audio: false,
        identity: identity, digest: digest), in: folder)
    try FileManager.default.moveItem(at: source, to: target)
    @MainActor final class Deliveries { var urls: [URL] = [] }
    let recovered = Deliveries()
    await TranscriptFiles.finishRecordingDeliveries(in: folder) { media, _ in
      recovered.urls.append(media)
      return true
    }
    #expect(recovered.urls == [target])
    await TranscriptFiles.finishRecordingDeliveries(in: folder) { _, _ in
      Issue.record("重试时不应再登记这份成品")
      return true
    }
  }

  /// 旧票据缺少原文件身份，即使标过已移动也不能登记后来占用目标路径的文件。
  @Test func legacyMovedDeliveryDoesNotRegisterReplacement() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appending(path: "source.mp4")
    let target = folder.appending(path: "target.mp4")
    try Data("replacement".utf8).write(to: target)
    try await TranscriptFiles.saveRecordingDelivery(
      .init(source: source, destination: target, volume: nil, audio: false, moved: true), in: folder)
    await TranscriptFiles.finishRecordingDeliveries(in: folder) { _, _ in
      Issue.record("目标身份未知，不能登记替换文件")
      return true
    }
    let records = try FileManager.default.contentsOfDirectory(
      at: folder.appending(path: "recording-recovery"), includingPropertiesForKeys: nil)
    #expect(records.filter { $0.pathExtension == "delivery" }.count == 1)
    #expect(try Data(contentsOf: target) == Data("replacement".utf8))
  }

  /// 跨卷拷贝完成却尚未移除原件时，从真实恢复入口接续既有成品。
  @Test func interruptedCopyFinishesWithoutMakingAnotherRecording() async throws {
    let root = try Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try await Self.segment(in: root, seconds: 0.5, videoUntil: 0.5, color: (0, 100, 210))
    let saved = root.appending(path: "saved")
    try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: false)
    let target = saved.appending(path: "delivered.mp4")
    try FileManager.default.copyItem(at: source, to: target)
    let identity = try #require(await TranscriptFiles.RecordingFileIdentity.read(source))
    let digest = try #require(await FileHash.digest(of: source, kind: .sha256))
    try await TranscriptFiles.saveRecordingDelivery(
      .init(source: source, destination: target, volume: nil, audio: false, identity: identity, digest: digest),
      in: root)
    let suite = "kitty-interrupted-copy-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(source.path, forKey: Prefs.screenRecordingInProgress)
    let ids = ScreenRecorder.stageInterruptedRecordings(defaults: defaults, medium: .screen)
    let notices = await ScreenRecorder.recoverRecordings(ids, into: saved, defaults: defaults, medium: .screen,
      dataDirectory: root)
    #expect(notices.map(\.detail) == [target.lastPathComponent])
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: saved.path) == [target.lastPathComponent])
    #expect(await FileHash.digest(of: target, kind: .sha256) == digest)
    #expect(ScreenRecorder.pendingRecordingRecovery(defaults: defaults, medium: .screen).isEmpty)
    await TranscriptFiles.finishRecordingDeliveries(in: root) { url, audio in
      #expect(url == target && !audio)
      return true
    }
    await TranscriptFiles.finishRecordingDeliveries(in: root) { _, _ in
      Issue.record("已交付的同一个成品不能重复登记")
      return false
    }
  }

  /// 写完成标记前中断后，旧挂载点离线，原卷新路径已确认源不存在。
  @Test func unconfirmedMoveCanFinishAfterSourceVolumeRemounts() async throws {
    let root = try Self.folder()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "offline").appending(path: "recording.mp4")
    let relocated = root.appending(path: "remounted").appending(path: "recording.mp4")
    let target = root.appending(path: "saved.mp4")
    try Data("target bytes".utf8).write(to: target)
    let identity = try #require(await TranscriptFiles.RecordingFileIdentity.read(target))
    let originalVolume = ["root": source.deletingLastPathComponent().path, "uuid": "source-id"]
    try await TranscriptFiles.saveRecordingDelivery(
      .init(
        source: source, destination: target, volume: originalVolume, audio: false,
        identity: identity),
      in: root)
    for state: ScreenRecorder.RecoveryAvailability in [.unavailable, .present, .missing] {
      @MainActor final class Registration { var files: [URL] = [] }
      let registration = Registration()
      await TranscriptFiles.finishRecordingDeliveries(
        in: root,
        locating: { file, volume in
          guard file == source else {
            return await ScreenRecorder.locateRecoverySource(file, volume: volume)
          }
          #expect(volume == originalVolume)
          return (relocated, originalVolume, state)
        }
      ) { file, _ in
        registration.files.append(file)
        return true
      }
      #expect(registration.files == (state == .missing ? [target] : []))
    }
  }

  /// 继续和放弃复用原卷身份，挂载后在新路径续跑清理，旧挂载点的同名文件不受影响。
  @Test func resumeAndDiscardAfterRemount() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let old = folder.appending(path: "old")
    let current = folder.appending(path: "current")
    let saved = old.appending(path: "saved")
    let renamed = current.appending(path: "saved")
    let original = saved.appending(path: ".record.mp4")
    let remounted = renamed.appending(path: ".record.mp4")
    for directory in [saved, renamed] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try Data("other volume".utf8).write(to: original)
    try Data("original volume".utf8).write(to: remounted)
    let suite = "kitty-recording-remount-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let identity = ["root": old.path, "uuid": "recording-volume"]
    let remountedIdentity = ["root": current.path, "uuid": "recording-volume"]
    ScreenRecorder.preserveRecordingVolume(
      identity, for: original, defaults: defaults, medium: .screen)
    let offline: @Sendable (URL, [String: String]?) async -> ScreenRecorder.RecoverySource = {
      ($0, $1, .unavailable)
    }
    let online: @Sendable (URL, [String: String]?) async -> ScreenRecorder.RecoverySource = {
      file, volume in
      guard let root = volume?["root"], let uuid = volume?["uuid"],
        let target = ScreenRecorder.relocatedRecoveryURL(
          file, root: root, uuid: uuid, mounted: [(current, "recording-volume")])
      else { return (file, volume, .unavailable) }
      return (target, remountedIdentity, await ScreenRecorder.recoveryAvailability(of: target))
    }
    #expect(
      await ScreenRecorder.recordingResumePaths(
        [original], directory: saved, defaults: defaults, medium: .screen, locating: offline) == nil
    )
    let resumed = try #require(
      await ScreenRecorder.recordingResumePaths(
        [original], directory: saved, defaults: defaults, medium: .screen, locating: online))
    #expect(resumed.parts == [remounted] && resumed.directory.path == renamed.path)
    #expect(
      ScreenRecorder.recordingVolume(for: remounted, defaults: defaults, medium: .screen)
        == remountedIdentity)

    defaults.set(original.path, forKey: Prefs.screenRecordingInProgress)
    ScreenRecorder.stageDiscardedRecording([original], defaults: defaults, medium: .screen)
    let reopened = try #require(UserDefaults(suiteName: suite))
    #expect(ScreenRecorder.stageInterruptedRecordings(defaults: reopened, medium: .screen).isEmpty)
    await ScreenRecorder.removeDiscardedRecordings(
      defaults: reopened, medium: .screen, locating: offline)
    #expect(FileManager.default.fileExists(atPath: remounted.path))
    await ScreenRecorder.removeDiscardedRecordings(
      defaults: reopened, medium: .screen, locating: online)
    #expect(!FileManager.default.fileExists(atPath: remounted.path))
    #expect(try Data(contentsOf: original) == Data("other volume".utf8))
    #expect(
      ScreenRecorder.recordingVolume(for: original, defaults: reopened, medium: .screen) == nil)
    #expect(ScreenRecorder.pendingRecordingRecovery(defaults: reopened, medium: .screen).isEmpty)
  }

  /// 停止只存成一段时，该段照常进历史，等待恢复的段不会提前登记。
  @Test func partialRecordingRegistersSavedPart() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = try await Self.segment(
      in: folder, seconds: 0.6, videoUntil: 0.6, color: (0, 80, 200))
    let suite = "kitty-partial-history-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: Prefs.shotHistory)
    let db = try Database(path: folder.appending(path: "history.sqlite").path)
    let history = try ShotHistory(db: db, directory: folder.appending(path: "history"))
    history.defaults = defaults
    var result = ScreenRecorder.Result(
      file: saved, moved: false, duration: .seconds(1), reason: .user)
    result.recoveryPending = true
    result.savedParts = [.init(url: saved, duration: .seconds(0.6), isPlayable: true, moved: true)]
    #expect(ScreenRecorder.summary(result, folder: "保存目录")?.title == "已保存已录的部分")
    for part in result.historyOnlyParts {
      await history.record(file: part.url, poster: nil, kind: .video)
    }
    let reopened = try ShotHistory(db: db, directory: folder.appending(path: "history"))
    #expect(reopened.items.map(\.filePath) == [saved.path])
    result.moved = true
    result.recoveryPending = false
    #expect(result.historyOnlyParts.isEmpty)
    result.moved = false
    result.savedParts[0].moved = false
    #expect(result.historyOnlyParts.isEmpty)
  }

  /// 只用唯一 UUID 重映射卷内相对路径。
  @Test func relocatedRecordingRequiresOneMatchingVolume() {
    let media = URL(filePath: "/Volumes/Recorder/work/take.mp4")
    let relocated = URL(filePath: "/Volumes/Recorder 1", directoryHint: .isDirectory)
    #expect(ScreenRecorder.relocatedRecoveryURL(
      media, root: "/Volumes/Recorder", uuid: "old", mounted: [(relocated, "old")]
    )?.path == "/Volumes/Recorder 1/work/take.mp4")
    #expect(ScreenRecorder.relocatedRecoveryURL(
      media, root: "/Volumes/Recorder", uuid: "old", mounted: [(relocated, "other")]
    ) == nil)
    #expect(ScreenRecorder.relocatedRecoveryURL(
      media, root: "/Volumes/Recorder", uuid: "old", mounted: [(relocated, "old"), (relocated, "old")]
    ) == nil)
  }

  /// 停止收尾转交后即使媒体读取抛出 I/O 错误，仍可用同一任务再恢复。
  @Test func stoppedRecordingRetriesTransientMediaRead() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let saved = folder.appending(path: "saved")
    try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
    let suite = "kitty-retry-media-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let file = try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (220, 30, 30))
    defaults.set(file.path, forKey: Prefs.screenRecordingInProgress)
    ScreenRecorder.finishRecordingRecovery([file], id: file.path, defaults: defaults, medium: .screen)
    let queued = ScreenRecorder.pendingRecordingRecovery(defaults: defaults, medium: .screen)
    #expect(queued == [file.path] && defaults.string(forKey: Prefs.screenRecordingInProgress) == nil)
    let failed = await ScreenRecorder.recoverRecordings(
      queued, into: saved, defaults: defaults, medium: .screen, checking: { _ in
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
      })
    #expect(failed.isEmpty && ScreenRecorder.pendingRecordingRecovery(defaults: defaults, medium: .screen) == queued)
    let completed = await ScreenRecorder.recoverRecordings(queued, into: saved, defaults: defaults, medium: .screen)
    #expect(completed.first?.tone == .info)
    #expect(ScreenRecorder.pendingRecordingRecovery(defaults: defaults, medium: .screen).isEmpty)
  }

  /// 首段已经是 m4a 时，重拼输出不能占用它的源文件。
  @Test func mixedAudioJoinDoesNotOverwriteItsFirstInput() async throws {
    let folder = try Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "kitty-mixed-audio-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let video = try await Self.segment(in: folder, seconds: 0.6, videoUntil: 0.6, color: (220, 30, 30))
    let first = try #require(await ScreenRecorder.extractAudio(from: [video]))
    let before = try Data(contentsOf: first)
    let joined = try #require(await ScreenRecorder.joined(
      [first, video], medium: .audio, directory: folder, defaults: defaults))
    #expect(joined.url != first && joined.url != video)
    #expect(try Data(contentsOf: first) == before)
    #expect(joined.starts.count == 2)
  }

  /// 拼不成、各段分开存时结果岛说一声（正常停也是警告）
  @Test func summaryMentionsPieces() throws {
    var result = ScreenRecorder.Result(
      file: URL(filePath: "/tmp/录屏 2026-11-23 10.00.00.mp4"), moved: true, duration: .seconds(72),
      reason: .user)
    result.pieces = 3
    let text = try #require(ScreenRecorder.summary(result, folder: "桌面"))
    #expect(text.title == "已保存录屏")
    #expect(text.detail == "存成了 3 个文件 · 1:12")
    #expect("\(text.tone)" == "warning")
  }

  // MARK: 合成片段

  private static func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "kitty-join-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
  }

  /// 一段和系统录制同形状的 mp4：整块纯色的 H.264（30 fps，画面只到 videoUntil）+ 440 Hz 的 AAC 48 kHz 立体声（到 seconds），
  /// 文件时长到 seconds
  private static func segment(
    in folder: URL, seconds: Double, videoUntil: Double, color: (UInt8, UInt8, UInt8),
    width: Int = 320, height: Int = 192
  ) async throws -> URL {
    let url = folder.appending(path: "录屏 \(UUID()).mp4")
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let video = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
      ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: video,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
      ])
    let audio = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
      ])
    // 两路都按时间先后写；实时模式下写入器不为交错卡住某一路
    video.expectsMediaDataInRealTime = true
    audio.expectsMediaDataInRealTime = true
    writer.add(video)
    writer.add(audio)
    try #require(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    let frames = Int(videoUntil * 30)
    let samples = Int64(seconds * 48_000)
    var frame = 0
    var written: Int64 = 0
    while frame < frames || written < samples {
      if frame < frames, written >= samples || Double(frame) / 30 <= Double(written) / 48_000 {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        if let base = CVPixelBufferGetBaseAddress(pixels) {
          let bgra = UInt32(color.2) | UInt32(color.1) << 8 | UInt32(color.0) << 16 | 0xFF00_0000
          let count = CVPixelBufferGetBytesPerRow(pixels) * height / 4
          base.bindMemory(to: UInt32.self, capacity: count).update(repeating: bgra, count: count)
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
        adaptor.append(
          pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        frame += 1
      } else {
        let count = Int(min(1024, samples - written))
        while !audio.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
        audio.append(try tone(from: written, count: count))
        written += Int64(count)
      }
    }
    video.markAsFinished()
    audio.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: samples, timescale: 48_000))
    // 不用 await writer.finishWriting()：系统桥出来的异步版本恢复时会崩（同 VideoExportTests）
    await withCheckedContinuation { continuation in
      writer.finishWriting { continuation.resume() }
    }
    try #require(writer.status == .completed, "\(String(describing: writer.error))")
    return url
  }

  /// 一块 440 Hz、Float32 交错立体声的声音样本
  private static func tone(from start: Int64, count: Int) throws -> CMSampleBuffer {
    let description = AudioStreamBasicDescription(
      mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
      mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32,
      mReserved: 0)
    let format = try CMAudioFormatDescription(audioStreamBasicDescription: description)
    var values = [Float](repeating: 0, count: count * 2)
    for index in 0..<count {
      let value = Float(sin(2 * .pi * 440 * Double(start + Int64(index)) / 48_000) * 0.3)
      values[2 * index] = value
      values[2 * index + 1] = value
    }
    let block = try CMBlockBuffer(length: count * 8)
    try values.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
    return try CMSampleBuffer(
      dataBuffer: block, formatDescription: format, numSamples: count,
      presentationTimeStamp: CMTime(value: start, timescale: 48_000), packetDescriptions: [])
  }

  /// 某一刻（不放宽容差）取到的画面中心是什么颜色；取不到（空洞）是「空」
  private static func color(_ url: URL, at seconds: Double) async -> String {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    guard
      let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        .image,
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return "空" }
    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    guard let pixel = context.data?.assumingMemoryBound(to: UInt8.self) else { return "空" }
    let (red, green, blue) = (pixel[0], pixel[1], pixel[2])
    return red > 150 && green < 90 ? "红" : green > 150 && red < 90 ? "绿" : blue > 150 ? "蓝" : "?"
  }

  /// 整条音轨解码出来多少秒
  private static func decodedSeconds(_ url: URL) async throws -> Double {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderAudioMixOutput(
      audioTracks: [track],
      audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000])
    reader.add(output)
    reader.startReading()
    var frames = 0
    while let buffer = output.copyNextSampleBuffer() { frames += buffer.numSamples }
    return Double(frames) / 48_000
  }
}
