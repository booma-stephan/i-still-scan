import Foundation
import ImageCaptureCore
import ImageIO
import OSLog
import ScanDeskBridge
import SwiftUI
import UniformTypeIdentifiers

enum ScanSource: String, CaseIterable, Identifiable {
    case automatic = "Scanner default"
    case flatbed = "Flatbed"
    case feeder = "Document feeder"

    var id: Self { self }

    init(_ source: PaperSource) {
        switch source {
        case .automatic: self = .automatic
        case .flatbed: self = .flatbed
        case .feeder: self = .feeder
        }
    }

    var unit: ICScannerFunctionalUnitType? {
        switch self {
        case .automatic: nil
        case .flatbed: .flatbed
        case .feeder: .documentFeeder
        }
    }
}

enum ScanColorMode: String, CaseIterable {
    case automatic = "Driver default"
    case color = "Color"
    case grayscale = "Grayscale"
    case blackAndWhite = "Black & White"

    var pixelDataType: ICScannerPixelDataType? {
        switch self {
        case .automatic: nil
        case .color: .RGB
        case .grayscale: .gray
        case .blackAndWhite: .BW
        }
    }

    var preferredBitDepth: UInt { self == .blackAndWhite ? 1 : 8 }
}

@MainActor
final class ScannerController: NSObject, ObservableObject {
    enum ScanOutcome: Equatable {
        case completed, cancelled, failed
    }

    struct Device: Identifiable {
        let scanner: ICScannerDevice

        var id: String { scanner.uuidString ?? String(describing: ObjectIdentifier(scanner)) }
        var name: String { scanner.name ?? "Scanner" }
    }

    private enum Operation {
        case scan(directory: URL, dpi: Int, duplex: Bool)
        case checkDuplex
    }

    private enum Phase {
        case opening, choosingSource, scanning, cancelling, closing
    }

    private struct Job {
        let id = UUID()
        let scanner: ICScannerDevice
        let source: ScanSource
        let operation: Operation
        var phase = Phase.opening
        var scannerReady = false
        var ledger = ScanDelivery()
        var callbackURLs: Set<URL> = []
        var incomplete = false
        var snapshotBudget: Int64 = DocumentImport.maxWorkspaceBytes
        var pageBudget: Int = DocumentImport.maxPages
        var resolution = 0
        var lastDelivery = ContinuousClock.now
        var lastSweep = ContinuousClock.now
        var summary = ""
        var completed = false
    }

    @Published private(set) var devices: [Device] = []
    @Published var selectedID: String? {
        didSet {
            if selectedID != oldValue {
                source = .automatic
                resetSourceOptions()
            }
        }
    }
    @Published var source: ScanSource = .automatic {
        didSet { if source != oldValue { resetSourceOptions() } }
    }
    @Published var dpi = 300
    @Published private(set) var automaticDuplex = false
    @Published private var duplexCapabilities: [String: [ScanSource: Bool]] = [:]
    @Published private(set) var status = "Looking for scanners…"
    @Published private(set) var isBusy = false
    @Published private(set) var canCancel = false
    @Published private var sourcesByDevice: [String: [ScanSource]] = [:]
    struct UnitOptions {
        let resolutions: [Int]
        let paper: IndexSet
    }
    @Published private var options: [String: [ScanSource: UnitOptions]] = [:]
    @Published var paperType: Int?
    @Published var colorMode: ScanColorMode = .automatic
    private var disconnectedID: String?
    var availableSources: [ScanSource] { selectedID.flatMap { sourcesByDevice[$0] } ?? [.automatic] }
    private var unitOptions: UnitOptions? { selectedID.flatMap { options[$0]?[source] } }
    var needsCapabilityCheck: Bool { unitOptions == nil }
    var resolutions: [Int] { unitOptions?.resolutions ?? [dpi] }
    var paperSizes: [(Int, String)] {
        [(1, "A4"), (3, "US Letter"), (4, "US Legal")].filter { unitOptions?.paper.contains($0.0) == true }
    }
    var onFile: ((URL, URL?, Int) -> Void)?
    var onOrder: (([URL]) -> Void)?
    var onFinish: ((ScanOutcome) -> Void)?

    private let browser = ICDeviceBrowser()
    private let logger = Logger(subsystem: "local.scandesk.app", category: "Scanner")
    private var job: Job?
    private var timeout: Task<Void, Never>?
    private var deliveryWatch: Task<Void, Never>?
    private var started = false
    private var cancelRequested = false

    /// Nil until the scanner has reported what it offers.
    func offers(_ source: ScanSource) -> Bool? {
        selectedID.flatMap { sourcesByDevice[$0] }?.contains(source)
    }

