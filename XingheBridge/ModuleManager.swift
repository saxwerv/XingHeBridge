import Combine
import Foundation
import UIKit
import os

/// 星河桥的功能模块。蓝牙保活不属于这里：它是所有模块的前置底座。
enum FeatureModule: String, CaseIterable, Identifiable, Hashable {
    case clipboard
    case continuity
    case files
    case gallery
    case calendar
    case agent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .clipboard: return "剪贴板同步"
        case .continuity: return "跨设备接续"
        case .files: return "分布式文管"
        case .gallery: return "分布式图库"
        case .calendar: return "日程同步"
        case .agent: return "Siri 指令"
        }
    }

    var subtitle: String {
        switch self {
        case .clipboard: return "iPhone 复制，华为直接粘贴"
        case .continuity: return "分享一次，华为接着打开"
        case .files: return "浏览、预览、上传与下载"
        case .gallery: return "在华为浏览 iPhone 相册"
        case .calendar: return "华为发日程，iPhone 写入日历"
        case .agent: return "让华为响铃、导航、写剪贴板"
        }
    }

    var systemImage: String {
        switch self {
        case .clipboard: return "doc.on.clipboard"
        case .continuity: return "arrow.triangle.branch"
        case .files: return "folder.badge.gearshape"
        case .gallery: return "photo.on.rectangle.angled"
        case .calendar: return "calendar.badge.plus"
        case .agent: return "waveform"
        }
    }

    var servicePort: String? {
        switch self {
        case .continuity: return "18081"
        case .clipboard: return "18082"
        case .files: return "18083"
        case .gallery: return "18080"
        case .calendar: return "18084"
        case .agent: return nil
        }
    }
}

enum FeatureModuleState: Equatable {
    case off
    case stopping
    case starting
    case running
    case error(String)

    var title: String {
        switch self {
        case .off: return "未开启"
        case .stopping: return "正在停止"
        case .starting: return "正在启动"
        case .running: return "运行中"
        case .error: return "异常"
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .starting, .stopping: return true
        default: return false
        }
    }
}

enum ModuleError: LocalizedError {
    case bluetoothRequired
    case notConfigured(String)
    case serviceUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .bluetoothRequired:
            return "请先连接华为手机：打开 BLELive，等待蓝牙保活显示“已连接”。"
        case .notConfigured(let message):
            return message
        case .serviceUnavailable(let message):
            return message
        }
    }
}

enum AgentFeatureFlag {
    private static let key = "xinghebridge.agentEnabled"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
    }
}

/// 星河桥唯一的模块状态机。
///
/// 规则：
/// - 蓝牙保活（XingheBLE）永远由 AppDelegate 在冷启动时打开；
/// - 这里一次只允许一个功能运行；
/// - 切换时先停止旧模块并等待端口释放，再启动新模块；
/// - 冷启动不恢复上次功能。
@MainActor
final class ModuleManager: ObservableObject {
    static let shared = ModuleManager()

    @Published private(set) var activeFeature: FeatureModule?
    @Published private(set) var state: FeatureModuleState = .off
    @Published private(set) var isSwitching = false
    @Published private(set) var lastError = ""
    @Published private(set) var continuityProbeAt: Date?
    private var operationGeneration: UInt64 = 0
    private var recoveryInFlight = false
    private var lastProbedEndpoint = ""
    private var endpointProbeTask: Task<Void, Never>?
    /// 日程 18084 的"后台续命"任务：BLE 心跳唤醒后申请一段后台执行时间，
    /// 让监听保持可服务状态。参照 ClipboardSync 的 beginBackgroundTask 用法。
    private var calendarBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var settingsObserver: NSObjectProtocol?

    private let logger = Logger(
        subsystem: "com.example.xinghebridge",
        category: "Modules"
    )

