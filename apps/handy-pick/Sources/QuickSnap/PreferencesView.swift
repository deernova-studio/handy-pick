import SwiftUI
import QuickSnapCore

@MainActor
struct PreferencesView: View {
    @ObservedObject var model: PreferencesModel
    private var pane: Pane { model.pane }

    enum Pane: String, CaseIterable, Identifiable {
        case general, keys, history, labs
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return "通用"
            case .keys: return "快捷键"
            case .history: return "历史与隐私"
            case .labs: return "实验室"
            }
        }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .keys: return "keyboard"
            case .history: return "clock.arrow.circlepath"
            case .labs: return "flask"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabs
            Divider()
            ScrollView {
                VStack(spacing: 12) {
                    switch pane {
                    case .general: generalPane
                    case .keys: keysPane
                    case .history: historyPane
                    case .labs: labsPane
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            Divider()
            footer
        }
        .frame(minWidth: 520, idealWidth: 608, maxWidth: .infinity, minHeight: 400, idealHeight: 508, maxHeight: .infinity)
        .onChange(of: pane) { model.stopListening() }
        .onDisappear { model.stopListening() }
    }

    // MARK: 顶部分区与底栏

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(Pane.allCases) { item in
                Button { model.pane = item } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.symbol).font(.system(size: 17)).frame(height: 20)
                        Text(item.title).font(.system(size: 11.5))
                    }
                    .frame(width: 88, height: 46)
                    .foregroundStyle(pane == item ? Color.accentColor : Color.secondary)
                    .background(pane == item ? Color.primary.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(pane == item ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 8) {
            if !model.message.isEmpty {
                Image(systemName: model.isError ? "exclamationmark.triangle.fill" : "checkmark.circle")
                    .foregroundStyle(model.isError ? Color.orange : Color.secondary)
                Text(model.message)
                    .font(.system(size: 12))
                    .foregroundStyle(model.isError ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Button("完成") { model.finish() }
                .keyboardShortcut(model.recording != nil || model.trying ? nil : KeyboardShortcut.defaultAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    // MARK: 通用

    @ViewBuilder private var generalPane: some View {
        PrefGroup {
            PrefRow("选取记录时", detail: "按住 ⌥ Option 点击或回车，临时使用另一种动作") {
                Picker("选取记录时", selection: $model.pasteByDefault) {
                    Text("仅复制").tag(false)
                    Text("直接粘贴").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
        PrefGroup {
            PrefRow("悬停预览", detail: "停留时显示摘要，按空格放大预览") {
                Toggle("悬停预览", isOn: $model.hoverEnabled)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            rowLine
            PrefRow("预览延迟", dimmed: !model.hoverEnabled) {
                Picker("预览延迟", selection: $model.hoverDelay) {
                    ForEach([150, 350, 600], id: \.self) { Text("\($0) 毫秒").tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(!model.hoverEnabled)
            }
        }
        PrefGroup {
            PrefRow("外观") {
                Picker("外观", selection: $model.appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
        PrefGroup {
            PrefRow("辅助功能", detail: "全局快捷键与直接粘贴需要此权限") {
                permission(model.accessibility) { model.requestAccess() }
            }
            rowLine
            PrefRow("屏幕录制", detail: "截图需要此权限") {
                permission(model.screenRecording) { model.requestScreen() }
            }
        }
    }

    @ViewBuilder private func permission(_ granted: Bool, action: @escaping () -> Void) -> some View {
        if granted {
            Label("已授权", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        } else {
            Button("前往设置", action: action).controlSize(.small)
        }
    }

    // MARK: 快捷键

    @ViewBuilder private var keysPane: some View {
        if !model.accessibility {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("尚未获得辅助功能权限，全局快捷键暂时不会生效")
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("前往设置") { model.requestAccess() }.controlSize(.small)
            }
            .padding(.horizontal, 4)
        }
        PrefGroup {
            ForEach(Array(KeySlot.allCases.enumerated()), id: \.element.id) { item in
                if item.offset > 0 { rowLine }
                keyRow(item.element)
            }
        }
        PrefGroup {
            PrefRow("共用复制、粘贴与截图", detail: "三项都使用「复制」的快捷键，按下时根据选区和输入位置自动判断") {
                Toggle("共用复制、粘贴与截图", isOn: Binding(get: { model.shared }, set: { model.setShared($0) }))
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
        }
        HStack(spacing: 10) {
            Button(model.trying ? "结束试按" : "试按") { model.toggleTrial() }
            Text(model.trying ? "请按下任意快捷键，下方显示会触发的动作" : "试按只显示结果，不会执行动作")
                .font(.system(size: 11.5))
                .foregroundStyle(model.trying ? Color.accentColor : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("恢复默认快捷键") { model.restoreShortcuts() }
        }
        .controlSize(.small)
        .padding(.horizontal, 4)
    }

    private func keyRow(_ slot: KeySlot) -> some View {
        let follows = model.shared && (slot == .paste || slot == .capture)
        let source: KeySlot = follows ? .copy : slot
        let style = model.triggerStyle(source)
        let recording = model.recording == slot
        let hasStyle = slot == .copy || slot == .paste || slot == .capture
        let detail = follows ? "跟随「复制」" : recording ? "请按下新的组合键，Esc 取消" : ""
        return PrefRow(slot.title, detail: detail, dimmed: follows) {
            if hasStyle {
                Picker("触发方式", selection: Binding(get: { style }, set: { model.setTriggerStyle($0, for: slot) })) {
                    Text("单次").tag("once")
                    Text("连按两次").tag("twice")
                    Text("双击中键").tag("middle")
                }
                .pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize()
            }
            Button { model.record(slot) } label: {
                keyLabel(recording: recording, middle: style == "middle", name: model.binding(source).displayName)
            }
            .buttonStyle(.plain)
            .help(style == "middle" ? "改用键盘组合键" : "点击后按下新的组合键")
        }
        .disabled(follows)
    }

    private func keyLabel(recording: Bool, middle: Bool, name: String) -> some View {
        HStack(spacing: 3) {
            if recording || middle {
                Text(recording ? "按下新组合…" : "录制组合键")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
            } else {
                ForEach(Array(caps(name).enumerated()), id: \.offset) { item in
                    KeyCap(text: item.element)
                }
            }
        }
        .frame(minWidth: 96, minHeight: 28, alignment: recording ? .center : .trailing)
        .padding(.horizontal, 3)
        .background(recording ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(recording ? Color.accentColor : Color.clear, lineWidth: 1.5))
        .contentShape(Rectangle())
    }

    private func caps(_ name: String) -> [String] {
        var parts: [String] = []
        var rest = Substring(name)
        while let first = rest.first, "⌃⌥⇧⌘".contains(first) {
            parts.append(String(first))
            rest = rest.dropFirst()
        }
        if !rest.isEmpty { parts.append(String(rest)) }
        return parts
    }

    // MARK: 历史与隐私

    @ViewBuilder private var historyPane: some View {
        PrefGroup {
            PrefRow("保存方式", detail: model.storesLocally
                    ? "保存为本机文件（未加密，不上传），包含固定记录"
                    : "仅保存在内存，退出后清空，固定记录同样不保留") {
                Picker("保存方式", selection: Binding(get: { model.storesLocally }, set: { model.setLocal($0) })) {
                    Text("仅内存").tag(false)
                    Text("保存到本机").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
        PrefGroup {
            PrefRow("普通记录上限") {
                Picker("普通记录上限", selection: Binding(get: { model.historyLimit }, set: { model.setLimit($0) })) {
                    ForEach([20, 60, 100, 200], id: \.self) { Text("\($0)").tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            rowLine
            PrefRow("保留时长") {
                Picker("保留时长", selection: Binding(get: { model.retentionDays }, set: { model.setDays($0) })) {
                    ForEach([1, 7, 30, 0], id: \.self) { Text($0 == 0 ? "不限制" : "\($0) 天").tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
        caption("固定记录不受条数与时长限制，与普通记录共用 64 MB 容量。")
        PrefGroup {
            PrefRow("暂停记录", detail: "暂停时不记录新的复制内容，已有历史仍可使用") {
                Toggle("暂停记录", isOn: Binding(get: { model.paused }, set: { model.setPaused($0) }))
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            rowLine
            PrefRow("当前历史", detail: "\(model.count) 条记录，其中 \(model.pinnedCount) 条已固定") {
                Button("清空未固定") { model.clear(includingPinned: false) }
                    .disabled(model.count <= model.pinnedCount)
                Button("清空全部", role: .destructive) { model.clear(includingPinned: true) }
                    .disabled(model.count == 0)
            }
            .controlSize(.small)
        }
    }

    // MARK: 实验室

    @ViewBuilder private var labsPane: some View {
        PrefGroup {
            PrefRow("桌面贴图", detail: "从截图工具栏、图片预览或历史记录右键菜单将图片悬浮在桌面上") {
                Toggle("桌面贴图", isOn: $model.desktopPinsEnabled)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
        }
        caption("拖动移动，滚轮缩放，双击关闭。右键可选字、标注、调节透明度或开启鼠标穿透。在历史面板的齿轮菜单中可恢复交互、隐藏或显示全部。")
        caption("贴图仅在本次运行中显示。关闭此功能会收起并清除全部贴图，包括尚未确认的标注。")
        PrefGroup {
            PrefRow("图片文字搜索", detail: "在本机识别历史图片中的中英文，搜索时可用图片内的文字查找") {
                Toggle("图片文字搜索", isOn: $model.imageSearchEnabled)
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            if model.imageSearchEnabled {
                rowLine
                let status = model.imageFailures > 0 ? "有图片需要重试" : "没有待识别的图片"
                PrefRow(model.imagesRemaining > 0 ? "正在识别，还剩 \(model.imagesRemaining) 张" : status,
                        detail: model.imageFailures == 0 ? "新图片会在后台自动识别" : "\(model.imageFailures) 张识别失败") {
                    if model.imageFailures > 0 {
                        Button("重试失败项") { model.onRetryImages?() }.controlSize(.small)
                    }
                }
            }
        }
        caption("识别文字只保存在内存中，删除图片或关闭搜索时清除。开启搜索时会识别历史中已有的图片。")
    }

    // MARK: 通用小部件

    private var rowLine: some View {
        Divider().padding(.leading, 12)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.top, -4)
    }
}

/// 浅底圆角分组。
private struct PrefGroup<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        VStack(spacing: 0) { content }
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }
}

/// 分组内的一行：左侧标题与说明，右侧控件。
private struct PrefRow<Control: View>: View {
    private let title: String
    private let detail: String
    private let dimmed: Bool
    private let control: Control

    init(_ title: String, detail: String = "", dimmed: Bool = false, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.dimmed = dimmed
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(dimmed ? Color.secondary : Color.primary)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
    }
}

/// 键帽。
private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.2), radius: 0, x: 0, y: 1)
            )
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5))
    }
}
