//
//  RunController.swift
//  XcodeControl
//

import AppKit
import Foundation
import Observation

/// 运行状态机的唯一持有者：build → install → launch → running。
///
/// 关键交互约定：running 状态下再次点击运行 = 停止 + 重新构建运行，
/// 这是最高频的操作路径，必须是一次点击。
@MainActor
@Observable
final class RunController {

    // MARK: - 状态

    private(set) var phase: RunPhase = .idle
    /// 构建已用秒数，用于「Building · 12s」
    private(set) var elapsed: Int = 0

    // MARK: - 依赖

    private let prefs: Preferences
    private let notifications: NotificationService
    private let projects: ProjectStore
    private let devices: DeviceStore
    private let logs: LogStore
    private let buildService: any RunBuilding

    /// 构建失败时的回调。由 AppState 接上「自动展开日志」——
    /// 状态机不直接改 UI 展开态。
    var onFailure: (() -> Void)?

    /// 成功跑起来之后的回调。由 AppState 接上 DerivedData 自动回收。
    ///
    /// 挂在这里而不是启动时：启动后用户马上要按运行，扫描的磁盘 IO 会和构建抢资源；
    /// 而此刻构建刚结束、App 已经在跑，是这条路径上最空闲的时刻。
    var onRunStarted: (() -> Void)?

    // MARK: - 运行时句柄

    private var runTask: Task<Void, Never>?
    private var buildHandle: RunningProcess?
    private var launchHandle: RunningProcess?
    private var terminationTask: Task<Void, Never>?
    private var macApp: NSRunningApplication?
    private var macLaunchContainer: URL?
    private var macTerminationObserver: NSObjectProtocol?
    private var activeBundleID: String?
    private var activeDestination: RunDestination?
    @ObservationIgnored private var activeRunID: UUID?
    @ObservationIgnored private var bootTask: Task<Void, Error>?
    var contextReady: () -> Bool = { true }

    var canStart: Bool {
        !phase.isWorking && !projects.isLoading && !projects.isGitBranchBusy && contextReady()
    }
    private var ticker: Timer?

    init(
        prefs: Preferences,
        notifications: NotificationService,
        projects: ProjectStore,
        devices: DeviceStore,
        logs: LogStore,
        buildService: (any RunBuilding)? = nil
    ) {
        self.buildService = buildService ?? BuildService()
        self.prefs = prefs
        self.notifications = notifications
        self.projects = projects
        self.devices = devices
        self.logs = logs
    }

    // MARK: - 对外动作

    /// 运行按钮：idle/failed → 运行；running → 停止后重跑；working → 忽略。
    func primaryAction(clean: Bool = false) {
        guard canStart else { return }
        switch phase {
        case .idle, .failed:
            start(clean: clean)
        case .running:
            start(clean: clean)     // 内部会先干净地停掉旧进程
        case .building, .installing, .launching:
            break
        }
    }

    /// 停止按钮：构建中 = 取消构建；运行中 = 终止 App。
    func stopAction() {
        switch phase {
        case .building, .installing, .launching:
            cancelRun()
        case .running:
            activeRunID = nil
            terminateRunningApp()
            phase = .idle
        case .idle, .failed:
            break
        }
    }

    /// 关闭错误摘要
    func dismissFailure() {
        if phase.isFailed { phase = .idle }
    }