    private init() {
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleEndpointProbeIfNeeded()
            }
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        endpointProbeTask?.cancel()
    }

    var bleConnected: Bool {
        XingheBLE.shared.connectedCount > 0
    }

    /// 日程同步走局域网 HTTP，不依赖蓝牙保活，可以不连蓝牙直接开启。
    private func featureNeedsBLE(_ feature: FeatureModule) -> Bool {
        feature != .calendar
    }

    var clipboardFeatureActive: Bool {
        activeFeature == .clipboard && isPreciselyRunning(.clipboard)
    }

    func isPreciselyRunning(_ feature: FeatureModule) -> Bool {
        switch feature {
        case .continuity:
            return activeFeature == .continuity
                && state.isRunning
                && continuityProbeAt != nil
                && ContinuityConfig.load().isDirectConfigured
        case .clipboard:
            return activeFeature == .clipboard
                && state.isRunning
                && ContinuityConfig.load().isDirectConfigured
                && ClipboardSync.shared.running
                && ClipboardSync.shared.enabled
        case .files:
            return FileBridgeServer.shared.isListening(scope: .files)
        case .gallery:
            return GalleryServer.shared.running
                && GalleryServer.shared.port == 18080
        case .calendar:
            return CalendarBridgeServer.shared.running
        case .agent:
            return activeFeature == .agent && state.isRunning
        }
    }

    /// 冷启动只保留蓝牙保活。功能必须由用户本次显式开启。
    func prepareForLaunch() {
        operationGeneration &+= 1
        activeFeature = nil
        state = .off
        lastError = ""
        isSwitching = false
        recoveryInFlight = false
        continuityProbeAt = nil
        lastProbedEndpoint = ""
        endpointProbeTask?.cancel()
        ContinuityFeatureFlag.setEnabled(false)
        AgentFeatureFlag.setEnabled(false)
        ClipboardSync.shared.stop()
        FileBridgeServer.shared.stop()
        GalleryServer.shared.stop()
        CalendarBridgeServer.shared.stop()
        logger.notice("modules prepared: keepalive only")
    }

    func activate(_ feature: FeatureModule, force: Bool = false) async {
        await waitUntilIdle()
        await performActivate(feature, force: force)
    }

    private func performActivate(
        _ feature: FeatureModule,
        force: Bool
    ) async {
        if !force,
           activeFeature == feature,
           isPreciselyRunning(feature) {
            state = .running
            lastError = ""
            return
        }
        guard !featureNeedsBLE(feature) || bleConnected else {
            let message = ModuleError.bluetoothRequired.localizedDescription
            lastError = message
            state = .error(message)
            return
        }

        let generation = beginOperation()
        defer { finishOperation(generation) }
        lastError = ""
        if let current = activeFeature {
            state = .stopping
            await stop(
                current,
                disableContinuity: current != .continuity || feature != .continuity
            )
            guard generation == operationGeneration else { return }
            activeFeature = nil
        }

        state = .starting
        do {
            try await start(feature)
            guard generation == operationGeneration else {
                await stop(feature, disableContinuity: true)
                return
            }
            if feature != .agent,
               feature != .continuity,
               feature != .clipboard,
               !isPreciselyRunning(feature) {
                throw ModuleError.serviceUnavailable(
                    listeningMismatchMessage(for: feature)
                )
            }
            activeFeature = feature
            state = .running
            logger.notice("feature started \(feature.rawValue, privacy: .public)")
        } catch {
            // 启动失败时清掉可能已经部分启动的资源，避免“功能未开启但端口还在”。
            await stop(feature, disableContinuity: true)
            guard generation == operationGeneration else { return }
            activeFeature = nil
            let message = error.localizedDescription
            lastError = message
            state = .error(message)
            logger.error(
                "feature start failed \(feature.rawValue, privacy: .public): \(message, privacy: .public)"
            )
        }
    }

    func deactivate() async {
        await waitUntilIdle()
        await performDeactivate()
    }

    private func performDeactivate() async {
        let generation = beginOperation()
        defer { finishOperation(generation) }
        lastError = ""
        if let current = activeFeature {
            state = .stopping
            await stop(current)
            guard generation == operationGeneration else { return }
            activeFeature = nil
        }
        state = .off
    }

    func toggle(_ feature: FeatureModule) async {
        await waitUntilIdle()
        if activeFeature == feature {
            if isPreciselyRunning(feature) {
                await performDeactivate()
            } else {
                await performActivate(feature, force: true)
            }
        } else {
            await performActivate(feature, force: false)
        }
    }

    /// BLE 心跳只补发队列并修复用户已选择功能的监听，不改变选择。
    func handleBLEHeartbeat() {
        logger.notice(
            "heartbeat handler active=\(self.activeFeature?.rawValue ?? "nil") ble=\(self.bleConnected) clipboard=\(self.clipboardFeatureActive) listening=\(FileBridgeServer.shared.listeningPort.map { String($0) } ?? "nil")"
        )
        if ContinuityPendingStart.consume() {
            Task {
                do {
                    try await FileBridgeServer.shared.startAndWait(
                        scopes: [.continuity]
                    )
                    Stage0Diagnostics.log("pending_continuity_listener_started")
                } catch {
                    Stage0Diagnostics.log(
                        "pending_continuity_listener_failed " +
                        "\(error.localizedDescription)"
                    )
                }
            }
        }
        ContinuityDelivery.shared.retryPendingInBackground()
        if activeFeature == .clipboard, ClipboardSync.shared.running {
            ClipboardSync.shared.pollFromBLEKeepalive()
        }
        guard let active = activeFeature, active != .continuity else { return }
        // 日程（18084）是"前台 HTTP 服务"：BLE 心跳是让它保持可服务的关键。
        // 心跳一响就续一段后台执行时间；监听还活着就不动它（不再每次 restart，
        // 避免请求撞进 stop/start 窗口而连不上）；真挂了才重新拉起。
        if active == .calendar {
            ensureCalendarServingInBackground()
            return
        }
        Task { await recoverActiveFeature(active) }
    }

    /// BLE 心跳唤醒后调用：给 18084 续后台执行时间；监听不在就跑一次 startFeature。
    /// 幂等：监听正常时只续命、不重启端口。
    private func ensureCalendarServingInBackground() {
        beginCalendarBackgroundTaskIfNeeded()
        if CalendarBridgeServer.shared.running {
            return
        }
        Task { [weak self] in
            let ok = await CalendarBridgeServer.shared.startFeature()
            await MainActor.run {
                if ok {
                    self?.state = .running
                    self?.lastError = ""
                } else {
                    self?.lastError = CalendarBridgeServer.shared.status
                }
            }
        }
    }

    /// 续一段后台执行时间（作用域内有效，系统到期会自动结束）。
    private func beginCalendarBackgroundTaskIfNeeded() {
        let app = UIApplication.shared
        guard app.applicationState != .active else { return }
        if calendarBackgroundTask != .invalid { return }
        // 用 var 先声明再赋值（参照 ClipboardSync 的写法），避免 let 自引用编译错误。
        var task: UIBackgroundTaskIdentifier = .invalid
        task = app.beginBackgroundTask(withName: "CalendarServeBackground") { [weak self] in
            app.endBackgroundTask(task)
            Task { @MainActor [weak self] in
                if let self, self.calendarBackgroundTask == task {
                    self.calendarBackgroundTask = .invalid
                }
            }
        }
        calendarBackgroundTask = task
    }

    private func endCalendarBackgroundTask() {
        guard calendarBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(calendarBackgroundTask)
        calendarBackgroundTask = .invalid
    }

    func appDidEnterBackground() {
        // 功能不跨进程恢复；这里只记录，具体服务由系统挂起。
        Stage0Diagnostics.log("modules_background active=\(activeFeature?.rawValue ?? "none")")
    }

    func appWillEnterForeground() {
        Stage0Diagnostics.log("modules_foreground active=\(activeFeature?.rawValue ?? "none")")
        // 回前台后不再需要后台续命，释放掉之前申请的后台任务。
        endCalendarBackgroundTask()
        ContinuityDelivery.shared.retryPendingInBackground()
        guard let active = activeFeature else { return }
        guard !featureNeedsBLE(active) || bleConnected else {
            let message = ModuleError.bluetoothRequired.localizedDescription
            lastError = message
            state = .error(message)
            return
        }
        Task { await recoverActiveFeature(active, forceProbe: true) }
    }

    /// 只修复用户已经开启的功能，不允许把 nil 或其他功能改成接续。
    private func recoverActiveFeature(
        _ feature: FeatureModule,
        forceProbe: Bool = false
    ) async {
        guard !isSwitching, !recoveryInFlight else { return }
        guard activeFeature == feature, !featureNeedsBLE(feature) || bleConnected else { return }
        if isPreciselyRunning(feature) && feature != .calendar {
            if feature == .continuity {
                if !forceProbe {
                    ContinuityDelivery.shared.retryPendingInBackground()
                    return
                }
            } else {
                return
            }
        }
        // calendar：回前台后监听可能被系统挂起，running=true 不代表还能连，强制重启一次
        if feature == .calendar {
            await CalendarBridgeServer.shared.restart()
            state = .running
            lastError = ""
            return
        }
        let generation = operationGeneration
        recoveryInFlight = true
        isSwitching = true
        defer {
            recoveryInFlight = false
            if generation == operationGeneration {
                isSwitching = false
            }
        }
        guard !featureNeedsBLE(feature) || bleConnected else { return }

        do {
            switch feature {
            case .clipboard:
                let config = ContinuityConfig.load()
                guard config.isDirectConfigured else {
                    throw ModuleError.serviceUnavailable(
                        "剪贴板启动失败：尚未收到华为端点或 Token 为空"
                    )
                }
                if !ClipboardSync.shared.running {
                    ClipboardSync.shared.attach(ble: XingheBLE.shared)
                    ClipboardSync.shared.start()
                }
                guard generation == operationGeneration,
                      activeFeature == .clipboard else {
                    return
                }
                state = .running
                lastError = ""
                return
            case .continuity:
                let config = ContinuityConfig.load()
                guard config.isDirectConfigured else {
                    throw ModuleError.serviceUnavailable(
                        "接续启动失败：尚未收到华为端点或 Token 为空"
                    )
                }
                _ = try await ContinuityDelivery.shared.probeHuawei(config: config)
                guard generation == operationGeneration,
                      activeFeature == .continuity else {
                    return
                }
                continuityProbeAt = Date()
                lastProbedEndpoint = endpointFingerprint(config)
                XingheBLE.shared.notifyContinuityReady()
                ContinuityDelivery.shared.retryPendingInBackground()
                state = .running
                lastError = ""
                return
            case .files:
                try await FileBridgeServer.shared.startAndWait(
                    scopes: [.files]
                )
            case .gallery:
                let ok = await GalleryServer.shared.startFeature()
                guard ok else {
                    throw ModuleError.serviceUnavailable(
                        GalleryServer.shared.status
                    )
                }
            case .calendar:
                let ok = await CalendarBridgeServer.shared.startFeature()
                guard ok else {
                    throw ModuleError.serviceUnavailable(
                        CalendarBridgeServer.shared.status
                    )
                }
            case .agent:
                return
            }
            guard generation == operationGeneration else { return }
            guard activeFeature == feature else { return }
            guard isPreciselyRunning(feature) else {
                state = .error(listeningMismatchMessage(for: feature))
                return
            }
            state = .running
            lastError = ""
        } catch {
            guard generation == operationGeneration,
                  activeFeature == feature else { return }
            await stop(feature, disableContinuity: false)
            let message = error.localizedDescription
            lastError = message
            state = .error(message)
        }
    }

    private func start(_ feature: FeatureModule) async throws {
        switch feature {
        case .clipboard:
            let config = ContinuityConfig.load()
            guard config.isDirectConfigured else {
                throw ModuleError.serviceUnavailable(
                    "剪贴板启动失败：尚未收到华为端点或 Token 为空"
                )
            }
            ClipboardSync.shared.attach(ble: XingheBLE.shared)
            ClipboardSync.shared.enabled = true
            ClipboardSync.shared.start()

        case .continuity:
            let config = ContinuityConfig.load()
            guard config.isDirectConfigured else {
                throw ModuleError.serviceUnavailable(
                    "接续启动失败：尚未收到华为端点或 Token 为空"
                )
            }
            // The continuity file ticket points at iPhone 18081. Start the
            // matching listener before advertising continuity as ready.
            try await FileBridgeServer.shared.startAndWait(scopes: [.continuity])
            _ = try await ContinuityDelivery.shared.probeHuawei(config: config)
            continuityProbeAt = Date()
            lastProbedEndpoint = endpointFingerprint(config)
            ContinuityFeatureFlag.setEnabled(true)
            ContinuityDelivery.shared.retryPendingInBackground()
            XingheBLE.shared.notifyContinuityReady()

        case .files:
            try await FileBridgeServer.shared.startAndWait(scopes: [.files])
            HuaweiMountManager.shared.ensureMountedIfNeeded()

        case .gallery:
            let ok = await GalleryServer.shared.startFeature()
            guard ok else {
                throw ModuleError.serviceUnavailable(GalleryServer.shared.status)
            }
            guard GalleryServer.shared.running,
                  GalleryServer.shared.port == 18080 else {
                throw ModuleError.serviceUnavailable(
                    "图库启动失败：实际端口 \(GalleryServer.shared.port)"
                )
            }

        case .calendar:
            let ok = await CalendarBridgeServer.shared.startFeature()
            guard ok else {
                throw ModuleError.serviceUnavailable(CalendarBridgeServer.shared.status)
            }
            guard CalendarBridgeServer.shared.running else {
                throw ModuleError.serviceUnavailable(
                    "日程服务启动失败：\(CalendarBridgeServer.shared.status)"
                )
            }

        case .agent:
            guard AppSettings.shared.isConfigured else {
                throw ModuleError.notConfigured(
                    "请先在“设备与连接”里配置 relay 地址和 Token。"
                )
            }
            AgentFeatureFlag.setEnabled(true)
        }
    }

    private func stop(
        _ feature: FeatureModule,
        disableContinuity: Bool = true
    ) async {
        switch feature {
        case .clipboard:
            ClipboardSync.shared.stop()

        case .continuity:
            continuityProbeAt = nil
            lastProbedEndpoint = ""
            if disableContinuity {
                ContinuityFeatureFlag.setEnabled(false)
            }

        case .files:
            await FileBridgeServer.shared.stopAndWait()

        case .gallery:
            await GalleryServer.shared.stopAndWait()

        case .calendar:
            await CalendarBridgeServer.shared.stopAndWait()

        case .agent:
            AgentFeatureFlag.setEnabled(false)
        }
    }

    private func waitUntilIdle() async {
        while isSwitching {
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func beginOperation() -> UInt64 {
        operationGeneration &+= 1
        isSwitching = true
        return operationGeneration
    }

    private func finishOperation(_ generation: UInt64) {
        if generation == operationGeneration {
            isSwitching = false
        }
    }

    private func scheduleEndpointProbeIfNeeded() {
        guard activeFeature == .continuity, !isSwitching else { return }
        let config = ContinuityConfig.load()
        let fingerprint = endpointFingerprint(config)
        guard fingerprint != lastProbedEndpoint
                || continuityProbeAt == nil else {
            return
        }
        endpointProbeTask?.cancel()
        endpointProbeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.recoverActiveFeature(.continuity, forceProbe: true)
        }
    }

    private func endpointFingerprint(_ config: ContinuityConfig) -> String {
        "\(config.normalizedDirectBaseURL)|\(config.directToken)"
    }

    private func listeningMismatchMessage(
        for feature: FeatureModule
    ) -> String {
        let actualPort = FileBridgeServer.shared.listeningPort
            .map { String($0) } ?? "无"
        let scopes = FileBridgeServer.shared.listeningScopes
            .map(\.rawValue)
            .sorted()
            .joined(separator: ",")
        let expected = feature.servicePort ?? "无"
        return "\(feature.title)启动失败：实际监听 \(actualPort)（scope \(scopes.isEmpty ? "无" : scopes)），要求 \(expected) 且 scope 精确匹配"
    }
}
