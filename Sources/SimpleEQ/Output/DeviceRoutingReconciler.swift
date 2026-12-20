import AudioToolbox
import CoreAudio
import Foundation

enum DeviceRoutingTrigger: Equatable {
    case configurationChange
    case periodicVerification
    case explicit
}

enum DeviceRoutingScope: Equatable {
    case verifyOutputOnly
    case full
}

/// 定期の検算だけを読み出しのみに絞る (可視性の再適用は毎回打ってよい書き込みではないため)。
func deviceRoutingScope(trigger: DeviceRoutingTrigger) -> DeviceRoutingScope {
    switch trigger {
    case .periodicVerification: return .verifyOutputOnly
    case .configurationChange, .explicit: return .full
    }
}

enum DriverVisibilityIntent: Equatable {
    case visible
    /// AirPlay モードの間は、接続断・切り替え中の経由がドライバでなく一般デバイスになるよう隠す。
    case hidden
    case notMaintained
}

func driverVisibilityIntent(maintains: Bool, airPlayEngaged: Bool) -> DriverVisibilityIntent {
    guard maintains else { return .notMaintained }
    return airPlayEngaged ? .hidden : .visible
}

/// 可視性の実値を優先し、読めなかった場合のみ解決 ID の変化を代理指標にする。
/// - Parameter isHidden: 可視性の実値。読めなかった場合は nil。
func driverVisibilityWriteNeeded(
    intent: DriverVisibilityIntent, previousID: AudioDeviceID?, resolvedID: AudioDeviceID, isHidden: Bool?
) -> Bool {
    let wantsHidden: Bool
    switch intent {
    case .notMaintained: return false
    case .visible: wantsHidden = false
    case .hidden: wantsHidden = true
    }
    guard let isHidden else { return resolvedID != previousID }
    return isHidden != wantsHidden
}

/// 専用ドライバのデバイスが OS の一覧やボリューム表示で名乗る表示名。
enum DriverDisplayName {
    private static let outputSeparator = " - "

    /// - Parameter maxLength: UTF-16 単位。超える分は出力先名の末尾を落とす。
    static func compose(outputDeviceName: String?, fallback: String, maxLength: Int) -> String {
        guard let outputDeviceName, !outputDeviceName.isEmpty else { return fallback }
        return truncating(fallbackBrand(fallback) + outputSeparator + outputDeviceName, toUTF16Length: maxLength)
    }

    private static func fallbackBrand(_ fallback: String) -> String {
        String(fallback.prefix { !$0.isWhitespace })
    }

    private static func truncating(_ text: String, toUTF16Length limit: Int) -> String {
        guard text.utf16.count > limit else { return text }
        var truncated = ""
        for character in text {
            guard truncated.utf16.count + character.utf16.count <= limit else { break }
            truncated.append(character)
        }
        return truncated
    }
}

struct ReconciledOutputDevice {
    let observedDeviceID: AudioDeviceID?
    let nameSourceDeviceID: AudioDeviceID?

    static func nameSource(_ id: AudioDeviceID?) -> ReconciledOutputDevice {
        ReconciledOutputDevice(observedDeviceID: id, nameSourceDeviceID: id)
    }
    static func observedOnly(_ id: AudioDeviceID?) -> ReconciledOutputDevice {
        ReconciledOutputDevice(observedDeviceID: id, nameSourceDeviceID: nil)
    }
}

func driverDeviceNameHandoffTarget(
    outputDeviceID: AudioDeviceID?, defaultOutputConfirmedAsDriver: Bool
) -> AudioDeviceID? {
    defaultOutputConfirmedAsDriver ? outputDeviceID : nil
}

func driverListenerRebindNeeded(previousID: AudioDeviceID?, resolvedID: AudioDeviceID) -> Bool {
    resolvedID != previousID
}

func aliveListenerRebindActions(
    registered: Set<AudioDeviceID>, desired: Set<AudioDeviceID>
) -> (remove: Set<AudioDeviceID>, add: Set<AudioDeviceID>) {
    (remove: registered.subtracting(desired), add: desired.subtracting(registered))
}

protocol AudioRoutingEngine: AnyObject, Sendable {
    var intendedOutputDeviceUID: String? { get }
    var intendedOutputDeviceUIDAtSuspension: String? { get }
    var processingState: ProcessingState { get }
    func currentOutputDeviceID(_ token: AudioWorldToken) -> AudioDeviceID?
    @discardableResult
    func switchOutputDevice(to device: ResolvedOutputDevice, _ token: AudioWorldToken) -> Bool
    func updateDriverDeviceID(_ id: AudioDeviceID?, _ token: AudioWorldToken)
    var driverDeviceListenerDeviceID: AudioDeviceID? { get }
    func suspend(cause: SuspensionCause, _ token: AudioWorldToken)
    func evaluateRingStalled(_ token: AudioWorldToken) -> Bool
    func reoccupyOutputVolumeRoute(_ token: AudioWorldToken)
}

