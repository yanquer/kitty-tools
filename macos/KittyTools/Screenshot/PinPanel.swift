// 钉图：把截图钉在原位置当参考。不激活本 App、出现时不抢键盘（修旧版钉图抢焦点，§11 #48）；
// 拖动移动，双击或 Esc 关闭（Esc、按键要先点一下钉图）。缩放（2026-11-24 拍板，按系统手势规范）：触控板捏合、鼠标滚轮以鼠标为锚点；
// 触控板两指滑不缩放（系统里它是滚动），妙控鼠标没有捏合、滑动照旧缩放；按住 ⌘ 滚动 / 两指滑是调透明度（scrollUse）。
// 拖边、拖角也是缩放（2026-12-24 用户要的）：对边 / 对角不动、保持宽高比；自己做，不给窗口 .resizable——带上它，拖到屏幕顶上
// 松手系统的窗口平铺会把钉图撑满，带阴影的窗口截图的边也不在窗口的边上。
// 按键和截图出图一致（体检 C9 D17）：⌘C 拷贝、O 识字并拷贝、⌘S 存储到快速保存的文件夹、⇧⌘S 另存为…、⌘+ / ⌘- 放大 / 缩小（以钉图中心）、
// ⌘0 原始大小、⌘W 关闭；右键菜单：拷贝 / 识字并拷贝 / 翻译 / 存储到「桌面」/ 另存为… / 共享…（产品体检 C5）｜ 透明度 / 放大 / 缩小 /
// 原始大小 ｜ 关闭，
// VoiceOver 的自定义动作同一份（B45）。
// 透明度是 10–100% 的滑块（2026-10-03 用户要求，原来点一下换一档；对标 CleanShot 的钉图）：悬停圆钮点开、右键「透明度 ▸」里是同一行，
// 拖动实时生效。滑块放在菜单里：菜单是自己的窗口，钉图整个窗口按透明度变淡，滑块放进钉图里会跟着一起淡。
// 长截图时和选区相交的钉图让开（B40：不接鼠标、淡到 0.3，滚轮和自动滚动落到下面的窗口）。
// 隐藏 / 显示、关闭全部是两个全局动作（HotKeyAction.pinsToggle / pinsClose，默认不设键；菜单栏、启动器、主界面里有钉图时列）；关闭全部之后
// 岛上「撤销」原样放回（PinBoard.Closed）。
// Whisker（mac-whisker §6 钉图）：圆角 10 + 系统阴影；钉上时窗口 1.04 → 1 弹簧回弹（超过半屏的只淡入）；悬停 0.3 s 后右上角淡入透明度 / 关闭两个
// 22 pt HUD 圆钮；缩放时中央 HUD 显示百分比、停手 0.7 s 淡出；关闭时缩到 0.92 并淡出 0.16 s。
// 不做点击穿透（穿透要全局抢一个热键才能再点回来）、不做钉图历史；钉图会出现在之后的截图里。
// 「钉住剪贴板里的图」（第二轮体检 F1）：从剪贴板取图（只读）、解码、找钉的位置在这里，AppDelegate.pinClipboard 串起来。
// 剪贴板里是文字时（issue #4，同贴图工具）把文字排成一张卡片图再钉（clipboardText / textCard），之后就是一张普通的钉图。

import AppKit
import Carbon.HIToolbox
import ImageIO
import OSLog
import Observation
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

@Observable final class PinBoard {
  private(set) var panels: [PinPanel] = []
  /// 触控板捏合（Kitty 不在前台时系统的捏合到不了钉图，PinPinch 文件头）：指针停在哪张钉图上就跟哪张
  @ObservationIgnored let pinch = PinPinch()
  private(set) var isHidden = false
  private(set) var focused: PinPanel?
  /// 拷贝 / 快速保存 / 另存为 / 识字并拷贝 / 翻译（动作、图、像素 / 点；.pin 不会来），由 AppDelegate 接到截图的输出上
  @ObservationIgnored var problem: (String) -> Void = { Island.announce("\($0)") }
  @ObservationIgnored var output: @MainActor (RegionSelector.Action, CGImage, CGFloat) -> Void = {
    _, _, _ in
  }
  /// 右键「上传并拷贝链接」（2026-12-19，AppDelegate 接：编码好交给 ShotUpload.run）：图、像素 / 点
  @ObservationIgnored var upload: @MainActor (CGImage, CGFloat) -> Void = { _, _ in }

  /// 单次拷贝完整钉图为 PNG 文件，由 AppDelegate 接到截图文件输出。
  /// 钉图上选中的字拿去做什么（2026-11-17 拍板 C3）
  enum TextAction { case copy, translate, search }
  /// 选中的字的拷贝 / 翻译 / 搜索，由 AppDelegate 接（拷贝走 Paster.write(string:record: true) + 刘海岛、翻译开翻译浮窗、
  /// 搜索用启动器排第一的搜索引擎）；单测接住看，不碰真的剪贴板。查询（系统词典的小窗）钉图自己弹
  @ObservationIgnored var textOutput: @MainActor (TextAction, String) -> Void = { _, _ in }
  @ObservationIgnored var searchEngine: () -> SearchEngine? = {
    Feature.launcher.isOn ? WebSearch.primary() : nil
  }

  /// 选中的字能不能查询：一行、不超过 40 个字（词典查的就是词和短语；一大段交给它会画成伸出钉图的一长行、什么也查不到）
  nonisolated static func looksUp(_ text: String) -> Bool {
    !text.isEmpty && text.count <= 40 && !text.contains(where: \.isNewline)
  }

  @ObservationIgnored var copyAsFile: (CGImage, CGFloat) -> Void = { _, _ in }

  /// 继续标注由 AppDelegate 接到同一套标注遮罩。
  @ObservationIgnored var edit: (PinPanel) -> Void = { _ in }

  /// 截图直接钉出时，将可编辑的底图、标注和窗口截图外观一起交给钉图。
  func pin(_ capture: RegionSelector.Capture) {
    pin(
      capture.image, frame: capture.frame, original: capture.original,
      annotations: capture.annotations, scale: capture.scale, window: capture.isWindow)
  }

  /// frame：截图时选区的位置（点，全局坐标）。钉图不抢键盘、VoiceOver 的焦点不在它上面：主动播报
  func pin(
    _ image: CGImage, frame: CGRect, original: CGImage? = nil,
    annotations: [Annotation] = [], scale: CGFloat? = nil, window: Bool = false,
    windowTransform: CGAffineTransform = .identity
  ) {
    // 钉图归截图这个功能（Feature）：关着时哪条路过来（剪贴板、角落的缩略图…）都不钉，入口那边也藏了
    guard Feature.screenshot.isOn else { return }
    if isHidden { isHidden = false }
    focused = nil
    syncVisibility()
    let panel = PinPanel(
      image: image, frame: frame, board: self, original: original,
      annotations: annotations, scale: scale, window: window, windowTransform: windowTransform)
    panel.onProblem = { [weak self] in self?.problem($0) }
    panels.append(panel)
    panel.popIn()
    Log.screenshot.info("钉图 \(image.width)×\(image.height) px · 共 \(panels.count) 张")
    Island.announce("已钉到屏幕")
  }

  /// 长截图开始（体检 B40）：和选区相交的钉图让开——不接鼠标（滚轮、自动滚动的合成滚轮落到下面的窗口，不再缩放钉图）、
  /// 淡到 0.3（还看得见）。长截图滤掉了本 App，长图里本来就没有钉图
  func suspend(covering region: CGRect) {
    for panel in panels where panel.frame.intersects(region) { panel.suspend() }
  }

  /// 长截图结束（拷贝、存储、取消、出错都走这里）：放回原来的透明度、重新接鼠标
  func resume() {
    for panel in panels { panel.resume() }
  }

  func close(_ panel: PinPanel) {
    panel.cancelTransform()
    panels.removeAll { $0 === panel }
    Log.screenshot.info("关掉一张钉图 · 剩 \(panels.count) 张")
    if focused === panel { focused = nil }
    if panels.isEmpty { isHidden = false }
    panel.fadeOut()
    syncVisibility()
  }

  /// 「关闭全部钉图」关掉的那一批：窗口原样留着，拿它能放回来（restore）。岛上「撤销」那个按钮拿着它，提示收了就放掉、
  /// 图跟着释放
  final class Closed {
    let panels: [PinPanel]
    init(_ panels: [PinPanel]) { self.panels = panels }
  }

  /// 还能撤销的那一批（弱引用，提示收了就是 nil）：连按两下快捷键时，第二下不把「撤销」顶掉
  @ObservationIgnored private(set) weak var closed: Closed?

  @discardableResult func closeAll() -> Closed {
    Log.screenshot.info("关掉全部钉图（\(panels.count) 张）")
    sortByStacking()
    let closed = Closed(panels)
    self.closed = closed
    for panel in panels {
      panel.cancelTransform()
      panel.fadeOut()
    }
    panels = []
    focused = nil
    isHidden = false
    return closed
  }

  /// 撤销「关闭全部钉图」：还是原来那几扇窗口，位置、大小、透明度、认出来的字、谁压着谁都在。原来藏着的也露出来（不然看不出放回来了）
  func restore(_ closed: Closed) {
    guard Feature.screenshot.isOn else { return }  // 同 pin：功能刚关掉
    if isHidden { toggleHidden() }
    Log.screenshot.info("放回关掉的钉图（\(closed.panels.count) 张）")
    panels += closed.panels
    for panel in closed.panels { panel.reappear() }
  }

  /// 没有钉图时不动（快捷键随时按得到；翻成「藏着」的话菜单里就写错了）
  /// 隐藏全部优先于专注，恢复时仍保持用户选择的专注对象。
  func toggleHidden() {
    guard !panels.isEmpty else { return }
    sortByStacking()
    isHidden.toggle()
    Log.screenshot.info(isHidden ? "钉图藏起" : "钉图露出")
    syncVisibility()
  }

  /// 专注只隐藏其他钉图；关闭或退出专注后恢复仍存在的图片。
  func toggleFocus(_ panel: PinPanel) {
    guard panels.contains(where: { $0 === panel }) else { return }
    focused = focused === panel ? nil : panel
    LocalLog.capture.notice("钉图专注变化 focused=\(self.focused?.windowNumber ?? -1) hidden=\(self.isHidden)")
    syncVisibility()
  }

  /// 编辑状态与收纳、专注统一协调，编辑关闭不能重新显示本应隐藏的图片。
  func setEditing(_ panel: PinPanel, _ editing: Bool) {
    guard panels.contains(where: { $0 === panel }) else { return }
    panel.isEditing = editing
    syncVisibility()
  }

  /// 只调整可见性，不激活应用或改变图片内容。
  private func syncVisibility() {
    for panel in panels {
      let show = !isHidden && !panel.isEditing && (focused == nil || focused === panel)
      if show, !panel.isVisible {
        panel.orderFrontRegardless()
      } else if !show, panel.isVisible {
        panel.orderOut(nil)
      }
    }
  }


  private func sortByStacking() {
    // orderedIndex 不认 NSPanel，照窗口编号认。对不齐就不动：宁可叠放乱，不能少一张
    let front = (NSWindow.windowNumbers(options: .allSpaces) ?? []).compactMap { number in
      panels.first { $0.windowNumber == number.intValue }
    }
    if front.count == panels.count { panels = front.reversed() }
  }
}

// MARK: 钉住剪贴板里的图（第二轮体检 F1）

extension PinBoard {
  /// 剪贴板里要钉的图在哪
  nonisolated enum Source: Equatable, Sendable {
    /// 剪贴板上的图片数据（PNG、TIFF、JPEG、HEIC…，排在最前的那一种）
    case data(Data)
    /// 从访达复制的图片文件
    case file(URL)
  }