    func startBrowsing() {
        guard !started else { return }
        started = true
        browser.delegate = self
        let locations = ICDeviceLocationTypeMask.local.rawValue | ICDeviceLocationTypeMask.remote.rawValue
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.scanner.rawValue | locations) ?? .scanner
        browser.start()
    }

    var duplexSupport: Bool? {
        guard let selectedID else { return nil }
        return source == .flatbed ? false : duplexCapabilities[selectedID]?[source]
    }

    var isCheckingDuplex: Bool {
        if case .checkDuplex? = job?.operation { return true }
        return false
    }

    private func resetSourceOptions() {
        automaticDuplex = false
        colorMode = .automatic
        paperType = nil
        if let nearest = unitOptions?.resolutions.min(by: { abs($0 - dpi) < abs($1 - dpi) }) { dpi = nearest }
    }

    func setAutomaticDuplex(_ enabled: Bool) {
        automaticDuplex = enabled && duplexSupport == true
    }

    func checkDuplexSupport() {
        guard job == nil, unitOptions == nil,
              let scanner = devices.first(where: { $0.id == selectedID })?.scanner,
              sessionAvailable(on: scanner) else { return }
        start(Job(scanner: scanner, source: source, operation: .checkDuplex))
    }

    private func sessionAvailable(on scanner: ICScannerDevice) -> Bool {
        if scanner.hasOpenSession {
            status = "The previous scanner session is still open. Reconnect the scanner and try again."
            return false
        }
        return true
    }

    @discardableResult
    func scan(into workspace: URL, remainingPages: Int = DocumentImport.maxPages) -> Bool {
        guard job == nil, let scanner = devices.first(where: { $0.id == selectedID })?.scanner,
              sessionAvailable(on: scanner) else { return false }
        let directory = workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let remainingBytes: Int64
        do {
            remainingBytes = DocumentImport.maxWorkspaceBytes - (try DocumentImport.storageUsed(in: workspace))
            guard remainingPages > 0, remainingBytes > 0 else { throw DocumentImport.Limit("This document is full. Start a new document to continue scanning.") }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            status = "Could not create a temporary folder. \(error.localizedDescription)"
            return false
        }
        start(Job(
            scanner: scanner,
            source: source,
            operation: .scan(directory: directory, dpi: dpi, duplex: automaticDuplex),
            snapshotBudget: remainingBytes, pageBudget: remainingPages
        ))
        return true
    }

    private func start(_ next: Job) {
        cancelRequested = false
        job = next
        isBusy = true
        canCancel = true
        status = isCheckingDuplex ? "Checking automatic duplex support…" : "Connecting to \(next.scanner.name ?? "scanner")…"
        next.scanner.delegate = self
        watch(.opening, seconds: 45, message: "The scanner did not respond. Check its connection and try again.")
        next.scanner.requestOpenSession()
    }

    func cancel() {
        guard let job, canCancel else { return }
        if job.phase == .scanning { collectScanFiles() }
        cancelRequested = true
        canCancel = false
        status = isCheckingDuplex ? "Cancelling duplex check…" : "Cancelling scan…"
        logger.notice("Scanner cancellation requested")
        if job.phase == .scanning {
            self.job?.phase = .cancelling
            watch(.cancelling, seconds: 3, message: "Scan cancellation timed out.")
            job.scanner.cancelScan()
        } else {
            watch(job.phase, seconds: 3, message: "Scan cancellation timed out.")
        }
    }

    private func watch(_ phase: Phase, seconds: UInt64, message: String) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            guard let self, self.job?.phase == phase else { return }
            if phase == .closing {
                self.status = self.cancelRequested
                    ? "The app stopped waiting. If the scanner is still feeding, press Stop on the device."
                    : "\(message) The scanner did not confirm that its session closed."
                self.logger.warning("Timed out waiting for scanner to close; controls released")
                self.resetJob()
            } else {
                self.finish(self.cancelRequested ? self.cancelSummary : message)
            }
        }
    }

    private func prepare(_ scanner: ICScannerDevice) {
        guard let job, job.scanner === scanner, job.phase == .opening, job.scannerReady, scanner.hasOpenSession,
              !scanner.availableFunctionalUnitTypes.isEmpty else { return }
        sourcesByDevice[Device(scanner: scanner).id] = ScanSource.allCases.filter { source in
            source.unit.map { scanner.availableFunctionalUnitTypes.contains(NSNumber(value: $0.rawValue)) } ?? true
        }
        if cancelRequested {
            finish(cancelSummary)
        } else if let type = job.source.unit, type != scanner.selectedFunctionalUnit.type {
            guard scanner.availableFunctionalUnitTypes.contains(NSNumber(value: type.rawValue)) else {
                recordDuplexSupport(false, for: job)
                finish("This scanner does not offer the selected paper source.")
                return
            }
            self.job?.phase = .choosingSource
            status = "Selecting paper source…"
            watch(.choosingSource, seconds: 30, message: "The scanner did not select the paper source.")
            scanner.requestSelect(type)
        } else {
            useUnit(scanner, unit: scanner.selectedFunctionalUnit)
        }
    }

    private func afterDriverCallback(_ phase: Phase, action: @escaping (ScannerController) -> Void) {
        guard let id = job?.id else { return }
        Task { [weak self] in
            // Apple’s scanner service can report readiness before returning from its delegate callback.
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, self.job?.id == id, self.job?.phase == phase else { return }
            action(self)
        }
    }

    private func recordDuplexSupport(_ supported: Bool, for job: Job) {
        let id = Device(scanner: job.scanner).id
        if job.source != .automatic {
            // Some drivers treat the last selected unit as their next default.
            duplexCapabilities[id]?.removeValue(forKey: .automatic)
            options[id]?.removeValue(forKey: .automatic)
        }
        duplexCapabilities[id, default: [:]][job.source] = supported
        if selectedID == id, source == job.source, !supported { automaticDuplex = false }
    }

    private func useUnit(_ scanner: ICScannerDevice, unit: ICScannerFunctionalUnit) {
        guard let job else { return }
        timeout?.cancel()
        let feeder = unit as? ICScannerFunctionalUnitDocumentFeeder
        let supported = feeder?.supportsDuplexScanning == true
        recordDuplexSupport(supported, for: job)
        let sizes = feeder?.supportedDocumentTypes ?? (unit as? ICScannerFunctionalUnitFlatbed)?.supportedDocumentTypes ?? []
        let available = unit.supportedResolutions.filter { (1...9600).contains($0) }
        let preferred = available.filter { [75, 100, 150, 200, 300, 400, 600, 1200].contains($0) }
        var shown = Set(preferred)
        if let nearest = available.min(by: { abs($0 - self.dpi) < abs($1 - self.dpi) }) {
            shown.insert(nearest)
            self.dpi = nearest
        }
        if shown.isEmpty { shown.insert(max(1, unit.resolution)) }
        options[Device(scanner: scanner).id, default: [:]][job.source] = UnitOptions(resolutions: shown.sorted(), paper: sizes)
        guard case let .scan(directory, dpi, duplex) = job.operation else {
            finish("Ready to scan.")
            return
        }
        guard !duplex || supported else {
            finish("Automatic duplex is unavailable for this source. Scan each side and click Duplex.")
            return
        }
        let resolution = unit.supportedResolutions.min { abs($0 - dpi) < abs($1 - dpi) }
        if let resolution { unit.resolution = resolution }
        if let mode = colorMode.pixelDataType {
            unit.pixelDataType = mode
            if let depth = ICScannerBitDepth(rawValue: colorMode.preferredBitDepth),
               unit.supportedBitDepths.contains(Int(depth.rawValue)) {
                unit.bitDepth = depth
            }
            guard unit.pixelDataType == mode else {
                finish("The scanner declined \(colorMode.rawValue) for this paper source. Choose a different Scan Mode.")
                return
            }
        }
        if let paperType, sizes.contains(paperType), let size = ICScannerDocumentType(rawValue: UInt(paperType)) {
            feeder?.documentType = size
            (unit as? ICScannerFunctionalUnitFlatbed)?.documentType = size
        }
        if supported { feeder?.duplexScanningEnabled = duplex }
        if unit.scanArea.isEmpty, !unit.physicalSize.equalTo(.zero) {
            unit.scanArea = CGRect(origin: .zero, size: unit.physicalSize)
        }
        scanner.transferMode = .fileBased
        scanner.downloadsDirectory = directory
        scanner.documentName = "Scan"
        scanner.documentUTI = UTType.tiff.identifier
        self.job?.phase = .scanning
        self.job?.resolution = unit.resolution
        self.job?.lastDelivery = .now
        status = "Scanning at \(unit.resolution) dpi…"
        logger.notice("Requesting feeder or flatbed scan at \(unit.resolution, privacy: .public) dpi")
        watchDeliveries()
        scanner.requestScan()
    }

    private var cancelSummary: String {
        if isCheckingDuplex { return "Duplex check cancelled." }
        return job?.ledger.deliveries.isEmpty == false
            ? "Scan cancelled. Pages received before cancellation are in the queue."
            : "Scan cancelled."
    }

    private func watchDeliveries() {
        deliveryWatch?.cancel()
        deliveryWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard let self, self.job?.phase == .scanning else { return }
                guard let active = self.job, case let .scan(directory, _, _) = active.operation else { return }
                let interval: Duration = active.callbackURLs.isEmpty ? .seconds(1) : .seconds(5)
                if active.lastSweep.duration(to: .now) >= interval {
                    self.job?.lastSweep = .now
                    let entries = await Task.detached(priority: .utility) { ScanDelivery.candidates(in: directory) }.value
                    guard self.job?.id == active.id, self.job?.phase == .scanning else { return }
                    for entry in entries where entry.stamp.modified.timeIntervalSinceNow <= -1 { self.accept(entry) }
                }
                guard let job = self.job else { return }
                let quiet = job.lastDelivery.duration(to: .now)
                if !job.ledger.deliveries.isEmpty, quiet >= .seconds(20),
                   job.scanner.selectedFunctionalUnit.scanInProgress == false {
                    self.finish("Received \(job.ledger.deliveries.count) scan files. The scanner did not confirm completion. Check the pages before pairing.")
                    return
                }
                if quiet >= .seconds(120) {
                    job.scanner.cancelScan()
                    self.finish("The scanner stopped sending pages.")
                    return
                }
            }
        }
    }

    private func collectScanFiles(transferFinished: Bool = false) {
        guard let job, case let .scan(directory, _, _) = job.operation else { return }
        let entries = ScanDelivery.candidates(in: directory)
        for entry in entries { accept(entry, final: transferFinished) }
        let external = job.callbackURLs.subtracting(entries.map(\.url))
        for url in external {
            if let entry = ScanDelivery.entry(url) { accept(entry, final: transferFinished) }
            else if transferFinished && !job.ledger.deliveries.contains(where: { $0.entry.url == url }) { self.job?.incomplete = true }
        }
    }

    private func accept(_ entry: ScanDelivery.Entry, final: Bool = false) {
        guard let active = job, active.phase == .scanning || active.phase == .cancelling,
              case let .scan(directory, _, _) = active.operation else { return }
        do {
            if let (snapshot, replaced) = try job?.ledger.receive(entry, into: directory.deletingLastPathComponent(), final: final, byteLimit: active.snapshotBudget, pageLimit: active.pageBudget) {
                job?.lastDelivery = .now
                onFile?(snapshot, replaced, active.resolution)
                status = "\(job?.ledger.deliveries.count ?? 0) scan files received…"
            }
        } catch {
            job?.incomplete = true
            status = error.localizedDescription
            if error is DocumentImport.Limit, active.phase == .scanning {
                active.scanner.cancelScan()
                finish(error.localizedDescription)
            }
        }
    }

    private func finish(_ summary: String, completed: Bool = false) {
        guard let job, job.phase != .closing else { return }
        deliveryWatch?.cancel()
        status = cancelRequested ? "Finishing cancellation…" : "Closing scanner session…"
        canCancel = false
        self.job?.summary = summary
        self.job?.completed = completed
        self.job?.phase = .closing
        watch(.closing, seconds: cancelRequested ? 7 : 10, message: summary)
        job.scanner.requestCloseSession()
    }

    private func resetJob(outcome: ScanOutcome = .failed, sessionEnded: Bool = false) {
        guard let job else { return }
        timeout?.cancel()
        deliveryWatch?.cancel()
        job.scanner.delegate = nil
        if case let .scan(directory, _, _) = job.operation {
            onOrder?(job.ledger.orderedSnapshots)
            // After a timeout or lost connection the driver may still be writing, so the next launch clears that folder.
            if job.completed || (sessionEnded && (outcome == .cancelled || !job.ledger.hasUnreceivedScans(in: directory))) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        self.job = nil
        isBusy = false
        canCancel = false
        if case .scan = job.operation { onFinish?(outcome) }
    }

    private func forget(_ device: ICDevice) {
        guard let scanner = device as? ICScannerDevice else { return }
        let id = Device(scanner: scanner).id
        options[id] = nil
        sourcesByDevice[id] = nil
        duplexCapabilities.removeValue(forKey: id)
        devices.removeAll { $0.id == id }
        if selectedID == id { disconnectedID = id; selectedID = nil }
        if job?.scanner === device {
            status = "Scanner disconnected."
            resetJob()
        } else if devices.isEmpty, job == nil {
            status = "No scanner found. Connect a scanner or import files."
        }
    }
}