extension AudioEngine: AudioRoutingEngine {}

typealias DeviceRoutingScheduler = @Sendable (_ after: TimeInterval, _ work: @escaping @Sendable (AudioWorldToken) -> Void) -> Void

typealias AdoptedOutputDeviceReporter = @Sendable (ResolvedOutputDevice, AudioWorldToken) -> Void

typealias DefaultOutputReachReporter = @Sendable (Bool) -> Void

typealias RingStallReporter = @Sendable (Bool) -> Void

typealias ConfigurationChangeReporter = @Sendable (AudioWorldToken) -> Void

/// アプリが持つあるべき状態 (UID) と、デバイス構成の実状態を突き合わせて是正する単一の入口。
/// reconcile(trigger:) は冪等で、実状態があるべき状態と一致していれば何も書き込まない。
final class DeviceRoutingReconciler: @unchecked Sendable {
    /// 日常操作からの自動復帰が、ユーザに気づかれずに済む上限時間。
    static let recoveryDeadline: TimeInterval = 30
    static let verificationInterval: TimeInterval = recoveryDeadline / 2
    /// 構成変更通知の合流窓。ディスプレイスリープ復帰では通知が連続発火するため束ねる。設計値。
    static let coalescingWindow: TimeInterval = 0.2

    private static let aliveAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsAlive,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private let directory: AudioDeviceDirectory
    private let engine: AudioRoutingEngine
    private let driverLifecycle: DriverLifecycleController
    private let outputController: OutputDeviceController
    private let activationCoordinator: AudioActivationCoordinator
    private let driverDeviceUID: String
    private let audioWorld: AudioWorld
    private let schedule: DeviceRoutingScheduler
    private let didAdoptOutputDevice: AdoptedOutputDeviceReporter
    private let didObserveDefaultOutputReach: DefaultOutputReachReporter
    private let didObserveRingStalled: RingStallReporter
    private let didReconcileConfigurationChange: ConfigurationChangeReporter
    private let airPlayMode: AirPlayModeReconciling
    private let now: @Sendable () -> Date
    private let soundEffectsOutputKeeper: SoundEffectsOutputKeeper

    private var adoptsSystemOutputSelection: Bool
    private var followsNewOutputDevices: Bool
    private var followExcludedOutputDeviceUIDs: Set<String>
    private var lastOutputDeviceList: OutputDeviceListSnapshot?
    private var defaultOutputConfirmedReachingDriverOnLastPass = false
    private var followReturn = OutputDeviceFollowReturn()
    private var lastDriverDeviceID: AudioDeviceID?
    private var coalescingPending = false
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var listenerHandler: (@Sendable () -> Void)?
    private var aliveListenerDeviceIDs: Set<AudioDeviceID> = []
    private var aliveListenerRegistrations: [AudioDeviceID: PropertyListenerRegistration] = [:]
    private var automaticResumeThrottle = RetryThrottle(
        interval: DeviceRoutingReconciler.automaticResumeRetryInterval,
        maxConsecutiveFailures: DeviceRoutingReconciler.automaticResumeMaxConsecutiveFailures
    )

    /// 通知の再入で試行が自分自身を駆動し続けないよう、定期検算と同じ周期に揃える。
    static let automaticResumeRetryInterval: TimeInterval = verificationInterval

    static let automaticResumeMaxConsecutiveFailures =
        Int((recoveryDeadline / automaticResumeRetryInterval).rounded(.up)) + 1

