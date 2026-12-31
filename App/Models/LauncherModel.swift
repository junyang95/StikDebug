import Combine
import Foundation
import Network
import NetworkExtension
import UIKit
#if !targetEnvironment(simulator)
import StikJIT
#endif

struct LauncherProcess: Identifiable, Sendable {
    let id: Int32
    let name: String
}

@MainActor
final class LauncherModel: ObservableObject {
    @Published var developerModeConfirmed = false {
        didSet {
            defaults.set(developerModeConfirmed, forKey: "developerModeConfirmed")
            if !developerModeConfirmed { invalidatePreparation() }
        }
    }
    @Published private(set) var pairingFileName: String?
    @Published private(set) var isBusy = false
    @Published private(set) var isPrepared = false
    @Published private(set) var progressKey = "progress.idle"
    @Published private(set) var progressFraction: Double?
    @Published private(set) var progressDetail: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var successMessage: String?
    @Published private(set) var processes: [LauncherProcess] = []
    @Published var targetPID = ""

    @Published private(set) var applications: [LauncherApplication] = []
    @Published private(set) var applicationError: String?
    @Published private(set) var deviceDetails: [String: String] = [:]
    @Published private(set) var profiles: [LauncherProfile] = []
    @Published private(set) var operationLog: [String] = []
    @Published private(set) var locationIsSimulated = false
    @Published private(set) var applicationIcons: [String: Data] = [:]
    @Published private(set) var iconLoadRevision = 0
    @Published private(set) var setupNavigationRevision = 0
    @Published private(set) var connectionMode: DeviceConnectionMode
    @Published private var externalConnection = ExternalConnectionValidation()
    var canAttemptDeviceConnection: Bool {
        DeviceConnectionPolicy.canAttempt(mode: connectionMode, builtInConnected: vpn.isConnected)
    }
    var isDeviceConnectionReady: Bool {
        guard !isRecheckingConnection else { return false }
        return DeviceConnectionPolicy.isReady(mode: connectionMode, builtInConnected: vpn.isConnected, external: externalConnection)
    }
    var isRecheckingConnection: Bool { foregroundCheck != nil }
    var connectionStatusKey: String {
        if isRecheckingConnection { return "progress.checking_connection" }
        guard connectionMode == .external else { return vpn.status.localizationKey }
        switch externalConnection.phase {
        case .unverified: return "connection.external.unverified"
        case .checking: return "connection.external.checking"
        case .verified: return "connection.external.verified"
        }
    }
    let scripts = ScriptLibrary()
    let console = LauncherConsole()

    @Published private(set) var wifiState: WiFiRequirementState = .checking
    var isWiFiAvailable: Bool { wifiState.isAvailable }
    var wifiStatusKey: String {
        switch wifiState {
        case .checking: return "wifi.checking"
        case .available: return "wifi.available"
        case .unavailable: return "wifi.required"
        }
    }
    private let wifi = WiFiRequirementMonitor()
    private var wifiObservation: AnyCancellable?
    private var operationWiFiInterrupted = false
    private var operationRequiresWiFi = true

