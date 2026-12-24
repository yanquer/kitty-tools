// 常驻缩略图的视频卡（录屏第 3 批，拍板 R11-a）：右键菜单 / VoiceOver 动作（没有存储、钉图，有打开、移到废纸篓；截图卡不变）、
// 旁白名字带时长；「拷贝」拷的是文件（Paster 写文件 URL）并记一条文件条目进剪贴板历史（C8-a，注入内存库，不碰真实历史库和
// 真实剪贴板）；文件被移走时什么都不拷。录音卡（录音第 5 批）是同一种卡片：菜单、拷贝同视频卡，旁白「录音，…」。
// 第 7 批：只有视频卡有「转成 GIF」（录音卡、截图卡没有）；转成的 GIF 卡操作同视频卡、没有「转成 GIF」。
// 卡片窗口只建不显示。

import AppKit
import Carbon.HIToolbox
import Testing

@testable import KittyTools

@MainActor
struct VideoCardTests {
  /// 同路径替换后，从已经打开的录制卡不能复制或拖出替换件。
  @Test func recordingCardDoesNotExportAReplacedFile() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "kitty-card-media-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let media = directory.appending(path: "same.mp4")
    try Data("original recording".utf8).write(to: media)
    let shelf = ShotShelf()
    let original = card(media, shelf: shelf)
    var copied: [URL] = []
    shelf.copyFile = { copied.append($0) }
    original.copyAgain()
    #expect(copied == [media])
    let promise = original.dragItem()
    let type = try #require(promise.registeredTypeIdentifiers.first)
    try Data("replacement recording".utf8).write(to: media, options: .atomic)
    original.copyAgain()
    #expect(copied == [media])
    #expect(original.dragItem().registeredTypeIdentifiers.isEmpty)
    let delivered = await withCheckedContinuation { continuation in
      _ = promise.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
        continuation.resume(returning: url != nil)
      }
    }
    #expect(!delivered)
  }

  /// 等待卡片动画或历史写入时发生的换件不得被后续入口接管。
  @Test(arguments: [false, true])
  func recordingDeliveryKeepsIdentityThroughCardAndHistory(_ replace: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "kitty-card-delivery-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let media = root.appending(path: "recording.mp4")
    try Data("original".utf8).write(to: media)
    let identity = try #require(await TranscriptFiles.RecordingFileIdentity.read(media))
    let suite = "kitty-card-history-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: Prefs.shotHistory)
    let app = AppDelegate()
    app.stores = try .init(in: root)
    app.shotHistory.defaults = defaults
    let shelf = ShotShelf()
    var copied: [URL] = []
    shelf.copyFile = { copied.append($0) }
    let (gate, release) = AsyncStream<Void>.makeStream()
    let finish = Task {
      for await _ in gate {}
      _ = await app.shotHistory.record(file: media, poster: nil, kind: .video, expected: identity)
      let card = ShelfCard(
        recording: media, seconds: 1, poster: nil, source: Self.rect, rect: Self.rect,
        screen: nil, panel: NSPanel(), shelf: shelf, identities: [media: identity])
      card.copyAgain()
    }
    if replace { try Data("replacement".utf8).write(to: media, options: .atomic) }
    release.finish()
    await finish.value
    #expect(copied == (replace ? [] : [media]))
    #expect(try AppDelegate.Stores(in: root).shots.items.map(\.filePath) == (replace ? [] : [media.path]))
  }

  private static let rect = CGRect(x: -20000, y: -20000, width: 200, height: 125)

  private func card(_ url: URL, shelf: ShotShelf = ShotShelf()) -> ShelfCard {
    ShelfCard(
      recording: url, seconds: 83, poster: nil, source: Self.rect, rect: Self.rect, screen: nil,
      panel: NSPanel(), shelf: shelf)
  }

  /// 历史关闭时，角落卡片的钉图和改标注都携带未合成底图与标注。
  @Test(arguments: [false, true])
  func imageCardPassesEditableLayersToPinAndEditor(historyExists: Bool) async throws {
    let image = try #require(CGContext(
      data: nil, width: 60, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    let mark = Annotation(shape: .rectangle(CGRect(x: 2, y: 2, width: 18, height: 10)))
    let annotated = ShotHistory.compose(image, annotations: [mark], scale: 2)
    let shelf = ShotShelf()
    var received: ShotShelf.EditableImage?
    var scale: CGFloat?
    let id = UUID()
    let history = historyExists ? Task<UUID?, Never> { id } : nil
    shelf.historyIsOn = { historyExists }
    shelf.pin = { _, _, _, outputScale, editable in
      received = editable
      scale = outputScale
    }
    func card() -> ShelfCard {
      ShelfCard(
        image: annotated, scale: 2, source: Self.rect, rect: Self.rect, badge: .copied,
        screen: nil, panel: NSPanel(), shelf: shelf, history: history, editable: (image, [mark]))
    }
    card().pin()
    #expect(received?.original === image && received?.annotations == [mark] && scale == 2)
    received = nil
    scale = nil
    var lookups = [UUID]()
    shelf.annotateFromHistory = { received in
      lookups.append(received)
      return false
    }
    shelf.annotate = { original, outputScale, annotations in
      received = (original, annotations)
      scale = outputScale
    }
    await card().edit()?.value
    #expect(lookups == (historyExists ? [id] : []))
    #expect(received?.original === image && received?.annotations == [mark] && scale == 2)
    if historyExists {
      received = nil
      shelf.annotateFromHistory = { requested in
        #expect(requested == id)
        return true
      }
      await card().edit()?.value
      #expect(received == nil)
    }
  }

  @Test func menuHasNoSaveOrPinButTrash() throws {
    let video = card(URL(filePath: "/tmp/录屏 a.mp4"))
    // 第 7 批：「转成 GIF」紧跟「拷贝」；第二轮体检 R1：后面再跟「压缩」；2026-10-26：末尾多「在历史里看」；
    // 产品体检 C5 N2：「拷贝」后面「共享…」，「打开」后面「修剪…」（第七轮体检 N5 起开 App 里的修剪窗口）
    #expect(
      video.menu == [
        [.copy, .share, .gif, .compress, .open, .trim, .quickTimeTrim, .reveal, .history], [.trash], [.close],
      ])
    #expect(
      video.menu.flatMap { $0 }.map(\.title) == [
        "拷贝", "共享…", "转成 GIF", "压缩", "打开", "修剪…", "用 QuickTime Player 修剪", "在访达中显示", "在历史里看",
        "移到废纸篓", "关闭",
      ])
    #expect(video.canCompress)
    // 压缩出来的那张视频卡：能转 GIF，不能再压
    let compressed = ShelfCard(
      file: .video(URL(filePath: "/tmp/录屏 a 压缩版.mp4"), seconds: 83), poster: nil,
      source: Self.rect, rect: Self.rect, screen: nil, panel: NSPanel(), shelf: ShotShelf(),
      isCompressed: true)
    #expect(
      compressed.menu == [
        [.copy, .share, .gif, .open, .trim, .quickTimeTrim, .reveal, .history], [.trash], [.close],
      ])
    #expect(!compressed.canCompress && compressed.accessibilityName == "录屏，1 分 23 秒")
    #expect(video.accessibilityName == "录屏，1 分 23 秒")
    #expect(video.badge.folder == FileManager.default.displayName(atPath: "/tmp"))
    // 截图卡的菜单：拷贝 / 存储 / 共享… / 改标注 / 钉图 /（存过的）在访达中显示 ｜ 关闭，没有移到废纸篓
    let image = try #require(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    for (badge, menu) in [
      (
        FlyCard.Badge.copied,
        [[ShelfCard.Command.copy, .save, .share, .upload, .edit, .pin, .history], [.close]]
      ),
      (
        .saved(URL(filePath: "/nonexistent/a.png")),
        [[.copy, .save, .share, .upload, .edit, .pin, .reveal, .history], [.close]]
      ),
    ] {
      let shot = ShelfCard(
        image: image, png: Data(), scale: 2, source: Self.rect, rect: Self.rect, badge: badge,
        screen: nil, panel: NSPanel(), shelf: ShotShelf())
      #expect(shot.menu == menu)
      #expect(shot.accessibilityName == "截图缩略图")
    }
  }

  /// 在点击和异步卡片任务之间写入新剪贴板内容，复制、保存、双击保存兜底都不能抢回。
  @Test(arguments: ["copy", "save", "open"])
  func imageCardReservesClipboardBeforeDispatch(_ action: String) async throws {
    let board = NSPasteboard(name: .init("kitty-shelf-ticket-\(UUID())"))
    defer { board.releaseGlobally() }
    let directory = FileManager.default.temporaryDirectory.appending(path: "kitty-shelf-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let offered = directory.appending(path: "early.png")
    let image = try #require(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    let png = try #require(await ScreenshotOutput.png(image, scale: 1))
    let shelf = ShotShelf()
    let shot = ShelfCard(
      image: image, png: png, scale: 1, source: Self.rect, rect: Self.rect, badge: .copied,
      screen: nil, panel: NSPanel(), shelf: shelf)
    var observedTicket = false
    var done = false
    shelf.prepareCopy = { source in
      guard let source else { return nil }
      let offer = ScreenshotOutput.FileOffer(
        url: offered, source: source, format: .init())
      #expect(Paster.write(promising: offer, to: board))
      return (.init(sequence: 1, pasteboard: board), offer)
    }
    shelf.copy = { data, prepared in
      observedTicket = prepared?.ticket.isCurrent(sequence: 1, pasteboard: board) == true
      #expect(await prepared?.offer?.fulfill(data) == true)
      if observedTicket {
        board.clearContents()
        board.setData(data, forType: .png)
      }
      done = true
      return nil
    }
    shelf.saveFallbackTicket = { .init(sequence: 1, pasteboard: board) }
    shelf.save = { data, ticket in
      observedTicket = ticket?.isCurrent(sequence: 1, pasteboard: board) == true
      if observedTicket {
        board.clearContents()
        board.setData(data, forType: .png)
      }
      done = true
      return nil
    }

    switch action {
    case "copy":
      shot.copyAgain()
      #expect(board.string(forType: .fileURL) == offered.absoluteString)
      #expect(try Data(contentsOf: offered) == png)
    case "save": shot.save()
    default: shot.open()
    }
    board.clearContents()
    board.setString("来自另一个 App 的内容", forType: .string)
    for _ in 0..<100 where !done { await Task.yield() }
    #expect(done && !observedTicket)
    #expect(board.string(forType: .string) == "来自另一个 App 的内容")
  }

  /// 截图历史关着（第四轮体检 U13）：录制卡、截图卡的右键都没有「在历史里看」
  @Test func menuHidesHistoryWhenOff() throws {
    let shelf = ShotShelf()
    shelf.historyIsOn = { false }
    let video = card(URL(filePath: "/tmp/录屏 a.mp4"), shelf: shelf)
    #expect(
      video.menu == [[.copy, .share, .gif, .compress, .open, .trim, .quickTimeTrim, .reveal], [.trash], [.close]])
    let image = try #require(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    let shot = ShelfCard(
      image: image, png: Data(), scale: 2, source: Self.rect, rect: Self.rect, badge: .copied,
      screen: nil, panel: NSPanel(), shelf: shelf)
    #expect(!shot.menu.joined().contains(.history))
  }

  /// 拷贝 = 文件 URL 进剪贴板 + 一条文件条目进历史（再拷一次只挪到最前）；文件被移走了就不拷
  @Test func copyWritesFileURLAndRecordsFileEntry() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "kitty-video-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "录屏 2026-09-30 10.00.00.mp4")
    try Data([0]).write(to: file)
    let store = try ClipboardStore(
      db: Database(path: ":memory:"), images: ImageStore(directory: folder))
    let shelf = ShotShelf()
    var written: [NSPasteboardItem] = []
    // AppDelegate 接的是 Paster.write(files:) + recordFiles；这里不写真实剪贴板，只看要写的东西
    shelf.copyFile = { url in
      written = Paster.items(files: [url])
      store.recordFiles([url])
    }
    let video = card(file, shelf: shelf)
    video.perform(.copy)
    video.perform(.copy)
    #expect(written.count == 1)
    let url = try #require(written.first?.string(forType: .fileURL).flatMap(URL.init(string:)))
    #expect(url.standardizedFileURL == file.standardizedFileURL)
    #expect(store.items.count == 1)
    #expect(store.items.first?.kind == .file)
    #expect(store.items.first?.filePaths == [file.path])
    // 从历史里取出来粘贴也是同一个文件 URL
    #expect(
      store.pasteboardItems(for: try #require(store.items.first)).first?.string(forType: .fileURL)
        == file.absoluteString)

    try FileManager.default.removeItem(at: file)
    written = []
    video.perform(.copy)
    #expect(written.isEmpty)
    #expect(store.items.count == 1)
  }

  /// 录音卡（录音第 5 批）：同一种卡片的另一种内容——菜单、拷贝（写文件、记文件条目）同视频卡，旁白名字「录音，1 分 23 秒」
  @Test func audioCardWorksLikeVideoCard() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "kitty-audio-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "录音 2026-09-30 10.00.00.m4a")
    try Data([0]).write(to: file)
    let shelf = ShotShelf()
    var copied: [URL] = []
    shelf.copyFile = { copied.append($0) }
    let audio = ShelfCard(
      recording: file, seconds: 83, audio: true, poster: nil, source: Self.rect, rect: Self.rect,
      screen: nil, panel: NSPanel(), shelf: shelf)
    #expect(audio.kind == .audio(file, seconds: 83))
    #expect(audio.kind.recording?.medium == .audio)
    // 没有「转成 GIF」；末尾同别的卡多一条「在历史里看」（2026-10-26）
    #expect(audio.menu == [[.copy, .share, .open, .reveal, .history], [.trash], [.close]])
    #expect(audio.accessibilityName == "录音，1 分 23 秒")
    #expect(audio.badge.folder == FileManager.default.displayName(atPath: folder.path))
    audio.perform(.copy)
    #expect(copied == [file])
    // 视频卡的 kind 还是 .video
    #expect(card(file).kind.recording?.medium == .screen)
  }

  /// GIF 卡（第 7 批）：第一帧当图、左下「GIF」胶囊；菜单同视频卡但没有「转成 GIF」，拷贝拷的是 .gif 文件，旁白「GIF 动图」
  @Test func gifCardWorksLikeVideoCardWithoutGIF() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "kitty-gifcard-\(UUID())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "录屏 2026-09-30 10.00.00.gif")
    try Data([0]).write(to: file)
    let shelf = ShotShelf()
    var copied: [URL] = []
    shelf.copyFile = { copied.append($0) }
    let gif = ShelfCard(
      file: .gif(file), poster: nil, source: Self.rect, rect: Self.rect, screen: nil,
      panel: NSPanel(), shelf: shelf)
    #expect(gif.kind.file == file && gif.kind.recording == nil)
    #expect(gif.menu == [[.copy, .share, .open, .reveal, .history], [.trash], [.close]])
    #expect(!gif.canCompress)
    #expect(gif.accessibilityName == "GIF 动图")
    #expect(gif.badge.folder == FileManager.default.displayName(atPath: folder.path))
    #expect(gif.fileURL == file)
    gif.perform(.copy)
    #expect(copied == [file])
  }

  /// 指针在缩略图 / 晾衣绳的卡片上时的按键（第五轮体检 A3）：⌘C 拷贝、⌘S 存储、Esc 关；按字符认 C、S（换了键盘布局也对），
  /// 带别的修饰键、别的键都不认（面板把键盘还回去）。录屏卡没有「存储」：⌘S 不认
  @Test func hoverKeysMapToCardCommands() throws {
    func command(_ key: String, _ code: Int, _ flags: NSEvent.ModifierFlags = []) -> ShelfCard
      .Command?
    {
      HoverKeyPanel.command(key: key, keyCode: code, flags: flags)
    }
    #expect(command("c", kVK_ANSI_C, .command) == .copy)
    // 字符是 C 就算（Dvorak 上 C 不在 C 键位）
    #expect(command("C", kVK_ANSI_J, [.command, .capsLock]) == .copy)
    #expect(command("s", kVK_ANSI_S, .command) == .save)
    #expect(command("\u{1b}", kVK_Escape) == .close)
    #expect(command("\u{1b}", kVK_Escape, .shift) == nil)
    #expect(command("c", kVK_ANSI_C) == nil)
    #expect(command("c", kVK_ANSI_C, [.command, .shift]) == nil)
    // 空格不接：没有现成的快速查看（拿去「用默认 App 打开」不对）
    #expect(command(" ", kVK_Space) == nil)
    // 什么时候拿键盘（评审 1）：允许、指针下面就是这扇窗口、最近 1 秒没按过键、键盘不在本 App 别的窗口里，缺一样都不拿
    func takes(
      allowed: Bool = true, under: Bool = true, since: TimeInterval = 5, own: Bool = false
    ) -> Bool {
      HoverKeyPanel.takesKeyboard(
        allowed: allowed, underPointer: under, secondsSinceKey: since, keyboardInOwnWindow: own)
    }
    #expect(takes())
    #expect(takes(since: HoverKeyPanel.quiet))
    #expect(!takes(allowed: false) && !takes(under: false))
    #expect(!takes(since: 0.3) && !takes(own: true))
    let video = card(URL(filePath: "/tmp/录屏 a.mp4"))
    let save = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
        context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false,
        keyCode: UInt16(kVK_ANSI_S)))
    #expect(!video.key(save))
  }
}