    init(
        directory: AudioDeviceDirectory = CoreAudioDeviceDirectory(),
        engine: AudioRoutingEngine,
        driverLifecycle: DriverLifecycleController,
        outputController: OutputDeviceController,
        activationCoordinator: AudioActivationCoordinator,
        driverDeviceUID: String,
        initialDriverDeviceID: AudioDeviceID? = nil,
        adoptsSystemOutputSelection: Bool,
        followsNewOutputDevices: Bool,
        followExcludedOutputDeviceUIDs: Set<String> = [],
        didAdoptOutputDevice: @escaping AdoptedOutputDeviceReporter,
        didObserveDefaultOutputReach: @escaping DefaultOutputReachReporter = { _ in },
        didObserveRingStalled: @escaping RingStallReporter = { _ in },
        didReconcileConfigurationChange: @escaping ConfigurationChangeReporter = { _ in },
        airPlayMode: AirPlayModeReconciling = AirPlayModeNotApplicable(),
        audioWorld: AudioWorld,
        schedule: DeviceRoutingScheduler? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.now = now
        self.airPlayMode = airPlayMode
        self.directory = directory
        self.engine = engine
        self.driverLifecycle = driverLifecycle
        self.outputController = outputController
        self.activationCoordinator = activationCoordinator
        self.driverDeviceUID = driverDeviceUID
        self.lastDriverDeviceID = initialDriverDeviceID
        self.adoptsSystemOutputSelection = adoptsSystemOutputSelection
        self.followsNewOutputDevices = followsNewOutputDevices
        self.followExcludedOutputDeviceUIDs = followExcludedOutputDeviceUIDs
        self.didAdoptOutputDevice = didAdoptOutputDevice
        self.didObserveDefaultOutputReach = didObserveDefaultOutputReach
        self.didObserveRingStalled = didObserveRingStalled
        self.didReconcileConfigurationChange = didReconcileConfigurationChange
        self.audioWorld = audioWorld
        let resolvedSchedule: DeviceRoutingScheduler = schedule ?? { after, work in
            audioWorld.queue.asyncAfter(deadline: .now() + after) {
                work(audioWorld.assumingOnQueue())
            }
        }
        self.schedule = resolvedSchedule
        self.soundEffectsOutputKeeper = SoundEffectsOutputKeeper(
            directory: directory, audioWorld: audioWorld, driverDeviceUID: driverDeviceUID, schedule: resolvedSchedule
        )
    }

    /// 構成変更・検算・明示操作のいずれからも通る単一の入口。冪等。
    func reconcile(trigger: DeviceRoutingTrigger, _ token: AudioWorldToken) {
        // 是正の前ではなく後で観測する (是正が出力先を取り戻しうるため)。
        defer {
            didObserveDefaultOutputReach(outputController.defaultOutputReachesDriver(token))
            didObserveRingStalled(engine.evaluateRingStalled(token))
        }
        if engine.processingState == .active {
            automaticResumeThrottle.reset()
        }
        switch deviceRoutingScope(trigger: trigger) {
        case .verifyOutputOnly:
            guard !stateMatchesIntent(token) else { return }
            reconcileAll(token)
        case .full:
            reconcileAll(token)
        }
    }

    func setAdoptsSystemOutputSelection(_ adopts: Bool, _ token: AudioWorldToken) {
        adoptsSystemOutputSelection = adopts
    }

    func setFollowsNewOutputDevices(_ follows: Bool, _ token: AudioWorldToken) {
        followsNewOutputDevices = follows
        if !follows { followReturn.disarm() }
    }

    func setFollowExcludedOutputDeviceUIDs(_ uids: Set<String>, _ token: AudioWorldToken) {
        followExcludedOutputDeviceUIDs = uids
    }

    func noteLaunchOutputDevice(uid: String?, _ token: AudioWorldToken) {
        followReturn.launchUID = uid
    }

    func noteOutputDeviceChosenByUser(uid: String, previousUID: String?, _ token: AudioWorldToken) {
        noteOutputDeviceChosen(uid: uid, previousUID: previousUID)
    }

    /// 追従が ON の間は、手で選んだ出力先も消えたら直前の出力先へ戻す。
    private func noteOutputDeviceChosen(uid: String, previousUID: String?) {
        guard followsNewOutputDevices else {
            followReturn.disarm()
            return
        }
        guard uid != previousUID else { return }
        followReturn.noteFollowed(to: uid, from: previousUID)
    }

