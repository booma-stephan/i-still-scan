import Darwin
import Foundation
import os

/// Apply a second, narrower macOS sandbox to the separately installed OCR runtime.
enum OCRProcessPolicy {
    // The test harness registers individual progress files for its synthetic engines.
    // The app never populates this list from settings, the environment or MCP.
    static let instrumentationFiles = OSAllocatedUnfairLock(initialState: Set<URL>())

    static func configure(_ process: Process, executable: URL, staging: URL, modelCache: URL, bundledRuntime: URL? = nil) {
        let bin = executable.deletingLastPathComponent()
        let candidate = bin.deletingLastPathComponent()
        let inVenv = bin.lastPathComponent == "bin" && FileManager.default.fileExists(atPath: candidate.appendingPathComponent("pyvenv.cfg").path)
        let runtime = bundledRuntime ?? (inVenv ? candidate : executable)
        let python = bin.appendingPathComponent("python").resolvingSymlinksInPath()
        let pythonRoot = python.deletingLastPathComponent().deletingLastPathComponent()
        var profile = """
        (version 1)
        (allow default)
        (deny network*)
        (deny file-read-data)
        (allow file-read-data (vnode-type DIRECTORY))
        (allow file-read-data (literal "/") (subpath "/System/Library") (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/System/Cryptexes") (subpath "/usr") (subpath "/bin") (subpath "/sbin")
              (subpath "/Library/Apple") (subpath "/private/etc") (subpath "/dev")
              (subpath (param "RUNTIME")) (subpath (param "PYTHON")) (subpath (param "MODELS"))
              (subpath (param "STAGING")))
        (deny file-write*)
        (allow file-write* (subpath (param "STAGING")) (literal "/dev/null"))
        (deny appleevent-send)
        (deny mach-lookup)
        (allow mach-lookup (global-name "com.apple.system.logger") (global-name "com.apple.system.opendirectoryd.libinfo"))
        """
        func location(_ url: URL) -> String {
            if let resolved = realpath(url.path, nil) {
                defer { free(resolved) }
                return String(cString: resolved)
            }
            return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
        }
        var parameters: [String] = []
        let signals = instrumentationFiles.withLock { $0.filter { $0.deletingLastPathComponent() == bin } }
        for (index, file) in signals.enumerated() {
            let key = "TEST_SIGNAL_\(index)"
            profile += "\n(allow file-read-data file-write* (literal (param \"\(key)\")))"
            parameters += ["-D", key + "=" + location(file.deletingLastPathComponent()) + "/" + file.lastPathComponent]
        }
        let args = process.arguments ?? []
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")

        process.arguments = parameters + ["-D", "STAGING=" + location(staging), "-D", "RUNTIME=" + location(runtime),
                             "-D", "PYTHON=" + location(inVenv ? pythonRoot : runtime),
                             "-D", "MODELS=" + location(modelCache), "-p", profile, "/bin/sh", "-c",
                             "ulimit -f 262144 && ulimit -t 1800 && exec \"$@\"", "scandesk-ocr", executable.path] + args
    }
}
