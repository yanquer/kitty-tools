// 同步的执行层（便签未来计划 A1–A5，2026-10-22；2026-10-23 起全局同步也在这：规矩在 mac-native §2「便签同步」）：什么时候
// 合一轮、一轮怎么走。便签的文件夹写法和一轮该做什么在 NoteSyncFolder（纯函数），合并规则在 NoteSync；别的几类（片段和收藏、
// 生词本……，SyncSource）的合并规则在 SyncRecords；读写文件夹在 NoteSyncDisk（主线程外）。
// - **几部分**：便签（「notes」）和每一类 SyncSource；每部分一个勾（这台电脑自己的偏好 syncSkipped，默认都勾上）、跟着
//   各自的功能开关（featureOn：便签跟便签、片段与收藏跟剪贴板和片段（哪个开着都合）、生词本和翻译服务跟翻译、搜索和启动器收藏跟启动器、状态跟状态屏）
//   ——关着的那部分这一轮不合；设置那部分不跟功能，同步一开着就一直在合。一类先便签后别的：便签那部分停下来（文件夹不对、
//   刹车）整轮都停；别的哪一类出了问题只跳过那一类。
// - **开关**（A2 默认关）：设置里选了文件夹才开（enable：新的文件夹写标记、已经有库的接着用——标记还没下载完、读不出来，
//   或者没标记却有别的电脑的子文件夹，都不开：新写一个会把别的电脑全挡在外面；没标记的还得是空的，不往放着别的东西的
//   文件夹里撒子文件夹；文件夹和库编号记在这台电脑自己的偏好里，
//   不注册默认值、不跟着导出走；开了之后由调用方 start）；关掉（disable）只是不再同步，文件夹里的东西留着、本机的便签不动。
//   stop 之后 syncNow、刹车的「继续」都不再起一轮。
// - **从只同步便签的版本升上来的**（第三轮体检 R1，isUpgrade）：开着同步、设置没合过、勾从没存过——便签之外的几类在第一轮
//   之前先不勾（存下来），刘海岛（并进「已更新到」那座；岛上挂着警告时不弹）和设置页各说一声；设置页勾上还没合过的一类时
//   先问「合在一起？」（joins）。
// - **什么时候合**：开的时候一轮，之后每 20 秒一轮（ponytail: 轮询；同步盘本来就是几秒到几分钟的延迟，没变的文件只看属性
//   不读，几百个文件一轮几毫秒——真嫌慢再换 FSEvents），醒来时一轮，设置里「立即同步」一轮；一轮没完时再要的排在它后面。
// - **一轮**：先落盘（flush：写进文件夹的东西必须是落下去了的）→ 主线程外读文件夹 → 先认是不是那个文件夹（标记、格式；
//   读不出来、自己的 device.json 读不出来也停：这时认不出库被退回去了）→ 认出库被退回去了就先换编号（NoteStore.switchDevice，
//   要在写出去之前）→ 合（NoteSyncFolder.round）→ 刹车（A5：要放进最近删除的太多就停下来问，刘海岛上一个「继续」（条数变了
//   才再弹），设置页也有；「继续」只放行不超过当时那么多条的）→ **正在编辑的那几条先不换、也先不写出去**（key 窗口里拿着
//   焦点的、还挂着没确认的组字的：换进去之后编辑器会拿旧底 + 新打的字整段写回、钟又 +1，把同步来的盖掉；写出去的话别的
//   电脑每轮多一条另存的半截；等焦点离开再合）→ 落下去（applySync；没落下去就停，不写文件）→ 冲突另存了就在刘海岛说一句
//   （A3；带「查看」，产品体检 D7）→ 主线程外写出去（NoteSyncDisk.write）。
// - **认出库被退回去了**（时间机器把数据目录恢复成旧的）：① 文件夹里哪一版本机那一格的钟比库里的大；② 写出去的是第几轮
//   （epoch，只增不减）：便签文件、墓碑文件要动的那一轮先在库里 +1、device.json 最后写——自己子文件夹里记的比库里的大，
//   就是库退回去了（写到一半停了、换过文件夹、文件夹被恢复成旧的，都是文件夹里的小，不会认错）。
// - **状态**（设置页的状态行）：关着 / 正在同步 / 好了（上次同步的时刻）/ 停了（为什么：文件夹不在、不是那个文件夹、
//   更新版本写的、哪台的东西读不出来、读写出错、服务器不认密码）/ 等你确认（刹车）。别的电脑：名字和最后一次看到它的文件
//   变的时刻。
// - **停了要让人知道**（第五轮体检 U1）：要你去处理的（不是那个文件夹、更新版本写的、服务器不认密码 / 不让读写）马上在
//   刘海岛说一次，带「打开同步设置」（钥匙串里没有密码也算）；别的（文件夹不在、还没下载完、连不上……多半自己会好）一直停着
//   满 quietSpan（30 分钟）才说（睡着的那段不算：按 uptime 计时，睡眠时它不走）；一段停着里同一种只说一次（别的那几种
//   合起来算一种），说过的同时主界面底栏「设置」挂一个小橙点（needsAttention）。好好走完一轮、停在等确认、关掉同步，这一段
//   就算完了（点收掉，下回再停从头算）。刹车照旧自己上岛（wait）。
// - **跳过**（第三轮体检第 6 批）：一部分上一轮整轮走完、什么都没落也没写，这一轮的输入又一模一样——读到的文件属性
//   （NoteSyncDisk.Snapshot.stamps：路径、文件号、改动时间、大小，同读缓存认「没变」的那几样）、本机那份（便签：库的代数、
//   电脑编号、库里记的第几轮、两边的图片文件名；一类：交出来的值、账本）——就不合也不写这一部分（合出来的会和上一轮一样）。
//   有文件没下载完、读不出来、刚改过（不到 2 秒）的部分不跳过；哪一步停了，下一轮全都照常合。量到的数在 SyncProbeTests 文件头。
//   ponytail: 上一轮的输入只记在内存里，重启后第一轮全合；没变的一轮还是要把每个文件看一遍属性、比一遍，随文件数线性涨
//   （5000 条便签 -O 13–19 ms，1000 条约 6 ms）——要再省就换 FSEvents 只看变了的；有一个永远读不出来的文件（哪台不用了的
//   Mac 留下的坏文件）时，那一部分每轮都不跳过，回到原来每轮全合的样子。
// 拿下来的图片：编辑器里正开着的那条下次打开时才画出来（附件的尺寸在建的时候读）。
// 共用的 images/ 里没人引用的图（第四轮体检 E16）：便签那部分合完、写出去之前按 NoteSyncFolder.imagePurge 定删哪几张
// （账在库里 note_meta；本机图片目录不在、账读不出来都不删），跟着那一轮的写一起删；账上有到期的那一刻（imagesDue）
// 输入没变也不跳过。电脑名（device.json 里的）一次运行只取一次（第四轮体检 E24⑧：不每 20 秒问一遍系统）。
// ponytail: 退出时不再赶一轮（落盘照常，下次打开那一轮写出去）
// **连 WebDAV 服务器**（issue #18，2026-11-13）：同步的「文件夹」是数据目录里的一份镜像（sync-server/<编号>/，偏好
// notesSyncFolder 指着它），服务器网址、用户名在偏好里（syncServer / syncServerUser），密码在钥匙串（passwordKey）。一轮在
// flush 之后先 pull（NoteSyncServer：服务器上变了的拿进镜像），照常读镜像、合、写镜像，最后 push（本机写进镜像的送上去，
// 写镜像出了错也照送：写成了的那几个先送上去）；pull 有没拿下来的（超了每轮的请求数），这一轮整个当成没读清楚（不跳过、
// 不清共用图片）。一分钟一轮，三台起放慢（serverInterval：按次数限流的服务器，空闲一轮也要列 3 + 2 × 电脑数次目录）。服务器说请求
// 太多就退避（5、10、20、30 分钟，服务器说了等多久至少等它说的），这期间的一轮直接停在「请求太多」；连不上照常停在那一轮、
// 下一轮再试。**服务器不认密码（401）、不让读写（403）就不再自动重试**（第五轮体检 E1：每一轮都是一两次登录失败，NAS 数够了
// 会封这台电脑的 IP、连同一个出口的别的设备一起拦）：定时、醒来这些自动的轮停在「密码不对」不发请求，设置里「立即同步」
// （用户主动的一次）照发；「更新密码…」只换钥匙串里的密码，镜像和它的账留着，换完接着同步。ponytail: 拒过的记号只在内存里
// （rejected），每次重新打开 App 会再试一次（Basic 的服务器上是一次失败的登录）——要更省就把它存进偏好、换密码时清。
// 钥匙串里没有密码（noPassword）同样停下来等「更新密码…」。刹车、不是那个文件夹这些停在合之前的，这一轮也不 push（上一轮
// 没送完的等下一轮）。镜像不用了（停止同步、换服务器）在主线程外删：停止同步时先取消正在跑的那一轮（它只在网络请求上停得
// 下来，停下来之后看到文件夹换了就收手，不落东西、不上岛），等它走完、**到那时**再看留哪个（这期间可能已经连上了新服务器，
// 新镜像不能删）；上次没删完就退了的，启动时删（removeStaleMirrors，E14）。

import AppKit
import OSLog
import Observation

@Observable final class NoteSyncer {
  /// 现在怎样
  enum Status: Equatable {
    case off
    case syncing
    case idle
    case stopped(Problem)
    /// 刹车：这一轮要放进最近删除（或真删）这么多条，等用户说继续
    case waiting(trashing: Int)
  }

  /// 为什么停了
  enum Problem: Hashable {
    /// 文件夹不在（没登录 iCloud、移动硬盘没插、被删了）
    case missingFolder
    /// 不是那个文件夹（标记没了 / 换了）
    case notTheFolder
    /// 文件夹或某一类里有更新版本的 Kitty Tools 写的东西
    case newerFormat
    /// 哪台电脑的墓碑读不出来（多半是还没下载完；它的名字，没写名字是 nil）
    case unreadable(String?)
    /// 标记、本机自己的 device.json 读不出来（多半是还没下载完；ponytail: 真写坏了会一直停在这，要删掉那个文件）
    case downloading
    /// 读写出错（原因）
    case failed(String)
    /// 服务器说请求太多：这个时刻之前不合（连服务器时）
    case busy(Date)
    /// 服务器不认这组用户名密码（401）：自动的轮不再去试（E1）
    case unauthorized
    /// 服务器不让读写这个文件夹（403）：同上
    case forbidden
    /// 钥匙串里没有服务器的密码：等「更新密码…」
    case noPassword

    /// 日志里的原因：只有种类（电脑名字、出错原话不记；英文标识，在 Log 调用外面拼的词不进多语言目录）
    var logLabel: String {
      switch self {
      case .unreadable: "unreadable"
      case .failed: "failed"
      case .busy: "busy"
      default: "\(self)"
      }
    }

    /// 自己好不了、要你去处理的：马上在刘海岛说（U1）；别的停够 quietSpan 再说
    var needsYou: Bool {
      switch self {
      case .notTheFolder, .newerFormat, .unauthorized, .forbidden, .noPassword: true
      case .missingFolder, .unreadable, .downloading, .failed, .busy: false
      }
    }
  }

