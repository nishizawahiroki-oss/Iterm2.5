//
//  iTermTmuxSCPFile.swift
//  iTerm2SharedARC
//
//  A TransferrableFile that downloads a remote path by handing the work to
//  HirokiCustom/scripts/it2scp-fetch.sh. That script detaches the transfer into
//  a local tmux session (so it survives iTerm2 being busy, and can be watched or
//  killed with `tmux attach -t it2scp`) and publishes progress as a single line
//  of JSON that it rewrites atomically. We poll that JSON and republish it two
//  ways: as ordinary TransferrableFile progress, which makes the transfer show
//  up in the Downloads menu for free, and as a notification carrying a snapshot
//  that the in-terminal progress HUD renders.
//

import Foundation

// Immutable snapshot of the most recently parsed progress record. Read it from
// -[iTermTmuxSCPFile progressSnapshot] when handling
// iTermTmuxSCPFileProgressDidChange.
@objc(iTermTmuxSCPFileProgress)
class iTermTmuxSCPFileProgress: NSObject {
    // Transfer id. Also the name of the tmux window running the transfer.
    @objc let identifier: String

    // Last path component of the remote path.
    @objc let name: String

    // 0...100, or -1 when the total size could not be determined and the HUD
    // should draw an indeterminate bar.
    @objc let percent: Int

    // Human readable transfer rate, e.g. “10.2MB/s”. Empty when unknown.
    @objc let speed: String

    // Human readable time remaining, e.g. “00:12”. Empty or “--:--” when unknown.
    @objc let eta: String

    // One of starting, running, done, error.
    @objc let state: String

    // Nonnil only when state is error.
    @objc let errorReason: String?

    init(identifier: String,
         name: String,
         percent: Int,
         speed: String,
         eta: String,
         state: String,
         errorReason: String?) {
        self.identifier = identifier
        self.name = name
        self.percent = percent
        self.speed = speed
        self.eta = eta
        self.state = state
        self.errorReason = errorReason
        super.init()
    }

    func hasSameValues(as other: iTermTmuxSCPFileProgress) -> Bool {
        return (identifier == other.identifier &&
                name == other.name &&
                percent == other.percent &&
                speed == other.speed &&
                eta == other.eta &&
                state == other.state &&
                errorReason == other.errorReason)
    }
}

@objc(iTermTmuxSCPFile)
class iTermTmuxSCPFile: TransferrableFile {
    // Posted with the iTermTmuxSCPFile as the object every time the parsed
    // progress record changes, including the final done/error update.
    @objc static var progressDidChangeNotificationName: String {
        return "iTermTmuxSCPFileProgressDidChange"
    }
    static let progressDidChangeNotification =
        Notification.Name(iTermTmuxSCPFile.progressDidChangeNotificationName)

    private static let errorDomain = "com.iterm2.tmux-scp"

    // How long the progress file may go without changing before we give up. The
    // script rewrites it about once a second while scp is running, and the
    // longest legitimate quiet period is the initial `ssh du` round trip, which
    // ssh caps at its own 20 second connect timeout.
    private static let stallTimeout = TimeInterval(300)

    private static let pollInterval = TimeInterval(0.25)

    // The script reports a percentage, not byte counts, so scale it into the
    // byte counters the Downloads menu understands. 10000 gives the menu two
    // decimal places of resolution to draw with.
    private static let syntheticFileSize = 10000

    @objc let path: SCPPath

    // Root of the local download tree. The script appends a per-host directory.
    private let destinationRoot: String

    // Transfer id, shared with the script. Also names the tmux window.
    private let identifier: String

    private let progressDirectory: String
    private var progressFilePath: String {
        return (progressDirectory as NSString).appendingPathComponent(identifier + ".json")
    }

    private var timer: Timer?
    private var launcher: iTermCommandRunner?
    private var killer: iTermCommandRunner?
    private var _error: String?
    private var _localPath: String?
    private var _destination: String?
    private var lastActivity = Date()
    private var lastUpdatedField = Double(-1)
    private var reachedTerminalState = false

    // Most recently parsed progress record, or nil before the first one arrives.
    @objc private(set) var progressSnapshot: iTermTmuxSCPFileProgress?

    // Guid of the session that started this transfer. TransferrableFile has no
    // back-pointer to a session, and the in-terminal progress HUD has to show
    // the chip on that session only, so the guid rides along in the progress
    // notification's userInfo. Nil means no session claims the transfer and the
    // HUD stays hidden; the Downloads menu still shows it.
    @objc var sessionGUID: String?