  /// 取出剪贴板里要钉的图（只读：不写剪贴板、不记历史；单测传临时的具名剪贴板）。有文件就只看文件，取第一个是图片的
  /// （按扩展名：png、jpg、heic、gif…）——访达复制文件时还会放一份文件图标的 TIFF，不能钉成图标，所以非图片文件就是没有；
  /// 没有文件才取第一种图片数据（网页「拷贝图像」常连着网址、HTML 一起放，带着文字也照样取图）。文字、色值、空 → nil
  static func clipboardImage(in pasteboard: NSPasteboard = .general) -> Source? {
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
      !files.isEmpty
    {
      let image = files.first {
        UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true
      }
      return image.map(Source.file)
    }
    let type = pasteboard.types?.first { UTType($0.rawValue)?.conforms(to: .image) == true }
    return type.flatMap { pasteboard.data(forType: $0) }.map(Source.data)
  }

  /// 剪贴板里要钉的文字（issue #4）：没有图片时才轮到它（AppDelegate 先问 clipboardImage）。有文件就不算（访达复制文件时
  /// 字符串是文件名）；密码管理器标了 ConcealedType 的不钉（不把密码明着摆在屏幕上，同剪贴板历史不记它）。
  /// 收拾同 pinnableText
  static func clipboardText(in pasteboard: NSPasteboard = .general) -> String? {
    let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
    if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: options),
      !files.isEmpty
    {
      return nil
    }
    guard pasteboard.types?.contains(.init("org.nspasteboard.ConcealedType")) != true else {
      return nil
    }
    return pasteboard.string(forType: .string).flatMap(pinnableText)
  }

  /// 要钉的文字（纯函数；剪贴板、剪贴板历史里的文字条目共用）：首尾的空行去掉，行首的缩进留着；只有空白 → nil
  nonisolated static func pinnableText(_ raw: String) -> String? {
    let text = raw.trimmingCharacters(in: .newlines)
    return text.allSatisfy(\.isWhitespace) ? nil : text
  }

  /// 文字卡片最大多大（点）：宽 560、不超过可见区的六成；高到可见区的八成（clipboardFrame 超过八成才缩，卡片不会被缩小）
  static func textCardLimit(visible: CGRect) -> CGSize {
    CGSize(width: min(560, visible.width * 0.6), height: visible.height * 0.8)
  }

  /// 把文字排成一张卡片图（issue #4）：15 pt 系统字、行距 3.5（同翻译的阅读字号）、四周 12，底和字是系统的文本底色 / 文本色，
  /// 按 appearance 定深浅（钉的那一刻；之后换深浅色不跟，钉图本来就是一张图）。宽按最长的那行、超过 limit 折行；
  /// 高超过 limit 的截掉，最后一行末尾「…」。scale = 屏幕倍率（像素 ÷ 它 = 点，同钉图）。圆角由钉图自己裁。
  /// ponytail: 只排纯文字（不读 RTF / HTML 的格式、不认色值）；正文先截到 2 万字再排，几屏长的文字只钉得下开头
  static func textCard(
    _ text: String, scale: CGFloat, limit: CGSize, appearance: NSAppearance
  ) -> CGImage? {
    let padding: CGFloat = 12
    let font = NSFont.systemFont(ofSize: 15)
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = 3.5
    let string = NSAttributedString(
      string: String(text.prefix(20_000)),
      attributes: [.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.textColor])
    let inner = CGSize(width: limit.width - padding * 2, height: limit.height - padding * 2)
    let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    let fitted = string.boundingRect(
      with: CGSize(width: inner.width, height: .greatestFiniteMagnitude), options: options)
    // 放不下就截到整行（行高 = 字体行高 + 行距），最后一行由 truncatesLastVisibleLine 补「…」
    let line = NSLayoutManager().defaultLineHeight(for: font) + paragraph.lineSpacing
    let height =
      fitted.height <= inner.height ? fitted.height : (inner.height / line).rounded(.down) * line
    let size = CGSize(
      width: ceil(min(fitted.width, inner.width)) + padding * 2, height: ceil(height) + padding * 2)
    let (width, pixelHeight) = (Int(size.width * scale), Int(size.height * scale))
    guard width > 0, pixelHeight > 0,
      let context = CGContext(
        data: nil, width: width, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
          | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    // 翻转成左上角原点，文字从上往下排
    context.translateBy(x: 0, y: CGFloat(pixelHeight))
    context.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    appearance.performAsCurrentDrawingAppearance {
      NSColor.textBackgroundColor.setFill()
      CGRect(origin: .zero, size: size).fill()
      string.draw(
        with: CGRect(x: padding, y: padding, width: inner.width, height: ceil(height)),
        options: options.union(.truncatesLastVisibleLine))
    }
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()
  }

  /// 解码（mac-native §3 @concurrent 第 1 类）：缩略图接口按原尺寸整张解码，顺带按 EXIF 方向转正；GIF 取第一帧。
  /// 解不出来（文件没了、ImageIO 不认的格式如 SVG）是 nil
  @concurrent nonisolated static func decode(_ source: Source) async -> CGImage? {
    let image =
      switch source {
      case .data(let data): CGImageSourceCreateWithData(data as CFData, nil)
      case .file(let url): CGImageSourceCreateWithURL(url as CFURL, nil)
      }
    guard let image,
      let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
    else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: decodedSide(width: width, height: height),
    ]
    return CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary)
  }

  /// 解码出来的长边（纯函数）：超过 ImageStore.maxPixels（约 8K × 5K，剪贴板记图的上限）的等比缩到它以内——钉图本来就
  /// 缩在屏幕 80% 以内，上亿像素的全景图整张解码要几百 MB、钉着就一直占着。
  /// ponytail: 这样缩过的钉图拷贝 / 存储出来的也是缩过的那张，要原图就从文件拿
  nonisolated static func decodedSide(width: Int, height: Int) -> Int {
    let fit = min(1, (Double(ImageStore.maxPixels) / Double(width * height)).squareRoot())
    return Int(Double(max(width, height)) * fit)
  }

  /// 钉在哪（纯函数）：同剪贴板面板「钉到屏幕」（ClipboardPanelModel.pinFrame：可见区中央、超过 80% 等比缩小），
  /// 第几张取「从中央往右下数第一个空格」——已有钉图的中心落在那一格上（±1 点）就往下一格，连按几次依次错开 24 点。
  /// 不按钉图总数排：截图原地钉的、别的屏上的、拖走了的不占格，不该把新的一张挤离中央（按总数排的话钉图一多就一路错到
  /// 屏幕外）；关掉、挪走一张就让出它那一格
  static func clipboardFrame(
    pixels: CGSize, scale: CGFloat, visible: CGRect, pinned: [CGRect]
  ) -> CGRect {
    func slot(_ index: Int) -> CGRect {
      ClipboardPanelModel.pinFrame(pixels: pixels, scale: scale, visible: visible, index: index)
    }
    var index = 0
    while pinned.contains(where: {
      abs($0.midX - slot(index).midX) <= 1 && abs($0.midY - slot(index).midY) <= 1
    }) {
      index += 1
    }
    return slot(index)
  }

  /// 钉回当初框的那一块（纯函数）：大小按图的宽高比重算——选区宽，太高的等比缩到可见区高度的 90%，顶边对齐选区、
  /// 底边不出可见区。截图的图和选区同比例，照原样；长截图记的是选区（比图矮得多），直接拿它当窗口大小会被压扁。
  /// 常驻缩略图钉长截图、截图历史 / 晾衣绳钉回去都走它
  static func restoredFrame(pixels: CGSize, source: CGRect, visible: CGRect) -> CGRect {
    let aspect = pixels.height / max(pixels.width, 1)
    var size = CGSize(width: source.width, height: source.width * aspect)
    if size.height > visible.height * 0.9 {
      size = CGSize(width: visible.height * 0.9 / aspect, height: visible.height * 0.9)
    }
    return CGRect(
      x: source.minX, y: max(source.maxY - size.height, visible.minY), width: size.width,
      height: size.height)
  }

  /// 历史里的一条钉到哪（纯函数，第四轮体检 E3）：当初那一块还在某块屏上就钉回去（restoredFrame，按那块屏的可见区）；
  /// 没记位置（老条目）、或那块屏已经拔掉（和现在哪块屏都不相交）就钉在 fallback 可见区的中央（clipboardFrame）。
  /// screens：每块屏的 frame 和 visibleFrame
  static func historyFrame(
    pixels: CGSize, scale: CGFloat, source: CGRect?, screens: [(frame: CGRect, visible: CGRect)],
    fallback: CGRect, pinned: [CGRect]
  ) -> CGRect {
    guard let source, let screen = screens.first(where: { $0.frame.intersects(source) }) else {
      return clipboardFrame(pixels: pixels, scale: scale, visible: fallback, pinned: pinned)
    }
    return restoredFrame(pixels: pixels, source: source, visible: screen.visible)
  }
}

/// 一张钉图。无边框窗口默认当不了 key（收不到 Esc / ⌘C），所以要子类化
final class PinPanel: NSPanel {
  private(set) var original: CGImage
  private let sourceImage: CGImage
  private(set) var isTransforming = false
  private var transformTask: Task<Void, Never>?
  private var transformUndo: [ImageTransform.Action] = []
  private var transformRedo: [ImageTransform.Action] = []
  var canUndoTransform: Bool { !transformUndo.isEmpty }
  var canRedoTransform: Bool { !transformRedo.isEmpty }
  var onProblem: (String) -> Void = { Island.announce("\($0)") }
  let editingScale: CGFloat
  /// 输出沿用钉上时的显示倍率，与查看取景和编辑坐标倍率分别保存。
  let outputScale: CGFloat
  private(set) var annotations: [Annotation]
  private(set) var isMiniature = false
  private(set) var isLocked = false
  var isEditing = false {
    didSet {
      if isEditing {
        setOpaquePreview(false)
        textSelection?.stop()
      }
    }
  }
  var textSelection: PinTextSelection? { (contentView as? PinView)?.textSelection }
  var selectedText: String? { textSelection?.selectedText }

  private func resetScrollAnchor() { (contentView as? PinView)?.resetScrollAnchor() }

  func prepareText() async {
    (contentView as? PinView)?.prepareAutomaticText()
    await textSelection?.waitUntilAnalyzed()
  }
  private var expandedFrame: CGRect?

