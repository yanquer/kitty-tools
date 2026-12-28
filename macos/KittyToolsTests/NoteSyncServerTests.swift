// 连 WebDAV 服务器同步（Notes/NoteSyncServer.swift + NoteSyncer 里连服务器那几处，issue #18）：一个假服务器（FakeDAV：
// 拦下发往 *.kitty-fake.test 的请求，一个临时文件夹当服务器上的 /dav/，真读真写），两台「电脑」（真的 NoteStore、临时
// 偏好域、各自的镜像目录；密码存在内存里，不碰钥匙串）——连上（没有的文件夹建好、有库的接着用、不往放着别的东西的文件夹里
// 撒子文件夹、密码不对说清楚）、便签和片段来回传、一台连服务器一台直接用那个文件夹也能合、图片上传下载（不留临时文件）、
// 没变的文件不再拿、一轮的请求数用完了下一轮接着传 / 接着拿、服务器说请求太多就退避、连不上停在这一轮、停止同步清掉密码和镜像。
// 第五轮体检：服务器改了密码之后自动的轮不再去试、「更新密码」接着同步（E1），停着该让人知道的时候（U1），镜像在跑的那一轮
// 走完再删、启动时清掉残留的（E14）。
// 都在临时目录、临时偏好域里，用完删；不碰真实的数据目录、偏好、钥匙串。

import Foundation
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import KittyTools

@MainActor
struct NoteSyncServerTests {
  private let root = FileManager.default.temporaryDirectory.appending(
    path: "kitty-webdav-\(UUID().uuidString)", directoryHint: .isDirectory)
  /// 假服务器上 /dav/ 底下的东西
  private var served: URL { root.appending(path: "服务器", directoryHint: .isDirectory) }
  /// 同步的那个文件夹（服务器上的 /dav/同步/）
  private var shared: URL { served.appending(path: "同步", directoryHint: .isDirectory) }

  /// 一台电脑：便签、片段（同一个内存库）、偏好域、同步（镜像在它自己的临时目录里）
  private final class Mac {
    let store: NoteStore
    let syncer: NoteSyncer
    let suite: String
    let defaults: UserDefaults
    let clipboard: ClipboardStore
    /// 「钥匙串」里的密码
    var password: String?

    init(host: String, root: URL, session: URLSession, database: String = ":memory:") throws {
      let db = try Database(path: database, wal: database != ":memory:")
      store = try NoteStore(db: db, wait: { _ in }, host: host)
      store.images = NoteImageStore(directory: root.appending(path: "图片-\(host)"))
      suite = TestDefaults.name("kitty-webdav-tests")
      defaults = UserDefaults(suiteName: suite)!
      syncer = NoteSyncer(
        store: store, defaults: defaults, mirrors: root.appending(path: "镜像-\(host)"))
      clipboard = try ClipboardStore(
        db: try Database(path: ":memory:"),
        images: ImageStore(directory: root.appending(path: "剪贴板图片-\(host)")))
      syncer.session = session
      syncer.sources = [clipboard]
      syncer.computerName = { host }
      syncer.editing = { [] }
      syncer.loadPassword = { [unowned self] in password }
      syncer.savePassword = { [unowned self] in password = $0 }
    }

    deinit { TestDefaults.remove(suite) }
  }

  private func makeServer() throws -> String {
    try FileManager.default.createDirectory(at: served, withIntermediateDirectories: true)
    return FakeDAV.add(root: served)
  }

  private func account(_ host: String, password: String = FakeDAV.password) -> WebDAV.Account {
    WebDAV.Account(
      folder: WebDAV.folder(address: "http://\(host)/dav", path: "同步")!, user: FakeDAV.user,
      password: password)
  }

  private func cleanUp(_ host: String) {
    FakeDAV.remove(host)
    try? FileManager.default.removeItem(at: root)
  }

  private func settle(_ macs: [Mac], times: Int = 2) async {
    for _ in 0..<times {
      for mac in macs { await mac.syncer.round() }
    }
  }

  private func bodies(_ mac: Mac) -> Set<String> { Set(mac.store.notes.map(\.body)) }

  private func snippets(_ mac: Mac) -> Set<String> {
    Set(mac.clipboard.items.filter(\.isSnippet).compactMap(\.text))
  }

