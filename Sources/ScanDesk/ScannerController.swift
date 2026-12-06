import Foundation
import ImageCaptureCore
import ImageIO
import OSLog
import SwiftUI
import UniformTypeIdentifiers

enum ScanSource: String, CaseIterable, Identifiable {
    case automatic = "Scanner default"
    case flatbed = "Flatbed"
    case feeder = "Document feeder"

    var id: Self { self }

    var unit: ICScannerFunctionalUnitType? {
        switch self {
        case .automatic: nil
        case .flatbed: .flatbed
        case .feeder: .documentFeeder
        }
    }
}

@MainActor
final class ScannerController: NSObject, ObservableObject {
    enum ScanOutcome: Equatable {
        case completed, cancelled, failed
    }

    struct Device: Identifiable {
        let scanner: ICScannerDevice

        var id: ObjectIdentifier { ObjectIdentifier(scanner) }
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
        var delivered: Set<URL> = []
        var resolution = 0
        var lastDelivery = ContinuousClock.now
        var summary = ""
        var completed = false
    }

    @Published private(set) var devices: [Device] = []
    @Published var selectedID: ObjectIdentifier? {
        didSet { if selectedID != oldValue { automaticDuplex = false } }
    }
    @Published var source: ScanSource = .automatic {
        didSet { if source != oldValue { automaticDuplex = false } }
    }
    @Published var dpi = 300
    @Published private(set) var automaticDuplex = false
    @Published private var duplexCapabilities: [ObjectIdentifier: [ScanSource: Bool]] = [:]
    @Published private(set) var status = "Looking for scanners…"
    @Published private(set) var isBusy = false
    @Published private(set) var canCancel = false
    var onFile: ((URL, Int) -> Void)?
    var onFinish: ((ScanOutcome) -> Void)?

    private let browser = ICDeviceBrowser()
    private let logger = Logger(subsystem: "local.scandesk.app", category: "Scanner")
    private var job: Job?
    private var timeout: Task<Void, Never>?
    private var deliveryWatch: Task<Void, Never>?
    private var started = false
    private var cancelRequested = false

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

    func setAutomaticDuplex(_ enabled: Bool) {
        automaticDuplex = enabled && duplexSupport == true
    }

    func checkDuplexSupport() {
        guard job == nil, duplexSupport == nil,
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
    func scan(into workspace: URL) -> Bool {
        guard job == nil, let scanner = devices.first(where: { $0.id == selectedID })?.scanner,
              sessionAvailable(on: scanner) else { return false }
        let directory = workspace.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            status = "Could not create a temporary folder. \(error.localizedDescription)"
            return false
        }
        start(Job(
            scanner: scanner,
            source: source,
            operation: .scan(directory: directory, dpi: dpi, duplex: automaticDuplex)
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
        let id = ObjectIdentifier(job.scanner)
        if job.source != .automatic {
            // Some drivers treat the last selected unit as their next default.
            duplexCapabilities[id]?.removeValue(forKey: .automatic)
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
        return job?.delivered.isEmpty == false
            ? "Scan cancelled. Pages received before cancellation are in the queue."
            : "Scan cancelled."
    }

    private func watchDeliveries() {
        deliveryWatch?.cancel()
        deliveryWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard let self, self.job?.phase == .scanning else { return }
                self.collectScanFiles()
                guard let job = self.job else { return }
                let quiet = job.lastDelivery.duration(to: .now)
                if !job.delivered.isEmpty, quiet >= .seconds(20),
                   job.scanner.selectedFunctionalUnit.scanInProgress == false {
                    self.finish("Pages received. The scanner did not send a completion callback.")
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
        guard let job, job.phase == .scanning, case let .scan(directory, _, _) = job.operation else { return }
        let keys: [URLResourceKey] = [.isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: .skipsHiddenFiles
        ) else { return }
        let candidates = files.compactMap { file -> (url: URL, created: Date)? in
            guard ["tif", "tiff"].contains(file.pathExtension.lowercased()),
                  let properties = try? file.resourceValues(forKeys: Set(keys)),
                  properties.isRegularFile == true, let modified = properties.contentModificationDate,
                  transferFinished || modified.timeIntervalSinceNow <= -1 else { return nil }
            return (file, properties.creationDate ?? modified)
        }.sorted {
            if $0.created != $1.created { return $0.created < $1.created }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
        for candidate in candidates {
            acceptFile(candidate.url, via: "scan folder")
        }
    }

    private func acceptFile(_ url: URL, via route: String) {
        guard let job, job.phase == .scanning, url.isFileURL else { return }
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        guard !job.delivered.contains(file),
              let image = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetCount(image) > 0,
              CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete else { return }
        self.job?.delivered.insert(file)
        self.job?.lastDelivery = .now
        logger.notice("Accepted a scan via \(route, privacy: .public); file count \(job.delivered.count + 1, privacy: .public)")
        onFile?(file, job.resolution)
        status = "\(job.delivered.count + 1) scan files received…"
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

    private func resetJob(outcome: ScanOutcome = .failed) {
        guard let job else { return }
        timeout?.cancel()
        deliveryWatch?.cancel()
        job.scanner.delegate = nil
        self.job = nil
        isBusy = false
        canCancel = false
        if case .scan = job.operation { onFinish?(outcome) }
    }

    private func forget(_ device: ICDevice) {
        let id = ObjectIdentifier(device)
        duplexCapabilities.removeValue(forKey: id)
        devices.removeAll { $0.id == id }
        if selectedID == id { selectedID = devices.first?.id }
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
        if selectedID == nil { selectedID = devices.first?.id }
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
            resetJob(outcome: cancelRequested ? .cancelled : .failed)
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
        resetJob(outcome: cancelRequested ? .cancelled : outcome)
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
        acceptFile(url, via: "file callback")
    }

    @objc(scannerDevice:didScanToURL:data:)
    func scannerDevice(_ scanner: ICScannerDevice, legacyScanTo url: URL?, data: Data?) {
        guard job?.scanner === scanner, let url else { return }
        acceptFile(url, via: "legacy file callback")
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
            let delivered = self.job?.delivered.isEmpty == false
            finish(delivered ? "Scan complete." : "The scan completed without receiving a page.", completed: delivered)
        }
    }
}
