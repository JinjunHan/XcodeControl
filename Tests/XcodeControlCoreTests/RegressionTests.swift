import Foundation
import UserNotifications
import XCTest
@testable import XcodeControlCore

final class RegressionTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = "XCC-Tests-" + UUID().uuidString
    private lazy var defaults = UserDefaults(suiteName: suite)!

    override func setUpWithError() throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try fm.removeItem(at: root)
    }

    @discardableResult
    private func put(_ relative: String, _ text: String = "") throws -> URL {
        let url = root.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @MainActor
    func testCleanupRequiresOwnershipAndNeverRemovesUserRoot() async throws {
        let prefs = Preferences(defaults: defaults)
        prefs.customDerivedDataRoot = root.path
        prefs.derivedDataLocation = .custom
        let managed = prefs.activeDerivedDataRoot
        let source = try put("Repository/Build/main.swift")
        let unmarked = try put("XcodeControl-DerivedData/Ordinary/Logs/readme")
        let project = root.appendingPathComponent("Example.xcodeproj")
        let cache = try XCTUnwrap(prefs.derivedDataPath(for: project))
        try ManagedDerivedData.prepare(cache, project: project)
        try ManagedDerivedData.prepare(cache, project: project)
        let policy = prefs.reapPolicy(knownProjectPaths: [], currentProjectPath: nil)
        XCTAssertTrue(DerivedDataReaper.scanSync(root: root, policy: policy).isEmpty)
        let protected = prefs.reapPolicy(knownProjectPaths: [project.path], currentProjectPath: project.path)
        XCTAssertTrue(DerivedDataReaper.scanSync(root: managed, policy: protected).isEmpty)
        let candidates = await DerivedDataReaper.scan(root: managed, policy: policy)
        XCTAssertEqual(candidates.map { FilePathIdentity.canonical($0.url.path) }, [FilePathIdentity.canonical(cache.path)])
        try await DerivedDataReaper.clearAll(root: managed, shared: false)
        XCTAssertFalse(fm.fileExists(atPath: cache.path))
        XCTAssertTrue(fm.fileExists(atPath: source.path))
        XCTAssertTrue(fm.fileExists(atPath: unmarked.path))
        XCTAssertTrue(fm.fileExists(atPath: managed.path))
    }

    func testReaperRejectsReplacedDirectoryAndSymlink() async throws {
        let managed = ManagedDerivedData.root(in: root)
        let project = root.appendingPathComponent("App.xcodeproj")
        let path = ProjectService.derivedDataPath(for: project, root: managed)
        try ManagedDerivedData.prepare(path, project: project)
        let candidates = await DerivedDataReaper.scan(root: managed, policy: .init(sharesRootWithXcode: false))
        XCTAssertEqual(candidates.count, 1)
        try fm.removeItem(at: path)
        try fm.createDirectory(at: path, withIntermediateDirectories: false)
        XCTAssertThrowsError(try ManagedDerivedData.prepare(path, project: project))
        let removed = await DerivedDataReaper.remove(candidates)
        XCTAssertEqual(removed.count, 0)
        XCTAssertTrue(fm.fileExists(atPath: path.path))
        try fm.removeItem(at: path)
        try fm.createSymbolicLink(at: path, withDestinationURL: root)
        XCTAssertThrowsError(try ManagedDerivedData.prepare(path, project: project))
        XCTAssertTrue(DerivedDataReaper.scanSync(root: managed, policy: .init(sharesRootWithXcode: false)).isEmpty)
    }

    private func appProject(_ name: String = "TwoApps") throws -> URL {
        let bundle = name + ".xcodeproj"
        try put(bundle + "/project.pbxproj", """
        {rootObject = ROOT; objects = {
        ROOT = { targets = ( ONE, TWO ); };
        ONE = { name = Helper; productType = "com.apple.product-type.application"; };
        TWO = { name = Main; productType = "com.apple.product-type.application"; };
        };}
        """)
        try put(bundle + "/xcshareddata/xcschemes/RunMain.xcscheme", """
        <Scheme><LaunchAction><BuildableProductRunnable>
        <BuildableReference BlueprintIdentifier="TWO" BlueprintName="Main" ReferencedContainer="container:\(bundle)"/>
        </BuildableProductRunnable></LaunchAction></Scheme>
        """)
        return root.appendingPathComponent(bundle)
    }

    func testLaunchActionOverridesBuildOrderAndMatchesDisplayedName() async throws {
        let url = try appProject()
        let project = XcodeProject(name: "TwoApps", bookmark: Data(), lastKnownPath: url.path,
                                   kind: .project, lastScheme: "RunMain")
        let name = await AppNameReader.read(project, language: "en")
        XCTAssertEqual(name?.name, "Main")
        let target = try XCTUnwrap(SharedSchemeMetadataReader.launchTarget(scheme: "RunMain", containers: [url]))
        let rows = ["Helper", "Main", "Main"].enumerated().map { index, name in
            ["buildSettings": ["TARGET_NAME": name, "FULL_PRODUCT_NAME": name + ".app",
                "PROJECT_FILE_PATH": index == 2 ? root.appendingPathComponent("Other.xcodeproj").path : url.path,
                "BUILT_PRODUCTS_DIR": root.path, "PRODUCT_BUNDLE_IDENTIFIER": "test.\(index)"]]
        }
        let json = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        let product = try XcodebuildAdapter.parseBuildSettings(json, launchTarget: target)
        XCTAssertEqual(product.productPath.lastPathComponent, "Main.app")
        XCTAssertEqual(product.bundleIdentifier, "test.1")
        XCTAssertThrowsError(try XcodebuildAdapter.parseBuildSettings(json))
    }

    func testNoSiblingLockFileOrAmbiguousWorkspaceFallback() throws {
        let a = root.appendingPathComponent("A.xcodeproj")
        let lock = "/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        let b = try put("B.xcodeproj" + lock)
        XCTAssertNil(SwiftPackageService.packageResolvedURL(project: a, kind: .project))
        let workspace = root.appendingPathComponent("Shared.xcworkspace")
        try put("Shared.xcworkspace/contents.xcworkspacedata", """
        <Workspace><FileRef location="group:A.xcodeproj"/><FileRef location="group:B.xcodeproj"/></Workspace>
        """)
        XCTAssertEqual(SwiftPackageService.packageResolvedURL(project: workspace, kind: .workspace), b)
        try put("A.xcodeproj" + lock)
        XCTAssertNil(SwiftPackageService.packageResolvedURL(project: workspace, kind: .workspace))
        let direct = try put("Shared.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        XCTAssertEqual(SwiftPackageService.packageResolvedURL(project: workspace, kind: .workspace), direct)
    }

    func testScanSkipsDirectoryLinksAndHonorsCancellation() async throws {
        try put("Nested/Only.xcodeproj/project.pbxproj")
        try fm.createSymbolicLink(at: root.appendingPathComponent("Cycle"), withDestinationURL: root)
        let result = await ProjectService.discoverProjects(under: root)
        XCTAssertEqual(result.map(\.lastPathComponent), ["Only.xcodeproj"])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ProjectService.discoverProjects(under: root)
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled.isEmpty)
    }

    @MainActor
    func testBatchNamesPersistWithOrderAndPreference() async throws {
        let prefs = Preferences(defaults: defaults)
        let storage = RecentProjectsStore(defaults: defaults)
        let projects = ProjectStore(store: storage)
        projects.prefs = prefs
        let urls = try (1...12).map { index in
            try put("Main\(index).xcodeproj/project.pbxproj", """
            {rootObject=R; objects={R={targets=(T);}; T={name=Single; productType="com.apple.product-type.application";};};}
            """).deletingLastPathComponent()
        }
        let result = await projects.addBatch(urls + [urls[0]])
        XCTAssertEqual(result.added, 12)
        XCTAssertEqual(result.skipped, 1)
        for _ in 0..<200 {
            if projects.items.allSatisfy({ $0.cachedAppName != nil }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(projects.items.allSatisfy { projects.displayName(for: $0) == "Single" })
        XCTAssertEqual(storage.load(), projects.items)
        prefs.showAppName = false
        XCTAssertEqual(projects.displayName(for: projects.items[0]), "Main12")
        projects.clearAll()
    }

    @MainActor
    func testBufferWrapResizeAndLatestIdentity() {
        let logs = LogStore()
        let prefs = Preferences(defaults: defaults)
        logs.prefs = prefs
        prefs.logCapacity = 100
        for i in 0..<250 { logs.append(String(i)) }
        let id = logs.entries.last?.id
        logs.append("250")
        XCTAssertNotEqual(logs.entries.last?.id, id)
        XCTAssertEqual(logs.entries.map(\.text), (151...250).map(String.init))
        prefs.logCapacity = 200
        logs.append("251")
        XCTAssertEqual(logs.entries.first?.text, "151")
        prefs.logCapacity = 100
        logs.append("252")
        XCTAssertEqual(logs.entries.first?.text, "153")
        XCTAssertEqual(logs.entries.count, 100)
    }

    @MainActor
    func testLogBatchFlushPreservesOrderWithoutDuplicates() async throws {
        var deliveries: [[String]] = []
        let batch = LogBatch { lines in deliveries.append(lines.map { $0.0 }) }
        batch.append("first", .stdout)
        batch.append("last error", .stderr)
        batch.flush()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(deliveries, [["first", "last error"]])
    }

    @MainActor
    func testNotificationPreferenceAndPermissionChanges() async {
        XCTAssertFalse(Preferences(defaults: defaults).notifyOnFailure)
        var permission = UNAuthorizationStatus.notDetermined
        var requests = 0
        let service = NotificationService(status: { permission }, request: { requests += 1; return false })
        await service.refreshAuthorization()
        XCTAssertEqual(requests, 0)
        await service.refreshAuthorization(requestIfNeeded: true)
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(service.isAuthorized)
        permission = .authorized
        await service.refreshAuthorization()
        XCTAssertTrue(service.isAuthorized)
        permission = .denied
        await service.refreshAuthorization()
        XCTAssertFalse(service.isAuthorized)
    }

    @MainActor
    func testSwitchAndCancelDuringSettingsCannotFailNextRun() async throws {
        let prefs = Preferences(defaults: defaults)
        let projects = ProjectStore(store: RecentProjectsStore(defaults: defaults))
        let other = RunDestination(id: "other", name: "Other", source: .device, platform: .iOS,
                                   osVersion: "26", state: .connected, deviceFamily: .phone)
        let devices = DeviceStore(destinations: [other, .localMac()])
        devices.selectedID = other.id
        let logs = LogStore()
        let service = SuspendedBuild()
        let run = RunController(prefs: prefs, notifications: NotificationService(), projects: projects,
                                devices: devices, logs: logs, buildService: service)
        var failures = 0
        run.onFailure = { failures += 1 }
        projects.onRestoreDestination = { id in
            XCTAssertFalse(run.canStart)
            run.primaryAction()
            XCTAssertEqual(run.phase, .idle)
            devices.restoreSelection(id)
        }
        defer { projects.onRestoreDestination = nil; run.shutdown() }
        let url = try appProject()
        let project = XcodeProject(name: "TwoApps", bookmark: try BookmarkStore.makeBookmark(for: url),
                                   lastKnownPath: url.path, kind: .project, lastScheme: "RunMain",
                                   lastDestinationID: RunDestination.macLocalID)
        await projects.select(project)
        XCTAssertEqual(devices.selectedID, RunDestination.macLocalID)
        XCTAssertEqual(projects.current?.lastDestinationID, RunDestination.macLocalID)
        run.primaryAction()
        for _ in 0..<100 where service.requests < 1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(service.requests, 1)
        run.stopAction()
        XCTAssertEqual(run.phase, .idle)
        XCTAssertEqual(logs.entries.filter { $0.text == L10n.t("已取消") }.count, 1)
        run.primaryAction()
        for _ in 0..<100 where service.requests < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(service.requests, 2)
        XCTAssertTrue(run.phase.isWorking)
        XCTAssertEqual(failures, 0)
        run.stopAction()
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(run.phase, .idle)
        XCTAssertEqual(failures, 0)
    }
}

@MainActor
private final class SuspendedBuild: RunBuilding {
    var requests = 0
    func build(_ request: XcodebuildAdapter.BuildRequest, onStart: (RunningProcess) -> Void,
               onLine: @escaping @Sendable (String, StreamKind) -> Void) async throws -> BuildService.BuildOutcome {
        .succeeded
    }

    func settingsAfterBuild(_ request: XcodebuildAdapter.BuildRequest) async throws -> ResolvedBuildSettings {
        requests += 1
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }
}