  /// 对端原地更新保留 inode、大小和时间时，新清单必须让正文及类别的旧解析缓存失效。
  @Test func publicationChangesInvalidateParsedFilesWithIdenticalAttributes() async throws {
    let receiving = root.appending(path: "receiver")
    let sending = root.appending(path: "sender")
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try Mac(host: "writer", root: root, session: FakeDAV.session())
    let device = writer.store.deviceID
    let library = UUID().uuidString
    let initial = writer.store.create(body: "before", now: .now)
    var edited = initial
    edited.body = "edited"
    let settingsPath = SyncRecords.Kind.settings.fileName
    let notePath = NoteSyncFolder.notesName + "/" + NoteSyncFolder.fileName(of: initial.id)
    let paths = [notePath, settingsPath]
    for (folder, epoch, note, value) in [
      (receiving, 1, initial, "before"), (sending, 2, edited, "edited"),
    ] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      #expect(await NoteSyncDisk.createMarker(in: folder, library: library) == nil)
      var plan = NoteSyncFolder.Publish()
      plan.writes = [note]
      let file = SyncRecords.File(
        records: ["fixture": .init(value: value, clock: [device: epoch], modified: Int64(epoch))])
      let written = await NoteSyncDisk.write(
        plan, folder: folder, device: device, name: "writer", epoch: epoch, images: nil,
        kinds: [.settings: SyncRecords.data(of: file, kind: .settings)], publication: UUID())
      #expect(written.problem == nil)
    }
    func own(_ folder: URL) -> URL {
      folder.appending(path: NoteSyncFolder.devicesName).appending(path: device)
    }
    let oldTime = Date(timeIntervalSince1970: 1_000)
    for path in paths {
      try FileManager.default.setAttributes(
        [.modificationDate: oldTime], ofItemAtPath: own(receiving).appending(path: path).path)
    }
    let previous = await NoteSyncDisk.read(
      folder: receiving, cache: .init(), kinds: [.settings], waitsForDeviceInfo: true)
    #expect(previous.folder.devices[device]?.notes[initial.id]?.body == initial.body)
    for path in paths {
      let previousFile = own(receiving).appending(path: path)
      let data = try Data(contentsOf: own(sending).appending(path: path))
      let oldBytes = try Data(contentsOf: previousFile)
      try #require(oldBytes.count == data.count)
      let handle = try FileHandle(forWritingTo: previousFile)
      try handle.write(contentsOf: data)
      try handle.close()
      try FileManager.default.setAttributes([.modificationDate: oldTime], ofItemAtPath: previousFile.path)
    }
    for control in [NoteSyncFolder.deviceInfoName, ".kitty-cutover", ".kitty-cutover-files"] {
      try Data(contentsOf: own(sending).appending(path: control)).write(
        to: own(receiving).appending(path: control), options: .atomic)
    }
    let updated = await NoteSyncDisk.read(
      folder: receiving, cache: previous.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(updated.pendingCloudDevices.isEmpty)
    #expect(updated.folder.devices[device]?.notes[initial.id]?.body == edited.body)
    let expected = await NoteSyncDisk.read(
      folder: sending, cache: .init(), kinds: [.settings], waitsForDeviceInfo: true)
    #expect(updated.kinds[.settings]?[device] == expected.kinds[.settings]?[device])
    #expect(
      updated.stamps[SyncRecords.Kind.settings.rawValue]
        != previous.stamps[SyncRecords.Kind.settings.rawValue])
  }

  /// 通过实际暂存、发布和读取路径，逐个打乱设备文件与附件的到达顺序。
  @Test(arguments: ["content-first", "control-first", "stale", "manifest-last"])
  func cloudPublicationWaitsForAllFiles(_ arrival: String) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try Mac(host: "writer", root: root, session: FakeDAV.session())
    let library = UUID().uuidString
    let device = writer.store.deviceID
    let devices = root.appending(path: NoteSyncFolder.devicesName)
    try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
    #expect(await NoteSyncDisk.createMarker(in: root, library: library) == nil)
    let image = NoteImages.Image(id: UUID(), ext: "png")
    let name = "\(image.id.uuidString).png"
    let local = root.appending(path: "local-images")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let imageBytes = Data("attachment bytes".utf8)
    try imageBytes.write(to: local.appending(path: name))
    let note = writer.store.create(body: "publication \(NoteImages.token(image))", now: .now)
    let erased = writer.store.create(body: "erased earlier", now: .now)
    let stamp = NoteSync.Tombstone(clock: erased.clock, state: Date(timeIntervalSince1970: 1_000))
    var plan = NoteSyncFolder.Publish()
    plan.writes = [note]
    plan.erased = [erased.id: stamp]
    plan.uploads = [image]
    let settings = SyncRecords.File(
      records: ["pref:notesFontSize": .init(value: "24", clock: [device: 1], modified: 1)])
    let stage = UUID()
    let staged = try await NoteSyncDisk.stageICloudDevice(
      plan, folder: root, id: stage, device: device, name: "writer", epoch: 8, images: local,
      kinds: [.settings: SyncRecords.data(of: settings, kind: .settings)], secretAccess: nil)
    #expect(staged.problem == nil)
    try await NoteSyncDisk.publishICloudDevice(
      folder: root, library: library, device: device, id: stage)
    let published = devices.appending(path: device)
    let control = [".kitty-cutover", NoteSyncFolder.deviceInfoName].map {
      published.appending(path: $0)
    }
    let payload = [
      published.appending(path: NoteSyncFolder.notesName).appending(
        path: NoteSyncFolder.fileName(of: note.id)),
      published.appending(path: NoteSyncFolder.erasedName),
      published.appending(path: SyncRecords.Kind.settings.fileName),
      root.appending(path: NoteSyncFolder.imagesName).appending(path: name),
    ]
    let delayed =
      switch arrival {
      case "content-first": control
      case "manifest-last": [published.appending(path: ".kitty-cutover-files")]
      default: payload
      }
    let values = try delayed.map { try Data(contentsOf: $0) }
    for url in delayed { try FileManager.default.removeItem(at: url) }
    if arrival == "stale" {
      var older = note
      older.body = "old generation"
      try Data(NoteSyncFolder.text(of: older).utf8).write(to: payload[0])
      try NoteSyncFolder.data(of: [:]).write(to: payload[1])
      try SyncRecords.data(of: .init(), kind: .settings).write(to: payload[2])
    }

    var cache = NoteSyncDisk.Cache()
    for (url, bytes) in zip(delayed, values) {
      let pending = await NoteSyncDisk.read(
        folder: root, cache: cache, kinds: [.settings], waitsForDeviceInfo: true)
      #expect(pending.pendingCloudDevices.contains(device))
      #expect(pending.folder.devices[device] == nil && pending.kinds[.settings]?[device] == nil)
      cache = pending.cache
      try bytes.write(to: url, options: .atomic)
    }
    let ready = await NoteSyncDisk.read(
      folder: root, cache: cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(ready.pendingCloudDevices.isEmpty)
    #expect(ready.folder.devices[device]?.notes[note.id]?.body == note.body)
    #expect(ready.folder.devices[device]?.erased == .read([erased.id: stamp]))
    #expect(ready.kinds[.settings]?[device] == .read(settings))
    let attachment = try Data(contentsOf: payload[3])
    #expect(ready.folder.images.contains(name) && attachment == imageBytes)
  }

  /// 首尾清单都完整，但中间的实际读目录没看到文件时，不能对外发布半轮。
  @Test(arguments: [false, true])
  func cloudPublicationWaitsIfReadingLosesTheNoteListing(_ listingUnavailable: Bool) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try Mac(host: "writer", root: root, session: FakeDAV.session())
    let device = writer.store.deviceID
    let image = NoteImages.Image(id: UUID(), ext: "png")
    let name = "\(image.id.uuidString).png"
    let local = root.appending(path: "local-images")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let bytes = Data("attachment".utf8)
    try bytes.write(to: local.appending(path: name))
    let note = writer.store.create(body: "new note \(NoteImages.token(image))", now: .now)
    let deleted = writer.store.create(body: "deleted note", now: .now)
    let tombstone = NoteSync.Tombstone(clock: deleted.clock, state: Date(timeIntervalSince1970: 1_000))
    var plan = NoteSyncFolder.Publish()
    plan.writes = [note]
    plan.erased = [deleted.id: tombstone]
    plan.uploads = [image]
    let settings = SyncRecords.File(
      records: ["pref:notesFontSize": .init(value: "24", clock: [device: 1], modified: 1)])
    let written = await NoteSyncDisk.write(
      plan, folder: root, device: device, name: "writer", epoch: 1, images: local,
      kinds: [.settings: SyncRecords.data(of: settings, kind: .settings)], publication: UUID())
    #expect(written.problem == nil)
    let pending = await NoteSyncDisk.read(
      folder: root, cache: .init(), kinds: [.settings], device: device, waitsForDeviceInfo: true,
      noteListing: { _ in listingUnavailable ? nil : [] })
    #expect(pending.pendingCloudDevices == [device])
    #expect(pending.folder.devices[device] == nil)
    #expect(pending.kinds[.settings]?[device] == nil)
    #expect(pending.ownBytes[.settings] == nil)
    let ready = await NoteSyncDisk.read(
      folder: root, cache: pending.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(ready.pendingCloudDevices.isEmpty)
    #expect(ready.folder.devices[device]?.notes[note.id]?.body == note.body)
    #expect(ready.folder.devices[device]?.erased == .read([deleted.id: tombstone]))
    #expect(ready.kinds[.settings]?[device] == .read(settings))
    #expect(ready.folder.images.contains(name))
    #expect(try Data(contentsOf: root.appending(path: NoteSyncFolder.imagesName).appending(path: name)) == bytes)

    let info = root.appending(path: NoteSyncFolder.devicesName).appending(path: device)
      .appending(path: NoteSyncFolder.deviceInfoName)
    let metadata = try Data(contentsOf: info)
    try FileManager.default.removeItem(at: info)
    let missingOwnInfo = await NoteSyncDisk.read(
      folder: root, cache: ready.cache, kinds: [.settings], device: device,
      waitsForDeviceInfo: true, localEpoch: 1)
    #expect(missingOwnInfo.pendingCloudDevices == [device])
    #expect(missingOwnInfo.folder.devices[device] == nil && missingOwnInfo.ownBytes[.settings] == nil)
    try metadata.write(to: info, options: .atomic)
    let complete = await NoteSyncDisk.read(
      folder: root, cache: missingOwnInfo.cache, kinds: [.settings], device: device,
      waitsForDeviceInfo: true, localEpoch: 1)
    #expect(complete.pendingCloudDevices.isEmpty && complete.ownBytes[.settings] != nil)
  }

  /// 后续轮次写完内容却未提交控制文件，通过重开账本和真实同步轮次恢复。
  @Test(arguments: [".kitty-cutover", NoteSyncFolder.deviceInfoName])
  func restartedCloudWriterCompletesAnInterruptedFollowup(_ failureFile: String) async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let path = root.appending(path: "writer.sqlite").path
    let writer = try Mac(host: "writer", root: root, session: FakeDAV.session(), database: path)
    defer { writer.syncer.stop() }
    writer.syncer.sources = [SettingsSync(defaults: writer.defaults, domainName: writer.suite)]
    writer.defaults.set(17, forKey: Prefs.notesFontSize)
    #expect(await writer.syncer.enable(server: account(host)) == nil)
    let note = writer.store.create(body: "first generation", now: .now)
    let deleted = writer.store.create(body: "to delete", now: .now)
    await writer.syncer.round()
    let cloud = root.appending(path: "cloud-restart-followup")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    writer.syncer.iCloudLocation = { .init(folder: cloud, account: "fixture") }
    writer.syncer.enableICloud()
    for _ in 0..<200 where writer.syncer.server != nil || writer.syncer.status != .idle {
      try await Task.sleep(for: .milliseconds(10))
    }
    writer.syncer.stop()
    try #require(writer.syncer.iCloudEnabled && writer.syncer.server == nil)

    let device = writer.store.deviceID
    let before = await NoteSyncDisk.read(
      folder: cloud, cache: .init(), kinds: [.settings], waitsForDeviceInfo: true)
    let first = try #require(before.folder.devices[device])
    try #require(first.publication != nil)
    let epoch = try #require(first.epoch)
    let image = NoteImages.Image(id: UUID(), ext: "png")
    let name = "\(image.id.uuidString).png"
    let imageBytes = Data("follow-up attachment".utf8)
    let images = try #require(writer.store.images)
    try FileManager.default.createDirectory(at: images.directory, withIntermediateDirectories: true)
    try imageBytes.write(to: images.directory.appending(path: name))
    let body = "second generation \(NoteImages.token(image))"
    writer.store.setBody(body, of: note.id)
    writer.store.erase(deleted.id)
    let tombstone = try #require(writer.store.erased[deleted.id])
    writer.defaults.set(20, forKey: Prefs.notesFontSize)

    let file = cloud.appending(path: NoteSyncFolder.devicesName).appending(path: device)
      .appending(path: failureFile)
    let originalControl = try Data(contentsOf: file)
    let attempt = NoteSyncer(store: writer.store, defaults: writer.defaults, mirrors: writer.syncer.mirrors)
    defer { attempt.stop() }
    attempt.sources = [SettingsSync(defaults: writer.defaults, domainName: writer.suite)]
    attempt.iCloudLocation = writer.syncer.iCloudLocation
    attempt.computerName = {
      do {
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
      } catch { Issue.record(error) }
      return "writer"
    }
    await attempt.round()
    guard case .stopped(.failed) = attempt.status else {
      Issue.record("实际控制文件写入应该失败：\(attempt.status)")
      return
    }
    try FileManager.default.removeItem(at: file)
    try originalControl.write(to: file, options: .atomic)
    let pending = await NoteSyncDisk.read(
      folder: cloud, cache: before.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(pending.pendingCloudDevices == [device])
    #expect(pending.folder.devices[device] == nil && pending.kinds[.settings]?[device] == nil)

    let store = try NoteStore(db: Database(path: path), wait: { _ in }, host: "writer")
    store.images = images
    #expect(store.deviceID == device)
    #expect(try store.meta(NoteSyncer.epochKey) == String(epoch + 1))
    let restarted = NoteSyncer(store: store, defaults: writer.defaults, mirrors: writer.syncer.mirrors)
    defer { restarted.stop() }
    restarted.sources = [SettingsSync(defaults: writer.defaults, domainName: writer.suite)]
    restarted.iCloudLocation = writer.syncer.iCloudLocation
    restarted.computerName = { "writer" }
    await restarted.round()
    #expect(restarted.status == .idle)
    let ready = await NoteSyncDisk.read(
      folder: cloud, cache: pending.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(ready.pendingCloudDevices.isEmpty)
    let completed = try #require(ready.folder.devices[device])
    #expect(completed.epoch == epoch + 1 && completed.publication != first.publication)
    #expect(completed.notes[note.id]?.body == body && completed.notes[deleted.id] == nil)
    #expect(completed.erased == .read([deleted.id: tombstone]))
    let expectedSettings = ready.kinds[.settings]?[device]
    #expect(expectedSettings != before.kinds[.settings]?[device])
    if case .read(let settings) = expectedSettings {
      #expect(Double(settings.records["pref:notesFontSize"]?.value ?? "") == 20)
    } else {
      Issue.record("恢复后的设置文件应该可读")
    }
    let sharedImage = cloud.appending(path: NoteSyncFolder.imagesName).appending(path: name)
    #expect(ready.folder.images.contains(name) && (try? Data(contentsOf: sharedImage)) == imageBytes)
    await restarted.round()
    let unchanged = await NoteSyncDisk.read(
      folder: cloud, cache: ready.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(unchanged.folder.devices[device]?.publication == completed.publication)
  }

  /// 已列入旧清单的附件暂时不可见时不能发布省略它的新轮次。
  @Test func protectedPublicationRetainsPreviouslyPublishedAttachments() async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try Mac(host: "writer", root: root, session: FakeDAV.session())
    let device = writer.store.deviceID
    let image = NoteImages.Image(id: UUID(), ext: "png")
    let neverAvailable = NoteImages.Image(id: UUID(), ext: "png")
    let name = "\(image.id.uuidString).png"
    let local = root.appending(path: "local-images")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let bytes = Data("existing attachment".utf8)
    try bytes.write(to: local.appending(path: name))
    let note = writer.store.create(
      body: "\(NoteImages.token(image)) \(NoteImages.token(neverAvailable))", now: .now)
    let erased = writer.store.create(body: "erased", now: .now)
    let marker = NoteSync.Tombstone(clock: erased.clock, state: Date(timeIntervalSince1970: 1_000))
    var plan = NoteSyncFolder.Publish()
    plan.writes = [note]
    plan.erased = [erased.id: marker]
    plan.uploads = [image]
    let written = await NoteSyncDisk.write(
      plan, folder: root, device: device, name: "writer", epoch: 1, images: local,
      publication: UUID())
    try #require(written.problem == nil)
    let first = await NoteSyncDisk.read(folder: root, cache: .init(), waitsForDeviceInfo: true)
    #expect(first.folder.devices[device]?.notes[note.id]?.body == note.body)
    let file = root.appending(path: NoteSyncFolder.imagesName).appending(path: name)
    try FileManager.default.removeItem(at: file)
    let settings = SyncRecords.File(
      records: ["pref:notesFontSize": .init(value: "20", clock: [device: 1], modified: 1)])
    let kind = [SyncRecords.Kind.settings: SyncRecords.data(of: settings, kind: .settings)]
    let next = UUID()
    let blocked = await NoteSyncDisk.write(
      .init(), folder: root, device: device, name: "writer", epoch: 2, images: nil, kinds: kind,
      publication: next)
    #expect(blocked.problem != nil)
    let pending = await NoteSyncDisk.read(
      folder: root, cache: first.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(pending.pendingCloudDevices == [device])
    #expect(pending.kinds[.settings]?[device] == nil)
    try bytes.write(to: file)
    let retried = await NoteSyncDisk.write(
      .init(), folder: root, device: device, name: "writer", epoch: 2, images: nil, kinds: kind,
      publication: next)
    #expect(retried.problem == nil)
    let ready = await NoteSyncDisk.read(
      folder: root, cache: pending.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(ready.pendingCloudDevices.isEmpty)
    #expect(ready.folder.devices[device]?.publication == next)
    #expect(ready.folder.devices[device]?.notes[note.id]?.body == note.body)
    #expect(ready.kinds[.settings]?[device] == .read(settings))
    #expect(ready.folder.devices[device]?.erased == .read([erased.id: marker]))
    #expect(try Data(contentsOf: file) == bytes)
    let manifest = root.appending(path: NoteSyncFolder.devicesName).appending(path: device)
      .appending(path: ".kitty-cutover-files")
    let decoded = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
    #expect(Set((decoded["images"] as? [String: String] ?? [:]).keys) == [name])
  }

  /// 从未连接过其他库时仍使用旧设备格式，可与旧端逐文件同步。
  @Test func directlyEnablingICloudKeepsTheLegacyPublicationProtocol() async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try Mac(host: "writer", root: root, session: FakeDAV.session())
    defer { writer.syncer.stop() }
    let cloud = root.appending(path: "direct-cloud")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: false)
    let note = writer.store.create(body: "direct iCloud", now: .now)
    writer.syncer.iCloudLocation = { .init(folder: cloud, account: "fixture") }
    writer.syncer.enableICloud()
    for _ in 0..<200 where !writer.syncer.iCloudEnabled || writer.syncer.lastSync == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    writer.syncer.stop()
    #expect(writer.syncer.iCloudEnabled && writer.syncer.lastSync != nil)
    let device = writer.store.deviceID
    let info = cloud.appending(path: NoteSyncFolder.devicesName).appending(path: device)
      .appending(path: NoteSyncFolder.deviceInfoName)
    let described = try JSONDecoder().decode(NoteSyncFolder.DeviceInfo.self, from: Data(contentsOf: info))
    #expect(described.format == NoteSyncFolder.format && described.publication == nil)
    let peer = await NoteSyncDisk.read(folder: cloud, cache: .init(), waitsForDeviceInfo: true)
    #expect(peer.pendingCloudDevices.isEmpty)
    #expect(peer.folder.devices[device]?.notes[note.id]?.body == note.body)
  }

  /// 切换后的设置轮次继续保护内容先到或记录先到的读者，旧写入端可按格式退回原协议。
  @Test func settingsOnlyRoundKeepsCloudPublicationReadableInOrder() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let writer = try Mac(host: "writer", root: root, session: FakeDAV.session())
    defer { writer.syncer.stop() }
    let settings = SettingsSync(defaults: writer.defaults, domainName: writer.suite)
    writer.syncer.sources.append(settings)
    writer.defaults.set(18.0, forKey: Prefs.notesFontSize)
    #expect(await writer.syncer.enable(server: account(host)) == nil)
    await writer.syncer.round()
    let cloud = root.appending(path: "cloud-settings-followup")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    writer.syncer.iCloudLocation = { .init(folder: cloud, account: "fixture") }
    writer.syncer.enableICloud()
    for _ in 0..<200 where writer.syncer.server != nil || writer.syncer.status != .idle {
      try await Task.sleep(for: .milliseconds(10))
    }
    writer.syncer.stop()
    #expect(writer.syncer.iCloudEnabled && writer.syncer.server == nil)
    let device = writer.store.deviceID
    let published = cloud.appending(path: NoteSyncFolder.devicesName).appending(path: device)
    let controls = [NoteSyncFolder.deviceInfoName, ".kitty-cutover", ".kitty-cutover-files"]
      .map { published.appending(path: $0) }
    let category = published.appending(path: SyncRecords.Kind.settings.fileName)
    let previousControls = try controls.map { try Data(contentsOf: $0) }
    let previousCategory = try Data(contentsOf: category)
    let initial = await NoteSyncDisk.read(
      folder: cloud, cache: .init(), kinds: [.settings], waitsForDeviceInfo: true)
    #expect(initial.folder.devices[device]?.publication != nil)
    let oldEpoch = try #require(initial.folder.devices[device]?.epoch)
    let ownSettings = try #require(initial.kinds[.settings]?[device])
    writer.defaults.set(22.0, forKey: Prefs.notesFontSize)
    await writer.syncer.round()
    let updated = await NoteSyncDisk.read(
      folder: cloud, cache: initial.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(updated.pendingCloudDevices.isEmpty)
    #expect(updated.folder.devices[device]?.publication != nil)
    #expect(updated.folder.devices[device]?.publication != initial.folder.devices[device]?.publication)
    #expect(updated.folder.devices[device]?.epoch == oldEpoch + 1)
    #expect(updated.kinds[.settings]?[device] != ownSettings)
    let newControls = try controls.map { try Data(contentsOf: $0) }
    let newCategory = try Data(contentsOf: category)
    try previousCategory.write(to: category, options: .atomic)
    let metadataFirst = await NoteSyncDisk.read(
      folder: cloud, cache: .init(), kinds: [.settings], waitsForDeviceInfo: true)
    #expect(metadataFirst.pendingCloudDevices.contains(device))
    #expect(metadataFirst.kinds[.settings]?[device] == nil)

    try newCategory.write(to: category, options: .atomic)
    for (url, bytes) in zip(controls, previousControls) { try bytes.write(to: url, options: .atomic) }
    let contentFirst = await NoteSyncDisk.read(
      folder: cloud, cache: .init(), kinds: [.settings], waitsForDeviceInfo: true)
    #expect(contentFirst.pendingCloudDevices.contains(device))
    #expect(contentFirst.kinds[.settings]?[device] == nil)
    for (url, bytes) in zip(controls, newControls) { try bytes.write(to: url, options: .atomic) }
    let complete = await NoteSyncDisk.read(
      folder: cloud, cache: contentFirst.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(complete.kinds[.settings]?[device] == updated.kinds[.settings]?[device])

    // 旧端看到格式不相同即会重写 device.json。只改类别时它不会增加轮次。
    let legacy = NoteSyncFolder.DeviceInfo(name: "writer", epoch: oldEpoch + 1)
    let modern = try JSONDecoder().decode(NoteSyncFolder.DeviceInfo.self, from: newControls[0])
    #expect(modern.format != legacy.format)
    try previousCategory.write(to: category, options: .atomic)
    try JSONEncoder().encode(legacy).write(to: controls[0], options: .atomic)
    let legacyWrite = await NoteSyncDisk.read(
      folder: cloud, cache: complete.cache, kinds: [.settings], waitsForDeviceInfo: true)
    #expect(legacyWrite.pendingCloudDevices.isEmpty)
    #expect(legacyWrite.kinds[.settings]?[device] == ownSettings)
  }

  /// WebDAV 先同步加密配置，再同步密文；两台模拟电脑复用同一份内存 iCloud 钥匙串。
  @Test func credentialsTravelEncryptedThroughServer() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    var cloud: [String: Data] = [:]
    var keysA = ["zhipu.apiKey": "webdav-private-key"]
    var keysB: [String: String] = [:]
    let servicesA = TranslateServiceStore(services: [.zhipu])
    let servicesB = TranslateServiceStore(services: [.zhipu])
    let secretA = SecretSync(
      services: servicesA, defaults: a.defaults,
      read: { keysA[$0] }, write: { keysA[$1] = $0 },
      readCloudKey: { cloud[$0] }, addCloudKey: { if cloud[$1] == nil { cloud[$1] = $0 } })
    let secretB = SecretSync(
      services: servicesB, defaults: b.defaults,
      read: { keysB[$0] }, write: { keysB[$1] = $0 },
      readCloudKey: { cloud[$0] }, addCloudKey: { if cloud[$1] == nil { cloud[$1] = $0 } })
    a.syncer.secretSync = secretA
    b.syncer.secretSync = secretB
    a.syncer.sources = [TranslateServiceSync(store: servicesA, defaults: a.defaults), secretA]
    b.syncer.sources = [TranslateServiceSync(store: servicesB, defaults: b.defaults), secretB]
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await settle([a])
    #expect(await b.syncer.enable(server: account(host)) == nil)
    await settle([b, a])
    #expect(keysB["zhipu.apiKey"] == "webdav-private-key")
    #expect(secretA.access?.configuration == secretB.access?.configuration)
    #expect(cloud.count == 1)
    let configuration = try Data(
      contentsOf: shared.appending(path: SecretSyncCipher.configurationName))
    #expect(configuration.range(of: Data("webdav-private-key".utf8)) == nil)
    let encrypted = try Data(
      contentsOf: shared.appending(path: "devices/\(a.store.deviceID)/secrets.json"))
    #expect(encrypted.range(of: Data("webdav-private-key".utf8)) == nil)
    keysA["zhipu.apiKey"] = "webdav-updated-key"
    await settle([a, b])
    #expect(keysB["zhipu.apiKey"] == "webdav-updated-key")
  }

  /// 两台镜像同时创建不同配置时，条件写入选出唯一版本，失败的一台采用服务器配置。
  @Test func concurrentSecretConfigurationsUseServerWinner() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    let first = root.appending(path: "candidate-a")
    let second = root.appending(path: "candidate-b")
    for mirror in [first, second] {
      try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
      try SyncRecords.encoder.encode(SecretSyncCipher.Configuration(keyID: UUID())).write(
        to: mirror.appending(path: SecretSyncCipher.configurationName))
    }
    let connection = account(host)
    let session = FakeDAV.session()
    async let a = NoteSyncServer.publishSecretConfiguration(
      connection, session: session, mirror: first)
    async let b = NoteSyncServer.publishSecretConfiguration(
      connection, session: session, mirror: second)
    let replaced = try await [a, b]
    #expect(replaced.filter { $0 }.count == 1)
    let expected = try Data(contentsOf: shared.appending(path: SecretSyncCipher.configurationName))
    for mirror in [first, second] {
      #expect(
        try Data(contentsOf: mirror.appending(path: SecretSyncCipher.configurationName)) == expected
      )
    }
  }

  /// 服务器拒绝加密配置时走统一权限暂停，换密码后继续使用同一个镜像。
  @Test func rejectedSecretConfigurationStopsPublication() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    FakeDAV.set(host) { $0.rejectSecretConfiguration = true }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    var cloud: [String: Data] = [:]
    let services = TranslateServiceStore(services: [.zhipu])
    let secrets = SecretSync(
      services: services, defaults: a.defaults,
      read: { _ in "must-stay-local" }, write: { _, _ in },
      readCloudKey: { cloud[$0] }, addCloudKey: { cloud[$1] = $0 })
    a.syncer.secretSync = secrets
    a.syncer.sources = [TranslateServiceSync(store: services, defaults: a.defaults), secrets]
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await settle([a])
    let mirror = try #require(a.syncer.folder)
    let device = shared.appending(path: "devices/\(a.store.deviceID)")
    #expect(a.syncer.status == .stopped(.forbidden) && a.syncer.needsPassword)
    #expect(secrets.status == .failed(WebDAV.Failure.forbidden.message))
    #expect(!FileManager.default.fileExists(atPath: device.appending(path: "secrets.json").path))
    #expect(!FakeDAV.log(host).contains { $0.hasPrefix("PUT ") && $0.hasSuffix("/secrets.json") })
    FakeDAV.clearLog(host)
    await a.syncer.round()
    #expect(FakeDAV.log(host).isEmpty && a.syncer.status == .stopped(.forbidden))

    FakeDAV.set(host) {
      $0.password = "新密码"
      $0.rejectSecretConfiguration = false
    }
    try a.syncer.updatePassword("新密码")
    await settle([a])
    #expect(a.password == "新密码" && a.syncer.folder == mirror)
    #expect(a.syncer.status == .idle && !a.syncer.needsPassword)
    #expect(FileManager.default.fileExists(atPath: device.appending(path: "services.json").path))
    #expect(FileManager.default.fileExists(atPath: device.appending(path: "secrets.json").path))
  }

  /// 从 iCloud 切到 WebDAV 或自选目录时清除旧连接意愿，切回 iCloud 时清除服务器状态。
  @Test func syncTransportsRemainMutuallyExclusive() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    let cloud = root.appending(path: "模拟云盘")
    let folder = root.appending(path: "自选目录")
    for path in [cloud, folder] {
      try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    }
    a.syncer.iCloudLocation = { throw NoteSyncDisk.ICloudFailure.signedOut }
    a.syncer.enableICloud()
    a.syncer.stop()
    #expect(await a.syncer.enable(server: account(host)) == nil)
    #expect(!a.syncer.iCloudEnabled && a.syncer.server == account(host).folder)
    #expect(a.defaults.object(forKey: Prefs.syncICloudEnabled) == nil)
    let oldFolder = a.syncer.folder
    let oldPassword = a.password
    a.syncer.iCloudLocation = { throw NoteSyncDisk.ICloudFailure.signedOut }
    FakeDAV.clearLog(host)
    a.syncer.enableICloud()
    #expect(a.syncer.isSwitchingToICloud && a.password == oldPassword)
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(a.syncer.iCloudSwitchProblem != nil && !a.syncer.iCloudEnabled)
    #expect(a.syncer.server == account(host).folder && a.syncer.folder == oldFolder)
    #expect(a.password == oldPassword && FakeDAV.log(host).isEmpty)
    await a.syncer.round()
    #expect(a.syncer.status == .idle && !FakeDAV.log(host).isEmpty)
    a.syncer.iCloudLocation = { .init(folder: cloud, account: "account-a") }
    #expect(await NoteSyncDisk.createMarker(in: cloud, library: UUID().uuidString) == nil)
    let devices = cloud.appending(path: NoteSyncFolder.devicesName)
    try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
    let blocked = devices.appending(path: a.store.deviceID)
    try Data([0]).write(to: blocked)
    a.syncer.enableICloud()
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(a.syncer.iCloudSwitchProblem != nil && !a.syncer.iCloudEnabled)
    #expect(a.password == oldPassword && a.syncer.folder == oldFolder)
    try FileManager.default.removeItem(at: blocked)

    try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
    let info = blocked.appending(path: NoteSyncFolder.deviceInfoName)
    try Data("invalid JSON".utf8).write(to: info)
    a.syncer.enableICloud()
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(
      a.syncer.iCloudSwitchProblem == NoteSyncDisk.ICloudFailure.deviceInfoUnreadable.errorDescription)
    #expect(a.syncer.server == account(host).folder && a.syncer.folder == oldFolder)
    #expect(a.password == oldPassword && !a.syncer.iCloudEnabled)
    try FileManager.default.removeItem(at: info)

    let other = devices.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
    try JSONEncoder().encode(NoteSyncFolder.DeviceInfo(name: "另一台")).write(
      to: other.appending(path: NoteSyncFolder.deviceInfoName))
    let erased = other.appending(path: NoteSyncFolder.erasedName)
    try Data("invalid JSON".utf8).write(to: erased)
    a.syncer.enableICloud()
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(a.syncer.iCloudSwitchProblem == NoteSyncDisk.ICloudFailure.unreadableTombstones.errorDescription)
    #expect(a.password == oldPassword && a.syncer.folder == oldFolder && !a.syncer.iCloudEnabled)
    try FileManager.default.removeItem(at: erased)

    let services = TranslateServiceStore(services: [.zhipu])
    a.syncer.sources.append(TranslateServiceSync(store: services, defaults: a.defaults))
    a.syncer.sources.append(SettingsSync(defaults: a.defaults, domainName: a.suite))
    for kind in [SyncRecords.Kind.settings, .services] {
      let broken = other.appending(path: kind.fileName)
      try Data("invalid JSON".utf8).write(to: broken)
      a.syncer.enableICloud()
      for _ in 0..<100 where a.syncer.isSwitchingToICloud {
        try await Task.sleep(for: .milliseconds(10))
      }
      #expect(a.syncer.iCloudSwitchProblem == NoteSyncDisk.ICloudFailure.unreadableRecords(kind).errorDescription)
      #expect(a.password == oldPassword && a.syncer.folder == oldFolder && !a.syncer.iCloudEnabled)
      try FileManager.default.removeItem(at: broken)
    }

    a.syncer.secretSync = SecretSync(
      services: services, defaults: a.defaults, read: { _ in nil }, write: { _, _ in },
      readCloudKey: { _ in nil }, addCloudKey: { _, _ in Issue.record("切换预检不能写钥匙串") })
    let configuration = cloud.appending(path: SecretSyncCipher.configurationName)
    let encrypted = other.appending(path: SyncRecords.Kind.secrets.fileName)
    try Data("bad configuration".utf8).write(to: configuration)
    a.syncer.enableICloud()
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(a.syncer.iCloudSwitchProblem == SecretSyncCipher.Failure.invalid.errorDescription)
    #expect(a.password == oldPassword && a.syncer.folder == oldFolder)
    try FileManager.default.removeItem(at: configuration)
    try Data("a sealed record".utf8).write(to: encrypted)
    a.syncer.enableICloud()
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(a.syncer.iCloudSwitchProblem == SecretSyncCipher.Failure.missing.errorDescription)
    #expect(a.password == oldPassword && !a.syncer.iCloudEnabled)
    // 编号有效、钥匙串尚未同步可进入确认，正常等待解锁不拦切换。
    try JSONEncoder().encode(SecretSyncCipher.Configuration(keyID: UUID())).write(to: configuration)

    a.syncer.enableICloud()
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try #require(a.syncer.pendingICloudJoin).devices == 1)
    #expect(a.password == oldPassword && a.syncer.folder == oldFolder && !a.syncer.iCloudEnabled)
    a.syncer.dismissICloudJoin()
    #expect(a.syncer.pendingICloudJoin == nil && a.password == oldPassword)

    a.syncer.enableICloud()
    for _ in 0..<100 where a.syncer.isSwitchingToICloud {
      try await Task.sleep(for: .milliseconds(10))
    }
    a.syncer.confirmICloudJoin(try #require(a.syncer.pendingICloudJoin))
    // 确认结束时仍在试写，等首轮实际提交后才检查旧密码是否已清除。
    for _ in 0..<200 where a.password != nil && a.syncer.iCloudSwitchProblem == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    a.syncer.stop()
    #expect(a.syncer.iCloudEnabled && a.syncer.server == nil && a.password == nil)
    #expect(await a.syncer.enable(folder: folder) == nil)
    #expect(!a.syncer.iCloudEnabled && a.syncer.server == nil && a.syncer.folder == folder)
  }

  // MARK: 连上、来回传

  /// 预检后才出现的另一台 Mac 触发确认，取消仍使用未清理的 WebDAV 连接。
  @Test func cancellingLateICloudJoinRestoresWebDAV() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    defer { a.syncer.stop() }
    #expect(await a.syncer.enable(server: account(host)) == nil)
    let oldFolder = try #require(a.syncer.folder)
    let oldPassword = a.password
    let cloud = root.appending(path: "cloud")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    var calls = 0
    let other = cloud.appending(path: NoteSyncFolder.devicesName).appending(path: UUID().uuidString)
    a.syncer.iCloudLocation = {
      calls += 1
      if calls == 3 {
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try JSONEncoder().encode(NoteSyncFolder.DeviceInfo(name: "晚到的设备")).write(
          to: other.appending(path: NoteSyncFolder.deviceInfoName))
      }
      return .init(folder: cloud, account: "account-a")
    }
    a.syncer.enableICloud()
    for _ in 0..<200 where a.syncer.pendingICloudJoin == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try #require(a.syncer.pendingICloudJoin).devices == 1)
    #expect(a.password == oldPassword)
    #expect(a.defaults.string(forKey: Prefs.notesSyncFolder) == oldFolder.path)
    a.syncer.dismissICloudJoin()
    #expect(!a.syncer.iCloudEnabled && a.syncer.server == account(host).folder)
    #expect(a.syncer.folder == oldFolder && a.password == oldPassword)
    #expect(FileManager.default.fileExists(atPath: oldFolder.path))
  }

  /// 首次发布失败时，旧 WebDAV 和对应的本地设置账本仍可用。
  @Test(arguments: [false, true])
  func failedFirstICloudWriteRestoresWebDAV(passwordRejected: Bool) async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    defer { a.syncer.stop() }
    let settings = SettingsSync(defaults: a.defaults, domainName: a.suite)
    a.syncer.sources.append(settings)
    a.defaults.set(18.0, forKey: Prefs.notesFontSize)
    let trialNote = a.store.create(body: "切换提交前不可见的便签", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    let oldFolder = try #require(a.syncer.folder)
    let oldLibrary = try #require(a.syncer.library)
    let oldLedger = try #require(try settings.syncLedger(library: oldLibrary))
    let oldPassword = a.password
    if passwordRejected {
      FakeDAV.set(host) { $0.password = "新密码" }
      await a.syncer.round()
      #expect(a.syncer.status == .stopped(.unauthorized))
    }
    let cloud = root.appending(path: "cloud-write-failure")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    let own = cloud.appending(path: NoteSyncFolder.devicesName).appending(path: a.store.deviceID)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: own.path) }
    var calls = 0
    a.syncer.iCloudLocation = {
      calls += 1
      if calls == 3 {
        // 预检通过并试读之后，真正写设备文件时才失败。
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: own.path)
      }
      return .init(folder: cloud, account: "account-a")
    }
    a.syncer.enableICloud()
    for _ in 0..<200 where a.syncer.iCloudSwitchProblem == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(a.syncer.iCloudSwitchProblem != nil)
    #expect(a.syncer.server == account(host).folder && !a.syncer.iCloudEnabled)
    #expect(a.password == oldPassword && a.syncer.folder == oldFolder)
    #expect(try settings.syncLedger(library: oldLibrary) == oldLedger)
    #expect(a.defaults.double(forKey: Prefs.notesFontSize) == 18.0)
    let peer = await NoteSyncDisk.read(folder: cloud, cache: .init(), kinds: [.settings])
    #expect(peer.folder.devices.values.allSatisfy { $0.notes[trialNote.id] == nil })
    FakeDAV.clearLog(host)
    if passwordRejected {
      #expect(a.syncer.status == .stopped(.unauthorized))
      #expect(a.syncer.needsPassword && a.syncer.needsAttention)
      await a.syncer.round()
      #expect(FakeDAV.log(host).isEmpty)
      try a.syncer.updatePassword("新密码")
    }
    await a.syncer.round(manual: true)
    #expect(!FakeDAV.log(host).isEmpty && a.syncer.status == .idle)
  }

  /// 目标库含本机同编号的更新账本时，试写失败必须保留旧连接的设备编号。
  @Test(arguments: [false, true], [0, 100])
  func iCloudReidentifiesDeviceOnlyAfterFirstWrite(fails: Bool, previousEpoch: Int) async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    defer { a.syncer.stop() }
    a.store.create(body: "旧库内容", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    let originalDevice = a.store.deviceID
    let originalNotes = a.store.notes
    let originalFolder = try #require(a.syncer.folder)
    let cloud = root.appending(path: "cloud-reidentification")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    let devices = cloud.appending(path: NoteSyncFolder.devicesName)
    let own = devices.appending(path: originalDevice)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: devices.path) }
    var calls = 0
    a.syncer.iCloudLocation = {
      calls += 1
      if calls == 3 {
        let info = NoteSyncFolder.DeviceInfo(name: "a", epoch: previousEpoch)
        try JSONEncoder().encode(info).write(to: own.appending(path: NoteSyncFolder.deviceInfoName))
        if fails {
          try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: devices.path)
        }
      }
      return .init(folder: cloud, account: "account-a")
    }
    a.syncer.enableICloud()
    for _ in 0..<200 {
      if fails ? a.syncer.iCloudSwitchProblem != nil : a.syncer.iCloudEnabled && a.syncer.status == .idle { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    if fails {
      #expect(a.syncer.iCloudSwitchProblem != nil)
      #expect(a.syncer.server == account(host).folder && a.syncer.folder == originalFolder)
      #expect(a.store.deviceID == originalDevice && a.store.notes == originalNotes)
      #expect(try a.store.meta("device") == originalDevice)
    } else {
      #expect(a.syncer.iCloudEnabled && a.syncer.status == .idle && a.syncer.server == nil)
      #expect(a.store.deviceID != originalDevice)
      #expect(try a.store.meta("device") == a.store.deviceID)
      let stored = devices.appending(path: a.store.deviceID).appending(path: NoteSyncFolder.deviceInfoName)
      #expect(FileManager.default.fileExists(atPath: stored.path))
      #expect(a.store.notes.map(\.body).contains("旧库内容"))
    }
  }

  /// 模拟目标发布成功后，本机某个类别首次保存失败。
  private final class FailingCloudKind: SyncSource {
    let syncKind: SyncRecords.Kind = .settings
    let syncJoin: SyncRecords.Join = .adopt
    let syncBusy = false
    var fail = true
    var applied = 0
    var changesDuringValidation = false
    private var reads = 0
    var ledger: SyncRecords.Ledger?
    func syncValues() -> [String: String] {
      reads += 1
      return ["fixture": changesDuringValidation && reads > 1 ? "2" : "1"]
    }
    func syncLedger(library: String) -> SyncRecords.Ledger? { ledger }
    func applySync(_ changes: [String: String?], ledger: SyncRecords.Ledger, library: String) -> SyncApplied {
      applied += 1
      guard !fail else { return .failure("test-local-apply") }
      self.ledger = ledger
      return .saved
    }
  }

  @Test func iCloudLocalApplyFailureRetriesInCommittedLibrary() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    defer { a.syncer.stop() }
    a.store.create(body: "旧库内容", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    let previous = try #require(a.syncer.folder)
    let cloud = root.appending(path: "cloud-local-apply")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    let source = FailingCloudKind()
    a.syncer.sources.append(source)
    a.syncer.iCloudLocation = { .init(folder: cloud, account: "account-a") }
    FakeDAV.clearLog(host)
    a.syncer.enableICloud()
    for _ in 0..<200 where source.applied == 0 {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(source.applied == 1)
    #expect(a.syncer.status == .stopped(.failed("test-local-apply")))
    #expect(a.syncer.iCloudEnabled && a.syncer.server == nil && a.syncer.folder == cloud)
    #expect(a.defaults.string(forKey: Prefs.notesSyncFolder) != previous.path)
    #expect(FakeDAV.log(host).isEmpty)
    a.syncer.stop()
    let reopened = NoteSyncer(store: a.store, defaults: a.defaults, mirrors: a.syncer.mirrors)
    reopened.session = FakeDAV.session()
    reopened.loadPassword = { a.password }
    reopened.savePassword = { a.password = $0 }
    reopened.iCloudLocation = { .init(folder: cloud, account: "account-a") }
    reopened.sources = [source]
    source.fail = false
    await reopened.round()
    #expect(reopened.iCloudEnabled && reopened.server == nil && reopened.status == .idle)
    #expect(source.ledger != nil && FakeDAV.log(host).isEmpty)
  }

  /// 身份切换前本机数据又变了，旧连接保留，目标库读者看不到暂存的便签或设置。
  @Test func iCloudValidationFailureLeavesStagedDataInvisible() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    defer { a.syncer.stop() }
    #expect(await a.syncer.enable(server: account(host)) == nil)
    let legacy = try #require(a.syncer.folder)
    let note = a.store.create(body: "只在原连接可见", now: .now)
    let cloud = root.appending(path: "cloud-validation-failure")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    let source = FailingCloudKind()
    source.changesDuringValidation = true
    a.syncer.sources.append(source)
    a.syncer.iCloudLocation = { .init(folder: cloud, account: "account-a") }
    a.syncer.enableICloud()
    for _ in 0..<200 where a.syncer.iCloudSwitchProblem == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(a.syncer.iCloudSwitchProblem != nil && !a.syncer.iCloudEnabled)
    #expect(a.syncer.folder == legacy && a.syncer.server == account(host).folder)
    #expect(try #require(a.store.note(note.id)).body == note.body)
    let target = await NoteSyncDisk.read(folder: cloud, cache: .init(), kinds: [.settings])
    #expect(target.folder.devices[a.store.deviceID]?.notes[note.id] == nil)
    #expect(target.kinds[.settings]?.isEmpty ?? true)
    let paths = try FileManager.default.contentsOfDirectory(
      atPath: cloud.appending(path: "devices").path)
    #expect(paths.allSatisfy { !$0.hasPrefix(".kitty-cutover-") })
  }

  /// 暂存途中写入失败或完整暂存后中断，旧连接继续，目标读者仍看到原目录。
  @Test(arguments: [false, true])
  func uncommittedCloudStageIsInvisibleAndRestartsOnWebDAV(writeFails: Bool) async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    defer { a.syncer.stop() }
    #expect(await a.syncer.enable(server: account(host)) == nil)
    let previous = try #require(a.syncer.folder)
    let library = UUID().uuidString
    let cloud = root.appending(path: "cloud-before-commit")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    #expect(await NoteSyncDisk.createMarker(in: cloud, library: library) == nil)
    let device = a.store.deviceID
    let old = a.store.create(body: "可见旧数据", now: .now)
    let new = a.store.create(body: "隐藏试写", now: .now)
    let clock = NoteSync.Tombstone(clock: old.clock, state: .now)
    let previousPlan = NoteSyncFolder.publish(
      local: [old], erased: [:], own: nil, localImages: [], folderImages: [])
    #expect(
      await NoteSyncDisk.write(
        previousPlan, folder: cloud, device: device, name: "a", epoch: 1, images: nil
      ).problem == nil)
    let stage = UUID()
    a.defaults.set(["folder": cloud.path, "id": stage.uuidString], forKey: "syncICloudStaging")
    var plan = NoteSyncFolder.Publish()
    plan.writes = [new]
    plan.erased = [old.id: clock]
    let settings = SyncRecords.File(
      records: ["fixture": .init(value: "staged", clock: [device: 1], modified: 1)])
    if writeFails { plan.uploads = [.init(id: UUID(), ext: "png")] }
    let images = root.appending(path: "empty-image-store")
    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
    let written = try await NoteSyncDisk.stageICloudDevice(
      plan, folder: cloud, id: stage, device: device, name: "a", epoch: 2, images: images,
      kinds: [.settings: SyncRecords.data(of: settings, kind: .settings)], secretAccess: nil)
    #expect(written.wrote == [new.id] && (written.problem != nil) == writeFails)

    for requiresInfo in [false, true] {
      let peer = await NoteSyncDisk.read(
        folder: cloud, cache: .init(), kinds: [.settings], waitsForDeviceInfo: requiresInfo)
      #expect(peer.folder.devices[device]?.notes[old.id]?.body == old.body)
      #expect(peer.folder.devices[device]?.notes[new.id] == nil)
      #expect(peer.folder.devices[device]?.erased == .read([:]))
      #expect(peer.kinds[.settings]?[device] == nil)
      #expect(peer.folder.devices[device]?.epoch == 1)
    }
    let reopened = NoteSyncer(store: a.store, defaults: a.defaults, mirrors: a.syncer.mirrors)
    reopened.session = FakeDAV.session()
    reopened.loadPassword = { a.password }
    reopened.savePassword = { a.password = $0 }
    FakeDAV.clearLog(host)
    await reopened.round()
    #expect(reopened.status == .idle && reopened.folder == previous)
    #expect(!reopened.iCloudEnabled && reopened.server == account(host).folder)
    #expect(!FakeDAV.log(host).isEmpty && a.password == FakeDAV.password)
    let files = try FileManager.default.contentsOfDirectory(
      atPath: cloud.appending(path: "devices").path)
    #expect(files == [device] && a.defaults.object(forKey: "syncICloudStaging") == nil)
  }

  /// 发布前和发布后中断，重启都接续同一目录，设备读者看不到提交前的试写。
  @Test(arguments: [false, true])
  func restartingCloudCutoverPublishesTheSameStagedDevice(alreadyPublished: Bool) async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    defer { a.syncer.stop() }
    #expect(await a.syncer.enable(server: account(host)) == nil)
    let local = a.store.create(body: "新一轮", now: .now)
    let cloud = root.appending(path: "cloud-cutover-interruption")
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    let library = UUID().uuidString
    #expect(await NoteSyncDisk.createMarker(in: cloud, library: library) == nil)
    let device = a.store.deviceID
    let old = try Mac(host: "old", root: root, session: FakeDAV.session()).store.create(
      body: "原有便签", now: .now)
    let oldPlan = NoteSyncFolder.publish(
      local: [old], erased: [:], own: nil, localImages: [], folderImages: [])
    let previous = await NoteSyncDisk.write(
      oldPlan, folder: cloud, device: device, name: "a", epoch: 1, images: nil)
    #expect(previous.problem == nil)
    let stage = UUID()
    var plan = NoteSyncFolder.Publish()
    plan.writes = [local]
    let attachment = NoteImages.Image(id: UUID(), ext: "png")
    let name = "\(attachment.id.uuidString).\(attachment.ext)"
    let images = root.appending(path: "local-cutover-images")
    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
    let attachmentData = Data("attachment bytes".utf8)
    try attachmentData.write(to: images.appending(path: name))
    plan.uploads = [attachment]
    let targetAttachment = cloud.appending(path: NoteSyncFolder.imagesName).appending(path: name)
    let written = try await NoteSyncDisk.stageICloudDevice(
      plan, folder: cloud, id: stage, device: device, name: "a", epoch: 2,
      images: images, kinds: [:], secretAccess: nil)
    #expect(written.problem == nil)
    let before = await NoteSyncDisk.read(folder: cloud, cache: .init())
    #expect(before.folder.devices[device]?.notes[old.id]?.body == old.body)
    #expect(before.folder.devices[device]?.notes[local.id] == nil)
    #expect(before.folder.devices[device]?.epoch == 1)
    #expect(!FileManager.default.fileExists(atPath: targetAttachment.path))
    let key = "syncICloudCommittedCutover"
    a.defaults.set(
      [
        "account": "account-a", "folder": cloud.path, "library": library,
        "stage": stage.uuidString, "device": device, "publishedEpoch": "2",
        "removeServerCredential": "true",
      ], forKey: key)
    if alreadyPublished {
      try await NoteSyncDisk.publishICloudDevice(
        folder: cloud, library: library, device: device, id: stage)
      // 上一轮用纯 UUID 保存收据，升级重启也应识别为发布完成。
      let receipt = cloud.appending(path: NoteSyncFolder.devicesName).appending(path: device)
        .appending(path: ".kitty-cutover")
      try Data(stage.uuidString.utf8).write(to: receipt, options: .atomic)
      let info = receipt.deletingLastPathComponent().appending(path: NoteSyncFolder.deviceInfoName)
      try JSONEncoder().encode(NoteSyncFolder.DeviceInfo(name: "a", epoch: 2)).write(to: info)
    }

    let reopened = NoteSyncer(store: a.store, defaults: a.defaults, mirrors: a.syncer.mirrors)
    reopened.session = FakeDAV.session()
    reopened.loadPassword = { a.password }
    reopened.savePassword = { a.password = $0 }
    reopened.iCloudLocation = { .init(folder: cloud, account: "account-a") }
    FakeDAV.clearLog(host)
    await reopened.round()
    await reopened.round()
    #expect(reopened.status == .idle && reopened.iCloudEnabled && reopened.server == nil)
    #expect(a.password == nil && a.defaults.object(forKey: key) == nil)
    #expect(FakeDAV.log(host).isEmpty)
    let after = await NoteSyncDisk.read(folder: cloud, cache: .init())
    #expect(after.folder.devices[device]?.notes[local.id]?.body == local.body)
    #expect(after.folder.devices[device]?.notes[old.id]?.body == old.body)
    #expect((after.folder.devices[device]?.epoch ?? 0) >= 2)
    #expect(try Data(contentsOf: targetAttachment) == attachmentData)
    let files = try FileManager.default.contentsOfDirectory(
      atPath: cloud.appending(path: NoteSyncFolder.devicesName).path)
    #expect(files == [device])
  }

  /// 已提交切换但旧连接字段还未清理时，启动只恢复目标配置。
  @Test func committedCloudPreferencesReplayAfterInterruption() throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    let cloud = root.appending(path: "pending-cloud")
    let key = "syncICloudCommittedCutover"
    a.defaults.set(account(host).folder.absoluteString, forKey: Prefs.syncServer)
    a.defaults.set("old", forKey: Prefs.syncServerUser)
    a.defaults.set(
      ["account": "account-a", "folder": cloud.path, "library": "new-library"], forKey: key)
    let reopened = NoteSyncer(store: a.store, defaults: a.defaults, mirrors: a.syncer.mirrors)
    #expect(reopened.iCloudEnabled && reopened.server == nil)
    #expect(reopened.folder?.path == cloud.path && reopened.library == "new-library")
    #expect(a.defaults.object(forKey: key) == nil)
    #expect(a.defaults.object(forKey: Prefs.syncServerUser) == nil)
  }

  /// iCloud 目标已按候选编号发布，重启要沿用这个编号并补清旧凭据。
  @Test func committedCloudReplaysPublishedDeviceAndPendingCredentialCleanup() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    let note = a.store.create(body: "原便签", now: .now)
    let originalDevice = a.store.deviceID
    let candidate = UUID().uuidString
    let cloud = root.appending(path: "pending-cloud-identity")
    let library = UUID().uuidString
    try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
    #expect(await NoteSyncDisk.createMarker(in: cloud, library: library) == nil)
    let projected = NoteStore.reidentifiedForSync(note, from: originalDevice, to: candidate)
    let plan = NoteSyncFolder.publish(
      local: [projected], erased: [:], own: nil, localImages: [], folderImages: [])
    let published = await NoteSyncDisk.write(
      plan, folder: cloud, device: candidate, name: "a", epoch: 21, images: nil)
    #expect(published.problem == nil)
    let key = "syncICloudCommittedCutover"
    a.defaults.set(account(host).folder.absoluteString, forKey: Prefs.syncServer)
    a.defaults.set("old", forKey: Prefs.syncServerUser)
    a.defaults.set(
      ["account": "account-a", "folder": cloud.path, "library": library, "oldDevice": originalDevice,
        "newDevice": candidate, "noteIDs": note.id, "publishedEpoch": "21", "removeServerCredential": "true"], forKey: key)
    let reopened = NoteSyncer(store: a.store, defaults: a.defaults, mirrors: a.syncer.mirrors)
    reopened.session = FakeDAV.session()
    reopened.iCloudLocation = { .init(folder: cloud, account: "account-a") }
    reopened.computerName = { "a" }
    reopened.loadPassword = { a.password }
    var cleanups = 0
    reopened.savePassword = { value in
      #expect(value == nil)
      cleanups += 1
      if cleanups == 1 { throw Keychain.Failure(status: -25308) }
    }
    FakeDAV.clearLog(host)
    await reopened.round()
    #expect(reopened.iCloudEnabled && reopened.server == nil)
    #expect(a.store.deviceID == candidate)
    #expect(try a.store.meta("device") == candidate)
    #expect(try a.store.meta(NoteSyncer.epochKey) == "21")
    let first = try #require(a.store.note(note.id))
    #expect(first.clock[candidate] == 1 && first.clock[originalDevice] == nil)
    #expect(cleanups == 1 && a.defaults.object(forKey: key) != nil)
    await reopened.round()
    #expect(cleanups == 2 && a.defaults.object(forKey: key) == nil)
    #expect(a.store.note(note.id)?.clock[candidate] == 1)
    #expect(FakeDAV.log(host).isEmpty)
  }

  /// 服务器上没有那个文件夹：建好、写标记；另一台接着同一个库；便签、片段、改动来回传；镜像在各自的目录里，密码只进「钥匙串」
  @Test func notesTravelThroughServer() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    let note = a.store.create(body: "A 写的", now: .now)
    a.clipboard.saveSnippet("A 的片段")
    #expect(await a.syncer.enable(server: account(host)) == nil)
    #expect(a.password == FakeDAV.password)
    #expect(a.defaults.string(forKey: Prefs.syncServer) == account(host).folder.absoluteString)
    #expect(a.syncer.server == account(host).folder && a.syncer.serverUser == FakeDAV.user)
    await a.syncer.round()
    #expect(a.syncer.status == .idle && a.syncer.uploading == 0)
    #expect(
      FileManager.default.fileExists(atPath: shared.appending(path: NoteSyncFolder.markerName).path)
    )
    #expect(
      FileManager.default.fileExists(
        atPath: shared.appending(path: "devices/\(a.store.deviceID)/device.json").path))
    let mirror = try #require(a.syncer.folder)
    #expect(mirror.path.hasPrefix(root.appending(path: "镜像-a").path))

    #expect(await b.syncer.enable(server: account(host)) == nil)
    #expect(b.syncer.library == a.syncer.library)
    b.store.create(body: "B 写的", now: .now)
    await settle([b, a])
    #expect(bodies(a) == ["A 写的", "B 写的"] && bodies(b) == bodies(a))
    #expect(snippets(b) == ["A 的片段"])
    #expect(b.syncer.peers.map(\.name) == ["a"])

    a.store.setBody("A 改过", of: note.id, now: .now.addingTimeInterval(5))
    await settle([a, b])
    #expect(bodies(b) == ["A 改过", "B 写的"])
    #expect(a.syncer.status == .idle && b.syncer.status == .idle)
  }

  /// 一台连服务器、一台直接用服务器上的那个文件夹（同步盘那样）：写法一样，合得到一起
  @Test func serverAndFolderMix() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    a.store.create(body: "连服务器的", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    b.store.create(body: "用文件夹的", now: .now)
    #expect(await b.syncer.enable(folder: shared) == nil)
    #expect(b.syncer.library == a.syncer.library)
    await settle([b, a])
    #expect(bodies(a) == ["连服务器的", "用文件夹的"] && bodies(b) == bodies(a))
  }

  /// 图片：本机的传上去（先传临时名再改名，不留临时文件）、对面拿下来；对面已经有的同名图不再下载
  @Test func imagesTravelThroughServer() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    let stored = try await NoteImageStore.store(
      data: NoteImageFixture.data(type: .png, width: 40, height: 30),
      in: try #require(a.store.images).directory
    ).get()
    a.store.create(body: "图 \(NoteImages.token(stored.image))", now: .now)
    for mac in [a, b] { #expect(await mac.syncer.enable(server: account(host)) == nil) }
    await settle([a, b])
    let name = "\(stored.image.id.uuidString).png"
    let images = try FileManager.default.contentsOfDirectory(
      atPath: shared.appending(path: "images").path)
    #expect(images == [name])
    #expect(b.store.images?.fileNames() == [name])
    // 只有 b 拿过一次：a 本机有这张，镜像里是克隆的
    #expect(FakeDAV.log(host).filter { $0 == "GET /同步/images/\(name)" }.count == 1)
  }

  /// 前面有反向代理的服务器核对不上 Destination，改名（MOVE）回 400 / 502（对标排查 notes-A1）：图片改成直接传、不留临时文件，
  /// 排在后面的 device.json 照样传上去；一轮里只试一次改名
  @Test(arguments: [400, 403, 502]) func imagesArriveWithoutMove(_ status: Int) async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    FakeDAV.set(host) { $0.moveStatus = status }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    var names: [String] = []
    for width in [40, 50] {
      let stored = try await NoteImageStore.store(
        data: NoteImageFixture.data(type: .png, width: width, height: 30),
        in: try #require(a.store.images).directory
      ).get()
      a.store.create(body: "图 \(NoteImages.token(stored.image))", now: .now)
      names.append("\(stored.image.id.uuidString).png")
    }
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    #expect(a.syncer.status == .idle && a.syncer.uploading == 0)
    let images = try FileManager.default.contentsOfDirectory(
      atPath: shared.appending(path: "images").path)
    #expect(images.sorted() == names.sorted())
    #expect(FakeDAV.log(host).filter { $0.hasPrefix("MOVE ") }.count == 1)
    #expect(await b.syncer.enable(server: account(host)) == nil)
    await settle([a, b])
    #expect(b.store.images?.fileNames().sorted() == names.sorted())
  }

  /// 永久删掉的：服务器上自己子文件夹里那个文件也删掉，另一台跟着删
  @Test func erasedNotesLeaveTheServer() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    let note = a.store.create(body: "要删的", now: .now)
    for mac in [a, b] { #expect(await mac.syncer.enable(server: account(host)) == nil) }
    await settle([a, b])
    #expect(bodies(b) == ["要删的"])
    a.store.erase(note.id, now: .now.addingTimeInterval(5))
    await settle([a, b])
    #expect(
      !FileManager.default.fileExists(
        atPath: shared.appending(
          path: "devices/\(a.store.deviceID)/notes/\(NoteSyncFolder.fileName(of: note.id))"
        ).path))
    #expect(b.store.note(note.id) == nil)
  }

  // MARK: 请求数

  /// 什么都没变的一轮：只列目录，不 GET、不 PUT
  @Test func unchangedFilesAreNotFetchedAgain() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    for index in 0..<5 { a.store.create(body: "第 \(index) 条", now: .now) }
    for mac in [a, b] { #expect(await mac.syncer.enable(server: account(host)) == nil) }
    await settle([a, b], times: 3)
    FakeDAV.clearLog(host)
    await settle([a, b])
    let log = FakeDAV.log(host)
    #expect(!log.isEmpty && log.allSatisfy { $0.hasPrefix("PROPFIND") })
    #expect(a.syncer.status == .idle && b.syncer.status == .idle)
  }

  /// 一轮的请求数用完了：没传上去的下一轮接着传（device.json 最后），没拿下来的下一轮接着拿；中间状态行有数
  @Test func budgetSpreadsOverRounds() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    let count = NoteSyncServer.budget + 15
    for index in 0..<count { a.store.create(body: "第 \(index) 条", now: .now) }
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    #expect(a.syncer.uploading > 0)
    let info = shared.appending(path: "devices/\(a.store.deviceID)/device.json")
    #expect(!FileManager.default.fileExists(atPath: info.path))
    for _ in 0..<3 where a.syncer.uploading > 0 { await a.syncer.round() }
    #expect(a.syncer.uploading == 0 && FileManager.default.fileExists(atPath: info.path))

    #expect(await b.syncer.enable(server: account(host)) == nil)
    await b.syncer.round()
    #expect(b.syncer.downloading > 0 && b.store.notes.count < count)
    for _ in 0..<6 where b.syncer.downloading > 0 || b.syncer.uploading > 0 {
      await b.syncer.round()
    }
    #expect(b.store.notes.count == count && b.syncer.downloading == 0)
    #expect(b.syncer.status == .idle)
  }

  /// 服务器分页列目录（坚果云一页 750 个）：接着取完，别的电脑后面几页的便签也拿得到，镜像里的不当成没了；下一页的网址只认同一台主机
  @Test func pagedListingIsReadToTheEnd() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    FakeDAV.set(host) { $0.page = 3 }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    for index in 0..<8 { a.store.create(body: "第 \(index) 条", now: .now) }
    for mac in [a, b] { #expect(await mac.syncer.enable(server: account(host)) == nil) }
    await settle([a, b], times: 3)
    #expect(b.store.notes.count == 8 && b.syncer.status == .idle)
    #expect(
      FakeDAV.log(host).contains { $0.hasPrefix("PROPFIND") && $0.hasSuffix("/notes/?from=3") })
    // 都稳了以后只有列目录：没有因为少列而重传
    await settle([a, b], times: 2)
    FakeDAV.clearLog(host)
    await settle([a, b])
    #expect(FakeDAV.log(host).allSatisfy { $0.hasPrefix("PROPFIND") })

    let page = try #require(URL(string: "https://dav.example.com/a/"))
    #expect(WebDAV.nextLink("</b?x=1>; rel=\"prev\", </a/?from=2>; rel=\"next\"") == "/a/?from=2")
    #expect(WebDAV.nextLink("</a>; rel=prev") == nil && WebDAV.nextLink(nil) == nil)
    #expect(
      WebDAV.nextPage("http://dav.example.com:8080/a/?from=2", after: page)?.absoluteString
        == "https://dav.example.com/a/?from=2")
    #expect(WebDAV.nextPage("https://evil.example/a/?from=2", after: page) == nil)
    // 带中文的文件夹：下一页的路径多编码了一层也认得是同一个文件夹
    let named = try #require(URL(string: "https://dav.example.com/dav/%E5%90%8C%20a/"))
    for path in ["%E5%90%8C%20a", "%25E5%2590%258C%2520a/"] {
      #expect(
        WebDAV.nextPage("https://dav.example.com/dav/\(path)?m=1", after: named)?.absoluteString
          == "https://dav.example.com/dav/%E5%90%8C%20a/?m=1")
    }
  }

  /// 服务器用 200 回了一张错误页：不当成拿好了，算「还在下载」，下一轮再拿（对标排查 notes-A2）
  @Test func garbledDownloadIsFetchedAgain() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    a.store.create(body: "正文", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    #expect(await b.syncer.enable(server: account(host)) == nil)
    FakeDAV.set(host) { $0.garbles = true }
    await b.syncer.round()
    #expect(b.store.notes.isEmpty && b.syncer.status != .idle)
    FakeDAV.set(host) { $0.garbles = false }
    await b.syncer.round()
    #expect(b.store.notes.map(\.body) == ["正文"] && b.syncer.status == .idle)
  }

  /// 几台都空闲着连同一个账号，每半小时列目录的次数不超过坚果云免费版的 600（对标排查 misc-A4）
  @Test func idleRoundsStayUnderTheLimit() {
    for devices in 1...10 {
      let rounds = 1800 / NoteSyncer.serverInterval(devices: devices)
      #expect(Double(devices * (3 + 2 * devices)) * rounds < 600, "\(devices) 台")
    }
    #expect(NoteSyncer.serverInterval(devices: 1) == 60)
    #expect(NoteSyncer.serverInterval(devices: 2) == 60)
  }

  // MARK: 出错

  /// 服务器说请求太多：停在「请求太多」，到点之前一轮都不发请求；过了时间、服务器好了接着同步
  @Test func busyServerBacksOff() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    a.store.create(body: "一", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    let now = Date.now
    a.syncer.clock = { now }
    FakeDAV.set(host) { $0.busy = true }
    await a.syncer.round()
    guard case .stopped(.busy(let until)) = a.syncer.status else {
      Issue.record("没停在请求太多：\(a.syncer.status)")
      return
    }
    // Retry-After 120 秒，退避第一回 5 分钟：取大的
    #expect(abs(until.timeIntervalSince(now) - 300) < 1)
    FakeDAV.clearLog(host)
    await a.syncer.round()
    #expect(FakeDAV.log(host).isEmpty)
    FakeDAV.set(host) { $0.busy = false }
    a.syncer.clock = { now.addingTimeInterval(301) }
    await a.syncer.round()
    #expect(a.syncer.status == .idle)
  }

  /// 密码不对：连不上，说清楚；连上之后服务器连不上了：停在这一轮，好了接着同步，本机这期间写的照样传上去
  @Test func wrongPasswordAndOffline() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    #expect(
      await a.syncer.enable(server: account(host, password: "错的"))
        == WebDAV.Failure.unauthorized.message)
    #expect(a.password == nil && a.syncer.isEnabled == false)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    FakeDAV.set(host) { $0.down = true }
    let note = a.store.create(body: "断网时写的", now: .now)
    await a.syncer.round()
    guard case .stopped(.failed(let reason)) = a.syncer.status else {
      Issue.record("没停下：\(a.syncer.status)")
      return
    }
    #expect(reason.hasPrefix("连不上服务器"))
    FakeDAV.set(host) { $0.down = false }
    await a.syncer.round()
    #expect(a.syncer.status == .idle)
    #expect(
      FileManager.default.fileExists(
        atPath: shared.appending(
          path: "devices/\(a.store.deviceID)/notes/\(NoteSyncFolder.fileName(of: note.id))"
        ).path))
  }

  /// 服务器上改了密码（E1）：停在「密码不对」（一轮只碰一次 401），之后自动的轮一个请求都不发、用户主动的一轮照发；
  /// 「更新密码」只换「钥匙串」里的、镜像留着，接着同步。要你处理的马上算该让人知道（U1），好了收掉
  @Test func rejectedPasswordStopsAutomaticRounds() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    a.store.create(body: "一", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    let mirror = try #require(a.syncer.folder)
    FakeDAV.set(host) { $0.password = "新密码" }
    FakeDAV.clearLog(host)
    await a.syncer.round()
    #expect(a.syncer.status == .stopped(.unauthorized))
    #expect(FakeDAV.log(host).count == 1)
    #expect(a.syncer.needsPassword && a.syncer.needsAttention && a.syncer.told == [.unauthorized])
    FakeDAV.clearLog(host)
    await a.syncer.round()
    #expect(FakeDAV.log(host).isEmpty && a.syncer.status == .stopped(.unauthorized))
    await a.syncer.round(manual: true)
    #expect(FakeDAV.log(host).count == 1 && a.syncer.status == .stopped(.unauthorized))
    a.syncer.savePassword = { _ in throw Keychain.Failure(status: -25308) }
    FakeDAV.clearLog(host)
    #expect(throws: Keychain.Failure.self) { try a.syncer.updatePassword("新密码") }
    #expect(a.password == FakeDAV.password && a.syncer.needsPassword && a.syncer.folder == mirror)
    await a.syncer.round()
    #expect(FakeDAV.log(host).isEmpty)
    a.syncer.savePassword = { [unowned a] in a.password = $0 }
    try a.syncer.updatePassword("新密码")
    #expect(a.password == "新密码")
    await a.syncer.round()
    #expect(a.syncer.status == .idle && a.syncer.folder == mirror)
    #expect(!a.syncer.needsAttention && a.syncer.told.isEmpty)

    let reopened = NoteSyncer(store: a.store, defaults: a.defaults, mirrors: a.syncer.mirrors)
    reopened.session = FakeDAV.session()
    reopened.loadPassword = { a.password }
    await reopened.round()
    #expect(reopened.status == .idle && reopened.folder == mirror)
  }

  /// 钥匙串里没有密码：一个请求都不发，停在要你处理的「没有密码」、给「更新密码…」；填上接着同步
  @Test func missingPasswordAsksForOne() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    // 重新打开 App，钥匙串里的没了
    let reopened = NoteSyncer(store: a.store, defaults: a.defaults, mirrors: a.syncer.mirrors)
    reopened.session = FakeDAV.session()
    reopened.computerName = { "a" }
    reopened.editing = { [] }
    reopened.loadPassword = { nil }
    var saved: String?
    reopened.savePassword = { saved = $0 }
    FakeDAV.clearLog(host)
    await reopened.round()
    #expect(reopened.status == .stopped(.noPassword) && FakeDAV.log(host).isEmpty)
    #expect(reopened.needsPassword && reopened.needsAttention && reopened.told == [.noPassword])
    try reopened.updatePassword(FakeDAV.password)
    #expect(saved == FakeDAV.password)
    await reopened.round()
    #expect(reopened.status == .idle && !reopened.needsAttention)
  }

  /// 连不上这类多半自己会好的（U1）：一直停满 30 分钟才算该让人知道、这一段只说一次；好了从头算
  @Test func slowProblemsWaitBeforeTelling() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    // 墙钟和醒着的时间（uptime）分开给：睡着时墙钟走、uptime 不走
    var now = Date.now
    var awake: TimeInterval = 1000
    a.syncer.clock = { now }
    a.syncer.uptime = { awake }
    func pass(_ seconds: TimeInterval, asleep: Bool = false) {
      now += seconds
      if !asleep { awake += seconds }
    }
    FakeDAV.set(host) { $0.down = true }
    await a.syncer.round()
    pass(29 * 60)
    await a.syncer.round()
    #expect(!a.syncer.needsAttention && a.syncer.told.isEmpty)
    pass(2 * 60)
    await a.syncer.round()
    #expect(a.syncer.needsAttention && a.syncer.told == [nil])
    pass(60)
    await a.syncer.round()
    #expect(a.syncer.told == [nil])
    FakeDAV.set(host) { $0.down = false }
    await a.syncer.round()
    #expect(a.syncer.status == .idle && !a.syncer.needsAttention && a.syncer.told.isEmpty)
    // 睡着的那段不算（合盖通勤回来）：醒着停 20 分钟 → 睡 2 小时 → 醒来不说 → 再醒着 11 分钟就说（醒着的加起来满 30 分钟）
    FakeDAV.set(host) { $0.down = true }
    await a.syncer.round()
    pass(20 * 60)
    await a.syncer.round()
    pass(2 * 3600, asleep: true)
    await a.syncer.round()
    #expect(!a.syncer.needsAttention && a.syncer.told.isEmpty)
    pass(11 * 60)
    await a.syncer.round()
    #expect(a.syncer.needsAttention && a.syncer.told == [nil])
  }

  /// 服务器上的那个文件夹里放着别的东西、又没有同步记录：不往里撒子文件夹
  @Test func refusesFolderWithOtherThings() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    try Data("别的".utf8).write(to: shared.appending(path: "文稿.txt"))
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    #expect(await a.syncer.enable(server: account(host)) == "这个文件夹里已经有别的东西了，换一个空文件夹来同步")
    #expect(!a.syncer.isEnabled && a.password == nil)
    #expect(
      !FileManager.default.fileExists(
        atPath: shared.appending(path: NoteSyncFolder.markerName).path)
    )
  }

  /// 服务器上的名字只认规范写法（编号大写）：镜像在默认不分大小写的 APFS 上，只差大小写的两个名字会落到同一个文件上；
  /// 别的程序写的小写名字不拿、不进镜像
  @Test func onlyCanonicalNamesAreKnown() async throws {
    let id = UUID().uuidString
    let lower = id.lowercased()
    #expect(NoteSyncServer.known("devices/\(id)/notes/\(id).md") != nil)
    #expect(NoteSyncServer.known("devices/\(id)/notes/\(lower).md") == nil)
    #expect(NoteSyncServer.known("devices/\(id)/device.json") != nil)
    #expect(NoteSyncServer.known("devices/\(lower)/device.json") == nil)
    #expect(NoteSyncServer.known("images/\(id).png") != nil)
    #expect(NoteSyncServer.known("images/\(lower).png") == nil)
    #expect(NoteSyncServer.known("images/\(id).PNG") == nil)

    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    let note = a.store.create(body: "正经的", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    // 别的程序往服务器上写了一份小写编号的便签文件（APFS 上建不出和正经那份只差大小写的文件，就拿另一个编号的小写写法）
    let notes = shared.appending(path: "devices/\(a.store.deviceID)/notes")
    let stray = UUID().uuidString.lowercased()
    try FileManager.default.copyItem(
      at: notes.appending(path: NoteSyncFolder.fileName(of: note.id)),
      to: notes.appending(path: "\(stray).md"))
    #expect(await b.syncer.enable(server: account(host)) == nil)
    FakeDAV.clearLog(host)
    await b.syncer.round()
    #expect(!FakeDAV.log(host).contains { $0.hasPrefix("GET") && $0.contains(stray) })
    #expect(bodies(b) == ["正经的"])
    let mirror = try #require(b.syncer.folder)
    #expect(
      !FileManager.default.fileExists(
        atPath: mirror.appending(path: "devices/\(a.store.deviceID)/notes/\(stray).md").path))
  }

  /// 测试连接：文件夹在 = 能读能写（写的小文件删掉了）；不在 = 连上了、连接时建；密码不对说清楚
  @Test func testConnection() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    #expect(try await NoteSyncServer.test(account(host), session: session).get() == .missing)
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    #expect(try await NoteSyncServer.test(account(host), session: session).get() == .ready)
    #expect(try FileManager.default.contentsOfDirectory(atPath: shared.path).isEmpty)
    let wrong = await NoteSyncServer.test(account(host, password: "错的"), session: session)
    #expect(wrong == .failure(.unauthorized))
  }

  // MARK: 真服务器

  /// 真服务器上走一遍（按需：TEST_RUNNER_KITTY_WEBDAV="地址|用户名|密码"，比如本机 Apache 的 mod_dav，或者一个网盘的
  /// WebDAV 测试账号；在地址底下建一个随机名字、带中文和空格的文件夹，用完删掉）：两台连上、便签（带一张图）和片段来回传、
  /// 改了的过去、标记不覆盖、空闲一轮状态还是好的。请求数看服务器的访问日志
  @Test(.enabled(if: ProcessInfo.processInfo.environment["KITTY_WEBDAV"] != nil))
  func liveServer() async throws {
    let parts = try #require(ProcessInfo.processInfo.environment["KITTY_WEBDAV"]).split(
      separator: "|", maxSplits: 2
    ).map(String.init)
    try #require(parts.count == 3)
    let name = "kitty-live-\(UUID().uuidString.prefix(8).lowercased()) 同步"
    let live = WebDAV.Account(
      folder: try #require(WebDAV.folder(address: parts[0], path: name)), user: parts[1],
      password: parts[2])
    defer { try? FileManager.default.removeItem(at: root) }
    let a = try Mac(host: "a", root: root, session: WebDAV.session)
    let b = try Mac(host: "b", root: root, session: WebDAV.session)
    #expect(try await NoteSyncServer.test(live, session: WebDAV.session).get() == .missing)
    let stored = try await NoteImageStore.store(
      data: NoteImageFixture.data(type: .png, width: 40, height: 30),
      in: try #require(a.store.images).directory
    ).get()
    let note = a.store.create(body: "图 \(NoteImages.token(stored.image))", now: .now)
    a.clipboard.saveSnippet("真服务器上的片段")
    #expect(await a.syncer.enable(server: live) == nil)
    await a.syncer.round()
    #expect(a.syncer.status == .idle && a.syncer.uploading == 0)
    // 标记不覆盖：别处已经写了就不写
    #expect(
      await NoteSyncServer.createMarker(live, session: WebDAV.session, library: "另一个") == .exists)
    #expect(await b.syncer.enable(server: live) == nil)
    #expect(b.syncer.library == a.syncer.library)
    b.store.create(body: "B 写的", now: .now)
    await settle([b, a, b])
    #expect(bodies(b).count == 2 && bodies(a) == bodies(b))
    #expect(snippets(b) == ["真服务器上的片段"])
    #expect(b.store.images?.fileNames() == ["\(stored.image.id.uuidString).png"])
    a.store.setBody(
      "改过 \(NoteImages.token(stored.image))", of: note.id, now: .now.addingTimeInterval(5))
    await settle([a, b])
    #expect(b.store.note(note.id)?.body.hasPrefix("改过") == true)
    await settle([a, b])
    #expect(a.syncer.status == .idle && b.syncer.status == .idle)
    #expect(a.syncer.downloading == 0 && b.syncer.uploading == 0)
    // 删掉这次建的文件夹
    var request = URLRequest(url: live.folder)
    request.httpMethod = "DELETE"
    request.setValue(
      "Basic " + Data("\(live.user):\(live.password)".utf8).base64EncodedString(),
      forHTTPHeaderField: "Authorization")
    _ = try? await WebDAV.session.data(for: request)
  }

  /// 镜像（E14）：只删名字是编号的子文件夹（别的东西不是这里建的），当前那个留着；启动时清掉上次没删完的
  @Test func staleMirrorsAreRemoved() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    #expect(await a.syncer.enable(server: account(host)) == nil)
    let mirror = try #require(a.syncer.folder)
    let parent = mirror.deletingLastPathComponent()
    let stale = parent.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let other = parent.appending(path: "别的", directoryHint: .isDirectory)
    for folder in [stale, other] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    a.syncer.removeStaleMirrors()
    for _ in 0..<200 where FileManager.default.fileExists(atPath: stale.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!FileManager.default.fileExists(atPath: stale.path))
    #expect(FileManager.default.fileExists(atPath: mirror.path))
    #expect(FileManager.default.fileExists(atPath: other.path))
  }

  /// 停止同步时正好有一轮在跑（E14）：那一轮取消掉、走完之后镜像删干净，不会被它拿下来的文件又建回来
  @Test func disableWaitsForRunningRound() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    #expect(await b.syncer.enable(server: account(host)) == nil)
    b.store.create(body: "B 写的", now: .now)
    await b.syncer.round()
    let mirror = try #require(a.syncer.folder)
    // 每个请求慢一点：a 的这一轮还在拿 b 的便签时停止同步
    FakeDAV.set(host) { $0.delay = 0.1 }
    FakeDAV.clearLog(host)
    a.syncer.start()
    for _ in 0..<300 where FakeDAV.log(host).isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    a.syncer.disable()
    // 等那一轮走完（请求停了半秒）
    var count = -1
    while count != FakeDAV.log(host).count {
      count = FakeDAV.log(host).count
      try await Task.sleep(for: .milliseconds(500))
    }
    for _ in 0..<200 where FileManager.default.fileExists(atPath: mirror.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!FileManager.default.fileExists(atPath: mirror.path))
  }

  /// 停止同步紧接着又连上（E14）：旧的那一轮还没收尾时新镜像就建好了（看过的那一眼交进来，连接不用再发请求）；旧的那一轮
  /// 走完之后删的是旧镜像，新镜像留着（留哪个是删的时候再看的）
  @Test func reconnectKeepsTheNewMirror() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    let b = try Mac(host: "b", root: root, session: session)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    #expect(await b.syncer.enable(server: account(host)) == nil)
    b.store.create(body: "B 写的", now: .now)
    await b.syncer.round()
    let old = try #require(a.syncer.folder)
    let seen = try await NoteSyncServer.inspect(
      account(host), session: session, device: a.store.deviceID
    ).get()
    FakeDAV.set(host) { $0.delay = 0.1 }
    FakeDAV.clearLog(host)
    a.syncer.start()
    for _ in 0..<300 where FakeDAV.log(host).isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    a.syncer.disable()
    #expect(await a.syncer.enable(server: account(host), seen: seen) == nil)
    let new = try #require(a.syncer.folder)
    #expect(new != old)
    var count = -1
    while count != FakeDAV.log(host).count {
      count = FakeDAV.log(host).count
      try await Task.sleep(for: .milliseconds(500))
    }
    for _ in 0..<200 where FileManager.default.fileExists(atPath: old.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!FileManager.default.fileExists(atPath: old.path))
    #expect(FileManager.default.fileExists(atPath: new.path))
  }

  /// 表单收起了（取消）：看过的那一眼交进来、不用再发请求的那条路上，落盘之前看到取消就什么都不记（U2）
  @Test func cancelledConnectWritesNothing() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let session = FakeDAV.session()
    let a = try Mac(host: "a", root: root, session: session)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    let b = try Mac(host: "b", root: root, session: session)
    let seen = try await NoteSyncServer.inspect(
      account(host), session: session, device: b.store.deviceID
    ).get()
    let connecting = Task { await b.syncer.enable(server: account(host), seen: seen) }
    connecting.cancel()
    #expect(await connecting.value != nil)
    #expect(!b.syncer.isEnabled && b.password == nil && b.syncer.server == nil)
    #expect(!FileManager.default.fileExists(atPath: b.syncer.mirrors.path))
  }

  /// 停止同步：偏好、密码清掉，镜像删掉（主线程外）；服务器上的东西留着
  @Test func disableForgetsServer() async throws {
    let host = try makeServer()
    defer { cleanUp(host) }
    let a = try Mac(host: "a", root: root, session: FakeDAV.session())
    a.store.create(body: "一", now: .now)
    #expect(await a.syncer.enable(server: account(host)) == nil)
    await a.syncer.round()
    let mirror = try #require(a.syncer.folder)
    a.syncer.disable()
    #expect(a.password == nil && a.syncer.server == nil && a.syncer.folder == nil)
    #expect(a.defaults.string(forKey: Prefs.syncServer) == nil)
    #expect(a.defaults.string(forKey: Prefs.syncServerUser) == nil)
    for _ in 0..<200 where FileManager.default.fileExists(atPath: mirror.path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!FileManager.default.fileExists(atPath: mirror.path))
    #expect(
      FileManager.default.fileExists(atPath: shared.appending(path: NoteSyncFolder.markerName).path)
    )
  }
}

