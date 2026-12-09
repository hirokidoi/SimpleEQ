import AppKit
import SwiftUI

/// Settings 画面。
/// EQ ウィンドウの Settings ボタンから、EQ ウィンドウとは独立した (自由に移動でき、幅は固定で高さのみ可変な) ウィンドウとして開く。
/// 各セクションは @Published プロパティへ直結するため、操作は即座に反映される。
struct SettingsView: View {
    @ObservedObject var viewModel: EQViewModel
    @ObservedObject var mixer: MixerModel
    var onDone: () -> Void
    /// スクロールが要らなくなる高さをウィンドウ側が上限に置けるよう、内容の超過量を知らせる。
    var onScrollOverflowChange: (CGFloat) -> Void

    @State private var loginItemEnabled = LoginItem.isEnabled
    @State private var showingResetPresetsConfirmation = false
    @State private var showingResetMixerConfirmation = false
    @State private var showingResetAVSyncOffsetConfirmation = false
    // ドラッグ中に確定すると刻みごとに構成変更で音が途切れるため、離したときだけ確定する。
    @State private var avSyncOffsetDraft = AVSyncOffsetDraft.idle

    var body: some View {
        VStack(spacing: 0) {
            header
            MeasuredScrollView(onOverflowChange: onScrollOverflowChange) {
                VStack(alignment: .leading, spacing: 0) {
                    generalSection
                    gainSection
                    deviceSection
                    handlesSection
                    presetsSection
                    mixerSection
                    visualizerSection
                }
                .padding(.horizontal, 24)
            }
            footer
        }
        // 高さの ideal は与えない (スクロールビューの測りに影響するため)。
        .frame(
            minWidth: EQLayout.settingsWindowWidth, idealWidth: EQLayout.settingsWindowWidth, maxWidth: EQLayout.settingsWindowWidth,
            minHeight: EQLayout.settingsWindowMinHeight
        )
        .background(EQLayout.textPanelBackground)
        .foregroundColor(EQLayout.Palette.text)
        // Picker/Slider 等のネイティブ (AppKit 由来) コントロールは .foregroundColor を無視するため、
        // 明示的に dark を指定してネイティブコントロールの見た目も合わせる。
        .colorScheme(.dark)
    }

    // MARK: - ヘッダー / フッター