  /// 一轮隔多久：同步文件夹 20 秒，连服务器 60 秒、三台起放慢（文件头）
  static let interval: TimeInterval = 20

  /// 连服务器时一轮隔多久。几台都空闲着，每台每轮也要列 3 + 2 × 台数次目录；坚果云免费版每 30 分钟 600 次
  /// （https://help.jianguoyun.com/?p=2064），按合起来不超过 450 次算（对标排查 misc-A4）
  static func serverInterval(devices: Int) -> TimeInterval {
    max(60, Double(devices * (3 + 2 * devices)) / 450 * 1800)
  }

  /// 这会儿一轮隔多久（peers 是别的电脑，另加自己）
  private var roundInterval: TimeInterval {
    server == nil ? Self.interval : Self.serverInterval(devices: peers.count + 1)
  }

  /// 多半自己会好的那几种停了多久才在刘海岛说（U1）
  static let quietSpan: TimeInterval = 30 * 60
  /// 服务器的密码在钥匙串里的名字
  static let passwordKey = "sync-server-password"
  /// 库里记「写出去的是第几轮」的那一项（note_meta）
  static let epochKey = "sync-epoch"

  // 下面四样只由一轮改（截图自检直接设）
  var status: Status = .off
  var lastSync: Date?
  /// 别的电脑（名字、最后一次看到它的文件变的时刻），按名字排
  var peers: [NoteSyncDisk.Peer] = []
  /// 这一轮还在等同步盘下载（连服务器时：服务器上变了、还没拿下来）的文件有几个
  var downloading = 0
  /// 连服务器时还没传上去的文件有几个
  var uploading = 0
  /// 停了、该让人知道了（U1：要你处理的，或者停了满 quietSpan）：主界面底栏「设置」挂小橙点，好了自己收
  private(set) var needsAttention = false
  /// 同步的文件夹、它的库编号（没开 = nil）：偏好里那两项的样子（设置页要跟着变，放在这里）
  private(set) var folder: URL?
  private(set) var library: String?
  /// 连服务器同步时：服务器上那个文件夹、用户名（同步文件夹的是 nil；偏好 syncServer / syncServerUser 的样子）
  private(set) var server: URL?
  private(set) var serverUser: String?
  /// 开关表示用户的同步意愿，系统暂不可用时仍保留开启状态并自动重试。
  private(set) var iCloudEnabled: Bool
  @ObservationIgnored var iCloudLocation: () async throws -> NoteSyncDisk.ICloudLocation = {
    try await NoteSyncDisk.iCloudLocation()
  }
  @ObservationIgnored private var cloudGeneration = 0
  @ObservationIgnored private var cloudFailure: String?
  @ObservationIgnored private var cloudSwitchTask: Task<Void, Never>?
  private(set) var isSwitchingToICloud = false
  @ObservationIgnored private var publishingICloudTrial = false
  private(set) var iCloudSwitchProblem: String?
  private(set) var pendingICloudJoin: ICloudJoin?
  @ObservationIgnored private var iCloudTrial: ICloudTrial?

  /// 空库切换在第一份实际同步快照读完前只改内存，落盘的原连接和钥匙串仍可接续。
  private static let iCloudCutoverKey = "syncICloudCommittedCutover"
  private static let iCloudStagingKey = "syncICloudStaging"

  private struct ICloudTrial {
    let account: String
    var joinApproved: Bool
    let folder: URL
    let library: String
    let server: URL?
    let serverUser: String?
    let password: String?
    let rejected: Bool
    let pausedUntil: Date?
    let lastSync: Date?
    let status: Status
    let needsAttention: Bool
    let stoppedSince: TimeInterval?
    let told: Set<Problem?>
  }

  /// 对话框针对实际核对过的 iCloud 库；到提交时重新验证账户、路径和库编号。
  struct ICloudJoin {
    let folder: URL
    let account: String
    let library: String
    let devices: Int
    let notes: Int
    let generation: Int
  }

  @ObservationIgnored let store: NoteStore
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored var island: Island?
  /// 刘海岛「打开同步设置」：设置 › 通用，落到同步那一节（AppDelegate 给）
  @ObservationIgnored var openSettings: () -> Void = {}
  /// 刘海岛「查看」：在全部便签窗口里选中这一条（冲突另存的那一版，在「最近删除」里；AppDelegate 给）
  @ObservationIgnored var reveal: (String) -> Void = { _ in }
  /// 正在编辑的便签（这一轮先不换它们）；单测换成自己给的
  @ObservationIgnored var editing: () -> Set<String> = { NoteSyncer.editingNotes() }
  @ObservationIgnored var clock: () -> Date = { .now }
  /// 停了多久用它算（U1）：开机后醒着的秒数，睡眠时不走——合盖的那段不算「一直停着」，也不会因为常合盖永远攒不够；单测换成
  /// 自己给的
  @ObservationIgnored var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  /// 便签之外接进同步的几类（AppDelegate 给：剪贴板、翻译历史……）
  @ObservationIgnored var sources: [SyncSource] = []
  /// 可选的密钥同步同时供通用设置页展示解锁和失败状态。
  var secretSync: SecretSync?
  /// 一部分（"notes" / 类别名）的功能开着没有（AppDelegate 给；单测里都开着）
  @ObservationIgnored var featureOn: (String) -> Bool = { _ in true }
  /// 这台电脑上不同步的几部分（设置页的勾）
  private(set) var skipped: Set<String>
  /// 设置页「同步」那一节说一句「现在也能同步别的几类，勾上要同步的」（upgraded 那次存下；勾上哪一类、看过那一节离开时
  /// 清掉，停止同步不清——再开时那几类照旧没勾）
  private(set) var newKindsHint: Bool
  /// 这次启动认出是从只同步便签的版本升上来的（AppDelegate 在刘海岛说一声）
  @ObservationIgnored private(set) var upgraded = false
  /// 这台电脑叫什么（device.json）；单测换成固定的
  @ObservationIgnored var computerName: () async -> String = { await NoteSyncDisk.computerName() }
  @ObservationIgnored private var cache = NoteSyncDisk.Cache()
  /// 连服务器用的会话、存取密码（单测换成假服务器、内存里的，不碰钥匙串）
  @ObservationIgnored var session = WebDAV.session
  @ObservationIgnored var loadPassword: () -> String? = { Keychain.get(NoteSyncer.passwordKey) }
  @ObservationIgnored var savePassword: (String?) throws -> Void = {
    try Keychain.write($0, for: NoteSyncer.passwordKey)
  }
  /// 密码：第一次用时从钥匙串取，之后记在内存里
  @ObservationIgnored private var password: String?
  /// 镜像都放在这下面（每连一次服务器一个子文件夹）
  @ObservationIgnored let mirrors: URL
  /// 服务器说请求太多：这个时刻之前不合；连着第几回了（退避加倍）
  @ObservationIgnored private var pausedUntil: Date?
  @ObservationIgnored private var backoffs = 0
  /// 服务器拒了这组用户名密码（401 / 403，E1）：自动的轮不再发请求，等「立即同步」「更新密码…」；连上了、换了服务器清掉
  @ObservationIgnored private var rejected = false
  /// 这一段停着是什么时候开始的（uptime；U1，好好走完一轮清掉）
  @ObservationIgnored private var stoppedSince: TimeInterval?
  /// 这一段停着里在刘海岛说过的：要你处理的按种类记，别的几种合起来记成 nil（单测看）
  @ObservationIgnored private(set) var told: Set<Problem?> = []
  @ObservationIgnored private var timer: Timer?
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var again = false
  /// 排在后面的那一轮里有用户主动要的（E1：拒过密码之后只有它发请求）
  @ObservationIgnored private var againManual = false
  /// 用户在刹车那里点了继续：当时每一部分各是几条（每部分只用自己的额度，不超过它的放行一次）
  @ObservationIgnored private var confirmed: [String: Int] = [:]
  /// 正在等确认的那一轮，每一部分要删几条（点「继续」时记成 confirmed）
  @ObservationIgnored private var pending: [String: Int] = [:]
  /// 刹车上一次弹刘海岛时是几条（一样的不再弹）
  @ObservationIgnored private var braked: Int?
  /// 上一轮整轮走完时什么都没做（没落什么、没写什么）的那几部分，当时的输入：这一轮一模一样就跳过这一部分（文件头「跳过」）
  @ObservationIgnored private var settled: [String: Inputs] = [:]
  /// 上一轮跳过了哪几部分（单测看）
  @ObservationIgnored private(set) var skippedParts: Set<String> = []
  /// 共用的 images/ 里账上下一张到期的时刻（E16）：到了就算输入没变也合一轮——文件夹一直不变的话，到期的删不掉
  @ObservationIgnored private var imagesDue: Date?
  /// 这台电脑叫什么：一次运行只取一次（E24⑧）
  @ObservationIgnored private var name: String?

  /// 一部分这一轮的输入里会变的那几样：读到的文件的属性（NoteSyncDisk.Stamp）+ 本机那份。一样就合出来、写出去的都一样
  private enum Inputs: Equatable {
    /// 便签：库的代数（改一条、合进来、清到期的都 +1）、电脑编号、库里记的第几轮、本机图片目录和文件夹 images/ 里的文件名
    case notes(
      stamps: [NoteSyncDisk.Stamp], generation: Int, device: String, epoch: Int,
      images: Set<String>, folderImages: Set<String>)
    /// 一类：电脑编号（换了编号要写出新的子文件夹）、本机那份、账本（账本被退回去了也认得出来）
    case records(
      stamps: [NoteSyncDisk.Stamp], device: String, values: Values, ledger: SyncRecords.Ledger?)
  }

  /// 一类交出来的值，按字节比（同 SyncRecords：只换了写法的改动也要发出去，不能当成没变跳过）
  private struct Values: Equatable {
    var values: [String: String]

    static func == (a: Values, b: Values) -> Bool {
      a.values.count == b.values.count
        && a.values.allSatisfy { key, value in
          b.values[key].map { SyncRecords.sameBytes($0, value) } ?? false
        }
    }
  }