    func startObserving(_ token: AudioWorldToken) {
        guard listenerBlock == nil else { return }
        let handler = audioWorld.propertyListenerHandler { [weak self] token in
            self?.scheduleConfigurationChangeReconcile(token)
        }
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        listenerHandler = handler
        listenerBlock = block
        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, audioWorld.listenerQueue, block)
        var defaultOutputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, audioWorld.listenerQueue, block)
        reconcile(trigger: .configurationChange, token)
    }

    /// 書き込みを伴う是正を遅延して打つ。
    func requestReconcile(after delay: TimeInterval) {
        schedule(delay) { [weak self] scheduledToken in
            self?.reconcile(trigger: .explicit, scheduledToken)
        }
    }

    /// 構成変更通知からの起動口。合流窓の間に届いた通知は 1 回のパスへ束ねる。
    func scheduleConfigurationChangeReconcile(_ token: AudioWorldToken) {
        airPlayMode.noteConfigurationNotification(token)
        guard !coalescingPending else { return }
        coalescingPending = true
        schedule(Self.coalescingWindow) { [weak self] scheduledToken in
            guard let self else { return }
            self.coalescingPending = false
            self.reconcile(trigger: .configurationChange, scheduledToken)
            self.didReconcileConfigurationChange(scheduledToken)
        }
    }

    /// 検算パス。読み出しのみで、実状態があるべき状態と一致していれば何も書き込まない。
    private func stateMatchesIntent(_ token: AudioWorldToken) -> Bool {
        guard airPlayMode.matchesIntent(adopts: adoptsSystemOutputSelection, token) else { return false }
        let airPlayEngaged = airPlayMode.isEngaged
        let resolvedDriverDeviceID = directory.resolveHiddenDeviceID(forUID: driverDeviceUID, token)
        guard driverVisibilityMatchesIntent(
            resolvedDriverDeviceID: resolvedDriverDeviceID, airPlayEngaged: airPlayEngaged, token
        ) else { return false }
        // AirPlay モードでは引き取り・出力経路・ドライバのリスナーをあるべき状態として問わない。
        let outputDeviceList = directory.outputDeviceListSnapshot(token)
        guard airPlayEngaged || systemOutputAdoption(outputDeviceList, token) == nil else { return false }
        guard !outputController.restoreObligationNeedsReconcile(token) else { return false }
        guard !airPlayEngaged else { return true }
        guard newOutputDeviceFollowTarget(outputDeviceList, token) == nil else { return false }
        guard driverListenerRegistrationMatchesIntent(resolvedDriverDeviceID: resolvedDriverDeviceID) else { return false }
        switch engine.processingState {
        case .active:
            return activeOutputRouteMatchesIntent(token)
        case .suspended(let cause):
            guard SuspensionPolicy.allowsAutomaticResume(cause) else { return true }
            return resolveAutomaticResumeTarget(token) == nil
        }
    }

    private func driverListenerRegistrationMatchesIntent(resolvedDriverDeviceID: AudioDeviceID?) -> Bool {
        guard engine.processingState == .active else { return true }
        guard let resolvedDriverDeviceID else { return true }
        return !driverListenerRebindNeeded(
            previousID: engine.driverDeviceListenerDeviceID, resolvedID: resolvedDriverDeviceID
        )
    }

    private func activeOutputRouteMatchesIntent(_ token: AudioWorldToken) -> Bool {
        guard let intendedUID = engine.intendedOutputDeviceUID else { return true }
        guard let currentID = engine.currentOutputDeviceID(token),
              let currentUID = directory.uid(forDeviceID: currentID, token) else { return false }
        guard outputSwitchDecision(intendedUID: intendedUID, currentUID: currentUID) == .notNeeded else { return false }
        let containsDriver = directory.containsDriverDevice(currentID, driverDeviceUID: driverDeviceUID, token)
        return !isExcludedFromOutputPicker(
            uid: currentUID, driverDeviceUID: driverDeviceUID,
            containsDriver: containsDriver, isAirPlay: directory.isAirPlayDevice(currentID, token)
        )
    }

    private func driverVisibilityMatchesIntent(
        resolvedDriverDeviceID: AudioDeviceID?, airPlayEngaged: Bool, _ token: AudioWorldToken
    ) -> Bool {
        guard let resolvedDriverDeviceID else { return true }
        let intent = driverVisibilityIntent(maintains: maintainsDriverVisibility, airPlayEngaged: airPlayEngaged)
        guard intent != .notMaintained else { return true }
        return !driverVisibilityWriteNeeded(
            intent: intent, previousID: resolvedDriverDeviceID, resolvedID: resolvedDriverDeviceID,
            isHidden: directory.isHidden(forDeviceID: resolvedDriverDeviceID, token)
        )
    }

    private var maintainsDriverVisibility: Bool {
        driverLifecycle.isVisibilityOwnedBySession && SuspensionPolicy.maintainsDriverVisibility(engine.processingState)
    }

    private func reconcileAll(_ token: AudioWorldToken) {
        let airPlayBranch = airPlayMode.reconcile(adopts: adoptsSystemOutputSelection, token)
        let driverDeviceID = reconcileDriverDevice(airPlayEngaged: airPlayMode.isEngaged, token)
        let outputDeviceList = directory.outputDeviceListSnapshot(token)
        defer {
            lastOutputDeviceList = outputDeviceList
            defaultOutputConfirmedReachingDriverOnLastPass = outputController.defaultOutputConfirmedReachingDriver(token)
        }
        let outputDevice: ReconciledOutputDevice
        let airPlayEndpointDeviceID: AudioDeviceID?
        switch airPlayBranch {
        case .engaged(let endpointDeviceID):
            // AirPlay モードの間は名前の元となる出力先を持たない。
            outputDevice = .observedOnly(engine.currentOutputDeviceID(token))
            airPlayEndpointDeviceID = endpointDeviceID
            followReturn.disarm()
        case .departed(let resumeCandidateUID):
            airPlayEndpointDeviceID = nil
            if let resumed = resumeAfterAirPlayDeparture(candidateUID: resumeCandidateUID, token) {
                outputDevice = .nameSource(resumed)
            } else {
                outputDevice = reconcileRoutingOutsideAirPlay(
                    driverDeviceID: driverDeviceID, outputDeviceList: outputDeviceList, token
                )
            }
        case .notApplicable:
            airPlayEndpointDeviceID = nil
            outputDevice = reconcileRoutingOutsideAirPlay(
                driverDeviceID: driverDeviceID, outputDeviceList: outputDeviceList, token
            )
        }
        outputController.reconcileRestoreObligation(token)
        rebindAliveListeners(
            driverDeviceID: driverDeviceID, outputDeviceID: outputDevice.observedDeviceID,
            airPlayEndpointDeviceID: airPlayEndpointDeviceID
        )
        if !airPlayMode.isEngaged { engine.reoccupyOutputVolumeRoute(token) }
        reconcileDriverDeviceName(driverDeviceID: driverDeviceID, outputDeviceID: outputDevice.nameSourceDeviceID, token)
    }

    private func reconcileRoutingOutsideAirPlay(
        driverDeviceID: AudioDeviceID?, outputDeviceList: OutputDeviceListSnapshot, _ token: AudioWorldToken
    ) -> ReconciledOutputDevice {
        adoptSystemOutputSelection(driverDeviceID: driverDeviceID, outputDeviceList: outputDeviceList, token)
        followNewOutputDevice(outputDeviceList, token)
        return reconcileOutputDevice(token)
    }

    // MARK: - 新しく現れた出力デバイスへの追従

    private func appearedOutputDeviceUID(_ outputDeviceList: OutputDeviceListSnapshot) -> String? {
        outputDeviceToFollow(
            previous: lastOutputDeviceList, current: outputDeviceList, intendedUID: engine.intendedOutputDeviceUID
        )
    }

    private func followsAppearedOutputDevice(uid: String) -> Bool {
        followsNewOutputDevices && !followExcludedOutputDeviceUIDs.contains(uid)
    }

    private func newOutputDeviceFollowTarget(
        _ outputDeviceList: OutputDeviceListSnapshot, _ token: AudioWorldToken
    ) -> ResolvedOutputDevice? {
        guard engine.processingState == .active,
              let uid = appearedOutputDeviceUID(outputDeviceList), followsAppearedOutputDevice(uid: uid) else { return nil }
        return directory.selectableOutputDevice(forUID: uid, driverDeviceUID: driverDeviceUID, token)
    }

    private func followNewOutputDevice(_ outputDeviceList: OutputDeviceListSnapshot, _ token: AudioWorldToken) {
        guard let target = newOutputDeviceFollowTarget(outputDeviceList, token) else { return }
        let previousUID = engine.intendedOutputDeviceUID
        guard engine.switchOutputDevice(to: target, token) else { return }
        followReturn.noteFollowed(to: target.uid, from: previousUID)
        didAdoptOutputDevice(target, token)
    }

    private func followReturnTarget(_ token: AudioWorldToken) -> ResolvedOutputDevice? {
        let candidates = followReturn.candidates(forVanished: engine.intendedOutputDeviceUID)
        guard !candidates.isEmpty, let intendedUID = engine.intendedOutputDeviceUID,
              directory.selectableOutputDevice(forUID: intendedUID, driverDeviceUID: driverDeviceUID, token) == nil
        else { return nil }
        return directory.firstSelectableOutputDevice(preferring: candidates, driverDeviceUID: driverDeviceUID, token)
    }

    private func returnFromVanishedFollowedDevice(_ token: AudioWorldToken) -> AudioDeviceID? {
        guard let target = followReturnTarget(token), engine.switchOutputDevice(to: target, token) else { return nil }
        followReturn.noteReturned(to: target.uid)
        didAdoptOutputDevice(target, token)
        return target.deviceID
    }

    /// ユーザー操作・接続断という出来事への応答なので、自動再開の間隔抑制の対象にしない。
    private func resumeAfterAirPlayDeparture(candidateUID: String?, _ token: AudioWorldToken) -> AudioDeviceID? {
        guard engine.processingState != .active,
              let candidateUID,
              let target = directory.selectableOutputDevice(forUID: candidateUID, driverDeviceUID: driverDeviceUID, token)
        else { return nil }
        let outcome = activationCoordinator.resume(outputDevice: target, trigger: .automatic, token)
        guard outcome.processingState == .active, let active = outcome.activeOutputDevice else { return nil }
        didAdoptOutputDevice(active, token)
        return active.deviceID
    }

    /// 出力先が確定したあとに呼ぶ (表示名が出力先の名前から決まるため)。
    private func reconcileDriverDeviceName(
        driverDeviceID: AudioDeviceID?, outputDeviceID: AudioDeviceID?, _ token: AudioWorldToken
    ) {
        guard let driverDeviceID else { return }
        guard SuspensionPolicy.writesDriverDeviceName(engine.processingState) else { return }
        guard applyDriverDevicePresentation(driverDeviceID: driverDeviceID, outputDeviceID: outputDeviceID, token) else { return }
        guard let handoffDeviceID = driverDeviceNameHandoffTarget(
            outputDeviceID: outputDeviceID,
            defaultOutputConfirmedAsDriver: outputController.defaultOutputConfirmedAsDriver(token)
        ) else { return }
        republishDriverDeviceNameToSystemUI(handoffDeviceID: handoffDeviceID, driverDeviceID: driverDeviceID, token)
    }

    /// ヘッドホン状態は表示名より先に書く。表示名の書き換えと受け渡しが OS の表示を読み直させる契機になる。
    /// - Returns: 表示名を書き換えたか。
    @discardableResult
    private func applyDriverDevicePresentation(
        driverDeviceID: AudioDeviceID, outputDeviceID: AudioDeviceID?, _ token: AudioWorldToken
    ) -> Bool {
        applyDriverHeadphoneRoute(driverDeviceID: driverDeviceID, outputDeviceID: outputDeviceID, token)
        return applyDriverDeviceName(driverDeviceID: driverDeviceID, outputDeviceID: outputDeviceID, token)
    }

    /// 読めない間は書かない (この名乗りを持たないドライバは読めない)。
    private func applyDriverHeadphoneRoute(
        driverDeviceID: AudioDeviceID, outputDeviceID: AudioDeviceID?, _ token: AudioWorldToken
    ) {
        guard let current = directory.headphoneRoute(forDeviceID: driverDeviceID, token) else { return }
        let intended = outputDeviceID.map { directory.isHeadphoneOutput($0, token) } ?? false
        guard current != intended else { return }
        guard intended else {
            directory.setHeadphoneRoute(false, forDeviceID: driverDeviceID, token)
            return
        }
        // 内蔵ヘッドホンと名乗ると、OS がサウンドエフェクトの再生装置を専用ドライバへ移す。
        soundEffectsOutputKeeper.keepingSoundEffectsOutput(across: {
            directory.setHeadphoneRoute(true, forDeviceID: driverDeviceID, token)
        }, token)
    }

    private func applyDriverDeviceName(
        driverDeviceID: AudioDeviceID, outputDeviceID: AudioDeviceID?, _ token: AudioWorldToken
    ) -> Bool {
        let intended = DriverDisplayName.compose(
            outputDeviceName: outputDeviceID.flatMap { directory.name(forDeviceID: $0, token) },
            fallback: DriverConfig.deviceName,
            maxLength: DriverConfig.nameOverrideMaxLength
        )
        // 読めない間は書かない。読めないまま書くと一致で止まれず、往復が合流窓ごとに続く。
        guard let currentName = directory.name(forDeviceID: driverDeviceID, token), currentName != intended else { return false }
        return directory.setName(intended, forDeviceID: driverDeviceID, token)
    }

    private func republishDriverDeviceNameToSystemUI(
        handoffDeviceID: AudioDeviceID, driverDeviceID: AudioDeviceID, _ token: AudioWorldToken
    ) {
        // 滞在時間を置くと EQ 未適用の音が漏れる。
        guard directory.setDefaultOutputDeviceID(handoffDeviceID, token) else { return }
        directory.setDefaultOutputDeviceID(driverDeviceID, token)
        guard !outputController.defaultOutputConfirmedAsDriver(token) else { return }
        // 掴み直せなかった理由が ID の陳腐化でありうるため、ここでは UID から解決し直させる。
        outputController.occupyDefaultOutputForDriver(token)
    }

    private struct SystemOutputAdoption {
        let target: ResolvedOutputDevice
        let movedToAppearedDevice: Bool
    }

    private func systemOutputAdoption(
        _ outputDeviceList: OutputDeviceListSnapshot, _ token: AudioWorldToken
    ) -> SystemOutputAdoption? {
        guard engine.processingState == .active else { return nil }
        let appearedUID = defaultOutputConfirmedReachingDriverOnLastPass ? appearedOutputDeviceUID(outputDeviceList) : nil
        guard adoptsSystemOutputSelection || appearedUID != nil else { return nil }
        guard !outputController.defaultOutputReachesDriver(token) else { return nil }
        guard let currentID = directory.defaultOutputDeviceID(token),
              let currentUID = directory.uid(forDeviceID: currentID, token) else { return nil }
        // ドライバが持っていた既定出力を OS が現れた端子へ移す場合がある。この移動だけは引き継ぎ設定に関わらず扱う。
        let movedToAppearedDevice = currentUID == appearedUID
        guard adoptsSystemOutputSelection || movedToAppearedDevice,
              let target = directory.selectableOutputDevice(forUID: currentUID, driverDeviceUID: driverDeviceUID, token)
        else { return nil }
        return SystemOutputAdoption(target: target, movedToAppearedDevice: movedToAppearedDevice)
    }

    /// 掴み直しを先に行うと、出力先が切り替わるまでの間、引き継ぐ前の出力先から音が出る。
    private func adoptSystemOutputSelection(
        driverDeviceID: AudioDeviceID?, outputDeviceList: OutputDeviceListSnapshot, _ token: AudioWorldToken
    ) {
        guard let adoption = systemOutputAdoption(outputDeviceList, token) else { return }
        let target = adoption.target
        let movedToAppearedDevice = adoption.movedToAppearedDevice
        if movedToAppearedDevice, !followsAppearedOutputDevice(uid: target.uid) {
            outputController.occupyDefaultOutputForDriver(driverDeviceID: driverDeviceID, token)
            return
        }
        let previousUID = engine.intendedOutputDeviceUID
        guard engine.switchOutputDevice(to: target, token) else { return }
        if let driverDeviceID {
            applyDriverDevicePresentation(driverDeviceID: driverDeviceID, outputDeviceID: target.deviceID, token)
        }
        outputController.occupyDefaultOutputForDriver(driverDeviceID: driverDeviceID, token)
        if movedToAppearedDevice {
            followReturn.noteFollowed(to: target.uid, from: previousUID)
        } else {
            noteOutputDeviceChosen(uid: target.uid, previousUID: previousUID)
        }
        didAdoptOutputDevice(target, token)
    }

    private func reconcileDriverDevice(airPlayEngaged: Bool, _ token: AudioWorldToken) -> AudioDeviceID? {
        let resolvedID = directory.resolveHiddenDeviceID(forUID: driverDeviceUID, token)
        let previousID = lastDriverDeviceID
        lastDriverDeviceID = resolvedID
        guard let resolvedID else { return nil }

        let intent = driverVisibilityIntent(maintains: maintainsDriverVisibility, airPlayEngaged: airPlayEngaged)
        if intent != .notMaintained, driverVisibilityWriteNeeded(
            intent: intent, previousID: previousID, resolvedID: resolvedID,
            isHidden: directory.isHidden(forDeviceID: resolvedID, token)
        ) {
            driverLifecycle.applyVisibility(hidden: intent == .hidden, deviceID: resolvedID, token)
        }
        if driverListenerRebindNeeded(
            previousID: engine.driverDeviceListenerDeviceID, resolvedID: resolvedID
        ) {
            engine.updateDriverDeviceID(resolvedID, token)
        }
        return resolvedID
    }

    private func reconcileOutputDevice(_ token: AudioWorldToken) -> ReconciledOutputDevice {
        switch engine.processingState {
        case .active:
            return reconcileActiveOutputDevice(token)
        case .suspended(let cause):
            guard SuspensionPolicy.allowsAutomaticResume(cause) else { return .nameSource(nil) }
            return .nameSource(attemptAutomaticResume(token))
        }
    }

    /// あるべき状態と一致していても、自ドライバ内包の Aggregate/Multi-Output になっていれば是正対象にする。
    private func reconcileActiveOutputDevice(_ token: AudioWorldToken) -> ReconciledOutputDevice {
        guard let intendedUID = engine.intendedOutputDeviceUID else {
            return .observedOnly(engine.currentOutputDeviceID(token))
        }
        if let returned = returnFromVanishedFollowedDevice(token) {
            return .nameSource(returned)
        }
        guard let currentID = engine.currentOutputDeviceID(token), let currentUID = directory.uid(forDeviceID: currentID, token) else {
            return .nameSource(correctOutputDevice(intendedUID: intendedUID, token))
        }
        let containsDriver = directory.containsDriverDevice(currentID, driverDeviceUID: driverDeviceUID, token)
        let currentIsUnsafe = isExcludedFromOutputPicker(
            uid: currentUID, driverDeviceUID: driverDeviceUID,
            containsDriver: containsDriver, isAirPlay: directory.isAirPlayDevice(currentID, token)
        )
        if outputSwitchDecision(intendedUID: intendedUID, currentUID: currentUID) == .notNeeded, !currentIsUnsafe {
            return .nameSource(currentID)
        }
        if let corrected = correctOutputDevice(intendedUID: intendedUID, token) {
            return .nameSource(corrected)
        }
        guard currentIsUnsafe else {
            return .nameSource(currentID)
        }
        if let evacuated = evacuateFromUnsafeOutputRoute(token) {
            return .nameSource(evacuated)
        }
        return .observedOnly(currentID)
    }

    private func correctOutputDevice(intendedUID: String, _ token: AudioWorldToken) -> AudioDeviceID? {
        guard let target = directory.selectableOutputDevice(forUID: intendedUID, driverDeviceUID: driverDeviceUID, token) else {
            return nil
        }
        guard engine.switchOutputDevice(to: target, token) else { return nil }
        return target.deviceID
    }

    /// 危険な出力経路 (自ドライバ自身・自ドライバを内包する Aggregate/Multi-Output) からの退避。
    /// 退避先も解決できない場合は音声処理そのものを停止する。
    /// - Returns: 退避できた場合の出力デバイス ID。退避先が無ければ nil。
    private func evacuateFromUnsafeOutputRoute(_ token: AudioWorldToken) -> AudioDeviceID? {
        guard let restoreUID = outputController.restoreTargetUID,
              let target = directory.selectableOutputDevice(forUID: restoreUID, driverDeviceUID: driverDeviceUID, token),
              engine.switchOutputDevice(to: target, token) else {
            engine.suspend(cause: .routeUnavailable, token)
            return nil
        }
        didAdoptOutputDevice(target, token)
        return target.deviceID
    }

    /// 間隔と回数の両方で抑える (失敗が構成変更通知を生んで自分自身を駆動し続けるため)。
    private func attemptAutomaticResume(_ token: AudioWorldToken) -> AudioDeviceID? {
        guard let target = resolveAutomaticResumeTarget(token) else { return nil }
        let attemptTime = now().timeIntervalSinceReferenceDate
        guard automaticResumeThrottle.allowsAttempt(now: attemptTime) else { return nil }
        automaticResumeThrottle.noteAttempt(now: attemptTime)
        let outcome = activationCoordinator.resume(outputDevice: target, trigger: .automatic, token)
        guard outcome.processingState == .active else {
            automaticResumeThrottle.noteFailure()
            return nil
        }
        automaticResumeThrottle.noteSuccess()
        if let resumedUID = outcome.activeOutputDevice?.uid, resumedUID != followReturn.followedUID {
            followReturn.noteReturned(to: resumedUID)
        }
        return outcome.activeOutputDevice?.deviceID
    }

    /// 停止直前のあるべき出力先 → 追従の戻り先 → 復帰対象の順に、厳密解決のみを試みる。
    private func resolveAutomaticResumeTarget(_ token: AudioWorldToken) -> ResolvedOutputDevice? {
        directory.firstSelectableOutputDevice(
            preferring: [engine.intendedOutputDeviceUIDAtSuspension]
                + followReturn.candidates(forVanished: engine.intendedOutputDeviceUIDAtSuspension)
                + [outputController.restoreTargetUID],
            driverDeviceUID: driverDeviceUID, token
        )
    }

    private func rebindAliveListeners(
        driverDeviceID: AudioDeviceID?, outputDeviceID: AudioDeviceID?, airPlayEndpointDeviceID: AudioDeviceID?
    ) {
        guard listenerBlock != nil, let handler = listenerHandler else { return }
        let desired = Set([driverDeviceID, outputDeviceID, airPlayEndpointDeviceID].compactMap { $0 })
        let actions = aliveListenerRebindActions(registered: aliveListenerDeviceIDs, desired: desired)
        for id in actions.remove {
            aliveListenerRegistrations.removeValue(forKey: id)?.remove()
        }
        for id in actions.add {
            aliveListenerRegistrations[id] = PropertyListenerRegistration.add(objectID: id, addresses: [Self.aliveAddress], queue: audioWorld.listenerQueue, handler: handler)
        }
        aliveListenerDeviceIDs = desired
    }
}