  /// 保留原图与可编辑标注，显示与输出仍使用合成图。
  init(
    image: CGImage, frame: CGRect, board: PinBoard, original: CGImage? = nil,
    annotations: [Annotation] = [], scale: CGFloat? = nil, window: Bool = false,
    windowTransform: CGAffineTransform = .identity
  ) {
    self.original = original ?? image
    sourceImage = original ?? image
    self.annotations = annotations
    outputScale = CGFloat(image.width) / max(frame.width, 1)
    editingScale = scale ?? outputScale
    // styleMask 必须在 init 里一次写全：.nonactivatingPanel 初始化后再加不生效
    super.init(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    level = .floating
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    // 透明窗口 + 圆角内容：系统阴影按内容形状算（改尺寸后 invalidateShadow）
    isOpaque = false
    backgroundColor = .clear
    hasShadow = !window
    animationBehavior = .none
    let margins = window ? ImageTransform.margins(WindowShot.margins, through: windowTransform) : nil
    let view = PinView(image: image, size: frame.size, board: board, windowMargins: margins)
    contentView = view
    initialFirstResponder = view
    setFrame(frame, display: false)
  }

  /// 锁定只防止误操作，右键、复制、解锁和明确关闭入口始终保留。
  func setLocked(_ locked: Bool) {
    guard locked != isLocked else { return }
    if isTransforming { cancelTransform(reason: "lock") }
    finishPopIn()
    isLocked = locked
    (contentView as? PinView)?.lockChanged()
    LocalLog.capture.notice("钉图锁定变化 window=\(self.windowNumber) locked=\(locked)")
    Island.announce(locked ? "钉图已锁定，可从右键菜单或 ⌘L 解锁" : "钉图已解锁")
  }

  /// 小卡片固定为 96×64 点，展开时恢复先前大小，并以当前位置的左上角为锚点。
  func setMiniature(_ miniature: Bool) {
    guard !isLocked, miniature != isMiniature else { return }
    finishPopIn()
    resetScrollAnchor()
    isMiniature = miniature
    if miniature { textSelection?.stop() }
    if miniature {
      expandedFrame = frame
      setFrame(CGRect(x: frame.minX, y: frame.maxY - 64, width: 96, height: 64), display: true)
    } else if let expandedFrame {
      let visible = NSScreen.screens.first { $0.frame.intersects(frame) }?.visibleFrame
      setFrame(
        Self.restoredMiniature(frame, size: expandedFrame.size, within: visible), display: true)
      self.expandedFrame = nil
    }
    contentView?.needsDisplay = true
    invalidateShadow()
    LocalLog.capture.notice("钉图收纳变化 window=\(self.windowNumber) miniature=\(miniature)")
  }

  /// 展开时夹回所在屏幕，屏外测试没有匹配屏幕时保持屏外位置。
  static func restoredMiniature(_ miniature: CGRect, size: CGSize, within visible: CGRect?)
    -> CGRect
  {
    var result = CGRect(
      x: miniature.minX, y: miniature.maxY - size.height, width: size.width, height: size.height)
    if let visible {
      result.origin.x = min(
        max(result.minX, visible.minX), max(visible.minX, visible.maxX - result.width))
      result.origin.y = min(
        max(result.minY, visible.minY), max(visible.minY, visible.maxY - result.height))
    }
    return result
  }

  /// 应用标注时只更新当前钉图，不新建副本，也不改动当前窗口位置。
  func applyEdits(
    image: CGImage, annotations: [Annotation], base: CGImage? = nil, cropped: Bool = false,
    transform: CGAffineTransform = .identity
  ) {
    if let base {
      original = base
      transformUndo = []
      transformRedo = []
    }
    self.annotations = annotations
    let view = contentView as? PinView
    if cropped {
      hasShadow = true
      view?.clearWindowShape()
    } else {
      view?.transformWindowMargins(through: transform)
    }
    replaceTransformedImage(image)
  }

  /// 原图与成品后台同向变换；撤销只存操作，避免保留一串大位图。
  func transform(_ action: ImageTransform.Action, replay: Int = 0) {
    guard !isLocked, !isTransforming, !isEditing, let composed = image else { return }
    setMiniature(false)
    finishPopIn()
    setOpaquePreview(false)
    textSelection?.stop()
    isTransforming = true
    let base = original
    let size = CGSize(
      width: CGFloat(base.width) / editingScale, height: CGFloat(base.height) / editingScale)
    let operation = UUID().uuidString
    LocalLog.capture.notice(
      "钉图变换开始 operation=\(operation, privacy: .public) action=\(action.rawValue, privacy: .public)")
    transformTask = Task { [weak self] in
      do {
        let changedBase = try await ImageTransform.image(base, action: action)
        let changed =
          composed === base ? changedBase : try await ImageTransform.image(composed, action: action)
        guard !Task.isCancelled, let self else { return }
        original = changedBase
        annotations = annotations.map { $0.transformed(action, size: size) }
        if replay < 0, let previous = transformUndo.popLast() {
          transformRedo.append(previous)
        } else if replay > 0, let next = transformRedo.popLast() {
          transformUndo.append(next)
        } else {
          transformUndo.append(action)
          transformRedo = []
          if transformUndo.count > 100 { transformUndo.removeFirst() }
        }
        (contentView as? PinView)?.transformWindowMargins(
          through: ImageTransform.mapping(action, size: size))
        replaceTransformedImage(changed, resetView: true)
        isTransforming = false
        LocalLog.capture.notice("钉图变换完成 operation=\(operation, privacy: .public)")
      } catch {
        guard !Task.isCancelled, let self else { return }
        isTransforming = false
        LocalLog.capture.error(
          "钉图变换失败 operation=\(operation, privacy: .public) cause=\(String(reflecting: error), privacy: .public)"
        )
        onProblem(error.localizedDescription)
      }
    }
  }

  /// 逆操作恢复方向和标注，不改变原图来源或把标注烘焙进底图。
  func undoTransform() {
    if let action = transformUndo.last { transform(action.inverse, replay: -1) }
  }

  /// 重新采用被撤销的操作。
  func redoTransform() { if let action = transformRedo.last { transform(action, replay: 1) } }

  /// 关闭后旧任务不能重新改动已收起的窗口。
  func cancelTransform(reason: String = "close") {
    if isTransforming {
      LocalLog.capture.notice("钉图变换取消 window=\(self.windowNumber) stage=\(reason, privacy: .public)")
    }
    transformTask?.cancel()
    transformTask = nil
    isTransforming = false
  }

  /// 保持当前查看倍率和中心，方向变化后按所在屏幕夹回可见范围。
  private func replaceTransformedImage(_ image: CGImage, resetView: Bool = false) {
    let old = self.image ?? image
    let oldFrame = frame
    let size = CGSize(
      width: oldFrame.width * CGFloat(image.width) / CGFloat(old.width),
      height: oldFrame.height * CGFloat(image.height) / CGFloat(old.height))
    (contentView as? PinView)?.replaceImage(image, resetView: resetView)
    if size != oldFrame.size {
      let desired = CGRect(
        x: oldFrame.midX - size.width / 2, y: oldFrame.midY - size.height / 2, width: size.width,
        height: size.height)
      let screen = NSScreen.screens.first { $0.frame.intersects(oldFrame) }?.visibleFrame
      setFrame(Self.restoredMiniature(desired, size: size, within: screen), display: true)
    }
    (contentView as? PinView)?.placeControls()
    invalidateShadow()
  }

  /// 当前合成图供编辑完成后的完整性验证与输出使用。
  var image: CGImage? { (contentView as? PinView)?.image }

  /// 先处理本窗口的空格预览，再把选字事件交给文字层。
  override func sendEvent(_ event: NSEvent) {
    if handleOpaquePreviewKey(event, ownsKeyboard: isKeyWindow) { return }
    if let view = contentView as? PinView, view.interceptTextEvent(event) { return }
    super.sendEvent(event)
  }

  /// 失去键盘后可能收不到松键，先恢复设定透明度。
  override func resignKey() {
    setOpaquePreview(false)
    super.resignKey()
  }

  /// 隐藏或调出专注的其它钉图后，保留设定透明度。
  override func orderOut(_ sender: Any?) {
    setOpaquePreview(false)
    resetScrollAnchor()
    super.orderOut(sender)
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  /// 滚轮缩放用的增量（点，乘 0.01 再取 e 的幂）：触控板、妙控鼠标给的像素增量照用；滚轮给的是行，一行算 8 点。平滑滚动
  /// （Kitty 的插件或别的工具）把一格滚轮换成一串像素增量、一行约 40 点（ScrollSmoothing.Settings.pointsPerLine 的 100%），
  /// 这种没有手势阶段（触控板、妙控鼠标的总带着开始 / 变化 / 结束或惯性）：按一行 8 点折回来，不然一格放大约 50%（不开时约 8%，issue #37）
  static func zoomDelta(_ deltaY: CGFloat, precise: Bool, phased: Bool) -> CGFloat {
    guard precise else { return deltaY * 8 }
    return phased ? deltaY : deltaY * 8 / 40
  }

  /// 一下滚动拿来做什么（纯函数，2026-11-24 拍板）
  enum ScrollUse: Equatable {
    /// 缩放：zoomDelta 折算过的点（一行 8 点），乘 0.01 再取 e 的幂
    case zoom(CGFloat)
    /// 调透明度：加多少（一行 5%，同一个折算）
    case opacity(CGFloat)
    /// 不管
    case none
  }

  /// 按着 ⌘ = 调透明度（滚轮、触控板、妙控鼠标都算；惯性不调——甩一下就从 100% 掉到 10%）；触控板（带手势阶段、不是妙控鼠标）
  /// 不缩放——系统里两指滑是滚动，缩放交给捏合；滚轮、平滑滚动换出来的滚轮、妙控鼠标（没有捏合）缩放。
  /// command 由调用方按这一下手势开始时定（中途松开 ⌘ 不换用途）。phased、momentum 是手指滑出来的才算：鼠标工具给滚轮
  /// 加上的手势阶段由调用方按发送设备去掉（PinView.device(of:)），和没有阶段的平滑滚动走同一条
  static func scrollUse(
    _ deltaY: CGFloat, precise: Bool, phased: Bool, momentum: Bool, command: Bool,
    magicMouse: Bool
  ) -> ScrollUse {
    let delta = zoomDelta(deltaY, precise: precise, phased: phased)
    if command { return momentum ? .none : .opacity(delta * 0.05 / 8) }
    return phased && !magicMouse ? .none : .zoom(delta)
  }

  /// 指针按在哪条边（离边 6 点以内）、哪个角（两条边都在 12 点以内：圆角让角上空了一块，要大一点才抓得住），都不在是 nil
  /// = 挪动。很小的钉图各边最多占四分之一，中间一半总留给挪动（纯函数）
  static func resizeHandle(at point: CGPoint, in rect: CGRect) -> RegionSelector.Handle? {
    let most = min(rect.width, rect.height) / 4
    func handle(_ inner: CGFloat) -> RegionSelector.Handle? {
      RegionSelector.handle(at: point, in: rect, tolerance: 4, inner: min(inner, most))
    }
    if let near = handle(12), [.bottomLeft, .bottomRight, .topRight, .topLeft].contains(near) {
      return near
    }
    return handle(6)
  }

  /// 把 handle 那条边 / 那个角拖到 point：缩放几倍、哪一点不动（对边的中点 / 对角）。拖角取对角线上离指针最近的那一点；
  /// 拖过了头（越过不动的那一点）给很小的正数，由缩放夹到最小（纯函数）
  static func resize(_ handle: RegionSelector.Handle, of rect: CGRect, to point: CGPoint)
    -> (factor: CGFloat, anchor: CGPoint)
  {
    let held = handle.point(in: rect)
    let anchor = CGPoint(x: 2 * rect.midX - held.x, y: 2 * rect.midY - held.y)
    let (dx, dy) = (held.x - anchor.x, held.y - anchor.y)
    let along = (point.x - anchor.x) * dx + (point.y - anchor.y) * dy
    return (max(along / (dx * dx + dy * dy), 0.001), anchor)
  }

  /// 拖着时钉图此刻在哪（纯函数）：拖动是窗口服务器挪的窗口，这期间 window.frame 约 0.1 秒才跟上一次（2026-12-24 屏上探针），
  /// 照它缩放钉图会跳回老地方。grip = 指针离钉图左下角多远，nil = 没拖着、frame 就是准的
  static func dragged(_ frame: CGRect, grip: CGPoint?, mouse: CGPoint) -> CGRect {
    guard let grip else { return frame }
    return CGRect(
      origin: CGPoint(x: mouse.x - grip.x, y: mouse.y - grip.y), size: frame.size)
  }

  /// 长截图让位时暂用整窗透明度，平时只改变图片层。
  var opacity: CGFloat = 1 {
    didSet { if !isSuspended { updatePictureOpacity() } }
  }
  static let opacityPercentRange = 10...100
  var opacityPercent: Int { Int((opacity * 100).rounded()) }
  private(set) var showsOpaquePreview = false
  /// 长截图期间让开着（B40）
  private(set) var isSuspended = false

  /// 只接当前窗口的无修饰空格。松键恢复，自动重复不能在切回窗口时重启全亮。
  func handleOpaquePreviewKey(_ event: NSEvent, ownsKeyboard: Bool) -> Bool {
    guard event.type == .keyDown || event.type == .keyUp, event.keyCode == kVK_Space else {
      return false
    }
    if event.type == .keyUp {
      guard showsOpaquePreview else { return false }
      setOpaquePreview(false)
      return true
    }
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    guard ownsKeyboard, flags.isEmpty, !isSuspended, !isEditing, !isTransforming, !isClosing
    else { return false }
    if !event.isARepeat { setOpaquePreview(true) }
    return true
  }

  /// 临时全亮只改变有效合成透明度，保持原设定及旁白状态。
  private func setOpaquePreview(_ showing: Bool) {
    guard showing != showsOpaquePreview else { return }
    showsOpaquePreview = showing
    updatePictureOpacity()
    if let contentView { NSAccessibility.post(element: contentView, notification: .valueChanged) }
  }

  /// 滑块和滚动共用整数百分比及取值范围，改变时同步旁白值。
  @discardableResult func setOpacityPercent(_ percent: Int) -> Bool {
    let range = Self.opacityPercentRange
    let next = CGFloat(min(max(percent, range.lowerBound), range.upperBound)) / 100
    guard next != opacity else { return false }
    opacity = next
    if let contentView { NSAccessibility.post(element: contentView, notification: .valueChanged) }
    return true
  }

  /// 在单独的图片层应用浏览透明度，保留按钮和 HUD 的原本对比度。
  private func updatePictureOpacity() {
    (contentView as? PinView)?.setPictureOpacity(isSuspended || showsOpaquePreview ? 1 : opacity)
  }

  func suspend() {
    guard !isSuspended else { return }
    finishPopIn()
    isSuspended = true
    setOpaquePreview(false)
    resetScrollAnchor()
    ignoresMouseEvents = true
    updatePictureOpacity()
    alphaValue = min(opacity, 0.3)
  }

  func resume() {
    guard isSuspended else { return }
    isSuspended = false
    ignoresMouseEvents = false
    updatePictureOpacity()
    alphaValue = 1
  }

  /// 钉上的回弹：终点（原位）、开始时间、逐帧驱动
  private var popping: (target: NSRect, began: CFTimeInterval)?
  private var popLink: CADisplayLink?
  /// 规则写的是 spring(0.35, 0.3)，§4 规定 bounce ≤ 0.25，按 pop 的上限取 0.25
  private static let popSpring = Spring(duration: 0.35, bounce: 0.25)

  /// 钉上：窗口从 1.04 倍（以中心为准）弹簧回到原位，同时 0.12 s 淡入。窗口帧动画只支持贝塞尔、实测冲不过头
  /// 也不认时长（同 OverlayPanel.squeezeIn），所以跟着显示器刷新逐帧按 SwiftUI Spring 算帧；不给内容图层放大
  /// （会被窗口边裁掉圆角）。减弱动态效果时只淡入；超过半屏的钉图也只淡入：几乎整屏的透明窗口逐帧改尺寸，窗口服务器
  /// 每帧都要重新分配几十 MB 的缓冲、按透明度重算阴影（ponytail: 大钉图没有回弹，要的话改成窗口定在 1.04 倍、只缩内容图层）
  func popIn() {
    let target = frame
    alphaValue = 0
    orderFrontRegardless()
    let reduced = Style.reduceMotion
    NSAnimationContext.runAnimationGroup { context in
      // 减弱动态效果时 pop 退成 0.2 s easeInOut 淡入（§7）
      context.duration = reduced ? Style.Beat.reduced : Style.fadeIn
      context.timingFunction = CAMediaTimingFunction(name: reduced ? .easeInEaseOut : .easeOut)
      animator().alphaValue = 1
    }
    let area = (self.screen ?? NSScreen.main)?.frame.size ?? .zero
    guard !reduced, target.width * target.height <= area.width * area.height / 2,
      let link = contentView?.displayLink(target: self, selector: #selector(stepPop))
    else { return }
    popping = (target, CACurrentMediaTime())
    setFrame(Self.scaled(target, by: 1.04), display: true)
    // 逐帧改窗口尺寸同 OverlayPanel.squeezeIn，一样最高 60 Hz（120 Hz 屏上 8.3 ms 一帧跟不上）
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    link.add(to: .main, forMode: .common)
    popLink = link
  }

  @objc private func stepPop(_ link: CADisplayLink) {
    guard let popping else { return finishPopIn() }
    let time = CACurrentMediaTime() - popping.began
    guard time < Self.popSpring.settlingDuration(target: 1.0, epsilon: 0.002) else {
      return finishPopIn()
    }
    let progress = Self.popSpring.value(target: 1.0, time: time)
    setFrame(Self.scaled(popping.target, by: 1.04 - 0.04 * progress), display: true)
  }

  /// 回弹停在原位：放完、用户开始拖动 / 缩放、关闭时都走这里（不然下一帧又把窗口按回去）
  func finishPopIn() {
    popLink?.invalidate()
    popLink = nil
    guard let target = popping?.target else { return }
    popping = nil
    setFrame(target, display: true)
    invalidateShadow()
  }

  /// 以中心为准缩放
  private static func scaled(_ rect: NSRect, by scale: CGFloat) -> NSRect {
    rect.insetBy(dx: rect.width * (1 - scale) / 2, dy: rect.height * (1 - scale) / 2)
  }

  func hide() {
    (contentView as? PinView)?.endHover()
    orderOut(nil)
  }

  /// 正在关（淡出中）：放回来以后，那次淡出收尾不再收窗口
  fileprivate private(set) var isClosing = false

  /// 关掉以后又放回来（PinBoard.restore）：收拾掉关闭动画、长截图让开的样子，淡入
  func reappear() {
    isClosing = false
    contentView?.layer?.removeAnimation(forKey: "close")
    (contentView as? PinView)?.endHover()
    isSuspended = false
    ignoresMouseEvents = false
    orderFrontRegardless()
    updatePictureOpacity()
    alphaValue = 1
  }

  /// 关闭：内容缩到 0.92（以中心为准）并淡出 0.16 s，完了再收窗口
  func fadeOut() {
    isClosing = true
    setOpaquePreview(false)
    (contentView as? PinView)?.willClose()
    finishPopIn()
    if !Style.reduceMotion, let layer = contentView?.layer {
      let size = layer.bounds.size
      let shrink = CABasicAnimation(keyPath: "transform")
      shrink.fromValue = CATransform3DIdentity
      shrink.toValue = CATransform3DConcat(
        CATransform3DConcat(
          CATransform3DMakeTranslation(-size.width / 2, -size.height / 2, 0),
          CATransform3DMakeScale(0.92, 0.92, 1)),
        CATransform3DMakeTranslation(size.width / 2, size.height / 2, 0))
      shrink.duration = Style.Beat.pinClose
      shrink.timingFunction = CAMediaTimingFunction(name: .easeIn)
      shrink.fillMode = .forwards
      shrink.isRemovedOnCompletion = false
      layer.add(shrink, forKey: "close")
    }
    NSAnimationContext.runAnimationGroup { context in
      context.duration = Style.Beat.pinClose
      context.timingFunction = CAMediaTimingFunction(name: .easeIn)
      animator().alphaValue = 0
    } completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.isClosing else { return }
        self.orderOut(nil)
      }
    }
  }

  /// 截图可能盖到菜单栏：原位置出现，别被挪下来
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    frameRect
  }
}