  init(
    store: NoteStore, defaults: UserDefaults = .standard,
    mirrors: URL = AppDelegate.supportDirectory.appending(
      path: "sync-server", directoryHint: .isDirectory)
  ) {
    self.store = store
    self.defaults = defaults
    self.mirrors = mirrors
    Self.finishCommittedICloudPreferences(in: defaults)
    iCloudEnabled = defaults.bool(forKey: Prefs.syncICloudEnabled)
    folder = defaults.string(forKey: Prefs.notesSyncFolder).map {
      URL(filePath: $0, directoryHint: .isDirectory)
    }
    library = defaults.string(forKey: Prefs.notesSyncLibrary)
    server = defaults.string(forKey: Prefs.syncServer).flatMap(URL.init(string:))
    serverUser = defaults.string(forKey: Prefs.syncServerUser)
    // 升级上来的：便签之外的几类先不勾、存下来（必须在第一轮之前：设置第一次合是整个跟着别的 Mac）
    let upgraded = Self.isUpgrade(defaults)
    if upgraded {
      defaults.set(SyncRecords.Kind.allCases.map(\.rawValue).sorted(), forKey: Prefs.syncSkipped)
      defaults.set(true, forKey: Prefs.syncNewKindsHint)
    }
    skipped = Set(defaults.stringArray(forKey: Prefs.syncSkipped) ?? [])
    newKindsHint = defaults.bool(forKey: Prefs.syncNewKindsHint)
    self.upgraded = upgraded
    NotificationCenter.default.addObserver(
      forName: NSNotification.Name.NSUbiquityIdentityDidChange, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.iCloudEnabled else { return }
        if self.iCloudTrial != nil {
          self.restoreICloudTrial()
          return
        }
        self.cloudGeneration += 1
        self.folder = nil
        self.library = nil
        self.syncNow()
      }
    }
  }

  /// 从只同步便签的版本（0.6.0）升上来、开着同步的这台：文件夹有、设置这一类没合过（没账本）、「同步的内容」的勾从没存过
  /// （0.7.0 起开同步时 enable 会存一份）。新加的几类要是默认都勾上，第一轮就把这台的设置、快捷键、功能开关整个换成别的
  /// Mac 的（adopt），再按对面的保留天数清历史，谁也没问过——所以先不勾，到设置页勾上时再问合不合在一起（joins）
  static func isUpgrade(_ defaults: UserDefaults) -> Bool {
    defaults.string(forKey: Prefs.notesSyncFolder) != nil
      && defaults.object(forKey: SyncLedger.key(.settings)) == nil
      && defaults.object(forKey: Prefs.syncSkipped) == nil
  }

  /// 便签那部分的名字（和类别名放在同一组勾里）
  static let notesPart = NoteSyncFolder.notesPart

  /// 这一部分同不同步（设置页的勾）
  func syncs(_ part: String) -> Bool { !skipped.contains(part) }

  /// 勾上 / 取消一部分：取消只是不再合它，账本和文件夹里的都留着（再勾上接着合，关着时本机改的照样算本机改的）
  func setSyncs(_ part: String, _ on: Bool) {
    if on { skipped.remove(part) } else { skipped.insert(part) }
    defaults.set(skipped.sorted(), forKey: Prefs.syncSkipped)
    if on {
      dismissHint()
      syncNow()
    }
  }

  /// 勾上这一类会是它第一次合（还没有这个库的账本），而文件夹里有（或者还不知道有没有）别的 Mac：设置页先问合不合在一起
  /// ——设置第一次合整个跟着别的 Mac，片段、搜索、翻译服务这些同样内容的只留文件夹那条。便签那部分不问（它没有账本，
  /// 合的时候两版都留下）
  func joins(_ part: String) -> Bool {
    guard let library, lastSync == nil || !peers.isEmpty,
      let source = sources.first(where: { $0.syncKind.rawValue == part })
    else { return false }
    // 读不出来也问（这一轮反正不合）
    return (try? source.syncLedger(library: library)) == nil
  }

  /// 不再说那句「现在也能同步别的几类」（勾上了哪一类、设置页那一节看过了）
  func dismissHint() {
    guard newKindsHint else { return }
    newKindsHint = false
    defaults.removeObject(forKey: Prefs.syncNewKindsHint)
  }

  var isEnabled: Bool { iCloudEnabled || (folder != nil && library != nil) }

  // MARK: 开关

  /// 用这个文件夹同步：没有标记的写一个（新的库），有标记的接着用那个库。返回没开成的原因（nil = 开了，调用方接着
  /// start）。文件夹里已经有别的电脑在同步时合不合在一起，由调用方先问（NoteSyncDisk.inspect）
  func enable(folder: URL, newLibrary: String? = nil, cloudGeneration expected: Int? = nil) async
    -> String?
  {
    let library: String
    do {
      library = try await preparedFolderLibrary(folder, newLibrary: newLibrary).library
    } catch {
      return error.localizedDescription
    }
    if Task.isCancelled { return String(localized: "已取消") }
    guard !publishingICloudTrial else { return String(localized: "正在切换到 iCloud") }
    if let expected, !iCloudEnabled || cloudGeneration != expected { return "iCloud 同步已关闭或账户已变更" }
    if expected == nil {
      defaults.removeObject(forKey: Self.iCloudCutoverKey)
      iCloudTrial = nil
      cancelICloudSwitch()
      cloudGeneration += 1
      iCloudEnabled = false
      defaults.removeObject(forKey: Prefs.syncICloudEnabled)
      defaults.removeObject(forKey: Prefs.syncICloudAccount)
      defaults.removeObject(forKey: Prefs.syncICloudUnconfirmedLibrary)
    }
    forgetServer()
    use(folder: folder, library: library)
    Log.sync.info("开同步：文件夹")
    return nil
  }

  private struct FolderProblem: LocalizedError {
    let errorDescription: String?
  }

  /// 只准备目标目录和库编号。调用方确认本轮仍有效后再切换当前连接。
  private func preparedFolderLibrary(_ folder: URL, newLibrary: String?) async throws
    -> (library: String, inspection: NoteSyncDisk.Inspection)
  {
    var inspection = await NoteSyncDisk.inspect(folder: folder, device: store.deviceID)
    try Task.checkCancellation()
    guard inspection.exists else {
      throw FolderProblem(errorDescription: String(localized: "这个文件夹不在了"))
    }
    if let refusal = Self.refusal(inspection) { throw FolderProblem(errorDescription: refusal) }
    if let library = inspection.marker?.library { return (library, inspection) }
    let fresh = newLibrary ?? UUID().uuidString
    if let problem = await NoteSyncDisk.createMarker(in: folder, library: fresh) {
      let latest = await NoteSyncDisk.inspect(folder: folder, device: store.deviceID)
      guard newLibrary != nil, latest.marker?.library == fresh else {
        throw FolderProblem(errorDescription: problem)
      }
      inspection = latest
    }
    try Task.checkCancellation()
    return (fresh, inspection)
  }

  /// 连这个服务器上的文件夹同步（同 enable(folder:)：没有这个文件夹的建好、没有标记的写一个；有别的电脑在用由调用方先问，
  /// NoteSyncServer.inspect）。seen：调用方刚看过的那一眼（表单「连接」先看过了，不再列一遍：U2）。镜像是新的一个子文件夹，
  /// 旧的在主线程外删掉；密码进钥匙串。返回没开成的原因
  func enable(server account: WebDAV.Account, seen: NoteSyncDisk.Inspection? = nil) async -> String?
  {
    var inspection: NoteSyncDisk.Inspection
    if let seen {
      inspection = seen
    } else {
      switch await NoteSyncServer.inspect(account, session: session, device: store.deviceID) {
      case .failure(let failure): return failure.message
      case .success(let fresh): inspection = fresh
      }
    }
    if !inspection.exists {
      if let failure = await NoteSyncServer.makeFolder(account, session: session) {
        return failure.message
      }
      inspection = NoteSyncDisk.Inspection(exists: true)
    }
    if let refusal = Self.refusal(inspection) { return refusal }
    var library = inspection.marker?.library
    if library == nil {
      let fresh = UUID().uuidString
      switch await NoteSyncServer.createMarker(account, session: session, library: fresh) {
      case nil: library = fresh
      case .exists?: return String(localized: "这个文件夹里刚有别的电脑开始同步，再连接一次")
      case let failure?: return failure.message
      }
    }
    // 表单收起了（「取消」、Esc）：什么都不记（这之后没有 await，过了这里就是开成了）
    if Task.isCancelled { return String(localized: "已取消") }
    guard !publishingICloudTrial else { return String(localized: "正在切换到 iCloud") }
    let mirror = mirrors.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    do {
      try FileManager.default.createDirectory(at: mirror, withIntermediateDirectories: true)
    } catch {
      return error.localizedDescription
    }
    do {
      try savePassword(account.password)
    } catch {
      LocalLog.storage.error("WebDAV 钥匙串连接写入失败：\(error.localizedDescription, privacy: .public)")
      try? FileManager.default.removeItem(at: mirror)
      return error.localizedDescription
    }
    // 切到服务器时结束 iCloud 的账户跟踪，让尚未返回的云盘准备结果失效。
    defaults.removeObject(forKey: Self.iCloudCutoverKey)
    iCloudTrial = nil
    cancelICloudSwitch()
    cloudGeneration += 1
    iCloudEnabled = false
    defaults.removeObject(forKey: Prefs.syncICloudEnabled)
    defaults.removeObject(forKey: Prefs.syncICloudAccount)
    defaults.removeObject(forKey: Prefs.syncICloudUnconfirmedLibrary)
    password = account.password
    defaults.set(account.folder.absoluteString, forKey: Prefs.syncServer)
    defaults.set(account.user, forKey: Prefs.syncServerUser)
    server = account.folder
    serverUser = account.user
    pausedUntil = nil
    backoffs = 0
    rejected = false
    use(folder: mirror, library: library)
    Log.sync.info("开同步：服务器")
    removeStaleMirrors()
    return nil
  }

  /// 这个文件夹（本机的，或者服务器上的）能不能拿来同步：不能的话说为什么
  private static func refusal(_ inspection: NoteSyncDisk.Inspection) -> String? {
    if inspection.markerUnreadable {
      return String(localized: "这个文件夹里的同步记录还没下载完（或者读不出来），稍后再试")
    }
    if let marker = inspection.marker, marker.format > NoteSyncFolder.format {
      return String(localized: "这个文件夹是更新版本的 Kitty Tools 用的，先更新再同步")
    }
    if inspection.marker == nil, inspection.devices > 0 {
      return String(localized: "这个文件夹里有别的电脑同步过的数据，却找不到同步记录（可能还没下载完），稍后再试")
    }
    // 没同步过的文件夹要是空的：不往「文稿」这种放着别的东西的文件夹里撒子文件夹
    if inspection.marker == nil, !inspection.empty {
      return String(localized: "这个文件夹里已经有别的东西了，换一个空文件夹来同步")
    }
    return nil
  }

  /// 记下同步的文件夹（连服务器时是镜像）和库编号
  private func use(folder: URL, library: String?) {
    defaults.set(folder.path, forKey: Prefs.notesSyncFolder)
    defaults.set(library, forKey: Prefs.notesSyncLibrary)
    // 这一版里开的同步（合不合在一起已经问过）：勾存一份，下次启动不当成升级上来的（isUpgrade）
    defaults.set(skipped.sorted(), forKey: Prefs.syncSkipped)
    self.folder = folder
    self.library = library
    cache = NoteSyncDisk.Cache()
    settled = [:]
  }

  /// 不再连服务器：偏好、钥匙串里的密码清掉，镜像在主线程外删掉（只在连过服务器时碰钥匙串）
  private func forgetServer(wasConnected: Bool = false, removesCredential: Bool = true) {
    let wasServer = wasConnected || server != nil || defaults.string(forKey: Prefs.syncServer) != nil
    defaults.removeObject(forKey: Prefs.syncServer)
    defaults.removeObject(forKey: Prefs.syncServerUser)
    server = nil
    serverUser = nil
    password = nil
    pausedUntil = nil
    backoffs = 0
    rejected = false
    uploading = 0
    guard wasServer else { return }
    if removesCredential {
      do {
        try savePassword(nil)
      } catch {
        LocalLog.storage.error("WebDAV 钥匙串删除失败：\(error.localizedDescription, privacy: .public)")
      }
    }
    removeStaleMirrors()
  }

  /// sync-server/ 下不是当前镜像的删掉（主线程外；E14）：停止同步、换了服务器、启动时（上次没删完就退了，AppDelegate 调）。
  /// 在跑的那一轮可能正往旧镜像里写（拿下来的文件、写出去的便签），等它走完再删——不然删和写交错，一份各台的明文留在数据
  /// 目录里。留哪个**等完了再看**：这期间可能又连上了新服务器（停止同步紧接着连接），按调用时的样子会把新镜像删掉，下一轮
  /// push 还会把账上有、镜像里没了的当成本机删了去服务器上删。没连服务器时全删
  func removeStaleMirrors() {
    let running = task
    Task { [weak self] in
      await running?.value
      guard let self else { return }
      let current = (iCloudTrial?.folder ?? folder).flatMap { folder in
        (iCloudTrial?.server ?? server) != nil
          && folder.deletingLastPathComponent().standardizedFileURL.path
            == mirrors.standardizedFileURL.path
          ? folder : nil
      }
      await NoteSyncServer.removeMirrors(in: mirrors, keeping: current)
    }
  }

  /// 「更新密码…」（E1）：只换钥匙串里的密码，镜像和它的账都留着（不用整份重新下载）；换完马上接着同步（用户主动的一轮）
  func updatePassword(_ new: String) throws {
    guard server != nil else {
      throw FolderProblem(errorDescription: String(localized: "WebDAV 同步已关闭"))
    }
    do {
      try savePassword(new)
    } catch {
      LocalLog.storage.error("WebDAV 钥匙串更新密码失败：\(error.localizedDescription, privacy: .public)")
      throw error
    }
    password = new
    rejected = false
    syncNow(manual: true)
  }

  /// 服务器拒了这组用户名密码（401 / 403）、钥匙串里没有密码：设置页那一行给「更新密码…」
  var needsPassword: Bool {
    switch status {
    case .stopped(.unauthorized), .stopped(.forbidden), .stopped(.noPassword): true
    default: false
    }
  }

  /// 不同步了：文件夹里的东西留着，本机的便签不动；为同步留着的几份缓存放掉。在跑的那一轮取消掉（网络请求停下来，
  /// 它看到文件夹换了就收手：文件头），镜像等它走完再删
  func disable() {
    guard !publishingICloudTrial else { return }
    defaults.removeObject(forKey: Self.iCloudCutoverKey)
    iCloudTrial = nil
    cancelICloudSwitch()
    task?.cancel()
    cloudGeneration += 1
    iCloudEnabled = false
    defaults.removeObject(forKey: Prefs.syncICloudEnabled)
    defaults.removeObject(forKey: Prefs.syncICloudAccount)
    defaults.removeObject(forKey: Prefs.syncICloudUnconfirmedLibrary)
    stop()
    SyncLedger.forget()
    for source in sources { source.syncStopped() }
    defaults.removeObject(forKey: Prefs.notesSyncFolder)
    defaults.removeObject(forKey: Prefs.notesSyncLibrary)
    forgetServer()
    folder = nil
    library = nil
    cache = NoteSyncDisk.Cache()
    settled = [:]
    peers = []
    lastSync = nil
    downloading = 0
  }

  /// 同时在多台 Mac 首次开启时使用共同的初始库编号。
  private static let initialCloudLibrary = "84BD9190-7E13-48BE-B6EC-00DD179B5745"

  /// 切换现有连接前验证目标；首次开启可以保留意愿，由定时轮询等待系统就绪。
  func enableICloud() {
    guard !isSwitchingToICloud, pendingICloudJoin == nil else { return }
    guard !iCloudEnabled, folder != nil || server != nil else {
      disable()
      iCloudEnabled = true
      defaults.set(true, forKey: Prefs.syncICloudEnabled)
      start()
      return
    }
    switchToICloud(confirmedJoin: nil)
  }

  /// 取消首次加入同时关闭开启意愿；取消切换则继续使用原连接。
  func dismissICloudJoin() {
    guard let joining = pendingICloudJoin else { return }
    pendingICloudJoin = nil
    if iCloudTrial != nil { return restoreICloudTrial() }
    if iCloudEnabled, folder == nil
      || defaults.string(forKey: Prefs.syncICloudUnconfirmedLibrary) == joining.library
    {
      disable()
    }
  }

  /// 确认针对刚才显示的目标，旧连接保留到复核成功。
  func confirmICloudJoin(_ joining: ICloudJoin) {
    guard !isSwitchingToICloud, joining.generation == cloudGeneration else { return }
    pendingICloudJoin = nil
    switchToICloud(confirmedJoin: joining)
  }

  /// 异步预检与切换共用一条入口，等待合并确认期间继续使用原连接。
  private func switchToICloud(confirmedJoin: ICloudJoin?) {
    let generation = cloudGeneration
    iCloudSwitchProblem = nil
    isSwitchingToICloud = true
    cloudSwitchTask = Task { [weak self] in
      guard let self else { return }
      do {
        let location = try await iCloudLocation()
        try Task.checkCancellation()
        let (library, _) = try await preparedFolderLibrary(
          location.folder, newLibrary: Self.initialCloudLibrary)
        try await checkICloudTarget(location.folder, library: library)
        let confirmed = try await iCloudLocation()
        let inspection = await NoteSyncDisk.inspect(folder: location.folder, device: store.deviceID)
        guard !Task.isCancelled, cloudGeneration == generation else { return }
        guard confirmed.account == location.account, confirmed.folder == location.folder else {
          throw NoteSyncDisk.ICloudFailure.accountChanged
        }
        guard inspection.marker?.library == library else { throw NoteSyncDisk.ICloudFailure.libraryChanged }
        if let confirmedJoin {
          guard confirmedJoin.account == location.account, confirmedJoin.folder == location.folder
          else { throw NoteSyncDisk.ICloudFailure.accountChanged }
          guard confirmedJoin.library == library else { throw NoteSyncDisk.ICloudFailure.libraryChanged }
        }
        if inspection.devices > 0, confirmedJoin == nil {
          pendingICloudJoin = ICloudJoin(
            folder: location.folder, account: location.account, library: library,
            devices: inspection.devices, notes: inspection.notes, generation: generation)
          isSwitchingToICloud = false
          cloudSwitchTask = nil
          return
        }
        cloudSwitchTask = nil
        if iCloudTrial != nil, confirmedJoin != nil {
          iCloudTrial?.joinApproved = true
          isSwitchingToICloud = false
          syncNow()
          return
        }
        if !iCloudEnabled, let oldFolder = folder, let oldLibrary = self.library {
          startICloudTrial(
            folder: location.folder, library: library, account: location.account,
            oldFolder: oldFolder, oldLibrary: oldLibrary, joinApproved: confirmedJoin != nil)
          return
        }
        disable()
        iCloudEnabled = true
        defaults.set(true, forKey: Prefs.syncICloudEnabled)
        defaults.set(location.account, forKey: Prefs.syncICloudAccount)
        if confirmedJoin == nil {
          defaults.set(library, forKey: Prefs.syncICloudUnconfirmedLibrary)
        }
        use(folder: location.folder, library: library)
        start()
      } catch {
        guard !Task.isCancelled, cloudGeneration == generation else { return }
        cloudSwitchTask = nil
        isSwitchingToICloud = false
        iCloudSwitchProblem = error.localizedDescription
        LocalLog.storage.error("icloud-sync switch failed reason=\(error.localizedDescription, privacy: .public)")
      }
    }
  }

  private func cancelICloudSwitch() {
    cloudSwitchTask?.cancel()
    cloudSwitchTask = nil
    isSwitchingToICloud = false
    iCloudSwitchProblem = nil
    pendingICloudJoin = nil
  }

  /// 开关取消试连接时继续原来的同步。
  func disableICloud() {
    guard !publishingICloudTrial else { return }
    if iCloudTrial != nil { restoreICloudTrial() } else { disable() }
  }

  /// 试读目标库时暂停旧轮次，保留偏好、密码与镜像，进程退出也会从旧连接继续。
  private func startICloudTrial(
    folder target: URL, library targetLibrary: String, account: String,
    oldFolder: URL, oldLibrary: String, joinApproved: Bool
  ) {
    iCloudTrial = ICloudTrial(
      account: account, joinApproved: joinApproved, folder: oldFolder, library: oldLibrary,
      server: server, serverUser: serverUser,
      password: password, rejected: rejected, pausedUntil: pausedUntil, lastSync: lastSync,
      status: status, needsAttention: needsAttention, stoppedSince: stoppedSince, told: told)
    task?.cancel()
    cloudGeneration += 1
    stop()
    iCloudEnabled = true
    server = nil
    serverUser = nil
    password = nil
    rejected = false
    pausedUntil = nil
    folder = target
    library = targetLibrary
    cache = NoteSyncDisk.Cache()
    settled = [:]
    start()
  }

  /// 取消后重新启动旧轮次，旧镜像与钥匙串无需重建。
  private func restoreICloudTrial() {
    guard let trial = iCloudTrial else { return }
    iCloudTrial = nil
    task?.cancel()
    cloudGeneration += 1
    stop()
    iCloudEnabled = false
    folder = trial.folder
    library = trial.library
    server = trial.server
    serverUser = trial.serverUser
    password = trial.password
    rejected = trial.rejected
    pausedUntil = trial.pausedUntil
    lastSync = trial.lastSync
    // 401/403 的自动轮会直接返回，必须恢复状态才仍能点「更新密码」。
    if case .stopped = trial.status {
      status = trial.status
      needsAttention = trial.needsAttention
      stoppedSince = trial.stoppedSince
      told = trial.told
    }
    secretSync?.syncStopped()
    cache = NoteSyncDisk.Cache()
    settled = [:]
    peers = []
    start()
  }

  /// 试读失败立即恢复原连接，错误仍留在 iCloud 开关旁。
  private func failICloudTrial(_ message: String) -> Bool {
    guard iCloudTrial != nil else { return false }
    restoreICloudTrial()
    iCloudSwitchProblem = message
    LocalLog.storage.error("icloud-sync trial failed reason=\(message, privacy: .public)")
    return true
  }

  /// 完整试写通过后先保存交接，再发布设备目录。重启可以继续尚未发布的同一份数据。
  private func commitICloudTrial(
    _ trial: ICloudTrial, folder: URL, library: String, deviceChange: [String: String],
    publishedEpoch: Int?, device: String, stage: UUID
  ) async -> Problem? {
    var commit = [
      "account": trial.account, "folder": folder.path, "library": library,
      "removeServerCredential": trial.server == nil ? "false" : "true",
      "stage": stage.uuidString, "device": device,
    ]
    commit.merge(deviceChange) { _, next in next }
    commit["publishedEpoch"] = publishedEpoch.map(String.init)
    publishingICloudTrial = true
    isSwitchingToICloud = true
    defer {
      publishingICloudTrial = false
      isSwitchingToICloud = false
    }
    defaults.set(commit, forKey: Self.iCloudCutoverKey)
    do {
      // 发布会被其它设备消费，先要求本机偏好系统落下可恢复的交接。
      guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
      try await NoteSyncDisk.publishICloudDevice(
        folder: folder, library: library, device: device, id: stage)
    } catch {
      LocalLog.storage.error(
        "icloud-sync publish failed id=\(stage.uuidString, privacy: .public) reason=\(error.localizedDescription, privacy: .public)"
      )
      defaults.removeObject(forKey: Self.iCloudCutoverKey)
      _ = defaults.synchronize()
      await NoteSyncDisk.discardICloudStage(folder: folder, id: stage)
      return .failed(error.localizedDescription)
    }
    iCloudTrial = nil
    defaults.set(true, forKey: Prefs.syncICloudEnabled)
    defaults.removeObject(forKey: Prefs.syncICloudUnconfirmedLibrary)
    defaults.set(trial.account, forKey: Prefs.syncICloudAccount)
    use(folder: folder, library: library)
    forgetServer(wasConnected: trial.server != nil, removesCredential: false)
    return nil
  }

  /// 中断在切换偏好写入之间时，启动先恢复已提交的连接，保留尚待完成的本机操作。
  private static func finishCommittedICloudPreferences(in defaults: UserDefaults) {
    guard let commit = defaults.dictionary(forKey: iCloudCutoverKey) as? [String: String],
      let account = commit["account"], let folder = commit["folder"], let library = commit["library"]
    else { return }
    defaults.set(true, forKey: Prefs.syncICloudEnabled)
    defaults.removeObject(forKey: Prefs.syncICloudUnconfirmedLibrary)
    defaults.set(account, forKey: Prefs.syncICloudAccount)
    defaults.set(folder, forKey: Prefs.notesSyncFolder)
    defaults.set(library, forKey: Prefs.notesSyncLibrary)
    defaults.removeObject(forKey: Prefs.syncServer)
    defaults.removeObject(forKey: Prefs.syncServerUser)
    if commit["stage"] == nil, commit["newDevice"] == nil, commit["publishedEpoch"] == nil,
      commit["removeServerCredential"] != "true"
    {
      defaults.removeObject(forKey: iCloudCutoverKey)
    }
  }

  /// 中断发生在发布前或发布后时，等目标库就绪再确认同一份设备目录。
  private func finishStagedICloudPublication() async -> Problem? {
    guard iCloudTrial == nil,
      let commit = defaults.dictionary(forKey: Self.iCloudCutoverKey) as? [String: String],
      let rawID = commit["stage"], let stage = UUID(uuidString: rawID),
      let device = commit["device"],
      let folder, let library, commit["folder"] == folder.path, commit["library"] == library
    else { return nil }
    do {
      try await NoteSyncDisk.publishICloudDevice(
        folder: folder, library: library, device: device, id: stage)
      return nil
    } catch {
      LocalLog.storage.error(
        "icloud-sync pending publish failed id=\(rawID, privacy: .public) reason=\(error.localizedDescription, privacy: .public)"
      )
      return .failed(error.localizedDescription)
    }
  }

  /// 没有切换交接的暂存只属于中断的试写，可在原连接上继续运行时清除。
  private func discardUncommittedICloudStage() async {
    let committed = defaults.dictionary(forKey: Self.iCloudCutoverKey) as? [String: String]
    guard !publishingICloudTrial,
      let pending = defaults.dictionary(forKey: Self.iCloudStagingKey) as? [String: String],
      let path = pending["folder"], let rawID = pending["id"], let id = UUID(uuidString: rawID),
      committed?["stage"] != rawID
    else { return }
    if await NoteSyncDisk.discardICloudStage(folder: URL(filePath: path), id: id),
      defaults.dictionary(forKey: Self.iCloudStagingKey) as? [String: String] == pending
    {
      defaults.removeObject(forKey: Self.iCloudStagingKey)
    }
  }

  /// 重启或失败后复用已经发布的编号，避免用户便签再次换号或旧钥匙串内容传到其它连接。
  private func finishLocalICloudCutover() -> Problem? {
    guard iCloudEnabled, iCloudTrial == nil,
      let commit = defaults.dictionary(forKey: Self.iCloudCutoverKey) as? [String: String],
      commit["folder"] == folder?.path, commit["library"] == library
    else { return nil }
    let epoch = commit["publishedEpoch"].flatMap(Int.init)
    if let expected = commit["newDevice"], store.deviceID != expected {
      guard store.deviceID == commit["oldDevice"] else {
        return .failed(String(localized: "本机同步数据已变化，请重新切换"))
      }
      let ids = Set((commit["noteIDs"] ?? "").split(separator: "\n").map(String.init))
      if let problem = reidentifyNotes(bumping: ids, to: expected, publishedEpoch: epoch) { return problem }
    } else if let epoch {
      do {
        let current = try store.meta(Self.epochKey).flatMap(Int.init) ?? 0
        if current < epoch { try store.setMeta(Self.epochKey, String(epoch)) }
      } catch {
        return .failed(error.localizedDescription)
      }
    }
    if commit["removeServerCredential"] == "true" {
      do {
        try savePassword(nil)
      } catch {
        // 旧连接已经停用，清理独立重试，不暂停新库。
        LocalLog.storage.error("iCloud 切换后旧 WebDAV 凭据待清理：\(error.localizedDescription, privacy: .public)")
        return nil
      }
    }
    defaults.removeObject(forKey: Self.iCloudCutoverKey)
    return nil
  }

  /// 切换和首次开启使用同一套预检。密钥加密记录由目标库各自的钥匙串访问状态处理。
  private func checkICloudTarget(_ folder: URL, library: String) async throws {
    let notesOn = syncs(Self.notesPart) && featureOn(Self.notesPart)
    let kinds = sources.map(\.syncKind).filter { kind in
      kind != .secrets && syncs(kind.rawValue) && featureOn(kind.rawValue)
    }
    try await NoteSyncDisk.checkWritableICloudFolder(
      folder, library: library, device: store.deviceID, syncsNotes: notesOn,
      includesImages: notesOn && store.images != nil, kinds: kinds)
    if secretSync != nil, syncs(SyncRecords.Kind.services.rawValue),
      featureOn(SyncRecords.Kind.services.rawValue)
    {
      _ = try await NoteSyncDisk.secretConfiguration(in: folder, library: library)
    }
  }

  /// 每轮先核对系统账户和云盘目录，避免退出或切换 Apple 账户后继续使用上次缓存的路径。
  private func prepareICloud() async -> Bool {
    let generation = cloudGeneration
    do {
      let location = try await iCloudLocation()
      guard iCloudEnabled, generation == cloudGeneration else { return false }
      if let trial = iCloudTrial {
        guard location.account == trial.account, location.folder == folder else {
          throw NoteSyncDisk.ICloudFailure.accountChanged
        }
        return true
      }
      if let account = defaults.string(forKey: Prefs.syncICloudAccount), account != location.account
      {
        throw NoteSyncDisk.ICloudFailure.accountChanged
      }
      if folder != location.folder || library == nil {
        let (target, _) = try await preparedFolderLibrary(
          location.folder, newLibrary: Self.initialCloudLibrary)
        try await checkICloudTarget(location.folder, library: target)
        let confirmed = try await iCloudLocation()
        let inspection = await NoteSyncDisk.inspect(folder: location.folder, device: store.deviceID)
        guard iCloudEnabled, generation == cloudGeneration else { return false }
        guard confirmed.account == location.account, confirmed.folder == location.folder else {
          throw NoteSyncDisk.ICloudFailure.accountChanged
        }
        guard inspection.marker?.library == target else { throw NoteSyncDisk.ICloudFailure.libraryChanged }
        if inspection.devices > 0, library != target {
          pendingICloudJoin = ICloudJoin(
            folder: location.folder, account: location.account, library: target,
            devices: inspection.devices, notes: inspection.notes, generation: generation)
          return false
        }
        if library != target {
          defaults.set(target, forKey: Prefs.syncICloudUnconfirmedLibrary)
        }
        use(folder: location.folder, library: target)
        Log.storage.info("icloud-sync drive folder connected")
      }
      defaults.set(location.account, forKey: Prefs.syncICloudAccount)
      cloudFailure = nil
      return true
    } catch {
      guard iCloudEnabled, generation == cloudGeneration else { return false }
      let reason = error.localizedDescription
      if failICloudTrial(reason) { return false }
      if cloudFailure != reason {
        LocalLog.storage.error(
          "icloud-sync prepare failed type=\(String(reflecting: type(of: error)), privacy: .public) reason=\(reason, privacy: .public)"
        )
        cloudFailure = reason
      }
      halt(.failed(reason))
      return false
    }
  }

  /// 开始（开着同步时）：马上一轮，之后每 interval 秒一轮
  func start() {
    guard isEnabled else { return }
    timer?.invalidate()
    let interval = roundInterval
    let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.syncNow()
        // 连服务器的，电脑多了就隔久一点
        if self.server != nil { self.timer?.fireDate = .now.addingTimeInterval(self.roundInterval) }
      }
    }
    // 晚几秒没关系（同步盘本来就是几秒到几分钟的延迟）：让系统把这次唤醒和别的计时器并在一起
    timer.tolerance = interval / 4
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    syncNow()
  }

  /// 停（便签这个功能关了、不同步了）：在走的那一轮走完就不再有下一轮
  func stop() {
    if timer != nil { Log.sync.info("停下同步") }
    cancelICloudSwitch()
    timer?.invalidate()
    timer = nil
    again = false
    againManual = false
    confirmed = [:]
    pending = [:]
    braked = nil
    status = .off
    recovered()
  }

  /// 马上合一轮（醒来时、刹车的「继续」、打开全部便签窗口……）；一轮没完就排在它后面。停着（stop 之后）不起。
  /// manual：用户主动要的（设置里「立即同步」、更新了密码）——服务器拒过这组密码之后（E1）只有这种还发请求
  func syncNow(manual: Bool = false) {
    guard isEnabled, timer != nil else { return }
    guard task == nil else {
      again = true
      againManual = againManual || manual
      return
    }
    task = Task { [weak self] in
      await self?.round(manual: manual)
      guard let self else { return }
      task = nil
      // 走这一轮时被停了：状态回到关着
      guard timer != nil else {
        status = .off
        return
      }
      if again {
        let manual = againManual
        again = false
        againManual = false
        syncNow(manual: manual)
      }
    }
  }

  /// 刹车那里点了「继续」
  func confirmTrashing() {
    allowTrashing()
    syncNow()
  }

  /// 下一轮不刹，只要要放进最近删除的不比现在等着的多（单测直接调它再 await round）
  func allowTrashing() {
    if case .waiting = status { confirmed = pending }
  }

  // MARK: 一轮

  /// 合一轮、写出去（单测直接 await 它）。manual 同 syncNow
  func round(manual: Bool = false) async {
    let previousStatus = status
    if iCloudTrial == nil { await discardUncommittedICloudStage() }
    if iCloudEnabled {
      guard pendingICloudJoin == nil, !isSwitchingToICloud else { return }
      status = .syncing
      if !(await prepareICloud()) { return }
      let generation = cloudGeneration
      let publication = await finishStagedICloudPublication()
      guard cloudGeneration == generation else { return }
      if let publication { return halt(publication) }
      if let problem = finishLocalICloudCutover() { return halt(problem) }
    }
    let cloudRound = cloudGeneration
    guard let folder, let library else { return }
    // 服务器拒过这组用户名密码（E1）：自动的轮不再带着它去试（每一次都是一次登录失败），停在原来的「密码不对」
    if rejected, !manual { return }
    Log.sync.info("一轮开始\(manual ? "（立即同步）" : "") · \(server != nil ? "服务器" : "文件夹")")
    status = .syncing
    // 刹车的「继续」：每部分只用自己的额度，走到刹车那一步（这一轮定了停不停）才用掉
    let allowance = confirmed
    let notesOn = syncs(Self.notesPart) && featureOn(Self.notesPart)
    if notesOn { store.flush() }
    // 这一轮没整轮走完（停在哪一步）的话下一轮都照常合
    let previous = settled
    settled = [:]
    var settling: [String: Inputs] = [:]
    var skipping: Set<String> = []
    // 连服务器：先把服务器上变了的拿进镜像（文件头）
    var account: WebDAV.Account?
    var pulled: NoteSyncServer.Pulled?
    if server != nil {
      guard let current = self.account() else {
        return halt(.noPassword)
      }
      if let pausedUntil, clock() < pausedUntil { return halt(.busy(pausedUntil)) }
      let result = await NoteSyncServer.pull(
        current, session: session, mirror: folder, device: store.deviceID,
        images: notesOn ? store.images?.directory : nil,
        // 首次发布加密配置最多需要一次条件写入和一次读取，预留在每轮总额度里。
        budget: NoteSyncServer.budget - (secretSync == nil ? 0 : 2))
      guard self.folder == folder, self.library == library else { return }
      if let failure = result.failure { return fail(failure) }
      if result.missing { return halt(.missingFolder) }
      pausedUntil = nil
      backoffs = 0
      rejected = false
      account = current
      pulled = result
    }
    if let secretSync {
      if syncs(SyncRecords.Kind.services.rawValue), featureOn(SyncRecords.Kind.services.rawValue) {
        await secretSync.prepare(
          folder: folder, library: library, createsConfiguration: iCloudTrial == nil)
      } else {
        secretSync.syncStopped()
      }
    }
    guard self.folder == folder, self.library == library, cloudRound == cloudGeneration else {
      return
    }
    var secretPublishProblem: String?
    if let account, let secretSync, secretSync.access != nil {
      do {
        let replaced = try await NoteSyncServer.publishSecretConfiguration(
          account, session: session, mirror: folder)
        guard self.folder == folder, self.library == library, cloudRound == cloudGeneration else {
          return
        }
        if replaced { await secretSync.prepare(folder: folder, library: library) }
      } catch {
        guard self.folder == folder, self.library == library, cloudRound == cloudGeneration else {
          return
        }
        secretSync.syncStopped()
        secretSync.report(error, stage: "webdav-configuration", library: library)
        switch error {
        case .busy, .unauthorized, .forbidden: return fail(error)
        default: break
        }
        secretPublishProblem = error.message
      }
    }
    guard self.folder == folder, self.library == library, cloudRound == cloudGeneration else {
      return
    }
    let secretAccess = secretSync?.access
    let sources = self.sources.filter {
      ($0.syncKind == .secrets || syncs($0.syncKind.rawValue)) && featureOn($0.syncKind.rawValue)
        && ($0.syncKind != .secrets
          || (secretAccess != nil && syncs(SyncRecords.Kind.services.rawValue)))
    }
    let epoch: Int
    do {
      epoch = try store.meta(Self.epochKey).flatMap { Int($0) } ?? 0
    } catch {
      return halt(.failed(error.localizedDescription))
    }
    var snapshot = await NoteSyncDisk.read(
      folder: folder, cache: cache, kinds: sources.map(\.syncKind), device: store.deviceID,
      secretAccess: secretAccess, waitsForDeviceInfo: iCloudEnabled, localEpoch: epoch)
    // 读的时候被关了、换了文件夹：这一轮作废
    guard self.folder == folder, self.library == library, cloudRound == cloudGeneration else {
      return
    }
    cache = snapshot.cache
    downloading = snapshot.downloading
    if let pulled {
      downloading = pulled.waiting
      // 服务器上还有没拿下来的：镜像里是旧的那几份，这一轮哪部分都不算读清楚
      if pulled.waiting > 0 {
        snapshot.unsettled.formUnion([Self.notesPart] + sources.map(\.syncKind.rawValue))
      }
    }
    if snapshot.missing {
      if failICloudTrial(String(localized: Self.notice(.missingFolder))) { return }
      return halt(.missingFolder)
    }
    // 文件夹里的东西信得过之前什么都不动（换编号也不）
    if snapshot.markerUnreadable || snapshot.unreadableInfo.contains(store.deviceID)
      || !snapshot.pendingCloudDevices.isEmpty
    {
      if !snapshot.pendingCloudDevices.isEmpty, previousStatus != .stopped(.downloading) {
        Log.storage.info(
          "icloud-sync waiting for device records count=\(snapshot.pendingCloudDevices.count)")
      }
      if failICloudTrial(String(localized: Self.notice(.downloading))) { return }
      return halt(.downloading)
    }
    if let stop = NoteSyncFolder.check(snapshot.folder.marker, library: library) {
      let failure = problem(for: stop, in: snapshot)
      if failICloudTrial(String(localized: Self.notice(failure))) { return }
      return halt(failure)
    }
    guard canMergeNewICloudLibrary(folder, library: library, snapshot: snapshot) else { return }
    let trial = iCloudTrial
    var deviceChange: [String: String] = [:]
    var validateAfterWrite: [() -> Problem?] = []
    var applyAfterWrite: [() -> Problem?] = []
    if let error = snapshot.secretProblem {
      secretSync?.report(error, stage: "read", library: library)
    }
    peers = snapshot.peers.filter { $0.id != store.deviceID }.sorted {
      ($0.name ?? $0.id).localizedStandardCompare($1.name ?? $1.id) == .orderedAscending
    }

    var plan = NoteSyncFolder.Publish()
    var device = store.deviceID
    // 切换到曾用过的库时使用新设备路径，避免对端用同一路径残留的旧 device.json 读取新文件。
    let replacesPublishedDevice = trial != nil && snapshot.folder.devices[device]?.name != nil
    var localNotes = store.notes
    var projected: (notes: [Note], erased: [String: NoteSync.Tombstone])?
    let localImages = notesOn ? store.images?.fileNames() ?? [] : []
    let noteInputs = Inputs.notes(
      stamps: snapshot.stamps[Self.notesPart] ?? [], generation: store.generation,
      device: store.deviceID, epoch: epoch, images: localImages,
      folderImages: snapshot.folder.images)
    let notesSettled = !snapshot.unsettled.contains(Self.notesPart)
    let imagesDueNow = imagesDue.map { clock() >= $0 } ?? false
    if notesOn, notesSettled, !imagesDueNow, previous[Self.notesPart] == noteInputs {
      settling[Self.notesPart] = noteInputs
      skipping.insert(Self.notesPart)
    } else if notesOn {
      // 库被退回去了吗（文件头注释）：① 钟；② 第几轮——恢复之后又打了字、计数追上了也认得出来（光看钟认不出：同一台
      // 电脑同一个计数的两回改动，钟分不出来）。认出来就换编号，和自己文件夹里那一版不一样的都记一笔新编号的改动（走另存
      // 那条路，两版都留下）
      var regressed = NoteSyncFolder.regressed(
        local: store.notes, folder: snapshot.folder, device: store.deviceID)
      let own = snapshot.folder.devices[store.deviceID]
      let rolledBack = (own?.epoch ?? 0) > epoch
      if rolledBack, let own {
        regressed.formUnion(store.notes.filter { own.notes[$0.id] != $0 }.map(\.id))
      }
      if !regressed.isEmpty || rolledBack || replacesPublishedDevice {
        let newDevice = UUID().uuidString
        if trial != nil {
          let originalDevice = device
          let generation = store.generation
          let changes = regressed
          localNotes = localNotes.map { note in
            changes.contains(note.id)
              ? NoteStore.reidentifiedForSync(note, from: originalDevice, to: newDevice) : note
          }
          validateAfterWrite.append {
            guard self.store.deviceID == originalDevice, self.store.generation == generation else {
              return .failed(String(localized: "本机同步数据已变化，请重新切换"))
            }
            return nil
          }
          deviceChange = [
            "oldDevice": originalDevice, "newDevice": newDevice,
            "noteIDs": changes.sorted().joined(separator: "\n"),
          ]
        } else {
          if let problem = reidentifyNotes(bumping: regressed, to: newDevice) { return halt(problem) }
          localNotes = store.notes
        }
        device = newDevice
      }
      var held: Set<String> = []
      var merged = false
      switch NoteSyncFolder.round(
        local: localNotes, erased: store.erased, folder: snapshot.folder, library: library,
        now: clock())
      {
      case .failure(let reason):
        return halt(problem(for: reason, in: snapshot))
      case .success(let round):
        if round.brakes, round.trashing > allowance[Self.notesPart] ?? 0 {
          return wait(
            [Self.notesPart: round.trashing], title: "便签同步先停下了",
            detail: "这一轮要把 \(round.trashing) 条便签放进「最近删除」")
        }
        merged = !round.merges.isEmpty
        held = editing().intersection(round.merges.keys)
        let merges = round.merges.filter { !held.contains($0.key) }
        if trial != nil {
          projected = Self.projectNotes(
            local: localNotes, erased: store.erased, merges: merges, tombstones: round.tombstones)
          applyAfterWrite.append { self.applySyncedNotes(merges, tombstones: round.tombstones) }
        } else {
          if let problem = applySyncedNotes(merges, tombstones: round.tombstones) { return halt(problem) }
          localNotes = store.notes
        }
      }
      plan = NoteSyncFolder.publish(
        local: projected?.notes ?? localNotes, erased: projected?.erased ?? store.erased,
        own: snapshot.folder.devices[device],
        localImages: localImages, folderImages: snapshot.folder.images)
      // 没换进来的那几条也先不写出去（还是没合的样子：别的电脑会把它当成和自己各改各的、另存一条）
      plan.writes.removeAll { held.contains($0.id) }
      if trial == nil {
        plan.imageDeletes = purgeImages(snapshot, localImages: localImages, readable: notesSettled)
      }
      // 什么都没换、什么都不用写（也没换编号）：输入不变的话下一轮也一样
      if notesSettled, !merged, plan.isEmpty, regressed.isEmpty, !rolledBack {
        settling[Self.notesPart] = noteInputs
      }
    }

    if !notesOn, replacesPublishedDevice {
      let original = device
      device = UUID().uuidString
      deviceChange = ["oldDevice": original, "newDevice": device, "noteIDs": ""]
      validateAfterWrite.append {
        self.store.deviceID == original
          ? nil : .failed(String(localized: "本机同步数据已变化，请重新切换"))
      }
    }

    // 别的几类：一类一类合，落进各自的库（账本同一个事务），要写的文件交给 write；哪一类停了只跳过它
    var kindFiles: [SyncRecords.Kind: Data] = [:]
    var waiting: [String: Int] = [:]
    var trouble: Problem? = secretPublishProblem.map(Problem.failed)
    for source in sources {
      let part = source.syncKind.rawValue
      switch merge(
        source, snapshot: snapshot, library: library, device: device, allowance: allowance[part] ?? 0,
        previous: previous[part], delayingApply: trial != nil,
        validation: &validateAfterWrite, deferred: &applyAfterWrite)
      {
      case .done(let data, let inputs):
        if let data { kindFiles[source.syncKind] = data }
        settling[part] = inputs
      case .unchanged(let inputs):
        settling[part] = inputs
        skipping.insert(part)
      case .skipped: break
      case .braked(let count): waiting[part] = count
      case .problem(let problem): trouble = trouble ?? problem
      }
    }
    if trial != nil {
      if let trouble { return halt(trouble) }
      if !waiting.isEmpty {
        return wait(waiting, title: "同步先停下了", detail: "确认同步删除后继续切换")
      }
    }

    // 便签、墓碑要动：先在库里记「第几轮」+1，device.json 最后写（NoteSyncDisk.write）——文件夹里的比库里的大就是库被
    // 退回去了；没写成的话文件夹里的小，不会认错。这一轮没合便签：照文件夹里已经写着的写（不往小里写——库被退回去了的话，
    // 等便签再勾上时还认得出来）
    var next = notesOn ? epoch : max(epoch, snapshot.folder.devices[store.deviceID]?.epoch ?? 0)
    let activePublication = snapshot.folder.devices[device]?.publication != nil
    let advancesEpoch = plan.touchesNotes || trial != nil
      || (activePublication
        && (!kindFiles.isEmpty || !plan.uploads.isEmpty || !plan.imageDeletes.isEmpty))
    if advancesEpoch {
      // 切换库即使只带类别，也用新轮次区分云盘晚到的旧设备记录。
      guard next < Int.max else {
        return halt(.failed(NoteSyncDisk.ICloudFailure.deviceInfoUnreadable.localizedDescription))
      }
      next += 1
      let epoch = next
      let saveEpoch = { () -> Problem? in
        do {
          try self.store.setMeta(Self.epochKey, String(epoch))
          return nil
        } catch {
          return .failed(error.localizedDescription)
        }
      }
      if trial != nil { applyAfterWrite.append(saveEpoch) }
      else if let problem = saveEpoch() { return halt(problem) }
    }
    let name: String
    if let cached = self.name {
      name = cached
    } else {
      name = await computerName()
      self.name = name
    }
    // 读取或合并期间被停止密钥同步时丢弃这一轮密钥输出，其他类别照常写。
    guard self.folder == folder, self.library == library, cloudRound == cloudGeneration else {
      return
    }
    if secretSync?.access?.id != secretAccess?.id {
      kindFiles[.secrets] = nil
    }
    let written: NoteSyncDisk.Written
    if let trial {
      let stage = UUID()
      defaults.set(["folder": folder.path, "id": stage.uuidString], forKey: Self.iCloudStagingKey)
      do {
        written = try await NoteSyncDisk.stageICloudDevice(
          plan, folder: folder, id: stage, device: device, name: name, epoch: next,
          images: store.images?.directory, kinds: kindFiles, secretAccess: secretAccess)
      } catch {
        guard self.folder == folder, self.library == library, cloudRound == cloudGeneration
        else { return }
        return halt(.failed(error.localizedDescription))
      }
      guard self.folder == folder, self.library == library, cloudRound == cloudGeneration
      else {
        await NoteSyncDisk.discardICloudStage(folder: folder, id: stage)
        return
      }
      if let problem = written.problem { return halt(.failed(problem)) }
      for validate in validateAfterWrite {
        if let problem = validate() {
          await NoteSyncDisk.discardICloudStage(folder: folder, id: stage)
          guard self.folder == folder, self.library == library, cloudRound == cloudGeneration
          else { return }
          return halt(problem)
        }
      }
      if let problem = await commitICloudTrial(
        trial, folder: folder, library: library, deviceChange: deviceChange,
        publishedEpoch: advancesEpoch ? next : nil, device: device, stage: stage)
      {
        return halt(problem)
      }
      if let problem = finishLocalICloudCutover() { return halt(problem) }
      defaults.removeObject(forKey: Self.iCloudStagingKey)
      for apply in applyAfterWrite {
        if let problem = apply() { return halt(problem) }
      }
    } else {
      let updatesPublication = account == nil && activePublication
        && (advancesEpoch || next > (snapshot.folder.devices[device]?.epoch ?? 0))
      written = await NoteSyncDisk.write(
        plan, folder: folder, device: device, name: name, epoch: next,
        images: store.images?.directory, kinds: kindFiles, secretAccess: secretAccess,
        publication: updatesPublication ? UUID() : nil)
    }
    // 拿下来的图已经在本机的图片目录里了（别处出了错、换了文件夹也一样）：按「没图」建的墙卡片、编辑器里的占位框换上它们
    store.imagesArrived(Set(written.downloaded.map(\.id)))
    // 写成了的便签：这次运行里新建的空白便签丢掉时要留墓碑（NoteStore.dropIfBlank）
    store.published(written.wrote)
    // 删成了的共用图片从账上去掉（E16）：别的电脑补传回来时从头记，不会刚传上来就又删
    if !written.deletedImages.isEmpty { forgetPurged(written.deletedImages) }
    guard self.folder == folder else { return }
    // 连服务器：写进镜像的送上去（写镜像出了错也送：写成了的先送）
    if let account, let pulled {
      let pushed = await NoteSyncServer.push(
        account, session: session, mirror: folder, device: store.deviceID, budget: pulled.left,
        folders: pulled.folders)
      guard self.folder == folder else { return }
      uploading = pushed.waiting
      if let failure = pushed.failure { return fail(failure) }
    }
    if let problem = written.problem { return halt(.failed(problem)) }
    settled = settling
    skippedParts = skipping
    lastSync = clock()
    if !waiting.isEmpty {
      let count = waiting.values.reduce(0, +)
      let titles = sources.filter { waiting[$0.syncKind.rawValue] != nil }.map(\.syncKind.title)
      return wait(
        waiting, title: "同步先停下了",
        detail: "这一轮要删掉 \(count) 条\(titles.joinedAsList())里的东西")
    }
    confirmed = [:]
    braked = nil
    if let trouble { return halt(trouble) }
    Log.sync.info(
      "一轮好了：写 \(written.wrote.count) 个文件 · 拿下 \(written.downloaded.count) 张图 · 删 \(written.deletedImages.count) 张共用图"
    )
    if iCloudEnabled, defaults.string(forKey: Prefs.syncICloudUnconfirmedLibrary) == library {
      defaults.removeObject(forKey: Prefs.syncICloudUnconfirmedLibrary)
    }
    if sources.contains(where: { $0.syncKind == .secrets }) { secretSync?.succeeded() }
    status = .idle
    recovered()
  }

  /// 持久化新设备编号及需要重新登记的便签版本。
  private func reidentifyNotes(
    bumping notes: Set<String>, to device: String, publishedEpoch: Int? = nil
  ) -> Problem? {
    do {
      guard try store.switchDevice(bumping: notes, to: device, publishedEpoch: publishedEpoch) else {
        return .failed(store.saveProblem ?? String(localized: "便签没存上"))
      }
      return nil
    } catch {
      return .failed(error.localizedDescription)
    }
  }

  /// 试连接期按将要合并的便签生成发布计划，写盘成功前保留本机正文与墓碑。
  private static func projectNotes(
    local: [Note], erased: [String: NoteSync.Tombstone], merges: [String: NoteSync.Merge],
    tombstones: [String: NoteSync.Tombstone]
  ) -> (notes: [Note], erased: [String: NoteSync.Tombstone]) {
    var notes = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
    var erased = erased
    var copies: [Note] = []
    for (id, merge) in merges.sorted(by: { $0.key < $1.key }) {
      let prior = notes[id]
      guard prior?.revision == merge.base else { continue }
      copies += merge.copies
      notes[id] = merge.note
      if merge.note != nil, prior == nil { erased[id] = nil }
      if merge.note == nil, let prior {
        var stamp = NoteSync.Tombstone(clock: prior.clock, state: prior.stateTime)
        for other in [erased[id], tombstones[id]].compactMap({ $0 }) {
          stamp = stamp.merged(with: other)
        }
        erased[id] = stamp
      }
    }
    for copy in copies
    where notes[copy.id] == nil && erased[copy.id] == nil && tombstones[copy.id] == nil {
      notes[copy.id] = copy
    }
    return (notes.values.sorted(by: { $0.id < $1.id }), erased)
  }

  /// 落盘后提示可查看的冲突版本，普通同步和试连接沿用同一入口。
  private func applySyncedNotes(
    _ merges: [String: NoteSync.Merge], tombstones: [String: NoteSync.Tombstone]
  ) -> Problem? {
    let before = Set(store.notes.map(\.id))
    guard store.applySync(merges, tombstones: tombstones) else {
      return .failed(store.saveProblem ?? String(localized: "便签没存上"))
    }
    if let first = merges.values.flatMap(\.copies).map(\.id).first(where: {
      !before.contains($0) && store.note($0) != nil
    }) {
      island?.show(
        "两台电脑改了同一条便签", detail: "另一版放进了「最近删除」", tone: .info,
        symbol: "arrow.triangle.2.circlepath.circle.fill",
        actions: [.init("查看", opens: true) { [weak self] in self?.reveal(first) }])
    }
    return nil
  }

  /// 空库预检后可能已有另一台设备写入。用首轮合并实际读到的快照兜底，避免采用未经同意的设置。
  private func canMergeNewICloudLibrary(
    _ folder: URL, library: String, snapshot: NoteSyncDisk.Snapshot
  ) -> Bool {
    guard iCloudEnabled, iCloudTrial != nil
      || defaults.string(forKey: Prefs.syncICloudUnconfirmedLibrary) == library
    else { return true }
    guard snapshot.deviceListingComplete,
      let account = iCloudTrial?.account ?? defaults.string(forKey: Prefs.syncICloudAccount)
    else {
      if !failICloudTrial(String(localized: Self.notice(.downloading))) { halt(.downloading) }
      return false
    }
    let others = snapshot.folder.devices.filter { $0.key != store.deviceID }
    guard !others.isEmpty, iCloudTrial?.joinApproved != true else { return true }
    let notes = Set(others.values.flatMap { $0.notes.keys }).count
    pendingICloudJoin = ICloudJoin(
      folder: folder, account: account, library: library, devices: others.count, notes: notes,
      generation: cloudGeneration)
    return false
  }

  /// 共用的 images/ 这一轮删哪几张（E16，规则在 NoteSyncFolder.imagePurge）：引用 = 本机的便签（含最近删除里的）+ 文件夹里
  /// 各台的；readable 是读文件那一层说的「读清楚了」，这里再看一遍每台的墓碑和便签文件。本机图片目录没接上、账读不出来
  /// 都不删（账写坏了从头记：只会晚删）；账变了存回库里（存不上下一轮从头记，同样只会晚删）
  private func purgeImages(
    _ snapshot: NoteSyncDisk.Snapshot, localImages: Set<String>, readable: Bool
  ) -> [String] {
    imagesDue = nil
    guard store.images != nil, !snapshot.folder.images.isEmpty else { return [] }
    let stored: String?
    do { stored = try store.meta(NoteSyncFolder.imageLedgerKey) } catch { return [] }
    let ledger = NoteSyncFolder.ledger(fromText: stored)
    let purge = NoteSyncFolder.imagePurge(
      folderImages: snapshot.folder.images,
      referenced: store.referencedImages.union(
        NoteSyncFolder.referencedImages(in: snapshot.folder)),
      localImages: Set(localImages.compactMap(NoteImageStore.identifier(ofFileNamed:))),
      ledger: ledger, readable: readable && NoteSyncFolder.isReadable(snapshot.folder), now: clock()
    )
    if purge.ledger != ledger {
      try? store.setMeta(NoteSyncFolder.imageLedgerKey, NoteSyncFolder.ledgerText(purge.ledger))
    }
    imagesDue = purge.due
    return purge.deletes
  }

  /// 删成了的共用图片从账上去掉（账读不出来、存不上：下一轮那张图不在了，imagePurge 自己会去掉）
  private func forgetPurged(_ names: Set<String>) {
    guard let stored = try? store.meta(NoteSyncFolder.imageLedgerKey) else { return }
    var ledger = NoteSyncFolder.ledger(fromText: stored)
    for name in names { ledger[name] = nil }
    try? store.setMeta(NoteSyncFolder.imageLedgerKey, NoteSyncFolder.ledgerText(ledger))
  }

  /// 一类合到哪了
  private enum KindStep {
    /// 合完了（要重写的自己那份；nil = 不用写）；什么都没落、没写的话带着这一轮的输入
    case done(Data?, settled: Inputs?)
    /// 输入和上一轮什么都没做的那一轮一样：跳过
    case unchanged(Inputs)
    /// 这一轮先不合（剪贴板面板里有还能撤销的改动）
    case skipped
    /// 刹车：这一轮要删这么多条
    case braked(Int)
    case problem(Problem)
  }

  /// 合一类：读到的各台那份 + 本机的 + 账本 → SyncRecords.round → 落下去（和账本一个事务）。别人的那份读不出来（还在下载）
  /// 这一类先不合（不知道它删了什么）；自己那份读不出来照常合（引擎接着见过的最大往上数）
  private func merge(
    _ source: SyncSource, snapshot: NoteSyncDisk.Snapshot, library: String, device me: String,
    allowance: Int, previous: Inputs?, delayingApply: Bool,
    validation: inout [() -> Problem?], deferred: inout [() -> Problem?]
  ) -> KindStep {
    guard !source.syncBusy else { return .skipped }
    if source.syncKind == .secrets, let error = snapshot.secretProblem {
      return .problem(.failed(error.localizedDescription))
    }
    let part = source.syncKind.rawValue
    var own: SyncRecords.File?
    var others: [SyncRecords.File] = []
    for (device, read) in snapshot.kinds[source.syncKind] ?? [:] {
      switch read {
      case .read(let file): if device == me { own = file } else { others.append(file) }
      case .newer: return .problem(.newerFormat)
      case .unreadable:
        guard device == me else {
          return .problem(.unreadable(snapshot.peers.first { $0.id == device }?.name))
        }
      }
    }
    let ledger: SyncRecords.Ledger?
    do {
      ledger = try source.syncLedger(library: library)
    } catch {
      return .problem(.failed(String(localized: "\(source.syncKind.title)的同步记录读不出来")))
    }
    let local: [String: String]
    do {
      local = try source.syncValues()
    } catch {
      (source as? SecretSync)?.report(error, stage: "collect", library: library)
      return .problem(.failed(error.localizedDescription))
    }
    let inputs =
      snapshot.unsettled.contains(part)
      ? nil
      : Inputs.records(
        stamps: snapshot.stamps[part] ?? [], device: me, values: Values(values: local),
        ledger: ledger)
    if let inputs, inputs == previous { return .unchanged(inputs) }
    let settings = source as? SettingsSync
    let mergeLedger = settings != nil
      ? ledger.map { SettingsSync.canonicalCursor(in: $0, local: local) } : ledger
    if let settings {
      own = settings.ownFileWithCachedCursor(own, ledger: ledger).map(SettingsSync.canonicalCursor)
      others = others.map(SettingsSync.canonicalCursor)
    }
    let outcome = SyncRecords.round(
      local: local, changed: source.syncChanged(), ledger: mergeLedger, own: own, others: others,
      me: me, now: Note.milliseconds(clock()), join: source.syncJoin)
    // 刹车：别处要删掉本机的、本机自己一下删掉的，加起来按删之前有几条算（设置不算：删一项 = 改回默认，没丢东西）
    let deleting = outcome.trashing + outcome.erasing
    if source.syncKind != .settings,
      NoteSyncFolder.brakes(trashing: deleting, alive: outcome.alive + outcome.erasing),
      deleting > allowance
    {
      return .braked(deleting)
    }
    // 编出来的自己那份太大（同步盘、别的电脑读不进来）：这一类不合、不写，说清楚（不每轮重写一份读不了的文件）
    let outgoing = settings == nil ? outcome.own : SettingsSync.cursorWireFile(outcome.own)
    let data = SyncRecords.data(of: outgoing, kind: source.syncKind)
    guard data.count <= NoteSyncDisk.maxErasedBytes else {
      return .problem(
        .failed(
          String(
            localized: "\(source.syncKind.title)超过 \(NoteSyncDisk.maxErasedBytes >> 20) MB，同步不了")))
    }
    if !outcome.changes.isEmpty || outcome.ledger != ledger {
      let apply = { () -> Problem? in
        switch source.applySync(outcome.changes, ledger: outcome.ledger, library: library) {
        case .saved: nil
        case .newer: .newerFormat
        case .failed: .failed(String(localized: "\(source.syncKind.title)没存上"))
        case .failure(let reason): .failed(reason)
        }
      }
      if delayingApply {
        validation.append {
          guard let latest = try? source.syncValues(), Values(values: latest) == Values(values: local)
          else { return .failed(String(localized: "本机同步数据已变化，请重新切换")) }
          return nil
        }
        deferred.append(apply)
      } else if let problem = apply() {
        return .problem(problem)
      }
    }
    // 和读到的自己那份按字节比（String 的相等按 Unicode 等价，只换了写法的改动会漏写）
    let unchanged = own != nil && snapshot.ownBytes[source.syncKind] == data
    let idle = unchanged && outcome.changes.isEmpty && outcome.ledger == ledger
    return .done(unchanged ? nil : data, settled: idle ? inputs : nil)
  }

  /// 刹车：停在这一轮，等用户说继续（条数变了才再弹刘海岛）。parts：每一部分要删几条（点继续时各自记下额度）
  private func wait(
    _ parts: [String: Int], title: LocalizedStringResource, detail: LocalizedStringResource
  ) {
    pending = parts
    confirmed = [:]
    let count = parts.values.reduce(0, +)
    Log.sync.warning("刹车：这一轮要删 \(count) 条，等确认")
    status = .waiting(trashing: count)
    recovered()
    if braked != count {
      island?.show(
        title, detail: detail, tone: .warning,
        actions: [.init("继续") { [weak self] in self?.confirmTrashing() }])
    }
    braked = count
  }

  /// 停在这一轮（下一轮照常来，问题没了就好了）。U1：要你处理的马上在刘海岛说，别的这一段停满 quietSpan 再说（文件头）
  private func halt(_ problem: Problem) {
    Log.sync.warning("停下：\(problem.logLabel)")
    if failICloudTrial(String(localized: Self.notice(problem))) { return }
    status = .stopped(problem)
    // 停止同步之后才停下来的那一轮（走到一半被关了）不说
    guard isEnabled else { return }
    let now = uptime()
    let since = stoppedSince ?? now
    stoppedSince = since
    let urgent = problem.needsYou
    guard urgent || now - since >= Self.quietSpan else { return }
    needsAttention = true
    guard told.insert(urgent ? problem : nil).inserted else { return }
    island?.show(
      "同步停了", detail: Self.notice(problem), tone: .warning,
      actions: [.init("打开同步设置", opens: true) { [weak self] in self?.openSettings() }])
  }

  /// 这一段停着结束了（好好走完一轮、停在等确认、关掉了同步）：小橙点收掉，下回再停从头算
  private func recovered() {
    stoppedSince = nil
    told = []
    needsAttention = false
  }

  /// 刘海岛上那一句（短；为什么、怎么办设置页那一行写全了）
  private static func notice(_ problem: Problem) -> LocalizedStringResource {
    switch problem {
    case .missingFolder: "找不到同步的那个文件夹"
    case .notTheFolder: "同步文件夹里的同步记录被换掉或删了"
    case .newerFormat: "有更新版本的 Kitty Tools 写的东西，先更新这台 Mac 上的"
    case .unauthorized: "服务器不认这个密码，先不再自动重试"
    case .noPassword: "钥匙串里没有服务器的密码"
    case .forbidden: "服务器不让读写这个文件夹，先不再自动重试"
    case .unreadable, .downloading: "有同步记录还读不出来，多半是还没下载完"
    case .failed(let reason): "\(reason)"
    case .busy: "服务器说请求太多"
    }
  }

  /// 连服务器的账号（密码第一次用时从钥匙串取）：取不到密码是 nil
  private func account() -> WebDAV.Account? {
    guard let server, let serverUser else { return nil }
    if password == nil { password = loadPassword() }
    guard let password else { return nil }
    return WebDAV.Account(folder: server, user: serverUser, password: password)
  }

  /// 连服务器这一轮没成：请求太多就退避（5、10、20、30 分钟；服务器说了等多久，至少等它说的）；不认密码、不让读写就不再
  /// 自动重试（E1）；别的停在这一轮、下一轮再试
  private func fail(_ failure: WebDAV.Failure) {
    switch failure {
    case .busy(let retryAfter):
      let wait = max(retryAfter ?? 0, min(300 * Double(1 << min(backoffs, 3)), 1800))
      backoffs += 1
      let until = clock().addingTimeInterval(wait)
      pausedUntil = until
      halt(.busy(until))
    case .unauthorized, .forbidden:
      rejected = true
      halt(failure == .unauthorized ? .unauthorized : .forbidden)
    default:
      halt(.failed(failure.message))
    }
  }

  private func problem(for stop: NoteSyncFolder.Stop, in snapshot: NoteSyncDisk.Snapshot)
    -> Problem
  {
    switch stop {
    case .notTheFolder: .notTheFolder
    case .newerFormat: .newerFormat
    case .unreadableTombstones(let device):
      .unreadable(snapshot.peers.first { $0.id == device }?.name)
    }
  }

  /// 正在编辑的便签：key 窗口里有输入框拿着焦点时，那扇窗口里的便签（正文框按编号认；标题框拿着焦点也算——它和正文在
  /// 同一扇窗口里）；别的窗口里还挂着没确认的组字的正文框。不是 key 的窗口打不了字，外面换了正文它照常换（NoteTextView.setText）
  static func editingNotes() -> Set<String> {
    var ids: Set<String> = []
    for window in NSApp.windows {
      let typing = window.isKeyWindow && window.firstResponder is NSTextView
      for editor in editors(in: window.contentView) where typing || editor.hasMarkedText() {
        if let id = editor.identifier?.rawValue { ids.insert(id) }
      }
    }
    return ids
  }

  private static func editors(in view: NSView?) -> [NoteTextView] {
    guard let view else { return [] }
    if let editor = view as? NoteTextView { return [editor] }
    return view.subviews.flatMap(editors(in:))
  }
}