    private var header: some View {
        HStack {
            Text("Settings").font(.system(size: 15, weight: .bold))
            Spacer()
            Button(action: onDone) {
                Text("Done")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(Color(red: 0.03, green: 0.07, blue: 0.1))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        Capsule().fill(LinearGradient(
                            colors: [EQLayout.Palette.cyan, EQLayout.Palette.cyanSoft],
                            startPoint: .leading, endPoint: .trailing
                        ))
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(EQLayout.Palette.panel)
        .overlay(alignment: .bottom) {
            Rectangle().fill(EQLayout.Palette.line).frame(height: 1)
        }
    }

    private var footer: some View {
        HStack {
            Text(versionText)
                .font(.system(size: 12.5))
                .foregroundColor(EQLayout.Palette.faint)
            Spacer()
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
        .overlay(alignment: .top) {
            Rectangle().fill(EQLayout.Palette.line).frame(height: 1)
        }
    }

    private var versionText: String { "SimpleEQ \(AppVersion.text)" }

    // MARK: - General

    private var generalSection: some View {
        PanelSection("General") {
            settingsRow(title: AlwaysOnTopMenu.title) {
                SettingsToggle(isOn: $viewModel.alwaysOnTop)
            }
            settingsRow(title: "起動時に EQ ウィンドウを表示") {
                SettingsToggle(isOn: $viewModel.showWindowOnLaunch)
            }
            settingsRow(title: "ビューモード") {
                HStack(spacing: EQLayout.settingsChoiceButtonSpacing) {
                    ForEach(ViewMode.allCases, id: \.self) { mode in
                        ChoiceButton(
                            mode.title, fontSize: EQLayout.settingsChoiceButtonFontSize,
                            isActive: viewModel.viewMode == mode
                        ) {
                            viewModel.viewMode = mode
                        }
                    }
                }
            }
            settingsRow(title: "ログイン時に自動起動") {
                SettingsToggle(isOn: Binding(
                    get: { loginItemEnabled },
                    set: { newValue in
                        LoginItem.setEnabled(newValue)
                        loginItemEnabled = LoginItem.isEnabled
                    }
                ))
                // システム設定側での承認・取り消しを、戻ってきた時点で拾う。
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                    loginItemEnabled = LoginItem.isEnabled
                }
            }
        }
    }

    // MARK: - Gain (即時反映)

    private var gainSection: some View {
        PanelSection("Gain") {
            preampSliderRow(
                title: "プリアンプ",
                subtitle: "AUTO 時はゲインカーブから自動的に決定される"
            ) {
                AutoToggleButton(isOn: preampAutoBinding(viewModel))
            } trailing: {
                ResetDotButton { viewModel.resetPreamp() }
            }
            .disabled(!viewModel.processingInEffect)
            .opacity(viewModel.processingInEffect ? 1 : EQLayout.disabledOpacity)

            sliderRow(
                title: "目標レベル",
                subtitle: "AUTO 時に狙う EQ 適用後のレベル",
                value: preampAutoTargetBinding(viewModel), range: AutoPreampSpec.targetDbRange, step: AutoPreampSpec.targetDbStep,
                defaultValue: AutoPreampSpec.targetDbDefault
            ) { EQLayout.formatSignedDb($0) }
            .disabled(!viewModel.preampAutoEnabled || !viewModel.processingInEffect)
            .opacity(viewModel.preampAutoEnabled && viewModel.processingInEffect ? 1 : EQLayout.disabledOpacity)
        }
    }

    // MARK: - Device

    private var deviceSection: some View {
        PanelSection("Device") {
            settingsRow(title: "取り込み専用ドライバ", subtitle: "検出されない時は専用ドライバをインストール（管理者権限が必要）してアプリの再起動が必要") {
                DriverStatusRow(viewModel: viewModel)
            }
            settingsRow(
                title: "起動時の出力デバイス", subtitle: "「自動選択」の場合は起動時の出力デバイスが自動的に選択される"
            ) {
                // このPickerは次回起動時に使う既定値の永続化のみを行い、現在の出力先には影響しない。
                sharedOutputDevicePicker(
                    selection: $viewModel.persistedDefaultOutputDeviceUID,
                    options: viewModel.availableOutputDeviceOptions,
                    autoLabel: "自動選択",
                    fallbackLabel: "選択中のデバイス (現在検出できません)"
                )
                ResetDotButton { viewModel.persistedDefaultOutputDeviceUID = nil }
            }
            settingsRow(
                title: "出力デバイス切り替えの自動追従",
                subtitle: "OS 側で出力先デバイスを切り替えたときにも自動的に追従する"
            ) {
                SettingsToggle(isOn: $viewModel.adoptsSystemOutputSelection)
            }
            settingsRow(
                title: "接続したデバイスへの自動切り替え",
                subtitle: "ヘッドフォンなどを接続すると出力先をそのデバイスへ切り替え、外すと元の出力先へ戻す"
            ) {
                SettingsToggle(isOn: $viewModel.followsNewOutputDevices)
            }
            PanelDetailRow(
                title: "接続しても切り替えないデバイス",
                subtitle: "ここに加えたデバイスは、接続しても出力先を切り替えない"
            ) {
                followExclusionAddButton
            } detail: {
                if !viewModel.followExcludedOutputDevices.isEmpty {
                    PanelDetailBox {
                        ForEach(viewModel.followExcludedOutputDevices, id: \.uid) { device in
                            followExclusionRow(device)
                        }
                    }
                }
            }
            settingsRow(
                title: "Bluetooth デバイスの自動切断",
                subtitle: "無音が続いたら出力先の Bluetooth デバイスとの接続を切る"
            ) {
                SettingsToggle(isOn: Binding(
                    get: { viewModel.displayedBluetoothAutoDisconnectEnabled },
                    set: { viewModel.bluetoothAutoDisconnectEnabled = $0 }
                ))
                .disabled(viewModel.bluetoothAuthorizationDenied)
                .opacity(viewModel.bluetoothAuthorizationDenied ? EQLayout.disabledOpacity : 1)
            }
            PanelDetailRow(title: "Bluetooth 自動切断までの無音時間", subtitle: "無音がこの時間続いたら接続を切る") {
                HStack(spacing: EQLayout.panelRowSpacing) {
                    Picker("", selection: $viewModel.bluetoothAutoDisconnectMinutes) {
                        ForEach(EQLayout.Tuning.bluetoothAutoDisconnectMinutesChoices, id: \.self) { minutes in
                            Text("\(minutes) 分").tag(minutes)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .colorScheme(.dark)
                    .foregroundColor(EQLayout.Palette.text)
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    ResetDotButton {
                        viewModel.bluetoothAutoDisconnectMinutes = EQLayout.Tuning.bluetoothAutoDisconnectMinutesDefault
                    }
                }
                .disabled(!viewModel.displayedBluetoothAutoDisconnectEnabled)
                .opacity(viewModel.displayedBluetoothAutoDisconnectEnabled ? 1 : EQLayout.disabledOpacity)
            } detail: {
                bluetoothAutoDisconnectStatusView
            }
        }
    }

    @ViewBuilder
    private var bluetoothAutoDisconnectStatusView: some View {
        if viewModel.bluetoothAuthorizationDenied {
            bluetoothStatusDetail("Bluetooth が許可されていません")
                .padding(.leading, EQLayout.panelDetailIndent)
        } else if viewModel.bluetoothAutoDisconnectEnabled, let line = bluetoothAutoDisconnectStatusLine {
            PanelDetailBox {
                HStack {
                    Text(line.deviceName).font(.system(size: 13))
                    Spacer(minLength: 0)
                    bluetoothStatusDetail(line.detail)
                }
                .frame(minHeight: EQLayout.resetDotDiameter)
            }
        }
    }

    private var bluetoothAutoDisconnectStatusLine: (deviceName: String, detail: String)? {
        switch viewModel.bluetoothAutoDisconnectStatus {
        case .playing(let deviceName):
            return (deviceName, "再生中")
        case .countingDown(let deviceName, let minutesRemaining):
            return (deviceName, "あと \(minutesRemaining) 分で切断")
        case .awaitingSound(let deviceName):
            return (deviceName, "音が鳴るまで待機中")
        case .off, .none, .unauthorized:
            return nil
        }
    }

    private var followExclusionAddButton: some View {
        Menu {
            ForEach(viewModel.followExclusionCandidates, id: \.uid) { option in
                Button(option.name) { viewModel.addFollowExclusion(option) }
            }
        } label: {
            Text("デバイスを追加")
        }
        .menuStyle(.button)
        .buttonStyle(PressableChoiceButtonStyle(fontSize: EQLayout.settingsChoiceButtonFontSize))
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(viewModel.followExclusionCandidates.isEmpty)
        .opacity(viewModel.followExclusionCandidates.isEmpty ? EQLayout.disabledOpacity : 1)
    }

    private func followExclusionRow(_ device: FollowExcludedOutputDevice) -> some View {
        HStack(spacing: 8) {
            Text(followExclusionLabel(device)).font(.system(size: 13))
            Spacer(minLength: 0)
            Button {
                viewModel.removeFollowExclusion(uid: device.uid)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(EQLayout.Palette.faint)
                    .frame(width: EQLayout.resetDotDiameter, height: EQLayout.resetDotDiameter)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
    }

    private func followExclusionLabel(_ device: FollowExcludedOutputDevice) -> String {
        let connected = viewModel.availableOutputDeviceOptions.contains { $0.uid == device.uid }
        return connected ? device.name : "\(device.name)（未接続）"
    }

    private func bluetoothStatusDetail(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(EQLayout.Palette.faint)
    }

    // MARK: - Handles (即時反映)

    private var handlesSection: some View {
        PanelSection("Handles") {
            settingsRow(
                title: "編集トリガー",
                subtitle: "ビジュアライザ上にゲイン設定ハンドルを出すための操作"
            ) {
                HStack(spacing: EQLayout.settingsChoiceButtonSpacing) {
                    ForEach(HandleRevealGesture.allCases, id: \.self) { gesture in
                        ChoiceButton(
                            gesture.title, fontSize: EQLayout.settingsChoiceButtonFontSize,
                            isActive: viewModel.handleRevealGesture == gesture
                        ) {
                            viewModel.handleRevealGesture = gesture
                        }
                    }
                }
            }

            sliderRow(
                title: "編集モードの保持時間",
                subtitle: "ポインタが外れてからハンドルを消すまでの猶予",
                value: $viewModel.handleRevealHoldSeconds,
                range: EQLayout.Tuning.handleRevealHoldSecondsRange,
                step: EQLayout.Tuning.handleRevealHoldSecondsStep,
                defaultValue: EQLayout.Tuning.handleRevealHoldSecondsDefault
            ) { String(format: "%.1f 秒", $0) }

            levelRow(
                title: "フェード速度", subtitle: "ゲイン設定ハンドルの表示/非表示の速さ", level: $viewModel.handleFadeLevel,
                scale: EQLayout.Tuning.handleFade
            )
            levelRow(
                title: "プレビュー追従速度", subtitle: "プリセット hover 時のカーブ追従", level: $viewModel.handlePreviewLevel,
                scale: EQLayout.Tuning.handlePreview
            )

            sliderRow(
                title: "編集中のレベル表示", subtitle: "ゲイン設定ハンドル表示中にバーの発光を薄くする度合い",
                value: $viewModel.ledDimAmount, range: EQLayout.Tuning.ledDimAmountRange,
                step: EQLayout.Tuning.ledDimAmountStep, defaultValue: EQLayout.Tuning.ledDimAmountDefault
            ) { "\(Int(($0 * 100).rounded()))%" }
        }
    }

    // MARK: - Presets

    private var presetsSection: some View {
        PanelSection("Presets") {
            settingsRow(title: "プリセットの初期化", subtitle: "現在登録されている内容をすべて削除して初期値に戻す") {
                resetExecutionButton(
                    "プリセットを初期化しますか？", isPresented: $showingResetPresetsConfirmation,
                    onConfirm: viewModel.resetAllPresets
                )
            }
        }
    }

    // MARK: - Mixer

    private var mixerSection: some View {
        PanelSection("Mixer") {
            settingsRow(title: "ミキサーの初期化", subtitle: "現在登録されているチャンネルをすべて削除して初期状態に戻す") {
                resetExecutionButton(
                    "ミキサーを初期化しますか？", isPresented: $showingResetMixerConfirmation,
                    onConfirm: mixer.resetToInitialState
                )
            }
        }
    }

    // MARK: - Visualizer (即時反映)

    private var visualizerFpsChoiceBinding: Binding<Double> {
        Binding(
            get: { Double(Self.visualizerFpsChoiceIndex(of: viewModel.visualizerFps)) },
            set: { viewModel.visualizerFps = EQLayout.Tuning.visualizerFpsChoices[Int($0)] }
        )
    }

    private static func visualizerFpsChoiceIndex(of fps: Double) -> Int {
        EQLayout.Tuning.visualizerFpsChoices.firstIndex(of: fps)
            ?? EQLayout.Tuning.visualizerFpsChoices.firstIndex(of: EQLayout.Tuning.visualizerFpsDefault)!
    }

    private var visualizerSection: some View {
        PanelSection("Visualizer") {
            settingsRow(title: "マスターレベルメーター表示", subtitle: "L/R 各チャンネルのレベルメーターを表示") {
                SettingsToggle(isOn: $viewModel.showLevelMeter)
            }

            sliderRow(
                title: "最大フレームレート", subtitle: "描画フレームレートの最大値",
                value: visualizerFpsChoiceBinding,
                range: 0...Double(EQLayout.Tuning.visualizerFpsChoices.count - 1), step: 1,
                defaultValue: Double(Self.visualizerFpsChoiceIndex(of: EQLayout.Tuning.visualizerFpsDefault))
            ) { "\(Int(EQLayout.Tuning.visualizerFpsChoices[Int($0)])) fps" }

            sliderRow(
                title: "レベルレンジ下限", subtitle: "静かな音への感度",
                value: $viewModel.floorDb, range: EQLayout.Tuning.floorDbRange, step: EQLayout.Tuning.floorDbStep,
                defaultValue: EQLayout.Tuning.floorDbDefault
            ) { "\(Int($0)) dBFS" }

            levelRow(
                title: "立ち上がり速度", subtitle: "アタックの機敏さ", level: $viewModel.attackLevel,
                scale: EQLayout.Tuning.attack
            )
            levelRow(
                title: "下がり速度", subtitle: "減衰時の機敏さ", level: $viewModel.releaseLevel,
                scale: EQLayout.Tuning.release
            )

            settingsRow(title: "ピークホールド表示", subtitle: "各バンドのピークインジケーターを表示") {
                SettingsToggle(isOn: $viewModel.peakHoldEnabled)
            }
            Group {
                sliderRow(
                    title: "ピーク保持時間", subtitle: "ピーク到達後、下がり始めるまでの時間",
                    value: $viewModel.peakHoldSeconds, range: EQLayout.Tuning.peakHoldSecondsRange, step: EQLayout.Tuning.peakHoldSecondsStep,
                    defaultValue: EQLayout.Tuning.peakHoldSecondsDefault
                ) { "\(Int(($0 * 1000).rounded())) ms" }
                sliderRow(
                    title: "ピーク減衰速度", subtitle: "保持時間経過後にピークが下がる速さ",
                    value: $viewModel.peakDecayDbPerSec, range: EQLayout.Tuning.peakDecayDbPerSecRange, step: EQLayout.Tuning.peakDecayDbPerSecStep,
                    defaultValue: EQLayout.Tuning.peakDecayDbPerSecDefault
                ) { $0 == 0 ? "減衰なし" : "\(Int($0)) dB/s" }
                sliderRow(
                    title: "ピークインジケーターの明るさ", subtitle: "バー本体の色から白へ寄せる度合い",
                    value: $viewModel.peakCapBrightenAmount, range: EQLayout.Tuning.peakCapBrightenAmountRange, step: EQLayout.Tuning.peakCapBrightenAmountStep,
                    defaultValue: EQLayout.Tuning.peakCapBrightenAmountDefault
                ) { "\(Int(($0 * 100).rounded()))%" }
            }
            .disabled(!viewModel.peakHoldEnabled)
            .opacity(viewModel.peakHoldEnabled ? 1 : EQLayout.disabledOpacity)

            let avSyncOffsetAdjustable = viewModel.avSyncOffsetTargetUID != nil
            sliderRow(
                title: "映像との同期補正", subtitle: avSyncOffsetSubtitle,
                value: avSyncOffsetBinding,
                range: EQViewModel.avSyncOffsetRange, step: EQViewModel.avSyncOffsetStep,
                defaultValue: EQViewModel.avSyncOffsetDefault,
                format: { Self.formatSignedMilliseconds($0) },
                onEditingChanged: avSyncOffsetEditingChanged
            )
            .disabled(!avSyncOffsetAdjustable)
            .opacity(avSyncOffsetAdjustable ? 1 : EQLayout.disabledOpacity)
            .onChange(of: viewModel.avSyncOffsetTargetUID) { _, _ in
                if case .editing = avSyncOffsetDraft { avSyncOffsetDraft = .discarded }
            }
            .onDisappear { avSyncOffsetDraft = .idle }

            settingsRow(title: "映像との同期補正の初期化", subtitle: "すべての出力先の補正を初期値に戻す") {
                resetExecutionButton(
                    "映像との同期補正を初期化しますか？", isPresented: $showingResetAVSyncOffsetConfirmation,
                    onConfirm: viewModel.resetAVSyncOffsets
                )
            }
        }
    }

    private enum AVSyncOffsetDraft {
        case idle
        case editing(Double)
        case discarded
    }

    private var avSyncOffsetBinding: Binding<Double> {
        Binding(
            get: {
                if case .editing(let value) = avSyncOffsetDraft { return value }
                return Double(viewModel.avSyncOffsetMilliseconds)
            },
            set: { newValue in
                switch avSyncOffsetDraft {
                case .editing: avSyncOffsetDraft = .editing(newValue)
                case .discarded: break
                case .idle: viewModel.avSyncOffsetMilliseconds = Int(newValue.rounded())
                }
            }
        )
    }

    private func avSyncOffsetEditingChanged(_ editing: Bool) {
        if editing {
            avSyncOffsetDraft = .editing(Double(viewModel.avSyncOffsetMilliseconds))
            return
        }
        if case .editing(let value) = avSyncOffsetDraft {
            viewModel.avSyncOffsetMilliseconds = Int(value.rounded())
        }
        avSyncOffsetDraft = .idle
    }

    private var avSyncOffsetSubtitle: String {
        if viewModel.isAirPlayMode { return "AirPlay では調整できません" }
        if viewModel.avSyncOffsetTargetUID == nil { return "出力先が確定していないため調整できません" }
        return "\(viewModel.resolvedOutputDeviceName) に適用"
    }

    private static func formatSignedMilliseconds(_ milliseconds: Double) -> String {
        let rounded = Int(milliseconds.rounded())
        let sign = rounded > 0 ? "+" : ""
        return "\(sign)\(rounded) ms"
    }

    // MARK: - 行ビルダー

    private func resetExecutionButton(
        _ confirmationTitle: String, isPresented: Binding<Bool>, onConfirm: @escaping () -> Void
    ) -> some View {
        Button {
            isPresented.wrappedValue = true
        } label: {
            Text("初期化実行")
                .font(.system(size: 13))
                .foregroundColor(EQLayout.Palette.faint)
                .frame(maxWidth: 100)
                .padding(.vertical, 10)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(EQLayout.Palette.buttonLine, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .destructiveConfirmationAlert(
            confirmationTitle, isPresented: isPresented, confirmTitle: "初期化", onConfirm: onConfirm
        )
    }

    @ViewBuilder
    private func settingsRow<Control: View>(
        title: String, subtitle: String? = nil, @ViewBuilder control: @escaping () -> Control
    ) -> some View {
        PanelRow(title: title, subtitle: subtitle, control: control)
    }

    private func sliderRow(
        title: String, subtitle: String? = nil,
        value: Binding<Double>, range: ClosedRange<Double>, step: Double, defaultValue: Double,
        format: @escaping (Double) -> String,
        onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) -> some View {
        panelSliderRow(
            title: title, subtitle: subtitle, value: value, range: range, step: step,
            defaultValue: defaultValue, format: format, onEditingChanged: onEditingChanged
        )
    }

    private func preampSliderRow<Inline: View, Trailing: View>(
        title: String, subtitle: String? = nil,
        @ViewBuilder inline: @escaping () -> Inline,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        sliderRow(
            title: title, subtitle: subtitle,
            value: preampSliderBinding(viewModel), range: PreampControl.range,
            format: { EQLayout.formatSignedDb($0) }, inline: inline, trailing: trailing
        )
    }

    private func sliderRow<Inline: View, Trailing: View>(
        title: String, subtitle: String? = nil,
        value: Binding<Double>, range: ClosedRange<Double>,
        format: @escaping (Double) -> String,
        @ViewBuilder inline: @escaping () -> Inline,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) -> some View {
        panelSliderRow(
            title: title, subtitle: subtitle, value: value, range: range, format: format,
            inline: inline, trailing: trailing
        )
    }

    /// 既定へ戻す点は行ごとの既定を見る (項目によって既定の段が違うため、共通の段へ戻すと起動直後の状態と食い違う)。
    private func levelRow(
        title: String, subtitle: String? = nil, level: Binding<Int>, scale: EQLayout.Tuning.LevelScale
    ) -> some View {
        settingsRow(title: title, subtitle: subtitle) {
            HStack(spacing: EQLayout.settingsChoiceButtonSpacing) {
                ForEach(1...scale.values.count, id: \.self) { lv in
                    levelButton(lv, isActive: level.wrappedValue == lv) { level.wrappedValue = lv }
                }
                ResetDotButton { level.wrappedValue = scale.defaultLevel }
            }
        }
    }

    private func levelButton(_ lv: Int, isActive: Bool, action: @escaping () -> Void) -> some View {
        ChoiceButton(
            "\(lv)", width: EQLayout.levelButtonWidth,
            fontSize: EQLayout.settingsChoiceButtonFontSize, isActive: isActive, action: action
        )
    }
}