extension ScannerController: @preconcurrency ICDeviceBrowserDelegate, @preconcurrency ICScannerDeviceDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let scanner = device as? ICScannerDevice,
              !devices.contains(where: { $0.scanner === scanner }) else { return }
        devices.append(Device(scanner: scanner))
        devices.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if selectedID == nil && (disconnectedID == nil || disconnectedID == Device(scanner: scanner).id) {
            selectedID = Device(scanner: scanner).id
            disconnectedID = nil
        }
        if job == nil { status = "Choose settings and scan when ready." }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        forget(device)
    }

    func deviceBrowserDidEnumerateLocalDevices(_ browser: ICDeviceBrowser) {
        if devices.isEmpty { status = "No scanner found. Connect a scanner or import files." }
    }

    func didRemove(_ device: ICDevice) { forget(device) }

    func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        guard let scanner = device as? ICScannerDevice, job?.scanner === scanner else { return }
        if job?.phase == .closing, error == nil {
            scanner.requestCloseSession()
            return
        }
        guard job?.phase == .opening else { return }
        if let error {
            status = cancelRequested ? cancelSummary : "Could not open scanner. \(error.localizedDescription)"
            resetJob(outcome: cancelRequested ? .cancelled : .failed, sessionEnded: true)
        } else if cancelRequested {
            finish(cancelSummary)
        } else {
            status = "Waiting for the scanner to become ready…"
            if job?.scannerReady == true {
                afterDriverCallback(.opening) { $0.prepare(scanner) }
            }
        }
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        guard let scanner = device as? ICScannerDevice, job?.scanner === scanner,
              job?.phase == .opening else { return }
        logger.notice("Scanner reported it is ready")
        job?.scannerReady = true
        afterDriverCallback(.opening) { $0.prepare(scanner) }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        guard let job, job.scanner === device else { return }
        logger.notice("Scanner close callback received")
        if let error {
            status = "Scanner session ended with an error. \(error.localizedDescription)"
        } else if job.phase == .closing {
            status = job.summary
        } else {
            status = "The scanner closed its session."
        }
        guard error == nil, job.phase == .closing else {
            resetJob()
            return
        }
        let outcome: ScanOutcome = job.completed ? .completed : .failed
        resetJob(outcome: cancelRequested ? .cancelled : outcome, sessionEnded: true)
    }

    func scannerDevice(_ scanner: ICScannerDevice, didSelect functionalUnit: ICScannerFunctionalUnit, error: (any Error)?) {
        guard job?.scanner === scanner, job?.phase == .choosingSource else { return }
        if cancelRequested {
            finish(cancelSummary)
        } else if let error {
            finish("Could not select the paper source. \(error.localizedDescription)")
        } else {
            afterDriverCallback(.choosingSource) {
                if $0.cancelRequested {
                    $0.finish($0.cancelSummary)
                } else {
                    $0.useUnit(scanner, unit: functionalUnit)
                }
            }
        }
    }

    func scannerDevice(_ scanner: ICScannerDevice, didScanTo url: URL) {
        guard job?.scanner === scanner else { return }
        job?.callbackURLs.insert(url.standardizedFileURL)
        if let entry = ScanDelivery.entry(url) { accept(entry) }
    }

    @objc(scannerDevice:didScanToURL:data:)
    func scannerDevice(_ scanner: ICScannerDevice, legacyScanTo url: URL?, data: Data?) {
        guard job?.scanner === scanner, let url else { return }
        job?.callbackURLs.insert(url.standardizedFileURL)
        if let entry = ScanDelivery.entry(url) { accept(entry) }
    }

    func scannerDevice(_ scanner: ICScannerDevice, didCompleteScanWithError error: (any Error)?) {
        guard let job, job.scanner === scanner, job.phase == .scanning || job.phase == .cancelling else { return }
        logger.notice("Scanner completion callback received")
        if cancelRequested {
            finish(cancelSummary)
        } else if let error {
            collectScanFiles()
            finish("Scan stopped. \(error.localizedDescription)")
        } else {
            collectScanFiles(transferFinished: true)
            let delivered = self.job?.ledger.deliveries.isEmpty == false
            let uncertain = self.job?.incomplete == true || self.job?.ledger.ambiguous == true
            let count = self.job?.ledger.deliveries.count ?? 0
            finish(uncertain ? "Received \(count) scan files. Check the pages before continuing. This pass cannot be paired."
                   : (delivered ? "Scan complete." : "The scan completed without receiving a page."), completed: delivered && !uncertain)
        }
    }
}