private final class PinView: NSView {
  private(set) var image: CGImage
  private let picture = CALayer()
  let textSelection = PinTextSelection(frame: .zero)
  private var localZoom = PinZoom()
  private var panStart: (point: CGPoint, center: CGPoint)?
  /// 钉上时的大小（点）：缩放的基准
  private var originalSize: CGSize
  private unowned let board: PinBoard

  /// 悬停后右上角的圆钮（缩小、放大、透明度、关闭）：15 就是按钮栈，macOS 26 是包着它的玻璃容器（两块相邻的玻璃共用取样）
  private let controls: NSView
  private let buttonStack = NSStackView()
  /// 缩小、放大两颗（2026-12-11 用户要的）：钉图窄到放不下四颗时藏起来，只留透明度、关闭（placeControls）
  private var zoomButtons: [NSView] = []
  /// 四颗圆钮放得下的最窄宽度：4 × 22 + 3 × 6 的按钮栏，两边各让 6
  private static let zoomButtonsWidth: CGFloat = 5 * 22 + 4 * 6 + 12
  private var lockButton: NSButton?
  /// 中央百分比供缩放和透明度共用。
  private let percentageHUD = HUDBar(radius: Style.Radius.control, height: 26)
  private let percentageLabel = NSTextField(labelWithString: "")
  private var hovering = false
  /// 每次更新加一，只有最后一次操作负责淡出提示。
  private var percentageGeneration = 0
  private var windowMargins: NSEdgeInsets?
  private let shotRadius = CGFloat(UserDefaults.standard.double(forKey: Prefs.screenshotCornerRadius))

  init(image: CGImage, size: CGSize, board: PinBoard, windowMargins: NSEdgeInsets?) {
    self.image = image
    self.windowMargins = windowMargins
    originalSize = size
    self.board = board
    let buttons = buttonStack
    if #available(macOS 26, *) {
      let container = NSGlassEffectContainerView()  // spacing 0：不融合
      container.contentView = buttons
      buttons.autoresizingMask = [.width, .height]
      controls = container
    } else {
      controls = buttons
    }
    super.init(frame: CGRect(origin: .zero, size: size))
    wantsLayer = true
    picture.name = "pin-picture"
    picture.frame = bounds
    picture.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    layer?.insertSublayer(picture, at: 0)
    textSelection.frame = bounds
    textSelection.autoresizingMask = [.width, .height]
    textSelection.acceptsPoint = { [weak self] point in
      guard let self else { return false }
      return (self.controls.isHidden || !self.controls.frame.contains(point))
        && self.resizeHandle(at: point, NSEvent.modifierFlags) == nil
    }
    textSelection.onCopy = { [weak board] in board?.textOutput(.copy, $0) }
    textSelection.contextMenu = { [weak self] in self?.menu(for: $0) }
    textSelection.onState = { [weak self] in
      guard let self else { return }
      NSAccessibility.post(element: self, notification: .valueChanged)
    }
    addSubview(textSelection)
    let side = 22 - 2 * HUDBar.materialInset
    let opacity = circle(
      barButton(
        NSImage(systemSymbolName: "circle.lefthalf.filled", accessibilityDescription: "透明度")!,
        tip: "透明度", action: #selector(showOpacity(_:)), size: CGSize(width: side, height: side)))
    let locking = barButton(
      NSImage(systemSymbolName: "lock.open", accessibilityDescription: "锁定钉图")!,
      tip: "锁定钉图（⌘L）", action: #selector(toggleLock), size: CGSize(width: side, height: side))
    lockButton = locking
    let close = circle(
      barButton(
        NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭")!, tip: "关闭",
        action: #selector(close), size: CGSize(width: side, height: side)))
    let zoomOut = circle(
      barButton(
        NSImage(systemSymbolName: "minus", accessibilityDescription: String(localized: "缩小"))!,
        tip: String(localized: "缩小"), action: #selector(zoomOutFromButton),
        size: CGSize(width: side, height: side)))
    let zoomIn = circle(
      barButton(
        NSImage(systemSymbolName: "plus", accessibilityDescription: String(localized: "放大"))!,
        tip: String(localized: "放大"), action: #selector(zoomInFromButton),
        size: CGSize(width: side, height: side)))
    zoomButtons = [zoomOut, zoomIn]
    buttons.spacing = 6
    buttons.setViews([zoomOut, zoomIn, opacity, circle(locking), close], in: .trailing)
    // 圆钮贴右上角、各让 6，百分比在 showZoom 里居中；之后窗口改尺寸（回弹、缩放、原始大小）都靠掩码跟着走。
    // 别挪进 layout() 里摆（issue #6）：布局阶段改带 autoresizing 约束的子视图 frame 会让约束失效（layout() 的文档不许）；
    // super.layout() 又把它们吸到像素格上，居中落在半点时 1x 屏上吸到整点、再摆回半点，来回到 AppKit 抛异常闪退
    controls.frame.size = buttons.fittingSize
    placeControls()
    controls.autoresizingMask = [.minXMargin, .minYMargin]
    controls.alphaValue = 0
    controls.isHidden = true  // 看不见时也不能点到（点击不看透明度）
    addSubview(controls)
    // 和尺寸胶囊同一种小标签：SF Mono 12 semibold，字离两边一样远（量出来约 13）。内边距写 12 而不是尺寸胶囊的 8：
    // 那个 8 是到数字框的边，数字框里到字还有约 4.5；这里的标签框贴着字（写 8 的话字离边只有 9，比尺寸胶囊紧一截）
    percentageLabel.font = SizeField.font
    percentageLabel.textColor = Style.HUD.text
    percentageHUD.stack.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
    percentageHUD.install([percentageLabel])
    percentageHUD.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
    percentageHUD.isHidden = true
    addSubview(percentageHUD)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
        owner: self))
  }

  /// 22 pt HUD 圆钮（按钮边长 22 − 2 × HUDBar.materialInset：15 的材质内缩 0.5 → 21，26 的玻璃铺满 → 22）
  private func circle(_ button: NSButton) -> HUDBar {
    button.symbolConfiguration = .init(pointSize: 10, weight: .bold)
    button.contentTintColor = Style.HUD.text
    let bar = HUDBar(radius: 11, height: 22)
    bar.stack.edgeInsets = NSEdgeInsets()
    bar.install([button])
    bar.widthAnchor.constraint(equalToConstant: 22).isActive = true
    bar.heightAnchor.constraint(equalToConstant: 22).isActive = true
    return bar
  }

  override func mouseEntered(with event: NSEvent) {
    hovering = true
    showResizeCursor(resizeHandle(at: event.locationInWindow, event.modifierFlags))
    board.pinch.hover(self) { [weak self] factor in self?.touchpadPinch(factor) }
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(0.3))
      guard let self, self.hovering else { return }
      self.prepareAutomaticText()
      self.placeControls()
      // 钉图太小时不放按钮（会盖住图）
      guard self.bounds.width >= 90, self.bounds.height >= 34 else { return }
      self.controls.isHidden = false
      self.fade(self.controls, in: true)
    }
  }