    /// 应用退出前的清理
    ///
    /// 宽限期要大于 xcodebuild 响应 SIGINT 的时间（实测约 0.6s），否则退出时
    /// 会跳过取消握手，把 XCBBuildService 里的编译器留在后台空转。
    func shutdown() {
        activeRunID = nil
        bootTask?.cancel()
        runTask?.cancel()
        buildHandle?.cancel(gracePeriod: 1.5)
        launchHandle?.cancel(gracePeriod: 1.5)
        stopTicker()
        if let macTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(macTerminationObserver)
        }
        MacAppLauncher.removeContainer(macLaunchContainer)
        macLaunchContainer = nil
    }

    // MARK: - 主流程

    private func start(clean: Bool) {
        guard let project = projects.current,
              let projectURL = projects.currentURL
        else {
            fail(L10n.t("还没有选择项目"))
            return
        }
        guard let scheme = projects.selectedScheme else {
            fail(L10n.t("还没有选择 scheme"))
            return
        }
        guard let destination = devices.selected else {
            fail(L10n.t("还没有选择运行目标"))
            return
        }

        runTask?.cancel()
        terminateRunningApp()
        let runID = logs.beginRun()
        activeRunID = runID
        let startedAt = Date()
        phase = .building(startedAt: startedAt, stage: clean ? L10n.t("清理后构建") : nil)
        elapsed = 0
        startTicker()

        activeDestination = destination
        projects.rememberDestination(destination.id)

        let request = XcodebuildAdapter.BuildRequest(
            project: projectURL,
            kind: project.kind,
            scheme: scheme,
            configuration: projects.selectedConfiguration,
            destination: destination,
            derivedDataPath: prefs.derivedDataPath(for: projectURL),
            clean: clean
        )

        runTask = Task { [weak self] in
            await self?.perform(request: request, project: project, startedAt: startedAt, runID: runID)
        }
    }

    private func perform(
        request: XcodebuildAdapter.BuildRequest, project: XcodeProject, startedAt: Date, runID: UUID
    ) async {
        guard activeRunID == runID, !Task.isCancelled else { return }
        let destination = request.destination
        if destination.source == .simulator, destination.state != .booted {
            bootTask = Task {
                try Task.checkCancellation()
                try await SimctlAdapter.boot(udid: destination.id)
                try Task.checkCancellation()
                try await SimctlAdapter.waitUntilBooted(udid: destination.id)
            }
        }
        let warmup = bootTask
        defer {
            warmup?.cancel()
            if activeRunID == runID {
                bootTask = nil
                buildHandle = nil
                runTask = nil
                if !phase.isRunning {
                    activeRunID = nil
                    activeBundleID = nil
                    activeDestination = nil
                }
            }
        }

        do {
            var outcome = try await build(request, startedAt: startedAt, runID: runID)
            guard activeRunID == runID else { return }
            if case .failed(_, let path?) = outcome, !FileManager.default.fileExists(atPath: path) {
                let message = L10n.t("模块缓存缺失，正在清理并重试")
                logs.append("\(message) · \(path)", level: .note)
                logs.beginBuildRetry()
                phase = .building(startedAt: startedAt, stage: message)
                var retry = request
                retry.clean = true
                outcome = try await build(retry, startedAt: startedAt, runID: runID)
                guard activeRunID == runID else { return }
            }
            buildHandle = nil
            switch outcome {
            case .cancelled:
                cancelRun()
                return
            case .failed:
                failFromLog(fallback: L10n.t("构建失败"))
                return
            case .succeeded:
                break
            }

            // 刚编完必须绕过缓存，以免安装旧 DerivedData 路径里的包。
            let settings = try await buildService.settingsAfterBuild(request)
            guard activeRunID == runID else { return }
            activeBundleID = settings.bundleIdentifier
            projects.recordBuiltAppName(for: project, product: settings.productPath)

            phase = .installing
            switch destination.source {
            case .simulator:
                try await warmup?.value
                try Task.checkCancellation()
                await SimctlAdapter.openSimulatorApp(udid: destination.id)
                try Task.checkCancellation()
                logs.append("Installing \(settings.productPath.lastPathComponent) → \(destination.name)", level: .note)
                try await SimctlAdapter.install(udid: destination.id, appPath: settings.productPath)
            case .device:
                guard destination.state == .connected else {
                    fail(L10n.t("设备未连接或未信任本机，请检查连接后重试"))
                    return
                }
                logs.append("Installing \(settings.productPath.lastPathComponent) → \(destination.name)", level: .note)
                try await DevicectlAdapter.install(deviceID: destination.id, appPath: settings.productPath)
            case .mac:
                break
            }

            guard activeRunID == runID else { return }
            // 旧进程按 bundle id 停止，必须等它结束，否则迟到的停止命令会误杀新实例。
            await terminationTask?.value
            guard activeRunID == runID else { return }
            terminationTask = nil
            phase = .launching
            let pid = try await launch(destination: destination, settings: settings, runID: runID)
            guard activeRunID == runID else { return }
            stopTicker()
            phase = .running(pid: pid)
            notifySucceeded(scheme: request.scheme, duration: max(0, Int(Date().timeIntervalSince(startedAt))))
            onRunStarted?()
        } catch {
            // 停止按钮已结算取消。旧任务不得改动下一轮的状态、通知或计时器。
            guard activeRunID == runID else { return }
            if error is CancellationError || Task.isCancelled {
                cancelRun()
            } else {
                fail(ErrorTranslator.summarize(error.localizedDescription))
            }
        }
    }

    private func build(
        _ request: XcodebuildAdapter.BuildRequest, startedAt: Date, runID: UUID
    ) async throws -> BuildService.BuildOutcome {
        try Task.checkCancellation()
        logs.append("$ xcodebuild \(XcodebuildAdapter.buildArguments(request).joined(separator: " "))", level: .note)
        let batch = LogBatch { [weak self] lines in
            guard let self, self.activeRunID == runID else { return }
            for (line, kind) in lines { self.ingest(line, kind: kind, startedAt: startedAt) }
        }
        defer { batch.flush() }
        return try await buildService.build(
            request, onStart: { buildHandle = $0 }, onLine: { batch.append($0, $1) }
        )
    }

    // MARK: - 通知

    /// 「发送通知」与「播放声音」是两个正交开关：可以只响不弹。
    private func notifySucceeded(scheme: String, duration: Int) {
        if prefs.notifyOnSuccess {
            notifications.notifyBuildSucceeded(
                scheme: scheme,
                duration: duration,
                playSound: prefs.soundOnSuccess
            )
        } else if prefs.soundOnSuccess {
            notifications.playSoundOnly()
        }
    }

    private func notifyFailed(summary: String) {
        if prefs.notifyOnFailure {
            notifications.notifyBuildFailed(summary: summary, playSound: prefs.soundOnFailure)
        } else if prefs.soundOnFailure {
            notifications.playSoundOnly()
        }
    }

    // MARK: - 启动

    private func launch(destination: RunDestination, settings: ResolvedBuildSettings, runID: UUID) async throws -> Int32? {
        if destination.source == .mac {
            let result = try await MacAppLauncher.launch(productAt: settings.productPath)
            guard activeRunID == runID else {
                result.application.terminate()
                MacAppLauncher.removeContainer(result.temporaryContainer)
                throw CancellationError()
            }
            macApp = result.application
            macLaunchContainer = result.temporaryContainer
            observeMacTermination(result.application, container: result.temporaryContainer, runID: runID)
            logs.append("Launched \(settings.productPath.lastPathComponent) (pid \(result.application.processIdentifier))", level: .note)
            return result.application.processIdentifier
        }

        let simulator = destination.source == .simulator
        let bundle = settings.bundleIdentifier
        if !prefs.attachConsole {
            if simulator { return try await SimctlAdapter.launchDetached(udid: destination.id, bundleID: bundle) }
            return try await DevicectlAdapter.launchDetached(deviceID: destination.id, bundleID: bundle)
        }

        let batch = LogBatch { [weak self] lines in
            guard let self, self.activeRunID == runID else { return }
            for (line, kind) in lines { self.logs.append(line, level: kind == .stderr ? .warning : .output) }
        }
        let onLine: @Sendable (String, StreamKind) -> Void = { batch.append($0, $1) }
        let onExit: @Sendable (Int32) -> Void = { [weak self] code in
            Task { @MainActor [weak self] in
                guard let self, self.activeRunID == runID else { return }
                batch.flush()
                self.launchHandle = nil
                // 启动观察期内的退出由下方的 isRunning 检查统一结算。
                guard self.phase.isRunning else { return }
                self.activeRunID = nil
                self.activeBundleID = nil
                self.activeDestination = nil
                if code == 0 { self.phase = .idle }
                else { self.failFromLog(fallback: L10n.t("App 已退出（退出码 %d）", code)) }
            }
        }
        let handle = try simulator
            ? SimctlAdapter.launchAttached(udid: destination.id, bundleID: bundle, onLine: onLine, onExit: onExit)
            : DevicectlAdapter.launchAttached(deviceID: destination.id, bundleID: bundle, onLine: onLine, onExit: onExit)
        launchHandle = handle
        try await Task.sleep(for: .milliseconds(simulator ? 900 : 1500))
        if !handle.isRunning {
            batch.flush()
            let reason = recentErrorText() ?? L10n.t("App 启动后立即退出")
            if simulator { throw SimctlError.launchFailed(reason) }
            throw DevicectlError.launchFailed(reason)
        }
        return nil
    }

    private func observeMacTermination(_ app: NSRunningApplication, container: URL?, runID: UUID) {
        if let macTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(macTerminationObserver)
        }
        macTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let terminated = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                  terminated.processIdentifier == app.processIdentifier
            else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 重跑时旧 App 的退出通知可能晚于新 App 的启动。只更新当前
                // 状态；旧的 WrappedBundle 无论如何都要清掉，但不能误删新容器。
                MacAppLauncher.removeContainer(container)
                guard self.activeRunID == runID,
                      self.macApp?.processIdentifier == app.processIdentifier else { return }
                self.macLaunchContainer = nil
                self.activeRunID = nil
                self.macApp = nil
                guard self.phase.isRunning else { return }
                self.phase = .idle
            }
        }
    }

    // MARK: - 停止与取消

    private func cancelRun() {
        activeRunID = nil
        bootTask?.cancel()
        bootTask = nil
        runTask?.cancel()
        runTask = nil
        buildHandle?.cancel()
        if phase == .launching {
            terminateRunningApp()
        } else {
            activeBundleID = nil
            activeDestination = nil
        }
        buildHandle = nil
        launchHandle = nil
        finishCancelled()
    }

    /// 取消是用户主动行为，不该呈现为错误——状态直接置为 idle。
    private func finishCancelled() {
        stopTicker()
        logs.append(L10n.t("已取消"), level: .note)
        phase = .idle
    }

    private func terminateRunningApp() {
        defer { activeBundleID = nil; activeDestination = nil }
        launchHandle?.cancel(gracePeriod: 1)
        launchHandle = nil

        if let destination = activeDestination, let bundleID = activeBundleID {
            switch destination.source {
            case .simulator:
                let udid = destination.id
                terminationTask = Task { await SimctlAdapter.terminate(udid: udid, bundleID: bundleID) }
            case .device:
                let deviceID = destination.id
                terminationTask = Task { await DevicectlAdapter.terminate(deviceID: deviceID, bundleID: bundleID) }
            case .mac:
                let app = macApp
                app?.terminate()
                macApp = nil
                // 正常情况下由 didTerminate 通知清理；进程已先退出时通知可能已经
                // 发出，因此这里补一次无害的兜底清理。
                if app?.isTerminated == true {
                    MacAppLauncher.removeContainer(macLaunchContainer)
                    macLaunchContainer = nil
                }
            }
        }
    }

    // MARK: - 日志与失败

    private func ingest(_ line: String, kind: StreamKind, startedAt: Date) {
        if let diagnostic = LogParser.parseDiagnostic(line) {
            logs.appendDiagnostic(diagnostic)
            logs.append(line, level: diagnostic.level)
        } else {
            logs.append(line, level: kind == .stderr ? .warning : .output)
        }

        // 阶段推断：把不确定进度粗略映射为几个可读阶段
        if case .building = phase, let stage = LogParser.stage(from: line) {
            phase = .building(startedAt: startedAt, stage: stage)
        }
    }

    private func recentErrorText() -> String? {
        let tail = logs.entries.suffix(20)
            .filter { $0.level == .error || $0.level == .warning }
            .map(\.text)
        return tail.isEmpty ? nil : tail.joined(separator: "\n")
    }

    private func failFromLog(fallback: String) {
        if let diagnostic = logs.firstError {
            fail(
                ErrorTranslator.translate(diagnostic.message) ?? diagnostic.message,
                // 只有这条路径带原文：它是一条结构化诊断，拷出来最多两行。
                // recentErrorText() 那条是二十行的尾部输出，整段塞进剪贴板不如
                // 让用户走日志面板的「拷贝完整日志」。
                raw: diagnostic.message,
                file: diagnostic.file,
                line: diagnostic.line
            )
            return
        }
        if let text = recentErrorText() {
            fail(ErrorTranslator.summarize(text))
            return
        }
        fail(fallback)
    }

    private func fail(_ summary: String, raw: String? = nil, file: String? = nil, line: Int? = nil) {
        stopTicker()
        phase = .failed(
            BuildFailure(
                summary: summary,
                raw: raw,
                file: file,
                line: line,
                fullLogRef: logs.currentRunID
            )
        )
        // 用户主动取消走 finishCancelled()，不经过这里——取消不发通知，
        // 与「取消不呈现为错误」的既有立场一致。
        notifyFailed(summary: summary)
        onFailure?()
    }

    // MARK: - 计时

    private func startTicker() {
        stopTicker()
        let id = activeRunID
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeRunID == id, self.ticker != nil, let startedAt = self.phase.startedAt ?? self.tickerStart else { return }
                self.elapsed = max(0, Int(Date().timeIntervalSince(startedAt)))
            }
        }
        tickerStart = Date()
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private var tickerStart: Date?

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    // MARK: - 派生展示

    /// 「Building · 12s」中的时间片段
    var elapsedDisplay: String { "\(elapsed)s" }

    var statusLine: String? {
        switch phase {
        case .idle: return nil
        case .building(_, let stage):
            let prefix = stage.map { "Building · \($0)" } ?? "Building"
            return "\(prefix) · \(elapsedDisplay)"
        case .installing: return "Installing · \(elapsedDisplay)"
        case .launching: return "Launching · \(elapsedDisplay)"
        case .running: return "Running"
        case .failed(let failure): return failure.summary
        }
    }
}
