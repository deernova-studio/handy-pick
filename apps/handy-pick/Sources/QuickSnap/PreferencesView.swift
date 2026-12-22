import SwiftUI
import QuickSnapCore

@MainActor
struct PreferencesView: View {
    @ObservedObject var model: PreferencesModel
    let onHeightChange: (CGFloat) -> Void

    enum Pane: String, CaseIterable, Identifiable {
        case general, keys, history, labs
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return L10n.text("settings.general")
            case .keys: return L10n.text("settings.shortcuts")
            case .history: return L10n.text("settings.history")
            case .labs: return L10n.text("settings.labs")
            }
        }
    }

    static let generalHeight: CGFloat = 436
    static let labsHeight: CGFloat = 164

    // Reserve room for the native grouped form and any transient shortcut feedback.
    // Form remains scrollable at smaller user-selected sizes.
    private var preferredHeight: CGFloat {
        switch model.pane {
        case .general: return Self.generalHeight
        case .keys:
            let separateRows = model.shared ? 0 : 2 * Deernova.tableRowHeight
            let permission = model.accessibility ? 0 : Deernova.tableRowHeight + Deernova.pageMargin
            return 352 + separateRows + permission
        case .history: return 432
        case .labs:
            let progress = model.imagesRemaining > 0 ? Deernova.rowHeight : 0
            let retry = model.imageFailures > 0 ? Deernova.tableRowHeight : 0
            return Self.labsHeight + (model.imageSearchEnabled ? progress + retry : 0)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $model.pane) {
                ForEach(Pane.allCases) { pane in
                    Form {
                        switch pane {
                        case .general: generalPane
                        case .keys: keysPane
                        case .history: historyPane
                        case .labs: labsPane
                        }
                    }
                    .formStyle(.grouped)
                    .toggleStyle(.switch)
                    .scrollContentBackground(.hidden)
                    .background(.canvas)
                    .tabItem { Text(pane.title) }
                    .tag(pane)
                }
            }
            .id(model.language)
            footer
        }
        .environment(\.locale, model.language.locale)
        .background(.canvas)
        .tint(.brandAccent)
        .onChange(of: model.pane) {
            model.stopListening()
            model.clearFeedback()
        }
        .onChange(of: preferredHeight) { onHeightChange(preferredHeight) }
        .onDisappear { model.stopListening() }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: Deernova.gapStack) {
            if !model.message.isEmpty {
                Text(model.message)
                    .font(.deernovaFootnote)
                    .foregroundStyle(model.isError ? Color.danger : Color.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Deernova.gapStack) {
                if model.pane == .keys {
                    Button(model.trying ? L10n.text("keys.stop") : L10n.text("keys.test")) { model.toggleTrial() }
                        .help(L10n.text("keys.testHelp"))
                    Button(L10n.text("keys.restore")) { model.restoreShortcuts() }
                }
                Spacer()
                Button(L10n.text("action.close")) { model.finish() }
                    .keyboardShortcut(model.recording != nil || model.trying ? nil : KeyboardShortcut.defaultAction)
            }
        }
        .padding(.horizontal, Deernova.sheetPadding)
        .padding(.vertical, Deernova.space3)
    }

    // MARK: 通用

    @ViewBuilder private var generalPane: some View {
        Section {
            choices(L10n.text("general.language"), selection: $model.language) {
                Text(L10n.text("general.system")).tag(AppLanguage.system)
                Text(verbatim: "简体中文").tag(AppLanguage.chinese)
                Text(verbatim: "English").tag(AppLanguage.english)
            }
            choices(L10n.text("general.appearance"), selection: $model.appearance) {
                Text(L10n.text("general.system")).tag("system")
                Text(L10n.text("general.light")).tag("light")
                Text(L10n.text("general.dark")).tag("dark")
            }
            choices(L10n.text("general.select"), selection: $model.pasteByDefault) {
                Text(L10n.text("general.copyOnly")).tag(false)
                Text(L10n.text("general.paste")).tag(true)
            }
            .help(L10n.text("general.selectHelp"))
            Toggle(L10n.text("general.hover"), isOn: $model.hoverEnabled)
                .tint(.success)
                .help(L10n.text("general.hoverHelp"))
            choices(L10n.text("general.delay"), selection: $model.hoverDelay) {
                ForEach([150, 350, 600], id: \.self) { Text(L10n.format("general.ms", $0)).tag($0) }
            }
            .disabled(!model.hoverEnabled)
        }
        Section(L10n.text("general.permissions")) {
            permission(L10n.text("general.accessibility"), purpose: L10n.text("general.accessHelp"), granted: model.accessibility, action: model.requestAccess)
            permission(L10n.text("general.screen"), purpose: L10n.text("action.capture"), granted: model.screenRecording, action: model.requestScreen)
        }
    }

    private func permission(_ name: String, purpose: String, granted: Bool, action: @escaping () -> Void) -> some View {
        LabeledContent {
            if granted {
                Text(L10n.text("general.allowed")).foregroundStyle(.inkSecondary)
            } else {
                Button(L10n.text("general.openSettings"), action: action)
                    .accessibilityLabel(L10n.format("general.allow", name))
            }
        } label: {
            HStack(spacing: Deernova.gapStack) {
                Text(name)
                Text(purpose).foregroundStyle(.inkSecondary)
            }
        }
    }

    // MARK: 快捷键

    @ViewBuilder private var keysPane: some View {
        if !model.accessibility {
            Section {
                LabeledContent(L10n.text("keys.permission")) {
                    Button(L10n.text("general.openSettings")) { model.requestAccess() }
                }
            }
        }
        Section(L10n.text("keys.actions")) {
            Toggle(L10n.text("keys.shared"), isOn: Binding(get: { model.shared }, set: { model.setShared($0) }))
                .tint(.success)
                .help(L10n.text("keys.sharedHelp"))
            if model.shared {
                keyRow(.copy, title: L10n.text("keys.auto"))
            } else {
                keyRow(.copy)
                keyRow(.paste)
                keyRow(.capture)
            }
        }
        Section(L10n.text("keys.history")) {
            keyRow(.panel)
            keyRow(.pin)
        }
    }

    private func keyRow(_ slot: KeySlot, title: String? = nil) -> some View {
        let label = title ?? slot.title
        let style = model.triggerStyle(slot)
        let recording = model.recording == slot
        let value = model.binding(slot).displayName
        return LabeledContent(label) {
            HStack(spacing: Deernova.gapStack) {
                if slot.action != nil {
                    Picker(L10n.format("keys.trigger", label), selection: Binding(
                        get: { model.triggerStyle(slot) },
                        set: { model.setTriggerStyle($0, for: slot) }
                    )) {
                        Text(L10n.text("keys.once")).tag("once")
                        Text(L10n.text("keys.twice")).tag("twice")
                        Text(L10n.text("keys.middle")).tag("middle")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
                Button { model.record(slot) } label: {
                    Text(recording ? L10n.text("keys.record") : style == "middle" ? L10n.text("keys.change") : value)
                        .frame(minWidth: Deernova.toolKeyWidth)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(recording ? L10n.format("keys.cancelRecording", label) : L10n.format("keys.changeShortcut", label))
                .accessibilityValue(value)
                .help(recording ? L10n.text("keys.cancel") : L10n.text("keys.recordHelp"))
            }
        }
    }

    // MARK: 历史与隐私

    @ViewBuilder private var historyPane: some View {
        Section {
            Toggle(L10n.text("privacy.pause"), isOn: Binding(get: { model.paused }, set: { model.setPaused($0) }))
                .tint(.success)
                .help(L10n.text("privacy.pauseHelp"))
            choices(L10n.text("privacy.storage"), selection: Binding(get: { model.storesLocally }, set: { model.setLocal($0) })) {
                Text(L10n.text("privacy.memory")).tag(false)
                Text(L10n.text("privacy.local")).tag(true)
            }
        } footer: {
            note(model.storesLocally
                 ? L10n.text("privacy.localNote")
                 : L10n.text("privacy.memoryNote"))
        }
        Section {
            choices(L10n.text("privacy.limit"), selection: Binding(get: { model.historyLimit }, set: { model.setLimit($0) })) {
                ForEach([20, 60, 100, 200], id: \.self) { Text(L10n.items($0)).tag($0) }
            }
            choices(L10n.text("privacy.retention"), selection: Binding(get: { model.retentionDays }, set: { model.setDays($0) })) {
                ForEach([1, 7, 30, 0], id: \.self) { days in
                    Text(days == 0 ? L10n.text("privacy.unlimited") : L10n.format(days == 1 ? "privacy.day" : "privacy.days", days)).tag(days)
                }
            }
        } header: {
            Text(L10n.text("privacy.regular"))
        } footer: {
            note(L10n.text("privacy.limitNote"))
        }
        Section {
            LabeledContent(L10n.format("privacy.summary", L10n.items(model.count), model.protectedCount)) {
                HStack(spacing: Deernova.gapStack) {
                    if model.canUndoClear {
                        Button(L10n.text("action.undoClear")) { model.undoClear() }
                    } else {
                        Button(L10n.text("privacy.clearRegular")) { model.clear(includingProtected: false) }
                            .disabled(model.count <= model.protectedCount)
                    }
                    Button(L10n.text("privacy.clearAll"), role: .destructive) { model.clear(includingProtected: true) }
                        .disabled(model.count == 0)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: 实验室

    @ScaledMetric(relativeTo: .body) private var labTitleWidth: CGFloat = 112

    @ViewBuilder private var labsPane: some View {
        Section {
            labToggle(L10n.text("labs.pins"), isOn: $model.desktopPinsEnabled,
                      detail: model.desktopPinsEnabled ? L10n.text("labs.pinsOn") : L10n.text("labs.pinsOff"))
                .help(L10n.text("labs.pinsHelp"))
            labToggle(L10n.text("labs.search"), isOn: $model.imageSearchEnabled,
                      detail: L10n.text("labs.searchDetail"))
                .help(L10n.text("labs.searchHelp"))
            if model.imageSearchEnabled {
                if model.imagesRemaining > 0 {
                    LabeledContent(L10n.text("labs.progress"), value: L10n.format("labs.remaining", model.imagesRemaining))
                }
                if model.imageFailures > 0 {
                    LabeledContent(L10n.format(model.imageFailures == 1 ? "labs.failure" : "labs.failures", model.imageFailures)) {
                        Button(L10n.text("labs.retry")) { model.onRetryImages?() }
                    }
                }
            }
        }
    }

    private func labToggle(_ title: String, isOn: Binding<Bool>, detail: String) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: Deernova.gapStack) {
                Text(title).frame(minWidth: labTitleWidth, alignment: .leading)
                Text(detail).foregroundStyle(.inkSecondary)
            }
        }
        .tint(.success)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.deernovaFootnote)
            .foregroundStyle(.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func choices<Value: Hashable, Options: View>(
        _ title: String, selection: Binding<Value>, @ViewBuilder options: () -> Options
    ) -> some View {
        LabeledContent(title) {
            Picker(title, selection: selection, content: options)
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
        }
    }
}