  func prepareAutomaticText() {
    guard let panel, board.panels.contains(where: { $0 === panel }),
      !panel.isMiniature, !panel.isEditing, !panel.isTransforming, !textSelection.isManual
    else { return }
    guard UserDefaults.standard.bool(forKey: Prefs.pinSelectsText), ImageAnalyzer.isSupported else {
      if textSelection.isEnabled { textSelection.stop() }
      return
    }
    if textSelection.state == .off || textSelection.state == .failed {
      textSelection.open(image, manual: false)
    }
  }

  override func mouseExited(with event: NSEvent) {
    // 窗口在指针底下变大小（点放大、捏合）时 AppKit 偶尔报一下离开，指针其实还在这张钉图上、不动鼠标也不会再报进入——
    // 当真了圆钮就收了，要重新移进来（2026-12-12 用户：点两下放大圆钮就没了）。指针下面最上层还是它就不算离开
    if let window, window.frame.contains(NSEvent.mouseLocation),
      NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        == window.windowNumber
    {
      return
    }
    hovering = false
    if pull == nil { showResizeCursor(nil) }
    board.pinch.leave(self)
    fade(controls, in: false)
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(Style.fadeOut))
      guard let self, !self.hovering else { return }
      self.controls.isHidden = true
    }
  }

  /// 当成鼠标离开了：窗口收走时系统不一定报离开（按快捷键时指针可能正停在上面），不退订的话触控板捏合还在缩放一张看不见的钉图
  func endHover() {
    hovering = false
    showResizeCursor(nil)
    board.pinch.leave(self)
    controls.alphaValue = 0
    controls.isHidden = true
  }

  /// 要关了（圆钮留着，跟着整张一起淡）
  func willClose() {
    textSelection.stop()
    showResizeCursor(nil)
    board.pinch.leave(self)
  }

  private func fade(_ view: NSView, in show: Bool) {
    NSAnimationContext.runAnimationGroup { context in
      context.duration = show ? Style.fadeIn : Style.fadeOut
      view.animator().alphaValue = show ? 1 : 0
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var wantsUpdateLayer: Bool { true }

  /// 调滑块时直接更新合成层，不重建像素、文字选区或操作区。
  func setPictureOpacity(_ opacity: CGFloat) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    picture.opacity = Float(opacity)
    CATransaction.commit()
  }

  func clearWindowShape() { windowMargins = nil }

  func transformWindowMargins(through transform: CGAffineTransform) {
    if let windowMargins {
      self.windowMargins = ImageTransform.margins(windowMargins, through: transform)
    }
  }

  override func updateLayer() {
    let crop = RegionSelector.pixelRect(
      localZoom.viewport,
      viewSize: CGSize(width: 1, height: 1),
      imageSize: CGSize(width: image.width, height: image.height))
    let miniature = panel?.isMiniature == true
    textSelection.viewport =
      localZoom.isEnabled && !miniature
      ? localZoom.viewport : CGRect(x: 0, y: 0, width: 1, height: 1)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    picture.contentsScale = layer?.contentsScale ?? 1
    picture.contents = localZoom.isEnabled && !miniature ? image.cropping(to: crop) : image
    picture.contentsGravity = miniature ? .resizeAspect : .resize
    picture.backgroundColor = miniature ? Style.HUD.solidFill.cgColor : nil
    let zoom = originalSize.width > 0 ? bounds.width / originalSize.width : 1
    let usesWindowShape = windowMargins != nil && !miniature && !localZoom.isEnabled
    let radius = usesWindowShape ? 0 : max(Style.Radius.card, shotRadius * zoom)
    let curve: CALayerCornerCurve = shotRadius > 0 ? .circular : .continuous
    picture.cornerRadius = radius
    picture.cornerCurve = curve
    picture.borderWidth = usesWindowShape ? 0 : Style.HUD.strokeWidth
    picture.borderColor = NSColor.separatorColor.cgColor
    layer?.cornerRadius = radius
    layer?.cornerCurve = curve
    layer?.masksToBounds = !usesWindowShape
    CATransaction.commit()
  }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  private var panel: PinPanel? { window as? PinPanel }
  private var isFocused: Bool { panel.map { board.focused === $0 } ?? false }
  private var scale: CGFloat { CGFloat(image.width) / originalSize.width }

  override func mouseDown(with event: NSEvent) {
    resetScrollAnchor()
    guard panel?.isLocked != true, panel?.isTransforming != true else {
      window?.makeKey()
      return
    }
    second = event.clickCount == 2 ? event.locationInWindow : nil
    // 按下的那一点（全局）：不读 NSEvent.mouseLocation——那是此刻的指针，有选字层时按下送到得晚，指针已经走了一截，
    // 拖出来的边就一直差这一截（屏上探针 2026-12-25）
    let pressed = window?.convertPoint(toScreen: event.locationInWindow)
    panel?.finishPopIn()
    window?.makeKey()  // 点过之后 Esc、⌘C 才归它
    (press, grip, pull) = (nil, nil, nil)
    if localZoom.isEnabled, panel?.isMiniature != true, !event.modifierFlags.contains(.option) {
      panStart = (convert(event.locationInWindow, from: nil), localZoom.center)
      return
    }
    if let window, let pressed,
      let handle = resizeHandle(at: window.convertPoint(fromScreen: pressed), event.modifierFlags)
    {
      let held = handle.point(in: body(in: exactFrame(of: window)))
      pull = (handle, CGSize(width: held.x - pressed.x, height: held.y - pressed.y))
      return
    }
    press = window.map { (event, $0.frame) }
    grip = event.locationInWindow
  }

  /// 正拖着哪条边 / 哪个角，和按下时它离指针多远（按在边里面几点，拖起来不跳）
  private var pull: (handle: RegionSelector.Handle, offset: CGSize)?

  /// 图自己那一块（rect 是整扇窗口）：带阴影的窗口截图要去掉四周的阴影
  private func body(in rect: CGRect) -> CGRect {
    guard windowMargins != nil else { return rect }
    let (margins, zoom) = (WindowShot.margins, rect.width / originalSize.width)
    return CGRect(
      x: rect.minX + margins.left * zoom, y: rect.minY + margins.bottom * zoom,
      width: rect.width - (margins.left + margins.right) * zoom,
      height: rect.height - (margins.top + margins.bottom) * zoom)
  }

  /// 这一点（窗口坐标）按下是改大小吗：圆钮上不是；按住 ⌥ 在哪拖都是挪
  private func resizeHandle(at point: CGPoint, _ modifiers: NSEvent.ModifierFlags)
    -> RegionSelector.Handle?
  {
    guard panel?.isLocked != true, panel?.isMiniature != true, panel?.isTransforming != true,
      !localZoom.isEnabled, !modifiers.contains(.option), controls.isHidden || !controls.frame.contains(point) else {
      return nil
    }
    return PinPanel.resizeHandle(at: point, in: body(in: bounds))
  }

  override func mouseMoved(with event: NSEvent) {
    guard panel?.isClosing != true else { return }  // 淡出的那一会儿不再换：窗口收走时不一定报离开，光标没人还
    showResizeCursor(resizeHandle(at: event.locationInWindow, event.modifierFlags))
  }

  /// 边上、角上换成改大小的光标；离开时只还自己换过的（字上的归选字层）。钉图多半没点过、别的 App 在前台，这时系统不理
  /// 后台 App 换光标：指针在边上的这一会儿让它算数（2026-12-25 用户同意用私有接口）
  private func showResizeCursor(_ handle: RegionSelector.Handle?) {
    if let handle {
      // 每次都设：挨着的两张钉图，后一张先报进入、前一张才报离开（那时关掉了）
      WindowServer.setsCursorInBackground(true)
      NSCursor.frameResize(position: SelectionView.position(of: handle), directions: .all).set()
    } else if resizeCursorShown {
      NSCursor.arrow.set()
      WindowServer.setsCursorInBackground(false)
    }
    resizeCursorShown = handle != nil
  }
  private var resizeCursorShown = false

  /// 按下还没动的那一下和当时的帧：动了才交给系统拖——按下就交的话，按着不动拨滚轮缩放过的钉图一松手就跳回按下时的位置
  /// （窗口服务器按按下那一刻的偏移摆，2026-12-24 屏上探针）
  private var press: (event: NSEvent, frame: CGRect)?
  /// 按着时指针离钉图左下角多远（PinPanel.dragged）
  private var grip: CGPoint?

  /// 双击关掉：等松手、没拖开 3 点才算，这里记着第二下按在哪——触控板的拖移样式选了「轻点两下、第二下按住拖」时，拖的那一下
  /// 按下就是连击的第二下，按下就当双击的话钉图一挪、一拖边就关了（2026-12-25，对标排查 screenshot-A2）。
  /// 看按下时是第几下：按得久一点再松手，系统给松手那一下的连击数是 0
  private var second: CGPoint?

  override func mouseDragged(with event: NSEvent) {
    if let start = second {
      let point = event.locationInWindow
      guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
      second = nil
    }
    guard panel?.isLocked != true, panel?.isTransforming != true else { return }
    if let panStart {
      let point = convert(event.locationInWindow, from: nil)
      localZoom.pan(
        from: panStart.center,
        by: CGSize(width: point.x - panStart.point.x, height: point.y - panStart.point.y),
        viewSize: bounds.size)
      needsDisplay = true
      return
    }
    if let pull, let window {
      let mouse = NSEvent.mouseLocation
      let (factor, anchor) = PinPanel.resize(
        pull.handle, of: body(in: exactFrame(of: window)),
        to: CGPoint(x: mouse.x + pull.offset.width, y: mouse.y + pull.offset.height))
      return zoom(by: factor, at: anchor)
    }
    guard let window, let press else { return }
    self.press = nil
    // 没缩放过就从按下的那一点拖（先动的那几点也跟上）；缩放过的从现在这一点
    window.performDrag(with: window.frame == press.frame ? press.event : event)
  }

  override func mouseUp(with event: NSEvent) {
    panStart = nil
    let clicked = second != nil
    (press, grip, pull, second) = (nil, nil, nil, nil)
    if !hovering { showResizeCursor(nil) }  // 拖着时已经离开了：那时没还（mouseExited），这里补上
    if clicked { close() }
  }


  /// 锁定时结束已有拖动并更新可见解锁按钮，不改变窗口位置或激活前台。
  func lockChanged() {
    panStart = nil
    resetScrollAnchor()
    let locked = panel?.isLocked == true
    let title = locked ? "解锁钉图" : "锁定钉图"
    lockButton?.image = NSImage(
      systemSymbolName: locked ? "lock.fill" : "lock.open", accessibilityDescription: title)
    lockButton?.toolTip = title + "（⌘L）"
    lockButton?.setAccessibilityLabel(title)
    lockButton?.contentTintColor = locked ? Style.Shot.accent : Style.HUD.text
    NSAccessibility.post(element: self, notification: .valueChanged)
  }

  /// 更换合成图时保留查看倍率，下一次重画使用新内容。
  func replaceImage(_ image: CGImage, resetView: Bool = false) {
    textSelection.stop()
    resetScrollAnchor()
    self.image = image
    if let panel {
      originalSize = CGSize(
        width: CGFloat(image.width) / panel.outputScale,
        height: CGFloat(image.height) / panel.outputScale)
    }
    if resetView {
      localZoom = PinZoom()
      panStart = nil
    }
    needsDisplay = true
  }

  /// 这一下手势开始时按没按 ⌘：同一下的变化和惯性都照它（妙控鼠标按着 ⌘ 滑完马上松开，惯性不会接着缩放）
  private var gestureCommand = false

  /// 一次普通滚动的屏幕锚点及其在窗口内的归一化位置。
  private struct ScrollAnchor {
    let point: CGPoint
    let fraction: CGPoint
    var wheelTimestamp: TimeInterval?
  }
  private var fixesScrollEdge = false
  private var scrollAnchor: ScrollAnchor?

  func resetScrollAnchor() { scrollAnchor = nil }

  override func scrollWheel(with event: NSEvent) {
    let momentum = !event.momentumPhase.isEmpty
    let phased = !event.phase.isEmpty || momentum
    let device = phased ? Self.device(of: event) : .wheelMouse
    let fingers = device != .wheelMouse
    var command = event.modifierFlags.contains(.command)
    if phased {
      if !event.phase.isDisjoint(with: [.mayBegin, .began]) {
        gestureCommand = command
      } else {
        command = gestureCommand
      }
    }
    switch PinPanel.scrollUse(
      event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas, phased: fingers,
      momentum: fingers && momentum, command: command, magicMouse: device == .magicMouse)
    {
    case .zoom(let delta):
      // 妙控鼠标的零增量开始与结束事件也会建立或结束这一段的锚点。
      if delta != 0 || (fixesScrollEdge && phased && !localZoom.isEnabled) {
        zoom(by: exp(delta * 0.01), scrollEvent: event)
      }
    case .opacity(let delta):
      resetScrollAnchor()
      guard let panel, !panel.isSuspended, !panel.isEditing, !panel.isTransforming,
        delta.isFinite, delta != 0
      else { return }
      let previous = panel.opacityPercent
      panel.opacity = min(max(panel.opacity + delta, 0.1), 1)
      guard panel.opacityPercent != previous else { return }
      NSAccessibility.post(element: self, notification: .valueChanged)
      let title = String(localized: "透明度 \(panel.opacityPercent)%")
      let inset = percentageHUD.stack.edgeInsets
      let width = (title as NSString).size(withAttributes: [.font: SizeField.font]).width
      showPercentage(
        width + inset.left + inset.right + HUDBar.materialInset * 2 <= bounds.width
          ? title : "\(panel.opacityPercent)%",
        accessibilityLabel: title)
    case .none: resetScrollAnchor()
    }
  }

  /// 发送设备的编号 → 哪种设备（同一台只查一次 IOKit；认不出的记 nil；重连换编号，多一条）
  private static var devices: [Int64: ScrollTap.Device?] = [:]

  /// 带手势阶段的滚动是谁发的（同 ScrollTap：没公开的字段 87 + IOKit）。没有设备（0）的是鼠标工具拿滚轮换出来的：它们「模拟
  /// 触控板」时给滚轮加上开始 / 变化 / 结束和惯性（有的默认就开着），真的触控板、妙控鼠标都带着设备编号——算滚轮，照样缩放
  /// （2026-12-24 用户反馈；0.10.4 起当成触控板，滚轮怎么拨都不动）。
  /// ponytail: 远程控制软件、别的 App 转发过来的触控板滑动也没有设备编号，会缩放；建一块虚拟触控板来发滚动的工具认成触控板、
  /// 不缩放（要它另开设置），有人报再看事件上的记号
  private static func device(of event: NSEvent) -> ScrollTap.Device? {
    guard let field = ScrollTap.senderField, let cgEvent = event.cgEvent else { return nil }
    let sender = cgEvent.getIntegerValueField(field)
    guard sender != 0 else { return .wheelMouse }
    if let known = devices[sender] { return known }
    let found = ScrollTap.device(sender: sender)
    devices.updateValue(found, forKey: sender)
    return found
  }

  /// 首次滚动时把指针投影到最近边，松手后的惯性继续用同一个点。
  private func fixedAnchor(for event: NSEvent, in frame: CGRect) -> ScrollAnchor? {
    let phase = event.phase
    let momentum = event.momentumPhase
    if phase.contains(.cancelled) || momentum.contains(.cancelled) || phase.contains(.mayBegin) {
      scrollAnchor = nil
      return nil
    }
    let wheel = phase.isEmpty && momentum.isEmpty
    // 无手势阶段的鼠标滚轮以相邻事件的间隔划分，连续拨动不跳边。
    let previousTick = scrollAnchor?.wheelTimestamp
    let continuesWheel = previousTick.map { (0...0.25).contains(event.timestamp - $0) } ?? false
    if phase.contains(.began) || (wheel && !continuesWheel) || (!wheel && previousTick != nil) {
      scrollAnchor = nil
    }
    defer {
      if momentum.contains(.ended) { scrollAnchor = nil }
    }
    if scrollAnchor == nil {
      let point =
        event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
      let x = min(max(point.x, frame.minX), frame.maxX)
      let y = min(max(point.y, frame.minY), frame.maxY)
      let candidates = [
        (abs(point.x - frame.minX), CGPoint(x: frame.minX, y: y)),
        (abs(point.x - frame.maxX), CGPoint(x: frame.maxX, y: y)),
        (abs(point.y - frame.minY), CGPoint(x: x, y: frame.minY)),
        (abs(point.y - frame.maxY), CGPoint(x: x, y: frame.maxY)),
      ]
      guard let anchor = candidates.min(by: { $0.0 < $1.0 })?.1 else { return nil }
      let fraction = CGPoint(
        x: (anchor.x - frame.minX) / frame.width, y: (anchor.y - frame.minY) / frame.height)
      scrollAnchor = ScrollAnchor(point: anchor, fraction: fraction)
    }
    if wheel { scrollAnchor?.wheelTimestamp = event.timestamp }
    return scrollAnchor
  }

  /// 最近一次收到系统的捏合：Kitty 在前台时系统的捏合也到得了，那 0.3 s 里触控板认出来的不再缩一次（PinPinch）
  private var systemPinchAt = Date.distantPast

  override func magnify(with event: NSEvent) {
    systemPinchAt = .now
    zoom(by: 1 + event.magnification)
  }

  /// 触控板认出来的捏合（PinPinch，主线程）：系统的捏合正在到就听系统的
  private func touchpadPinch(_ factor: CGFloat) {
    guard Date.now.timeIntervalSince(systemPinchAt) > 0.3 else { return }
    zoom(by: factor)
  }

  /// 换钉图的大小：animated 走 settle，否则一下子到。都走 animator——直接 setFrame 盖不掉还在走的弹簧（按 ⌘+ 后马上滚轮）
  private func resize(_ window: NSWindow, to frame: CGRect, animated: Bool) {
    window.animateFrame(
      frame, with: animated && !Style.reduceMotion ? Style.Motion.settle.curve : nil
    ) { [weak window] in window?.invalidateShadow() }
    window.invalidateShadow()
  }

  /// 上一次缩放算出来的帧（没取整的）和窗口落下的帧：窗口的帧只落在整点上、原点往下取整，连续缩放时从落下的帧接着算的话
  /// 每一步都往左下漂一点——触控板捏合一帧一小步，捏几下钉图就慢慢往下偏（2026-12-12 用户）。窗口还是落下的那个就从没取整的
  /// 接着算；拖动过、回弹、按键动画、别处改过帧（对不上）就从窗口的帧重新算
  private var zoomFrame: (exact: CGRect, landed: CGRect)?

  private func exactFrame(of window: NSWindow) -> CGRect {
    // 抬起没送到这里（选字层接走了）也算松开了
    if NSEvent.pressedMouseButtons & 1 == 0 { grip = nil }
    let frame = zoomFrame.flatMap { $0.landed == window.frame ? $0.exact : nil } ?? window.frame
    return PinPanel.dragged(frame, grip: grip, mouse: NSEvent.mouseLocation)
  }

  /// 普通缩放跟随指针，整窗滚动可固定到这段滚动开始时的最近边。
  private func zoom(by factor: CGFloat, at anchor: CGPoint? = nil, aroundCenter: Bool = false, aroundCorner: Bool = false, scrollEvent: NSEvent? = nil) {
    guard panel?.isTransforming != true, panel?.isLocked != true, panel?.isMiniature != true,
      panel?.isSuspended != true, panel?.isEditing != true,
      let window, factor.isFinite,
      factor > 0
    else {
      resetScrollAnchor()
      return
    }
    panel?.finishPopIn()
    let frame = exactFrame(of: window)
    let pointer = anchor ?? (aroundCorner ? CGPoint(x: frame.maxX, y: frame.maxY) : aroundCenter ? CGPoint(x: frame.midX, y: frame.midY) : NSEvent.mouseLocation)
    if localZoom.isEnabled {
      resetScrollAnchor()
      let point = convert(window.convertPoint(fromScreen: pointer), from: nil)
      localZoom.zoom(
        by: factor,
        at: CGPoint(x: point.x / max(bounds.width, 1), y: point.y / max(bounds.height, 1)))
      needsDisplay = true
      showZoom(localZoom.magnification)
      return
    }
    let minimum = max(min(1, max(0.1, 24 / originalSize.width)), min(1, 24 / originalSize.height))
    let scale = min(max(frame.width / originalSize.width * factor, minimum), 5)
    let size = CGSize(width: originalSize.width * scale, height: originalSize.height * scale)
    let origin: CGPoint
    if fixesScrollEdge, let scrollEvent {
      guard let anchor = fixedAnchor(for: scrollEvent, in: frame), factor != 1 else { return }
      origin = CGPoint(
        x: anchor.point.x - anchor.fraction.x * size.width,
        y: anchor.point.y - anchor.fraction.y * size.height)
    } else {
      resetScrollAnchor()
      let ratio = size.width / frame.width
      origin = CGPoint(
        x: pointer.x - (pointer.x - frame.minX) * ratio,
        y: pointer.y - (pointer.y - frame.minY) * ratio)
    }
    let target = CGRect(origin: origin, size: size)
    let animated = aroundCenter && keyAnimates
    resize(window, to: target, animated: animated)
    zoomFrame = animated ? nil : (target, window.frame)
    if grip != nil {
      let mouse = NSEvent.mouseLocation
      grip = CGPoint(x: mouse.x - target.minX, y: mouse.y - target.minY)
    }
    textSelection.overlay.setContentsRectNeedsUpdate()
    needsDisplay = true
    showZoom(scale)
  }

  /// 中央 HUD 显示当前倍数，停手 0.7 s 后淡出
  func placeControls(zoom: CGFloat? = nil) {
    let zoom = zoom ?? (originalSize.width > 0 ? bounds.width / originalSize.width : 1)
    let roomy = originalSize.width * zoom >= Self.zoomButtonsWidth
    if zoomButtons.contains(where: { $0.isHidden == roomy }) {
      for button in zoomButtons { button.isHidden = !roomy }
      controls.frame.size = buttonStack.fittingSize
    }
    let inset = panel?.isMiniature != true && !localZoom.isEnabled
      ? windowMargins ?? NSEdgeInsets() : NSEdgeInsets()
    controls.frame.origin = CGPoint(
      x: bounds.maxX - inset.right * zoom - controls.frame.width - 6,
      y: bounds.maxY - inset.top * zoom - controls.frame.height - 6)
  }

  private func showZoom(_ scale: CGFloat) {
    placeControls(zoom: localZoom.isEnabled ? nil : scale)
    showPercentage("\(Int((scale * 100).rounded()))%")
  }

  /// 百分比复用同一位置和淡出计时，快速交替操作时最新提示有效。
  private func showPercentage(_ text: String, accessibilityLabel: String? = nil) {
    percentageLabel.stringValue = text
    percentageLabel.setAccessibilityLabel(accessibilityLabel)
    percentageHUD.fit()
    percentageHUD.frame.origin = CGPoint(
      x: (bounds.width - percentageHUD.frame.width) / 2,
      y: (bounds.height - percentageHUD.frame.height) / 2)
    percentageHUD.isHidden = false
    percentageHUD.alphaValue = 1
    percentageGeneration += 1
    let generation = percentageGeneration
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(0.7))
      guard let self, self.percentageGeneration == generation else { return }
      self.fade(self.percentageHUD, in: false)
    }
  }

  /// 仅选字模式下接管本窗口的事件，不安装全局键鼠监听。
  func interceptTextEvent(_ event: NSEvent) -> Bool {
    guard textSelection.isEnabled else { return false }
    if event.type == .scrollWheel {
      scrollWheel(with: event)
      return true
    }
    if event.type == .magnify {
      magnify(with: event)
      return true
    }
    let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if event.type == .keyDown,
      event.keyCode == kVK_Escape
        || flags == .command && [kVK_ANSI_C, kVK_ANSI_A].contains(Int(event.keyCode))
    {
      keyDown(with: event)
      return true
    }
    return false
  }

  override func keyDown(with event: NSEvent) {
    if Int(event.keyCode) == kVK_Escape {
      if textSelection.isManual {
        textSelection.stop()
        window?.makeFirstResponder(self)
        return
      }
      if textSelection.hasSelection {
        textSelection.overlay.resetSelection()
        return
      }
      return close()
    }
    if !perform(event) { super.keyDown(with: event) }
  }

  /// 钉图是 key 时 ⌘ 组合键先到这里（体检 C9：⌘S 快速保存、⇧⌘S 另存为，同截图出图）
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard window?.isKeyWindow == true, event.isStrayCopy || perform(event) else {
      return super.performKeyEquivalent(with: event)
    }
    return true
  }

  /// 按键和右键菜单、VoiceOver 动作查同一张 commands 表（单测经 keyDown 锁住）：修饰键只比 ⌘⌃⌥⇧、不看大写锁定；
  /// 按住不放不反复执行（O 不反复识别、⌘S 不连存几张）
  private func perform(_ event: NSEvent) -> Bool {
    var flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
    var code = event.typedKeyCode
    switch code {
    case kVK_ANSI_KeypadPlus: code = kVK_ANSI_Equal
    case kVK_ANSI_KeypadMinus: code = kVK_ANSI_Minus
    case kVK_ANSI_Equal: flags.remove(.shift)
    default: break
    }
    guard
      let command = commands.first(where: {
        $0.keyCode == code && $0.modifiers == flags
      })
    else { return false }
    if !event.isARepeat, commandIsEnabled(command.action) {
      NSApp.sendAction(command.action, to: self, from: nil)
    }
    return true
  }

  /// 一条命令：按键、右键菜单和 VoiceOver 自定义动作共用（透明度只在菜单里）
  private struct Command {
    let title: String
    /// 菜单上显示的键；keyCode 是实际认的物理键（nil = 没有按键）
    let key: String
    let keyCode: Int?
    let modifiers: NSEvent.ModifierFlags
    let action: Selector
  }

  /// 按输出、图像操作和关闭排列，截图家族的共用动作同名同键。
  private var commands: [Command] {
    let selectedText = textSelection.selectedText ?? ""
    let line = selectedText.split(whereSeparator: \.isNewline).joined(separator: " ")
    let excerpt = line.count > 12 ? line.prefix(12) + "…" : line
    let engine = selectedText.isEmpty ? nil : board.searchEngine()
    return [
      Command(
        title: textSelection.hasSelection || textSelection.isManual ? "复制所选文字" : "拷贝",
        key: "c", keyCode: kVK_ANSI_C, modifiers: .command, action: #selector(copyImage)),
      Command(title: "拷贝图像", key: "", keyCode: nil, modifiers: [], action: #selector(copyFullImage)),
      Command(
        title: String(localized: "翻译「\(excerpt)」"), key: "", keyCode: nil, modifiers: [],
        action: #selector(translateSelectedText)),
      Command(
        title: String(localized: "用 \(engine?.displayName ?? "") 搜索"), key: "", keyCode: nil,
        modifiers: [], action: #selector(searchSelectedText)),
      Command(
        title: String(localized: "查询「\(excerpt)」"), key: "", keyCode: nil, modifiers: [],
        action: #selector(lookUpSelectedText(_:))),
      Command(title: "全选文字", key: "a", keyCode: kVK_ANSI_A, modifiers: .command, action: #selector(selectAllText)),
      Command(
        title: "拷贝为 PNG 文件", key: "", keyCode: nil, modifiers: [],
        action: #selector(copyImageAsFile)),
      Command(
        title: "识字并拷贝", key: "o", keyCode: kVK_ANSI_O, modifiers: [],
        action: #selector(recognizeText)),
      Command(
        title: "查看识字结果", key: "o", keyCode: kVK_ANSI_O, modifiers: .shift,
        action: #selector(inspectText)),
      Command(
        title: "翻译", key: "", keyCode: nil, modifiers: [], action: #selector(translateImage)),
      Command(
        title: ScreenshotOutput.saveTitle, key: "s", keyCode: kVK_ANSI_S, modifiers: .command,
        action: #selector(saveImage)),
      Command(
        title: "另存为…", key: "s", keyCode: kVK_ANSI_S, modifiers: [.command, .shift],
        action: #selector(saveImageAs)),
      Command(
        title: ShelfCard.Command.share.title, key: "", keyCode: nil, modifiers: [], action: #selector(shareImage)),
      Command(
        title: ShelfCard.Command.upload.title, key: "", keyCode: nil, modifiers: [],
        action: #selector(uploadImage)),
      Command(
        title: "继续标注", key: "e", keyCode: kVK_ANSI_E, modifiers: .command,
        action: #selector(editImage)),
      Command(
        title: localZoom.isEnabled ? "退出局部放大" : "局部放大", key: "z", keyCode: kVK_ANSI_Z,
        modifiers: .command,
        action: #selector(toggleLocalZoom)),
      Command(
        title: panel?.isMiniature == true ? "展开钉图" : "收起为小卡片", key: "m", keyCode: kVK_ANSI_M,
        modifiers: .command,
        action: #selector(toggleMiniature)),
      Command(
        title: isFocused ? "退出专注" : "专注这张钉图", key: "f", keyCode: kVK_ANSI_F, modifiers: .command,
        action: #selector(toggleFocus)),
      Command(
        title: panel?.isLocked == true ? "解锁钉图" : "锁定钉图", key: "l", keyCode: kVK_ANSI_L,
        modifiers: .command, action: #selector(toggleLock)),
      Command(title: "放大", key: "+", keyCode: kVK_ANSI_Equal, modifiers: .command, action: #selector(zoomIn)),
      Command(title: "缩小", key: "-", keyCode: kVK_ANSI_Minus, modifiers: .command, action: #selector(zoomOut)),
      Command(
        title: "原始大小", key: "0", keyCode: kVK_ANSI_0, modifiers: .command,
        action: #selector(actualSize)),
      Command(
        title: "向左旋转 90°", key: "", keyCode: nil, modifiers: [], action: #selector(rotateLeft)),
      Command(
        title: "向右旋转 90°", key: "", keyCode: nil, modifiers: [], action: #selector(rotateRight)),
      Command(
        title: "水平翻转", key: "", keyCode: nil, modifiers: [], action: #selector(flipHorizontal)),
      Command(title: "垂直翻转", key: "", keyCode: nil, modifiers: [], action: #selector(flipVertical)),
      Command(
        title: "撤销图像变换", key: "", keyCode: nil, modifiers: [], action: #selector(undoTransform)),
      Command(
        title: "重做图像变换", key: "", keyCode: nil, modifiers: [], action: #selector(redoTransform)),
      Command(
        title: "关闭", key: "w", keyCode: kVK_ANSI_W, modifiers: .command, action: #selector(close)),
      Command(
        title: textSelection.isEnabled ? "退出原位选字" : "原位选字", key: "t", keyCode: kVK_ANSI_T,
        modifiers: .command, action: #selector(toggleTextSelection)),
    ]
  }

  /// 缩放锚点只有菜单和旁白入口，跟随指针排在默认位置。
  private var scrollAnchorCommands: [Command] {
    [
      Command(
        title: String(localized: "跟随指针"), key: "", keyCode: nil, modifiers: [], action: #selector(followScrollPointer)),
      Command(
        title: String(localized: "固定最近边"), key: "", keyCode: nil, modifiers: [], action: #selector(fixScrollEdge)),
    ]
  }

  /// 锁定期间拒绝改变几何和编辑，复制、识字、透明度、专注、解锁与明确关闭仍可用。
  private func commandIsEnabled(_ action: Selector) -> Bool {
    if panel?.isTransforming == true { return action == #selector(close) }
    if action == #selector(uploadImage) { return Feature.screenshot.isOn }
    if action == #selector(copyImage), textSelection.isManual {
      return textSelection.hasSelection
    }
    if action == #selector(selectAllText) { return textSelection.state == .ready }
    if action == #selector(translateSelectedText) {
      return textSelection.hasSelection && Feature.translate.isOn
    }
    if action == #selector(searchSelectedText) {
      return textSelection.hasSelection && board.searchEngine() != nil
    }
    if action == #selector(lookUpSelectedText(_:)) {
      return textSelection.selectedText.map(PinBoard.looksUp) ?? false
    }
    if action == #selector(copyFullImage) { return textSelection.hasSelection || textSelection.isManual }
    if action == #selector(toggleTextSelection) {
      return panel?.isMiniature != true && panel?.isEditing != true
    }
    if action == #selector(undoTransform), panel?.canUndoTransform != true { return false }
    if action == #selector(redoTransform), panel?.canRedoTransform != true { return false }
    guard panel?.isLocked == true else { return true }
    return ![
      #selector(editImage), #selector(toggleLocalZoom), #selector(toggleMiniature),
      #selector(actualSize), #selector(zoomIn), #selector(zoomOut), #selector(rotateLeft), #selector(rotateRight),
      #selector(flipHorizontal), #selector(flipVertical), #selector(undoTransform),
      #selector(redoTransform),
    ].contains(action)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let items = commands.map(menuItem(for:))
    if let lookup = items.first(where: { $0.action == #selector(lookUpSelectedText(_:)) }) {
      lookup.representedObject = NSValue(point: convert(event.locationInWindow, from: nil))
    }
    let outputs = items.prefix { $0.action != #selector(editImage) }
    outputs.forEach(menu.addItem)
    if let selecting = items.first(where: { $0.action == #selector(toggleTextSelection) }) {
      selecting.state = textSelection.isEnabled ? .on : .off
      menu.addItem(selecting)
    }
    menu.addItem(.separator())
    let opacity = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
    opacity.submenu = opacityMenu()
    menu.addItem(opacity)
    items.dropFirst(outputs.count).prefix { $0.action != #selector(close) }.forEach(menu.addItem)
    if let index = menu.items.firstIndex(where: { $0.action == #selector(toggleLocalZoom) }) {
      let zoomItem = menu.items[index]
      zoomItem.state = localZoom.isEnabled ? .on : .off
      zoomItem.toolTip = "固定窗口大小，滚轮或捏合缩放、拖动查看；⌥ 拖动移动窗口。复制与保存保留完整图片。"
      let anchor = NSMenuItem(title: String(localized: "缩放锚点"), action: nil, keyEquivalent: "")
      anchor.toolTip = String(localized: "整窗滚动缩放时使用。")
      let submenu = NSMenu()
      submenu.autoenablesItems = false
      for command in scrollAnchorCommands {
        let item = menuItem(for: command)
        item.state = (command.action == #selector(fixScrollEdge)) == fixesScrollEdge ? .on : .off
        submenu.addItem(item)
      }
      anchor.submenu = submenu
      menu.insertItem(anchor, at: index + 1)
    }
    for item in menu.items {
      if item.action == #selector(toggleLock) { item.state = panel?.isLocked == true ? .on : .off }
      if item.action == #selector(toggleFocus) { item.state = isFocused ? .on : .off }
      if item.action == #selector(toggleMiniature) {
        item.state = panel?.isMiniature == true ? .on : .off
      }
    }
    menu.addItem(.separator())
    if let close = items.first(where: { $0.action == #selector(close) }) { menu.addItem(close) }
    return menu
  }

  /// 共用菜单项的目标、可用状态和键盘配置。
  private func menuItem(for command: Command) -> NSMenuItem {
    let item = NSMenuItem(title: command.title, action: command.action, keyEquivalent: command.key)
    item.keyEquivalentModifierMask = command.modifiers
    item.target = self
    item.isEnabled = commandIsEnabled(command.action)
    item.isHidden = (command.action == #selector(translateImage) && !Feature.translate.isOn)
      || (!item.isEnabled && [
        #selector(copyFullImage), #selector(translateSelectedText), #selector(searchSelectedText),
        #selector(lookUpSelectedText(_:)), #selector(selectAllText),
      ].contains(command.action))
    return item
  }

  // MARK: 无障碍（mac-whisker §7，体检 B45）：钉图平时没有看得见的按钮，整张图是一个元素，操作都在自定义动作里

  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? {
    textSelection.isEnabled ? .group : .image
  }
  override func accessibilityLabel() -> String? { "钉图" }

  override func accessibilityValue() -> Any? {
    let size = window?.frame.size ?? bounds.size
    let percent = panel?.opacityPercent ?? PinPanel.opacityPercentRange.upperBound
    let opacity = panel?.showsOpaquePreview == true
      ? String(localized: "临时全亮，设定透明度 \(percent)%")
      : String(localized: "透明度 \(percent)%")
    return "\(Int(size.width.rounded())) × \(Int(size.height.rounded())) 点，\(opacity)"
      + (localZoom.isEnabled ? "，局部放大 \(Int(localZoom.magnification * 100))%" : "")
      + (fixesScrollEdge ? String(localized: "，滚动缩放固定最近边") : "")
      + (panel?.isMiniature == true ? "，已收纳" : "")
      + (isFocused ? "，专注" : "")
      + (panel?.isLocked == true ? "，已锁定" : "")
      + (textSelection.isEnabled ? "，原位选字" : "")
  }

  override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
    (commands + scrollAnchorCommands).filter {
      commandIsEnabled($0.action)
        && ($0.action != #selector(translateImage) || Feature.translate.isOn)
    }.map {
      command in
      let action = command.action
      return NSAccessibilityCustomAction(name: command.title) { [weak self] in
        MainActor.assumeIsolated { NSApp.sendAction(action, to: self, from: nil) }
      }
    }
  }

  /// 恢复当前钉图的默认滚动方式。
  @objc private func followScrollPointer() { setScrollAnchorMode(fixed: false) }

  /// 为当前钉图预设滚动时固定最近边。
  @objc private func fixScrollEdge() { setScrollAnchorMode(fixed: true) }

  /// 切换只作用于当前钉图，下一次滚动重新取锚点。
  private func setScrollAnchorMode(fixed: Bool) {
    guard panel?.isTransforming != true, fixesScrollEdge != fixed else { return }
    fixesScrollEdge = fixed
    scrollAnchor = nil
    NSAccessibility.post(element: self, notification: .valueChanged)
  }

  /// 右键与旁白共享四个显式图像方向操作。
  @objc private func rotateLeft() { panel?.transform(.left) }
  /// 顺时针旋转。
  @objc private func rotateRight() { panel?.transform(.right) }
  /// 水平镜像。
  @objc private func flipHorizontal() { panel?.transform(.horizontal) }
  /// 垂直镜像。
  @objc private func flipVertical() { panel?.transform(.vertical) }
  /// 撤销最近一次方向变化。
  @objc private func undoTransform() { panel?.undoTransform() }
  /// 重做最近一次方向变化。
  @objc private func redoTransform() { panel?.redoTransform() }

  /// 快捷键、右键与旁白共享锁定入口，不使用点击穿透或额外全局热键。
  @objc private func toggleLock() { if let panel { panel.setLocked(!panel.isLocked) } }

  /// 收纳仅改变查看方式，原始图片和编辑标注保留在同一对象中。
  @objc private func toggleMiniature() {
    if let panel { panel.setMiniature(!panel.isMiniature) }
  }

  /// 专注由钉图集合统一控制，菜单、快捷键和旁白共用此动作。
  @objc private func toggleFocus() { if let panel { board.toggleFocus(panel) } }

  /// 打开现有标注遮罩；是否应用由用户在遮罩中确认。
  @objc private func editImage() { if let panel, !panel.isLocked { board.edit(panel) } }

  /// 查看模式只改变取景，不改变复制、识字和保存所用的完整图像。
  @objc private func toggleLocalZoom() {
    guard panel?.isLocked != true else { return }
    panel?.setMiniature(false)
    localZoom.toggle()
    panStart = nil
    resetScrollAnchor()
    needsDisplay = true
    Island.announce(localZoom.isEnabled ? "局部放大：滚轮或捏合缩放、拖动查看，⌥ 拖动移动窗口" : "已显示完整图片")
  }

  @objc private func copyImage() {
    if !textSelection.copySelection(), !textSelection.isManual { copyFullImage() }
  }

  @objc private func copyFullImage() { board.output(.copy, image, scale) }

  @objc private func selectAllText() {
    let overlay = textSelection.overlay
    let text = overlay.text
    overlay.selectedRanges = [text.startIndex..<text.endIndex]
  }

  @objc private func translateSelectedText() {
    guard let text = textSelection.selectedText, !text.isEmpty else { return }
    board.textOutput(.translate, text)
  }

  @objc private func searchSelectedText() {
    guard let text = textSelection.selectedText, !text.isEmpty else { return }
    board.textOutput(.search, text)
  }

  /// 系统词典的小窗，挂在右键按下的地方（读屏的自定义动作没有位置：钉图正中）
  @objc private func lookUpSelectedText(_ sender: Any?) {
    guard let text = textSelection.selectedText, PinBoard.looksUp(text) else { return }
    window?.makeKey()
    let point =
      ((sender as? NSMenuItem)?.representedObject as? NSValue)?.pointValue
      ?? CGPoint(x: bounds.midX, y: bounds.midY)
    showDefinition(
      for: NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 15)]),
      at: point)
  }

  /// 锁定、局部放大、收纳与选字时，仍拷贝当前完整合成图。
  @objc private func copyImageAsFile() {
    guard commandIsEnabled(#selector(copyImageAsFile)) else { return }
    board.copyAsFile(image, scale)
  }

  /// 用户手动开启实况文本，使用当前已打码的合成图，不改剪贴板或原图。
  @objc private func toggleTextSelection() {
    guard panel?.isMiniature != true else { return }
    if textSelection.isEnabled { textSelection.stop() } else { textSelection.open(image) }
  }
  @objc private func saveImage() { board.output(.save, image, scale) }
  @objc private func saveImageAs() { board.output(.saveAs, image, scale) }

  /// 共享…（产品体检 C5）：钉图没有文件，先按设置的格式（C6）写一份进拖出目录，再弹系统的共享面板（在点的地方）
  @objc private func shareImage() {
    let point = NSEvent.mouseLocation
    let (image, scale) = (image, scale)
    let format = ScreenshotOutput.Format.current()
    let url = ScreenshotOutput.copyFileURL(name: nil, format: format)
    Task {
      guard let data = await ScreenshotOutput.encoded(image, scale: scale, as: format),
        await ShotHistory.write(data, to: url)
      else { return }
      SharePicker.show([url], at: point)
    }
  }
  /// 查看钉图的识字结果，不改变当前钉图。
  @objc private func inspectText() { board.output(.inspect, image, scale) }

  @objc private func recognizeText() { board.output(.recognize, image, scale) }
  @objc private func translateImage() { board.output(.translate, image, scale) }
  @objc private func uploadImage() { board.upload(image, scale) }

  /// 只有一行透明度滑块的菜单：右键「透明度 ▸」的子菜单、圆钮弹出的都是它
  private func opacityMenu() -> NSMenu {
    let menu = NSMenu()
    let item = NSMenuItem()
    item.view = OpacitySlider(panel: panel)
    menu.addItem(item)
    return menu
  }

  /// 圆钮：在它下面弹出透明度滑块（同下拉菜单，左边对齐）；菜单开着时按钮保持按下的样子
  @objc private func showOpacity(_ sender: NSButton) {
    let anchor = convert(sender.bounds, from: sender)
    opacityMenu().popUp(
      positioning: nil, at: CGPoint(x: anchor.minX, y: anchor.minY - 4), in: self)
  }

  private var keyAnimates: Bool {
    guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
    return !event.isARepeat
  }

  @objc private func zoomInFromButton() { zoom(by: AnnotateOverlay.zoomStep, aroundCorner: true) }
  @objc private func zoomOutFromButton() { zoom(by: 1 / AnnotateOverlay.zoomStep, aroundCorner: true) }

  @objc private func zoomIn() { zoom(by: AnnotateOverlay.zoomStep, aroundCenter: true) }
  @objc private func zoomOut() { zoom(by: 1 / AnnotateOverlay.zoomStep, aroundCenter: true) }

  /// 回到钉上时的大小，左上角不动
  @objc private func actualSize() {
    guard panel?.isLocked != true else { return }
    resetScrollAnchor()
    panel?.setMiniature(false)
    localZoom = PinZoom()
    needsDisplay = true
    guard let window else { return }
    panel?.finishPopIn()
    let frame = window.frame
    resize(
      window,
      to: CGRect(
        x: frame.minX, y: frame.maxY - originalSize.height, width: originalSize.width,
        height: originalSize.height), animated: keyAnimates)
    zoomFrame = nil
    showZoom(1)
  }

  @objc private func close() {
    if let panel { board.close(panel) }
  }
}

/// 菜单里的透明度一行：滑块 + 右边的百分比，拖动时钉图跟着变。最低 10%：到 0 钉图就看不见了，
/// 却还挡着下面的鼠标、悬停圆钮也跟着看不见，只能靠「关闭全部钉图」关掉
private final class OpacitySlider: NSView {
  private weak var panel: PinPanel?
  private let slider: NSSlider
  private let label = NSTextField(labelWithString: "")

  init(panel: PinPanel?) {
    self.panel = panel
    // 这个构造出来是横的、连续的（拖动中一直发 action，钉图跟着手变）
    let range = PinPanel.opacityPercentRange
    slider = NSSlider(
      value: Double(panel?.opacityPercent ?? range.upperBound), minValue: Double(range.lowerBound),
      maxValue: Double(range.upperBound), target: nil, action: nil)
    super.init(frame: CGRect(x: 0, y: 0, width: 224, height: 30))
    slider.target = self
    slider.action = #selector(changed)
    // 跟随系统时系统自己取 AccentColor（品牌粉），选了 8 色之一时 AppKit 控件不跟，填充色单独给（mac-whisker §3「颜色」）
    slider.trackFillColor = NSColor(Style.brand)
    slider.setAccessibilityLabel("透明度")
    label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    label.textColor = .secondaryLabelColor
    label.alignment = .right
    for view in [slider, label] {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }
    // 左右各 14：和菜单项的文字对齐
    NSLayoutConstraint.activate([
      slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
      slider.centerYAnchor.constraint(equalTo: centerYAnchor),
      label.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 8),
      label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
      label.widthAnchor.constraint(equalToConstant: 36),
      label.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    showValue()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 按整数百分比设
  @objc private func changed() {
    panel?.setOpacityPercent(Int(slider.doubleValue.rounded()))
    showValue()
  }

  private func showValue() {
    label.stringValue = "\(Int(slider.doubleValue.rounded()))%"
    slider.setAccessibilityValueDescription(label.stringValue)
  }
}