    let vpn = LocalVPNManager()
    let pairing = OnDevicePairingManager()
    private let defaults: UserDefaults
    private let store: PairingRecordStore
    private let cacheDirectory: URL
    private let worker = DispatchQueue(label: "com.stik.JITLauncher.device", qos: .userInitiated)
    private var observation: AnyCancellable?
    private var isForeground = true
    @Published private var foregroundCheck: ForegroundConnectionCheck?
    private var foregroundCheckToken: LauncherOperationToken?
    private var preparationGeneration = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var operationExpired = false
    private var operationID: UUID?
    private var requestedApplication: (String, Bool)?
    private var operationTask: Task<Void, Never>?
    private var operationToken: LauncherOperationToken?
    private let iconWorker = DispatchQueue(label: "com.stik.JITLauncher.icons", qos: .utility)
    private var iconToken = LauncherOperationToken()
    private var iconRequests: [String: UUID] = [:]
    private var iconAttempts = Set<String>()
    private var iconCacheOrder: [String] = []
    private let connectionPathMonitor = NWPathMonitor()
    private var hasObservedConnectionPath = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        connectionMode = DeviceConnectionMode(persistedValue: defaults.string(forKey: "deviceConnectionMode"))
        let library = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("JITLauncher", isDirectory: true)
        store = PairingRecordStore(directory: library.appendingPathComponent("Pairing", isDirectory: true))
        cacheDirectory = library.appendingPathComponent("DeviceSupport", isDirectory: true)
        developerModeConfirmed = defaults.bool(forKey: "developerModeConfirmed")
        locationIsSimulated = defaults.bool(forKey: "locationIsSimulated")
        pairingFileName = store.hasRecord ? (defaults.string(forKey: "pairingFileName") ?? "pairing.plist") : nil
        observation = vpn.$status.removeDuplicates().sink { [weak self] status in
            guard let self, self.connectionMode == .builtIn, status != .connected else { return }
            self.invalidatePreparation()
        }
        vpn.canConnect = { [weak self] in
            guard let self else { return false }
            return self.connectionMode == .builtIn && self.isWiFiAvailable
        }
        wifiObservation = wifi.$state.removeDuplicates().sink { [weak self] state in
            guard let self else { return }
            self.wifiState = state
            if state == .available { self.checkOnForegroundIfReady() }
            guard state == .unavailable else { return }
            // Restoring the real location is recovery and can keep using an
            // existing local tunnel even when internet/Wi-Fi is unavailable.
            let cancelOperation = !self.isBusy || self.operationRequiresWiFi
            let hadActiveConnection = cancelOperation && (self.isBusy || self.isPrepared || self.pairing.isRunning || self.console.isRunning)
            if self.isBusy && cancelOperation { self.operationWiFiInterrupted = true }
            self.invalidatePreparation(cancelOperation: cancelOperation)
            self.pairing.cancel()
            if hadActiveConnection { self.errorMessage = self.localized("wifi.interrupted") }
        }
        pairing.connectionIsAvailable = { [weak self] in self?.isWiFiAvailable == true }
        pairing.canStart = { [weak self] in
            guard let self else { return false }
            guard self.isForeground, self.isWiFiAvailable, !self.isBusy, !self.vpn.isBusy,
                  !self.console.isRunning, !self.locationIsSimulated else { return false }
            self.cancelForegroundCheck()
            return true
        }
        pairing.didComplete = { [weak self] url, hostAltIRK in
            guard let self else { return }
            try self.store.importRecord(from: url, hostAltIRK: hostAltIRK) { record in
                #if !targetEnvironment(simulator)
                try StikJIT.validatePairingFile(at: record)
                #endif
            }
            self.defaults.set("pairing.plist", forKey: "pairingFileName")
            self.pairingFileName = "pairing.plist"
            self.developerModeConfirmed = true
            self.invalidatePreparation()
            self.successMessage = self.localized("pairing.on_device.complete")
        }
        connectionPathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.hasObservedConnectionPath = true }
                guard self.hasObservedConnectionPath else { return }
                // Until a backgrounded app is active again it has no verified
                // state to publish. Keep its pending request for a fresh check.
                if !self.isForeground, self.foregroundCheck != nil { return }
                if path.status == .satisfied, let check = self.newConnectionCheck() {
                    self.scheduleConnectionCheck(check)
                    self.wifi.refresh()
                    await self.refreshState()
                    return
                }
                guard self.connectionMode == .external else {
                    // A route change can leave the owned VPN marked connected.
                    // Its status and Wi-Fi observers handle actual disconnection.
                    self.invalidateConnectionPath()
                    return
                }
                let cancelOperation = !self.isBusy || self.operationRequiresWiFi
                let hadConnection = self.isDeviceConnectionReady || self.isPrepared || self.console.isRunning || (self.isBusy && cancelOperation)
                self.invalidatePreparation(cancelOperation: cancelOperation)
                if hadConnection && cancelOperation {
                    self.errorMessage = self.localized("error.external_connection_failed")
                }
            }
        }
        connectionPathMonitor.start(queue: DispatchQueue(label: "com.stik.JITLauncher.connection-path"))
    }

    deinit { connectionPathMonitor.cancel() }

    func setConnectionMode(_ mode: DeviceConnectionMode) {
        guard mode != connectionMode else { return }
        guard !isBusy, !pairing.isRunning, !console.isRunning, !console.isStopping, !vpn.isBusy else {
            errorMessage = localized("error.operation_busy")
            return
        }
        clearMessages()
        invalidatePreparation()
        connectionMode = mode
        defaults.set(mode.rawValue, forKey: "deviceConnectionMode")
        // Selecting a mode never starts or stops any VPN, including our own.
    }

    func enteredForeground() {
        // Permission sheets also emit .active; only a real background return
        // needs to invalidate the path, otherwise VPN consent can race .checking.
        guard !isForeground else { return }
        isForeground = true
        wifi.refresh()
    }

    @discardableResult
    func requireWiFi() -> Bool {
        guard isWiFiAvailable else {
            errorMessage = localized(wifiStatusKey)
            return false
        }
        return true
    }

    func connectVPN() async {
        guard connectionMode == .builtIn else { return }
        guard requireWiFi() else { return }
        await vpn.connect()
    }

    /// Reconnect the local tunnel so an existing location simulation can be stopped.
    func connectForLocationRecovery() async {
        guard isForeground, connectionMode == .builtIn, locationIsSimulated, store.hasRecord,
              !isBusy, !vpn.isBusy, !pairing.isRunning else { return }
        guard requireWiFi() else { return }
        await vpn.connect()
    }

    func refreshState() async {
        if !store.hasRecord {
            pairingFileName = nil
            invalidatePreparation()
        }
        let ticket = isForeground ? foregroundCheck?.id : nil
        if connectionMode == .builtIn {
            guard !vpn.isBusy else {
                if ticket != nil && foregroundCheckToken == nil { cancelForegroundCheck() }
                return
            }
            await vpn.refresh()
        }
        if let ticket { checkOnForegroundIfReady(refreshedRoute: ticket) }
    }

    private var canCheckOnForeground: Bool {
        isForeground && isWiFiAvailable && developerModeConfirmed && !isBusy && !pairing.isRunning
            && !console.isRunning && !console.isStopping && store.hasRecord
            && (connectionMode == .external || (!vpn.isBusy && vpn.isConnected && vpn.errorMessage == nil))
    }

    private func newConnectionCheck() -> ForegroundConnectionCheck? {
        ForegroundConnectionCheck(mode: connectionMode, prepared: isPrepared,
                                  external: externalConnection, idle: canCheckOnForeground)
    }

    private func scheduleConnectionCheck(_ check: ForegroundConnectionCheck) {
        invalidateConnectionPath()
        foregroundCheck = check
        externalConnection.invalidate()
        // Keep the application list, but only a fresh signed query can restore readiness.
        isPrepared = false
        progressKey = "progress.idle"
    }

    private func cancelForegroundCheck() {
        if foregroundCheckToken != nil && externalConnection.phase == .checking { externalConnection.invalidate() }
        foregroundCheckToken?.cancel()
        foregroundCheckToken = nil
        foregroundCheck = nil
    }

    private func invalidateConnectionPath() {
        cancelForegroundCheck()
        iconToken.cancel()
        iconToken = LauncherOperationToken()
        iconRequests.removeAll()
        #if !targetEnvironment(simulator)
        StikJIT.invalidateConnectionCache()
        #endif
    }

    /// Revalidate an existing setup without touching VPN preferences, mounting a
    /// DDI, or launching work. Manual actions always supersede this silent check.
    private func checkOnForegroundIfReady(refreshedRoute: UUID? = nil) {
        #if !targetEnvironment(simulator)
        guard isForeground, foregroundCheck?.beginIfReady(refreshedRoute: refreshedRoute,
                                                         wifiAvailable: isWiFiAvailable) == true,
              let check = foregroundCheck else { return }
        guard canCheckOnForeground else { cancelForegroundCheck(); return }
        let token = LauncherOperationToken()
        foregroundCheckToken = token
        let external = connectionMode == .external ? externalConnection.beginChecking() : nil
        let report = connectionReporter(token) { model in
            model.foregroundCheck?.acceptsResponse(for: check.id) == true && model.canCheckOnForeground
        }
        let record = store.fileURL
        Task { [weak self] in
            guard let self else { return }
            let mounted: Bool
            do {
                mounted = try await self.onDeviceWorker {
                    try token.check()
                    if check.verifyMount {
                        return try StikJIT.isDDIMounted(pairingFile: record, report: report, cancellationCheck: token.check)
                    }
                    try LauncherEngine.checkDeviceConnection(record: record, report: report, cancellationCheck: token.check)
                    return false
                }
            } catch {
                guard self.foregroundCheck?.acceptsResponse(for: check.id) == true else { return }
                self.cancelForegroundCheck()
                if !(error is CancellationError) {
                    self.appendLog(self.localized("error.connection_failed") + "\n" + error.localizedDescription)
                }
                return
            }
            guard self.foregroundCheck?.acceptsResponse(for: check.id) == true else { return }
            defer { self.cancelForegroundCheck() }
            guard self.canCheckOnForeground else { return }
            if let external, !self.externalConnection.recordPairedDeviceResponse(for: external) { return }
            self.isPrepared = mounted
            self.progressKey = mounted ? "progress.ready" : "progress.idle"
        }
        #endif
    }

    /// Opening setup only navigates; pairing and VPN remain explicit actions.
    func startSetup() {
        setupNavigationRevision += 1
    }

    func clearMessages() {
        errorMessage = nil
        successMessage = nil
        applicationError = nil
    }

    /// The picker supplies a temporary local copy; consume it before returning.
    @discardableResult
    func importPairingFile(from url: URL) -> Bool {
        clearMessages()
        guard !locationIsSimulated else {
            errorMessage = localized("error.restore_location_first")
            return false
        }
        guard !isBusy, !vpn.isBusy, !pairing.isRunning, !console.isRunning else {
            errorMessage = localized("error.operation_busy")
            return false
        }
        do {
            try store.importRecord(from: url) { record in
                #if targetEnvironment(simulator)
                // A preview must not claim that a record was validated by the device-only FFI.
                throw LauncherOperationError.deviceRequired
                #else
                try StikJIT.validatePairingFile(at: record)
                #endif
            }
            pairingFileName = url.lastPathComponent
            defaults.set(url.lastPathComponent, forKey: "pairingFileName")
            invalidatePreparation()
            successMessage = localized("success.pairing_imported")
            return true
        } catch PairingRecordStore.StoreError.tooLarge {
            errorMessage = localized("error.pairing_too_large")
        } catch PairingRecordStore.StoreError.invalidPropertyList {
            errorMessage = localized("error.invalid_pairing")
        } catch PairingRecordStore.StoreError.invalidHostIdentity {
            errorMessage = localized("error.invalid_pairing")
        } catch PairingRecordStore.StoreError.readFailed(let error) {
            errorMessage = pairingImportFailure("error.pairing_read_failed", error)
        } catch PairingRecordStore.StoreError.validationFailed(let error) {
            if case LauncherOperationError.deviceRequired = error {
                errorMessage = localized("error.device_required")
            } else {
                errorMessage = pairingImportFailure("error.invalid_pairing", error)
            }
        } catch PairingRecordStore.StoreError.writeFailed(let error) {
            errorMessage = pairingImportFailure("error.storage", error)
        } catch {
            errorMessage = pairingImportFailure("pairing.import_failed", error)
        }
        return false
    }

    func reportPairingPickerFailure(_ error: Error) -> String {
        clearMessages()
        let message = pairingImportFailure("error.pairing_picker_failed", error)
        errorMessage = message
        return message
    }

    private func pairingImportFailure(_ key: String, _ error: Error) -> String {
        // Error descriptions/userInfo may contain a private URL or pairing data.
        // Only expose standard error domains and numeric codes for support.
        let allowedDomains = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSURLErrorDomain]
        var codes: [String] = []
        var current: NSError? = error as NSError
        for _ in 0..<3 {
            guard let failure = current else { break }
            let domain = allowedDomains.contains(failure.domain) ? failure.domain : "ImportError"
            codes.append("\(domain) \(failure.code)")
            current = failure.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return localized(key) + "\n" + String(format: localized("error.pairing_diagnostic %@"), codes.joined(separator: " → "))
    }

    func removePairingFile() {
        guard !locationIsSimulated else { errorMessage = localized("error.restore_location_first"); return }
        guard !isBusy, !pairing.isRunning, !console.isRunning else { return }
        clearMessages()
        do {
            try store.removeRecord()
            defaults.removeObject(forKey: "pairingFileName")
            pairingFileName = nil
            invalidatePreparation()
        } catch { errorMessage = message("error.storage", error) }
    }

    func prepareDevice() {
        guard preflight() else { return }
        isPrepared = false
        let record = store.fileURL
        let cache = cacheDirectory
        perform(progress: "progress.checking_device", failure: "error.preparation_failed") { report, checkCancelled in
            try LauncherEngine.prepare(record: record, cache: cache, report: report, cancellationCheck: checkCancelled)
            return .prepared
        }
    }

    func restoreBundledDDI() {
        guard preflight() else { return }
        isPrepared = false
        let record = store.fileURL
        let cache = cacheDirectory
        perform(progress: "progress.preparing_ddi", failure: "ddi.error.prepare_failed") { report, checkCancelled in
            try LauncherEngine.restoreBundledDDI(cache: cache, report: report, cancellationCheck: checkCancelled)
            try checkCancelled()
            try LauncherEngine.prepare(record: record, cache: cache, report: report, cancellationCheck: checkCancelled)
            return .prepared
        }
    }

    func refreshProcesses() {
        guard preflight(requirePreparation: true) else { return }
        let record = store.fileURL
        let ownPID = ProcessInfo.processInfo.processIdentifier
        perform(progress: "progress.loading_processes", failure: "error.processes_failed") { _, _ in
            .processes(try LauncherEngine.processes(record: record).filter { $0.id != ownPID })
        }
    }

    func enableJIT() {
        guard preflight(requirePreparation: true) else { return }
        let pid: Int32
        do {
            pid = try TargetPIDValidator.validate(targetPID, ownPID: ProcessInfo.processInfo.processIdentifier)
        } catch TargetPIDValidator.ValidationError.ownProcess {
            errorMessage = localized("error.self_pid")
            return
        } catch {
            errorMessage = localized("error.invalid_pid")
            return
        }
        let configuration: LauncherJITConfiguration
        do {
            let processName = processes.first(where: { $0.id == pid })?.name ?? ""
            let matchingApps = applications.filter { !processName.isEmpty && $0.name == processName }
            let app = matchingApps.count == 1 ? matchingApps[0] :
                LauncherApplication(bundleIdentifier: "manual.pid", name: processName, isDebuggable: true, iconPNG: nil)
            configuration = try scripts.scriptData(for: app)
        } catch { errorMessage = error.localizedDescription; return }
        let record = store.fileURL
        let cache = cacheDirectory
        perform(progress: "progress.checking_device", failure: "error.jit_failed") { report, checkCancelled in
            let ready = try LauncherApplicationLaunch.checkReadiness(checkCancelled: checkCancelled) { check in
                try LauncherEngine.prepare(record: record, cache: cache, report: report, cancellationCheck: check)
            }
            try LauncherEngine.enable(pid: pid, prepared: ready, script: configuration, report: report, cancellationCheck: checkCancelled)
            return .enabled
        }
    }

    func executeExternal(_ request: LauncherExternalRequest) {
        guard !isBusy, !pairing.isRunning else {
            errorMessage = localized("error.operation_busy")
            return
        }
        guard preflight(requirePreparation: true) else { return }
        switch request {
        case .enableJIT(let bundleID), .launch(let bundleID):
            let enable = { if case .enableJIT = request { return true }; return false }()
            requestedApplication = (bundleID, enable)
            refreshApplications()
        case .terminate(let pid):
            terminateProcess(LauncherProcess(id: pid, name: "PID \(pid)"))
        }
    }

    func refreshApplications() {
        guard preflight() else { return }
        iconAttempts.removeAll()
        let record = store.fileURL
        let ownBundle = Bundle.main.bundleIdentifier
        perform(progress: "progress.loading_apps", failure: "error.apps_failed") { _, _ in
            .applications(try LauncherEngine.applications(record: record).filter { $0.isDebuggable && $0.bundleIdentifier != ownBundle })
        }
    }

    func requestApplicationIcon(for app: LauncherApplication) {
        guard isForeground, isWiFiAvailable, app.isDebuggable, isPrepared, isDeviceConnectionReady, !isBusy,
              applicationIcons[app.id] == nil, iconRequests[app.id] == nil,
              !iconAttempts.contains(app.id), iconRequests.count < 64,
              applications.contains(where: { $0.id == app.id }) else { return }
        let request = UUID()
        iconRequests[app.id] = request
        let token = iconToken
        let record = store.fileURL
        iconWorker.async { [weak self] in
            let data: Data?
            do {
                try token.check()
                data = try LauncherEngine.withCancellation(token) {
                    ApplicationIconThumbnail.make(try LauncherEngine.applicationIcon(app.id, record: record))
                }
            } catch { data = nil }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.iconRequests[app.id] == request else { return }
                self.iconRequests.removeValue(forKey: app.id)
                self.iconAttempts.insert(app.id)
                self.iconLoadRevision &+= 1
                guard let data else { return }
                self.applicationIcons[app.id] = data
                self.iconCacheOrder.removeAll { $0 == app.id }
                self.iconCacheOrder.append(app.id)
                while self.applicationIcons.values.reduce(0, { $0 + $1.count }) > 8 * 1024 * 1024 || self.iconCacheOrder.count > 128 {
                    let evicted = self.iconCacheOrder.removeFirst()
                    self.applicationIcons.removeValue(forKey: evicted)
                    self.iconAttempts.remove(evicted)
                }
            }
        }
    }

    func checkDeviceConnection() {
        guard preflight() else { return }
        let record = store.fileURL
        let mode = connectionMode
        perform(progress: "progress.checking_connection", failure: "error.connection_failed") { report, checkCancelled in
            // External mode is probed before the work closure by perform().
            if mode == .builtIn {
                try LauncherEngine.checkDeviceConnection(record: record, report: { report("log:" + $0, nil) },
                                                         cancellationCheck: checkCancelled)
            }
            return .connectionChecked
        }
    }

    func enteredBackground() {
        guard isForeground else { return }
        let check = newConnectionCheck()
        isForeground = false
        requestedApplication = nil
        console.stop()
        if operationToken?.leaveForeground() == true { operationTask?.cancel() }
        if let check {
            scheduleConnectionCheck(check)
        } else if connectionMode == .external {
            invalidatePreparation(cancelOperation: false)
        } else {
            invalidateConnectionPath()
        }
        // Already-started brief device work retains its finite background task.
        // Pending connection checks and queued icon reads cannot start new work.
    }

    func launchApplication(_ app: LauncherApplication, enableJIT: Bool) {
        guard preflight(requirePreparation: true) else { return }
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            errorMessage = localized("error.self_pid"); return
        }
        if enableJIT && !app.isDebuggable {
            errorMessage = localized("error.app_not_debuggable"); return
        }
        let script: LauncherJITConfiguration?
        do { script = enableJIT ? try scripts.scriptData(for: app) : nil }
        catch { errorMessage = error.localizedDescription; return }
        let record = store.fileURL
        let cache = cacheDirectory
        perform(progress: enableJIT ? "progress.checking_device" : "progress.launching_app", failure: "error.launch_failed") { report, checkCancelled in
            let pid = try LauncherApplicationLaunch.run(
                script: script,
                prepare: { check in
                    try LauncherEngine.prepare(record: record, cache: cache, report: report, cancellationCheck: check)
                },
                launch: { suspended in
                    report("progress.launching_app", nil)
                    return try LauncherEngine.launch(app.bundleIdentifier, record: record, suspended: suspended, report: report)
                },
                checkCancelled: checkCancelled,
                enable: { pid, script, ready in
                    try LauncherEngine.enable(pid: pid, prepared: ready, script: script, report: report, cancellationCheck: checkCancelled)
                },
                resume: { try LauncherEngine.resume($0, record: record) }
            )
            return .launched(app.bundleIdentifier, pid, enableJIT)
        }
    }

    func refreshDeviceDetails() {
        guard preflight() else { return }
        let record = store.fileURL
        perform(progress: "progress.device_details", failure: "error.tool_failed") { _, _ in
            .details(try LauncherEngine.details(record: record))
        }
    }

    func refreshProfiles() {
        guard preflight() else { return }
        let record = store.fileURL
        perform(progress: "progress.profiles", failure: "error.tool_failed") { _, _ in
            .profiles(try LauncherEngine.profiles(record: record))
        }
    }

    func importProfile(from url: URL) {
        guard preflight() else { return }
        let data: Data
        do {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 8 * 1024 * 1024 else {
                throw CocoaError(.fileReadTooLarge)
            }
            data = try Data(contentsOf: url)
            guard data.count <= 8 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        } catch { errorMessage = error.localizedDescription; return }
        let record = store.fileURL
        perform(progress: "progress.profiles", failure: "error.tool_failed") { _, _ in
            try LauncherEngine.installProfile(data, record: record)
            return .profiles(try LauncherEngine.profiles(record: record))
        }
    }

    func removeProfile(_ profile: LauncherProfile) {
        guard preflight() else { return }
        let record = store.fileURL
        perform(progress: "progress.profiles", failure: "error.tool_failed") { _, _ in
            try LauncherEngine.removeProfile(profile.id, record: record)
            return .profiles(try LauncherEngine.profiles(record: record))
        }
    }

    func terminateProcess(_ process: LauncherProcess) {
        guard preflight(requirePreparation: true) else { return }
        guard process.id > 0, process.id != ProcessInfo.processInfo.processIdentifier else {
            errorMessage = localized("error.self_pid"); return
        }
        let record = store.fileURL
        let ownPID = ProcessInfo.processInfo.processIdentifier
        perform(progress: "progress.process_control", failure: "error.tool_failed") { _, _ in
            try LauncherEngine.terminate(process.id, record: record)
            return .processes(try LauncherEngine.processes(record: record).filter { $0.id != ownPID })
        }
    }

    func simulateLocation(latitude: String, longitude: String) {
        guard preflight() else { return }
        guard let point = LauncherInput.coordinate(latitude, longitude) else {
            errorMessage = localized("error.coordinates"); return
        }
        let record = store.fileURL
        // The service can apply location before a timeout is observed. Preserve
        // restoration credentials even when its acknowledgement is lost.
        perform(progress: "progress.location", failure: "error.tool_failed", willRun: { [weak self] in
            self?.locationIsSimulated = true
            self?.defaults.set(true, forKey: "locationIsSimulated")
        }) { _, _ in
            try LauncherEngine.setLocation(point.0, point.1, record: record)
            return .location(true)
        }
    }

    func restoreLocation() {
        guard preflight(requireWiFi: false) else { return }
        let record = store.fileURL
        // An existing local connection can restore real location even when
        // the Wi-Fi path is unavailable. It cannot start a new simulation.
        perform(progress: "progress.location", failure: "error.tool_failed", requireWiFi: false) { _, _ in
            try LauncherEngine.clearLocation(record: record)
            return .location(false)
        }
    }

    func startConsole() {
        guard preflight() else { return }
        perform(progress: "progress.checking_connection", failure: "error.connection_failed") { _, _ in .consoleReady }
    }

    func clearOperationLog() { operationLog.removeAll() }
    private func appendLog(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        operationLog.append("[\(time)] " + String(text.prefix(4096)))
        if operationLog.count > 500 { operationLog.removeFirst(operationLog.count - 500) }
    }

    // These checks run before normal work starts or outside a user operation.
    // Revalidate their ticket on delivery so a cancelled check cannot append
    // a late success message to the next connection's log.
    private func connectionReporter(_ token: LauncherOperationToken,
                                    isCurrent: @escaping @MainActor (LauncherModel) -> Bool) -> (String) -> Void {
        { [weak self] message in
            DispatchQueue.main.async { [weak self] in
                guard let self, token.allowsForegroundCompletion, isCurrent(self) else { return }
                self.appendLog(message)
            }
        }
    }

    private func preflight(requirePreparation: Bool = false, requireWiFi: Bool = true) -> Bool {
        guard isForeground, !isBusy, !pairing.isRunning else { return false }
        clearMessages()
        guard !requireWiFi || self.requireWiFi() else { return false }
        #if targetEnvironment(simulator)
        errorMessage = localized("error.device_required")
        return false
        #else
        guard developerModeConfirmed else {
            errorMessage = localized("error.developer_mode")
            return false
        }
        guard store.hasRecord else {
            errorMessage = localized("error.pairing_required")
            return false
        }
        guard canAttemptDeviceConnection else {
            errorMessage = localized("error.vpn_required")
            return false
        }
        guard !requirePreparation || isPrepared else {
            errorMessage = localized("error.prepare_required")
            return false
        }
        return true
        #endif
    }

    private func invalidatePreparation(cancelOperation: Bool = true) {
        invalidateConnectionPath()
        externalConnection.invalidate()
        if cancelOperation {
            preparationGeneration += 1
            operationToken?.cancel()
            operationTask?.cancel()
        }
        iconAttempts.removeAll()
        iconCacheOrder.removeAll()
        applicationIcons.removeAll()
        isPrepared = false
        applications = []
        applicationError = nil
        processes = []
        deviceDetails = [:]
        profiles = []
        console.stop()
        requestedApplication = nil
        targetPID = ""
        successMessage = nil
        if !isBusy { progressKey = "progress.idle" }
    }

    private func perform(progress: String, failure: String, requireWiFi: Bool = true,
                         willRun: (() -> Void)? = nil,
                         work: @escaping (@escaping LauncherEngine.Report, @escaping () throws -> Void) throws -> LauncherResult) {
        cancelForegroundCheck()
        isBusy = true
        operationWiFiInterrupted = false
        operationRequiresWiFi = requireWiFi
        progressKey = connectionMode == .external && requireWiFi ? "progress.checking_connection" : progress
        progressFraction = nil
        progressDetail = nil
        operationExpired = false
        appendLog(localized(progressKey))
        let generation = preparationGeneration
        let operation = UUID()
        let token = LauncherOperationToken()
        let record = store.fileURL
        let mode = connectionMode
        let externalCheck = mode == .external && requireWiFi ? externalConnection.beginChecking() : nil
        operationID = operation
        operationToken = token
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "JIT operation") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.operationID == operation else { return }
                self.operationExpired = true
                self.invalidatePreparation()
                self.errorMessage = self.localized("error.background_expired")
                self.endBackgroundTask()
            }
        }
        operationTask = Task { [weak self] in
            guard let self else { return }
            let result: Result<LauncherResult, Error>
            do {
                if let externalCheck {
                    // A TCP route alone is insufficient: establish the paired tunnel.
                    // Each actual device operation also validates its own signed binding
                    // and connected-device identifier; this status check grants no access.
                    let report = self.connectionReporter(token) { model in
                        model.operationID == operation && generation == model.preparationGeneration
                            && !model.operationExpired && model.externalConnection.isCurrent(externalCheck)
                    }
                    try await self.onDeviceWorker {
                        try LauncherEngine.checkDeviceConnection(record: record, report: report, cancellationCheck: token.check)
                    }
                    try token.check()
                    try Task.checkCancellation()
                    guard self.operationID == operation, generation == self.preparationGeneration,
                          self.connectionMode == mode, self.canAttemptDeviceConnection,
                          self.isWiFiAvailable,
                          self.externalConnection.recordPairedDeviceResponse(for: externalCheck) else {
                        throw CancellationError()
                    }
                }
                try token.check()
                try Task.checkCancellation()
                if self.progressKey != progress { self.appendLog(self.localized(progress)) }
                self.progressKey = progress
                willRun?()
                result = .success(try await self.onDeviceWorker(token: token) { [weak self] in
                    try token.beginWork()
                    return try work({ key, fraction in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.operationID == operation, !self.operationExpired,
                                  generation == self.preparationGeneration else { return }
                            if key.hasPrefix("log:") { self.appendLog(String(key.dropFirst(4))) }
                            else if key.hasPrefix("ddi:") {
                                self.progressKey = "progress.preparing_ddi"
                                self.progressFraction = fraction
                                self.progressDetail = DDIDownloadProgress(String(key.dropFirst(4)))?.displayText
                            } else {
                                if self.progressKey != key { self.appendLog(self.localized(key)) }
                                self.progressKey = key
                                self.progressFraction = fraction
                                self.progressDetail = nil
                            }
                        }
                    }, token.check)
                })
            } catch { result = .failure(error) }
            self.completeOperation(result, operation: operation, generation: generation, failure: failure,
                                   token: token, mode: mode, externalCheck: externalCheck)
        }
    }

    private func onDeviceWorker<T>(token: LauncherOperationToken? = nil, _ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            worker.async {
                continuation.resume(with: Result {
                    guard let token else { return try work() }
                    return try LauncherEngine.withCancellation(token, work)
                })
            }
        }
    }

    private func completeOperation(_ result: Result<LauncherResult, Error>, operation: UUID,
                                   generation: Int, failure: String, token: LauncherOperationToken,
                                   mode: DeviceConnectionMode, externalCheck: UUID?) {
        guard operationID == operation else { return }
        endBackgroundTask()
        operationID = nil
        operationToken = nil
        operationTask = nil
        isBusy = false
        progressFraction = nil
        progressDetail = nil
        // Recovery state must survive even if cancellation happened while a
        // blocking device operation was returning its actual side effect.
        if case .success(.location(let simulated)) = result {
            locationIsSimulated = simulated
            defaults.set(simulated, forKey: "locationIsSimulated")
        }
        guard !operationExpired else { progressKey = "progress.idle"; return }
        if operationWiFiInterrupted {
            errorMessage = localized("wifi.interrupted")
            progressKey = "progress.idle"
            return
        }
        guard generation == preparationGeneration, mode == connectionMode, canAttemptDeviceConnection else {
            errorMessage = localized(mode == .external ? "error.external_connection_failed" : "error.prepare_required")
            progressKey = "progress.idle"
            return
        }
        if case .failure(let error) = result,
           !token.allowsForegroundCompletion,
           error is CancellationError {
            progressKey = isPrepared ? "progress.ready" : "progress.idle"
            return
        }
        if case .success = result, let externalCheck,
           (!externalConnection.isCurrent(externalCheck) || externalConnection.phase != .verified) {
            // Work may have finished during a real background transition. Keep
            // its recovery side effects above, but do not republish old readiness.
            if isForeground { errorMessage = localized("error.external_connection_failed") }
            progressKey = "progress.idle"
            return
        }
        switch result {
        case .success(.connectionChecked):
            self.progressKey = self.isPrepared ? "progress.ready" : "progress.idle"
        case .success(.consoleReady):
            if isForeground && token.allowsForegroundCompletion {
                self.console.start(pairingFile: self.store.fileURL)
            }
            self.progressKey = self.isPrepared ? "progress.ready" : "progress.idle"
        case .success(.prepared):
            self.isPrepared = true
            self.progressKey = "progress.ready"
            self.refreshApplications()
        case .success(.applications(let applications)):
            self.applications = applications
            self.applicationError = nil
            self.progressKey = "progress.ready"
            if let request = self.requestedApplication {
                self.requestedApplication = nil
                if let app = applications.first(where: { $0.bundleIdentifier == request.0 }) {
                    self.launchApplication(app, enableJIT: request.1)
                } else { self.errorMessage = self.localized("error.app_not_found") }
            }
        case .success(.launched(let bundleID, let pid, let enabled)):
            self.scripts.recordLaunch(bundleID)
            self.targetPID = String(pid)
            self.successMessage = self.localized(enabled ? "success.jit_enabled" : "success.app_launched")
            self.appendLog(self.successMessage! + " " + bundleID)
            self.progressKey = "progress.ready"
        case .success(.details(let details)):
            self.deviceDetails = details
            self.progressKey = "progress.ready"
        case .success(.profiles(let profiles)):
            self.profiles = profiles
            self.progressKey = "progress.ready"
        case .success(.location(let simulated)):
            self.locationIsSimulated = simulated
            self.defaults.set(simulated, forKey: "locationIsSimulated")
            self.successMessage = self.localized(simulated ? "success.location_set" : "success.location_reset")
            self.progressKey = self.isPrepared ? "progress.ready" : "progress.idle"
        case .success(.processes(let processes)):
            self.processes = processes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self.progressKey = "progress.ready"
        case .success(.enabled):
            self.successMessage = self.localized("success.jit_enabled")
            self.progressKey = "progress.ready"
        case .failure(let error):
            // A failed native operation may mean the external route disappeared.
            let externalConnectionFailed = mode == .external && !(error is CancellationError)
            if externalConnectionFailed { invalidatePreparation(cancelOperation: false) }
            if failure == "error.preparation_failed" || error is LauncherApplicationLaunch.ReadinessError {
                self.isPrepared = false
            }
            self.progressKey = self.isPrepared ? "progress.ready" : "progress.idle"
            self.errorMessage = self.message(failure, error)
            if failure == "error.apps_failed" {
                self.applicationError = self.errorMessage
                self.requestedApplication = nil
            }
            self.appendLog(self.errorMessage!)
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func localized(_ key: String) -> String {
        NSLocalizedString(key, tableName: key.hasPrefix("ddi.") ? "DDI" : nil, comment: "")
    }
    private func message(_ key: String, _ error: Error) -> String {
        localized(key) + "\n" + error.localizedDescription
    }
}

private enum LauncherResult {
    case prepared, processes([LauncherProcess]), enabled, connectionChecked, consoleReady
    case applications([LauncherApplication]), launched(String, Int32, Bool)
    case details([String: String]), profiles([LauncherProfile]), location(Bool)
}
private enum LauncherOperationError: Error { case deviceRequired }

/// All synchronous framework calls are executed by the model's single serial queue.
private enum LauncherEngine {
    typealias Report = (String, Double?) -> Void

    static func withCancellation<T>(_ token: LauncherOperationToken, _ work: () throws -> T) rethrows -> T {
        #if targetEnvironment(simulator)
        return try work()
        #else
        return try StikJIT.withConnectionCancellation({ try token.check() }, operation: work)
        #endif
    }

    static func checkDeviceConnection(record: URL, report: @escaping (String) -> Void,
                                      cancellationCheck: () throws -> Void) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.checkDeviceConnection(pairingFile: record, report: report, cancellationCheck: cancellationCheck)
        #endif
    }

    static func applicationIcon(_ bundleID: String, record: URL) throws -> Data {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        return try StikJIT.applicationIcon(bundleIdentifier: bundleID, pairingFile: record)
        #endif
    }

    static func restoreBundledDDI(cache: URL, report: @escaping Report, cancellationCheck: @escaping () throws -> Void) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.restoreBundledDDI(to: .default(in: cache), progress: {
            reportStage($0, report: report)
        }, cancellationCheck: cancellationCheck)
        #endif
    }

    #if targetEnvironment(simulator)
    struct PreparedDevice {}
    #else
    typealias PreparedDevice = StikJIT.PreparedJIT
    #endif

    @discardableResult
    static func prepare(record: URL, cache: URL, report: @escaping Report,
                        cancellationCheck: @escaping () throws -> Void) throws -> PreparedDevice {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        do {
            return try StikJIT.prepareJIT(pairingFile: record, ddiPaths: .default(in: cache), progress: {
                reportStage($0, report: report)
            }, cancellationCheck: cancellationCheck)
        } catch StikJITError.deviceNotReady(let reason) {
            throw NSError(domain: "JITLauncher", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        #endif
    }

    static func processes(record: URL) throws -> [LauncherProcess] {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        return try StikJIT.runningProcesses(pairingFile: record).map { LauncherProcess(id: $0.pid, name: $0.name) }
        #endif
    }

    static func enable(pid: Int32, prepared: PreparedDevice, script: LauncherJITConfiguration, report: @escaping Report,
                       cancellationCheck: @escaping () throws -> Void) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        report("progress.enabling_jit", nil)
        report("log:Selected JIT script: \(script.name); application requires script: \(script.requiresScript).", nil)
        try prepared.enable(targetPID: pid, script: .customBase64(script.data.base64EncodedString()),
                            forceScript: script.requiresScript,
                            progress: { report("log:" + $0, nil) }, cancellationCheck: cancellationCheck)
        #endif
    }

    static func applications(record: URL) throws -> [LauncherApplication] {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        return try StikJIT.installedApplications(pairingFile: record).map {
            LauncherApplication(bundleIdentifier: $0.bundleIdentifier, name: $0.name,
                                isDebuggable: $0.isDebuggable, iconPNG: $0.iconPNG)
        }
        #endif
    }

    static func launch(_ bundleID: String, record: URL, suspended: Bool, report: @escaping Report) throws -> Int32 {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        return try StikJIT.launchApplication(bundleIdentifier: bundleID, pairingFile: record, startSuspended: suspended,
                                             report: { report("log:[Launch] " + $0, nil) })
        #endif
    }

    static func resume(_ pid: Int32, record: URL) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.resumeProcess(pid: pid, pairingFile: record)
        #endif
    }

    static func terminate(_ pid: Int32, record: URL) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.terminateProcess(pid: pid, pairingFile: record)
        #endif
    }

    static func details(record: URL) throws -> [String: String] {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        return try StikJIT.deviceDetails(pairingFile: record)
        #endif
    }

    static func profiles(record: URL) throws -> [LauncherProfile] {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        return try StikJIT.provisioningProfiles(pairingFile: record).map {
            LauncherProfile(id: $0.id, name: $0.name, appIdentifier: $0.appIdentifier,
                            expirationDate: $0.expirationDate, data: $0.data)
        }
        #endif
    }

    static func installProfile(_ data: Data, record: URL) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.installProfile(data: data, pairingFile: record)
        #endif
    }

    static func removeProfile(_ identifier: String, record: URL) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.removeProfile(identifier: identifier, pairingFile: record)
        #endif
    }

    static func setLocation(_ latitude: Double, _ longitude: Double, record: URL) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.setSimulatedLocation(latitude: latitude, longitude: longitude, pairingFile: record)
        #endif
    }

    static func clearLocation(record: URL) throws {
        #if targetEnvironment(simulator)
        throw LauncherOperationError.deviceRequired
        #else
        try StikJIT.clearSimulatedLocation(pairingFile: record)
        #endif
    }

    #if !targetEnvironment(simulator)
    private static func reportStage(_ stage: StikJIT.PreparationStage, report: Report) {
        switch stage {
        case .checkingReachability: report("progress.checking_device", nil)
        case .connectionDiagnostic(let detail): report("log:" + detail, nil)
        case .checkingDDI: report("progress.checking_ddi", nil)
        case .installingDDI(let fraction, let status): report("ddi:" + status, fraction)
        case .mountingDDI(let fraction): report("progress.mounting_ddi", fraction)
        case .verifyingDDI: report("progress.verifying_ddi", nil)
        case .ready: report("progress.ready", nil)
        @unknown default: report("progress.checking_device", nil)
        }
    }
    #endif
}
