// 设置 › 窗口切换，提供独立开关、权限状态和快捷键速查入口。

import SwiftUI

/// 独立窗口切换的开关、操作说明及本机权限。
struct WindowSwitcherTab: View {
  @State private var trusted = Permissions.isAccessibilityTrusted
  @State private var recording = Permissions.isScreenRecordingAllowed

  @AppStorage(Prefs.dockPreviewReplaceCmdTab) private var replaceCmdTab = false
  @Environment(HotKeyCenter.self) private var center: HotKeyCenter?
  @Environment(SettingsNavigation.self) private var navigation: SettingsNavigation?
  @AppStorage(Prefs.dockPreviewSwitcherSize) private var switcherSize = SwitcherOptions.Size.auto
  @AppStorage(Prefs.dockPreviewSwitcherLook) private var switcherLook = SwitcherOptions.Look
    .thumbnails

  var body: some View {
    if let navigation {
      NavigationStack(path: Bindable(navigation).path) { page }
    } else {
      NavigationStack { page }
    }
  }

  private var page: some View {
    VStack(spacing: 0) {
      PageHeader(page: .windowSwitcher)
      form
    }
    .navigationTitle(SettingsPage.windowSwitcher.title)
    .navigationDestination(for: String.self) { route in
      if SettingsSubpage(route: route) == .dockPreviewSwitcher { WindowSwitcherPage() }
    }
  }

  private var form: some View {
    Form {
      Section {
        ShortcutsButton()
      } header: {
        Text("窗口切换")
      } footer: {
        SectionFootnote(
          "按最近使用顺序列出各个 App 的窗口。按住快捷键的修饰键连续切换，松开确认；⌘F 进入搜索后可以松开修饰键输入。关闭和最小化作用于选中的窗口，其他桌面的部分窗口仅支持切换。")
      }
      // 窗口切换器（2026-12-14）：快捷键就是开关，清掉就不用
      Section {
        if let center {
          HotKeyRow(target: .global(.windowSwitch), center: center)
          HotKeyRow(target: .global(.appWindowSwitch), center: center)
        }
        Toggle(isOn: $replaceCmdTab) {
          Text("换掉系统的 ⌘Tab")
          if WindowServer.canReplaceCommandTab {
            Text("⌘Tab 也打开这个切换器；退出 Kitty Tools 时还给系统")
          } else {
            Text("这台 Mac 上用不了")
          }
        }
        .disabled(!WindowServer.canReplaceCommandTab)
        .settingsAnchor(.dockPreviewReplaceCmdTab)
        SettingsPushRow(
          subpage: .dockPreviewSwitcher,
          isNew: navigation.map { SettingsItem.subpageIsNew(.dockPreviewSwitcher, fresh: $0.fresh) }
            ?? false,
          value: WindowSwitcherPage.status(look: switcherLook, size: switcherSize)
        ) {
          navigation?.path = [SettingsSubpage.dockPreviewSwitcher.route]
        }
      } header: {
        // 锚在标题上（挂在整组上，描圈会套在「换掉系统的 ⌘Tab」那一行外面）
        NewTitle("切换窗口", page: .windowSwitcher, fresh: navigation?.fresh ?? [])
          .settingsAnchor(.dockPreviewSwitcher)
      } footer: {
        SectionFootnote(
          "按住修饰键连按 Tab 挑一扇窗口，松开就切过去。W 关掉、M 最小化、Q 退出 App、H 隐藏 App、F 全屏、1–9 直接切到第几张、/ 搜索，Esc 不切。")
      }
      .gated(by: .windowSwitcher)
      Section {
        PermissionRow(
          title: "辅助功能", detail: "读取窗口、跟踪最近使用顺序、切换和管理窗口；没有它用不了",
          symbol: "hand.raised.fill", color: Style.Family.dockPreview, granted: trusted
        ) {
          Permissions.grant(.accessibility)
        }
        .settingsAnchor(.windowSwitcherAccessibility)
        PermissionRow(
          title: "屏幕录制", detail: "显示窗口缩略图；没有它显示应用图标和可读取的标题",
          symbol: HotKeyAction.screenRecord.symbol, color: Style.Family.screenshot,
          granted: recording
        ) {
          Permissions.grant(.screenRecording)
        }
        .settingsAnchor(.windowSwitcherThumbnails)
      } header: {
        Text("权限")
      } footer: {
        SectionFootnote("启用后开始记录窗口的使用顺序；启动时未观察到的历史使用顺序按系统窗口顺序显示。缩略图仅缓存在内存中，最多 40 张。")
      }
      PluginAboutSection(plugin: .windowSwitcher)
    }
    .formStyle(.grouped)
    .settingsScrollTarget()
    .onSettingsBecameKey {
      trusted = Permissions.isAccessibilityTrusted
      recording = Permissions.isScreenRecordingAllowed
    }
  }
}