    @objc(initWithPath:destinationRoot:)
    init(path: SCPPath, destinationRoot: String) {
        self.path = path
        self.destinationRoot = (destinationRoot as NSString).expandingTildeInPath
        self.identifier = iTermTmuxSCPFile.makeIdentifier(path: path)
        self.progressDirectory =
            ("~/.cache/iterm2-scp" as NSString).expandingTildeInPath
        super.init()
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - TransferrableFile

    override func protocolName() -> String? {
        return "scp"
    }

    override func authRequestor() -> String? {
        return path.usernameHostnameString
    }

    override func displayName() -> String? {
        return "scp from \(path.usernameHostnameString ?? "?"): \(path.path ?? "?")"
    }

    override func shortName() -> String? {
        return remoteBaseName
    }

    override func subheading() -> String? {
        return "\(path.hostname ?? "?") via tmux scp"
    }

    override func isDownloading() -> Bool {
        return true
    }

    override func localPath() -> String? {
        return _localPath
    }

    override func error() -> String? {
        return _error
    }

    override func destination() -> String? {
        return _destination ?? destinationRoot
    }

    override func download() {
        DLog("Begin tmux scp download of \(path) into \(destinationRoot) as \(identifier)")
        status = .starting
        FileTransferManager.sharedInstance().files.add(self)
        FileTransferManager.sharedInstance().transferrableFileDidStartTransfer(self)

        guard let remotePath = path.path, !remotePath.isEmpty else {
            finish(errorReason: "The remote path is empty.")
            return
        }
        guard let host = path.usernameHostnameString, !host.isEmpty else {
            finish(errorReason: "The remote host is unknown. Shell integration must be installed to download by ⌘-click.")
            return
        }
        guard let script = iTermTmuxSCPFile.scriptPath() else {
            finish(errorReason: "Could not find it2scp-fetch.sh. Set the advanced setting “Path to it2scp-fetch.sh” to its location.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: script) else {
            finish(errorReason: "The script at “\(script)” is not executable. Run chmod +x on it.")
            return
        }

        let arguments = ["--host", host,
                         "--remote", remotePath,
                         "--dest-root", destinationRoot,
                         "--id", identifier,
                         "--progress-dir", progressDirectory]
        DLog("Run \(script) \(arguments)")
        let runner = iTermCommandRunner(command: script,
                                        withArguments: arguments,
                                        path: NSHomeDirectory())
        runner.environment = iTermTmuxSCPFile.childEnvironment()
        runner.outputHandler = { data, handled in
            // The script prints the progress file path and exits. Drain it so it
            // can never block on a full pipe.
            if let data, let string = String(data: data, encoding: .utf8) {
                DLog("it2scp-fetch.sh: \(string)")
            }
            handled()
        }
        runner.completion = { [weak self] exitStatus in
            self?.launcherDidExit(exitStatus)
        }
        launcher = runner

        status = .transferring
        lastActivity = Date()
        startPolling()
        runner.run()
    }

    override func stop() {
        DLog("Stop requested for \(identifier)")
        if reachedTerminalState {
            return
        }
        FileTransferManager.sharedInstance().transferrableFileWillStop(self)
        stopPolling()
        launcher?.terminate()
        launcher = nil

        guard let tmux = iTermTmuxSCPFile.tmuxPath() else {
            DLog("No tmux found; cannot kill the transfer window.")
            didStop()
            return
        }
        let runner = iTermCommandRunner(command: tmux,
                                        withArguments: ["kill-window", "-t", "it2scp:\(identifier)"],
                                        path: NSHomeDirectory())
        runner.environment = iTermTmuxSCPFile.childEnvironment()
        runner.outputHandler = { _, handled in
            handled()
        }
        runner.completion = { [weak self] exitStatus in
            DLog("tmux kill-window exited with \(exitStatus)")
            self?.didStop()
        }
        killer = runner
        runner.run()
    }

    // MARK: - Launching

    private func launcherDidExit(_ exitStatus: Int32) {
        launcher = nil
        if reachedTerminalState {
            return
        }
        guard exitStatus != 0 else {
            // Expected: the script detaches into tmux and exits immediately.
            DLog("it2scp-fetch.sh detached successfully")
            return
        }
        DLog("it2scp-fetch.sh exited with \(exitStatus)")
        // Prefer whatever the script managed to record before dying.
        if let reason = progressSnapshot?.errorReason, !reason.isEmpty {
            finish(errorReason: reason)
        } else {
            finish(errorReason: "it2scp-fetch.sh exited with status \(exitStatus). Check that tmux is installed.")
        }
    }

    // MARK: - Polling

    private func startPolling() {
        stopPolling()
        let timer = Timer(timeInterval: iTermTmuxSCPFile.pollInterval,
                          target: self,
                          selector: #selector(pollTimerDidFire(_:)),
                          userInfo: nil,
                          repeats: true)
        // Common modes so progress keeps updating while a menu is tracking.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func pollTimerDidFire(_ firingTimer: Timer) {
        poll()
    }

    private func poll() {
        if reachedTerminalState {
            stopPolling()
            return
        }
        guard let record = readProgressRecord() else {
            checkForStall()
            return
        }

        let state = record["state"] as? String ?? ""
        let percent = (record["percent"] as? NSNumber)?.intValue ?? -1
        let rawReason = record["error"] as? String
        let errorReason: String? = (rawReason?.isEmpty ?? true) ? nil : rawReason
        let snapshot = iTermTmuxSCPFileProgress(
            identifier: record["id"] as? String ?? identifier,
            name: record["name"] as? String ?? remoteBaseName,
            percent: percent,
            speed: record["speed"] as? String ?? "",
            eta: record["eta"] as? String ?? "",
            state: state,
            errorReason: errorReason)
        if let dest = record["dest"] as? String, !dest.isEmpty {
            _destination = dest
        }

        let updated = (record["updated"] as? NSNumber)?.doubleValue ?? 0
        let changed = (progressSnapshot.map { !$0.hasSameValues(as: snapshot) } ?? true) || updated != lastUpdatedField
        lastUpdatedField = updated
        if !changed {
            checkForStall()
            return
        }
        lastActivity = Date()
        progressSnapshot = snapshot
        applyProgress(percent: percent, done: state == "done")
        FileTransferManager.sharedInstance().transferrableFileProgressDidChange(self)
        var userInfo: [AnyHashable: Any] = [:]
        if let sessionGUID {
            userInfo[iTermDownloadProgressSnapshot.sessionGUIDUserInfoKey] = sessionGUID
        }
        NotificationCenter.default.post(name: iTermTmuxSCPFile.progressDidChangeNotification,
                                        object: self,
                                        userInfo: userInfo)

        switch state {
        case "done":
            DLog("Transfer \(identifier) finished")
            _localPath = _destination
            finishSuccessfully()
        case "error":
            DLog("Transfer \(identifier) failed: \(snapshot.errorReason ?? "?")")
            finish(errorReason: snapshot.errorReason ?? "The transfer failed for an unknown reason.")
        default:
            break
        }
    }

    private func readProgressRecord() -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: progressFilePath) else {
            return nil
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            // A torn read is possible in principle even though the script writes
            // to a temp file and renames. Just wait for the next tick.
            return nil
        }
        return object as? [String: Any]
    }