// MARK: 假服务器

/// 假的 WebDAV 服务器：拦下发往 `*.kitty-fake.test` 的请求，`/dav/` 底下对应一个临时文件夹，按请求真读真写（PROPFIND
/// Depth 0 / 1、GET、PUT（If-None-Match: *）、DELETE、MKCOL、MOVE（Overwrite: F））。每个主机一份：根目录、记下的请求
/// （「方法 /dav/ 之后的路径」），故障开关（busy：回 503 + Retry-After 120；down：连不上），认的密码（password：改了它 =
/// 服务器上改了密码），每个请求慢多少（delay）
nonisolated final class FakeDAV: URLProtocol {
  static let user = "kitty"
  static let password = "密码 pw"

  struct Host: Sendable {
    var root: URL
    var log: [String] = []
    var busy = false
    var down = false
    var password = FakeDAV.password
    /// MOVE 一律回这个状态码（前面有反向代理的服务器核对不上 Destination）
    var moveStatus: Int?
    var rejectSecretConfiguration = false
    var delay: TimeInterval = 0
    /// 列目录一页几个（连文件夹自己）：后面的在 Link 响应头给的下一页（?from=N）里
    var page: Int?
    /// GET 一律用 200 回一张错误页
    var garbles = false
  }

  private static let hosts = Mutex<[String: Host]>([:])

  static func add(root: URL) -> String {
    let name = "h\(UUID().uuidString.prefix(8).lowercased()).kitty-fake.test"
    hosts.withLock { $0[name] = Host(root: root) }
    return name
  }

  static func remove(_ name: String) { hosts.withLock { $0[name] = nil } }
  static func set(_ name: String, _ change: (inout Host) -> Void) {
    hosts.withLock {
      if var host = $0[name] {
        change(&host)
        $0[name] = host
      }
    }
  }
  static func log(_ name: String) -> [String] { hosts.withLock { $0[name]?.log ?? [] } }
  static func clearLog(_ name: String) { set(name) { $0.log = [] } }

  static func session() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeDAV.self]
    return URLSession(configuration: configuration)
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host()?.hasSuffix(".kitty-fake.test") == true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func stopLoading() {}

  override func startLoading() {
    guard let url = request.url, let name = url.host(),
      let host = Self.hosts.withLock({ $0[name] })
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
      return
    }
    if host.down {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    let method = request.httpMethod ?? "GET"
    let path = Self.relative(url)
    Self.set(name) {
      $0.log.append("\(method) \(path ?? "?")\(url.query().map { "?" + $0 } ?? "")")
    }
    if host.delay > 0 { Thread.sleep(forTimeInterval: host.delay) }
    let (status, headers, body) =
      host.busy
      ? (503, ["Retry-After": "120"], Data())
      : method == "MOVE" && host.moveStatus != nil
        ? (host.moveStatus!, [:], Data())
        : method == "GET" && host.garbles
          ? (200, ["Content-Type": "text/html"], Data("<html>服务暂时不可用</html>".utf8))
          : respond(
            method, path: path, root: host.root, url: url, password: host.password, page: host.page)
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }

  /// /dav/ 之后的路径（解码的，前面带 /；不在 /dav/ 底下是 nil）
  private static func relative(_ url: URL) -> String? {
    let path = url.path(percentEncoded: false)
    guard path.hasPrefix("/dav") else { return nil }
    let rest = String(path.dropFirst(4))
    return rest.isEmpty ? "/" : rest
  }

  private func respond(
    _ method: String, path: String?, root: URL, url: URL, password: String, page: Int?
  ) -> (Int, [String: String], Data) {
    let expected =
      "Basic " + Data("\(Self.user):\(password)".utf8).base64EncodedString()
    guard request.value(forHTTPHeaderField: "Authorization") == expected else {
      return (401, ["WWW-Authenticate": "Basic realm=\"fake\""], Data())
    }
    guard let path else { return (404, [:], Data()) }
    let target = root.appending(path: String(path.dropFirst()))
    let files = FileManager.default
    var isFolder: ObjCBool = false
    let exists = files.fileExists(atPath: target.path, isDirectory: &isFolder)
    let parentExists = files.fileExists(atPath: target.deletingLastPathComponent().path)
    switch method {
    case "PROPFIND":
      guard exists else { return (404, [:], Data()) }
      var entries = [target]
      if isFolder.boolValue, request.value(forHTTPHeaderField: "Depth") != "0" {
        entries += ((try? files.contentsOfDirectory(atPath: target.path)) ?? []).sorted().map {
          target.appending(path: $0)
        }
      }
      var headers = ["Content-Type": "application/xml"]
      if let page {
        let from = url.query()?.split(separator: "=").last.flatMap { Int($0) } ?? 0
        if from + page < entries.count {
          headers["Link"] = "<\(url.path())?from=\(from + page)>; rel=\"next\""
        }
        entries = Array(entries.dropFirst(from).prefix(page))
      }
      return (207, headers, Self.multistatus(entries, root: root))
    case "GET":
      guard exists, !isFolder.boolValue, let data = try? Data(contentsOf: target) else {
        return (404, [:], Data())
      }
      return (200, ["ETag": Self.etag(target)], data)
    case "PUT":
      if target.lastPathComponent == SecretSyncCipher.configurationName,
        Self.hosts.withLock({ $0[url.host() ?? ""]?.rejectSecretConfiguration }) == true
      {
        return (403, [:], Data())
      }
      guard parentExists else { return (409, [:], Data()) }
      if exists, request.value(forHTTPHeaderField: "If-None-Match") == "*" {
        return (412, [:], Data())
      }
      // 条件写入使用文件系统的原子排他创建，避免并发测试同时通过存在性检查。
      do {
        try body.write(
          to: target,
          options: request.value(forHTTPHeaderField: "If-None-Match") == "*"
            ? .withoutOverwriting : .atomic)
      } catch let error as CocoaError where error.code == .fileWriteFileExists {
        return (412, [:], Data())
      } catch { return (500, [:], Data()) }
      return (201, ["ETag": Self.etag(target)], Data())
    case "DELETE":
      guard exists else { return (404, [:], Data()) }
      try? files.removeItem(at: target)
      return (204, [:], Data())
    case "MKCOL":
      if exists { return (405, [:], Data()) }
      guard parentExists else { return (409, [:], Data()) }
      try? files.createDirectory(at: target, withIntermediateDirectories: false)
      return (201, [:], Data())
    case "MOVE":
      guard exists, let destination = request.value(forHTTPHeaderField: "Destination"),
        let to = URL(string: destination).flatMap(Self.relative)
      else { return (404, [:], Data()) }
      let goal = root.appending(path: String(to.dropFirst()))
      if files.fileExists(atPath: goal.path) { return (412, [:], Data()) }
      do { try files.moveItem(at: target, to: goal) } catch { return (500, [:], Data()) }
      return (201, [:], Data())
    default:
      return (405, [:], Data())
    }
  }

  /// 请求体：data(for:) 带的、upload 给的流都认
  private var body: Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count > 0 else { break }
      data.append(buffer, count: count)
    }
    return data
  }

  private static func etag(_ url: URL) -> String {
    let values = try? url.resourceValues(forKeys: [
      .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey,
    ])
    let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
    return "\"\(values?.fileSize ?? 0)-\(modified)-\(values?.fileIdentifier ?? 0)\""
  }

  private static func multistatus(_ entries: [URL], root: URL) -> Data {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    var xml = #"<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">"#
    let base = root.standardizedFileURL.path
    for url in entries {
      let values = try? url.resourceValues(forKeys: [
        .isDirectoryKey, .fileSizeKey, .contentModificationDateKey,
      ])
      let folder = values?.isDirectory == true
      let relative = String(url.standardizedFileURL.path.dropFirst(base.count))
      let href =
        "/dav"
        + relative.split(separator: "/").map {
          "/" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        }.joined() + (folder ? "/" : "")
      xml += "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>"
      xml += folder ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/>"
      if !folder {
        xml += "<D:getcontentlength>\(values?.fileSize ?? 0)</D:getcontentlength>"
        xml += "<D:getetag>\(etag(url))</D:getetag>"
      }
      if let modified = values?.contentModificationDate {
        xml += "<D:getlastmodified>\(formatter.string(from: modified))</D:getlastmodified>"
      }
      xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }
    xml += "</D:multistatus>"
    return Data(xml.utf8)
  }
}