    private func applyProgress(percent: Int, done: Bool) {
        if done {
            fileSize = iTermTmuxSCPFile.syntheticFileSize
            bytesTransferred = UInt(iTermTmuxSCPFile.syntheticFileSize)
        } else if percent >= 0 {
            fileSize = iTermTmuxSCPFile.syntheticFileSize
            bytesTransferred = UInt(min(100, percent) * 100)
        } else {
            // Unknown total: leave fileSize at -1 so the menu draws an
            // indeterminate bar.
            fileSize = -1
            bytesTransferred = 0
        }
    }

    private func checkForStall() {
        guard Date().timeIntervalSince(lastActivity) > iTermTmuxSCPFile.stallTimeout else {
            return
        }
        DLog("Transfer \(identifier) stalled")
        finish(errorReason: "The transfer stopped reporting progress. Run “tmux attach -t it2scp” to investigate.")
    }

    // MARK: - Finishing

    private func finishSuccessfully() {
        if reachedTerminalState {
            return
        }
        reachedTerminalState = true
        stopPolling()
        removeProgressFile()
        FileTransferManager.sharedInstance().transferrableFile(self, didFinishTransmissionWithError: nil)
    }

    private func finish(errorReason reason: String) {
        if reachedTerminalState {
            return
        }
        reachedTerminalState = true
        _error = reason
        stopPolling()
        removeProgressFile()
        let error = NSError(domain: iTermTmuxSCPFile.errorDomain,
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: reason])
        FileTransferManager.sharedInstance().transferrableFile(self, didFinishTransmissionWithError: error)
    }

    private func didStop() {
        killer = nil
        if reachedTerminalState {
            return
        }
        reachedTerminalState = true
        stopPolling()
        removeProgressFile()
        FileTransferManager.sharedInstance().transferrableFileDidStopTransfer(self)
    }

    private func removeProgressFile() {
        try? FileManager.default.removeItem(atPath: progressFilePath)
    }

    // MARK: - Helpers

    private var remoteBaseName: String {
        let base = ((path.path ?? "") as NSString).lastPathComponent
        return base.isEmpty ? "download" : base
    }

    // The script sanitizes ids to this character set, so generate one that
    // survives the trip unchanged. Otherwise the progress file we poll for
    // would not be the one it writes.
    private static func sanitize(_ string: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return String(string.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    private static func makeIdentifier(path: SCPPath) -> String {
        let host = sanitize(path.hostname ?? "host")
        let base = sanitize(((path.path ?? "") as NSString).lastPathComponent)
        let unique = sanitize(String(UUID().uuidString.prefix(8)))
        return "\(host)-\(base.isEmpty ? "download" : base)-\(unique)"
    }

    // A GUI-launched app inherits launchd’s PATH, not the user’s shell PATH, so
    // the usual Homebrew locations have to be added by hand or tmux will not be
    // found.
    private static let extraPathDirectories = ["/opt/homebrew/bin",
                                               "/usr/local/bin",
                                               "/usr/bin",
                                               "/bin"]

    private static func childEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let inherited = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var directories = inherited.components(separatedBy: ":")
        for directory in extraPathDirectories where !directories.contains(directory) {
            directories.append(directory)
        }
        environment["PATH"] = directories.joined(separator: ":")
        return environment
    }

    private static func tmuxPath() -> String? {
        let fileManager = FileManager.default
        let searchPath = childEnvironment()["PATH"] ?? ""
        for directory in searchPath.components(separatedBy: ":") where !directory.isEmpty {
            let candidate = (directory as NSString).appendingPathComponent("tmux")
            if fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    // Preference order: the advanced setting, then the copy in the app bundle.
    private static func scriptPath() -> String? {
        let configured = iTermAdvancedSettingsModel.tmuxSCPFetchScriptPath() ?? ""
        if !configured.isEmpty {
            return (configured as NSString).expandingTildeInPath
        }
        return Bundle.main.path(forResource: "it2scp-fetch", ofType: "sh")
    }

    @objc static func destinationRootFromAdvancedSettings() -> String {
        let root = iTermAdvancedSettingsModel.tmuxSCPDownloadDestinationRoot() ?? ""
        if root.isEmpty {
            return ("~/Downloads/iterm-scp" as NSString).expandingTildeInPath
        }
        return (root as NSString).expandingTildeInPath
    }
}

// The in-terminal progress HUD renders any object that reports progress this
// way. Conforming explicitly is preferable to leaving it to the key-value
// coding fallback in +[iTermDownloadProgressSnapshot snapshotFromReporter:],
// because the compiler then checks that the two sides agree; the fallback
// exists only so the HUD can be merged ahead of a producer.
//
// These forward to the last parsed record rather than storing a second copy,
// so there is one source of truth for what the script last reported.
extension iTermTmuxSCPFile: iTermDownloadProgressReporting {
    var name: String {
        if let name = progressSnapshot?.name, !name.isEmpty {
            return name
        }
        // Before the first record arrives, fall back to the remote basename so
        // the chip has something to show the moment the transfer starts.
        return remoteBaseName
    }

    var percent: Int {
        return progressSnapshot?.percent ?? -1
    }

    var speed: String {
        return progressSnapshot?.speed ?? ""
    }

    var eta: String {
        return progressSnapshot?.eta ?? ""
    }

    // The wire values are shared with it2scp-fetch.sh and with
    // iTermDownloadProgressSnapshot.State, which parses them.
    var state: String {
        return progressSnapshot?.state ?? "starting"
    }

    // The snapshot calls this errorReason; the HUD contract calls it
    // errorMessage. Fall back to the failure recorded by -finish(errorReason:)
    // for failures that happen before any record is parsed, such as the script
    // being missing.
    var errorMessage: String? {
        if let reason = progressSnapshot?.errorReason, !reason.isEmpty {
            return reason
        }
        return _error
    }
}
