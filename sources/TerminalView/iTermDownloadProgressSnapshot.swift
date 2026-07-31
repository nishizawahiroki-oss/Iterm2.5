//
//  iTermDownloadProgressSnapshot.swift
//  iTerm2SharedARC
//
//  Created by Claude on 8/1/26.
//

import Foundation

// The contract that a file transfer must satisfy in order to drive the
// download progress HUD. iTermTmuxSCPFile (a TransferrableFile subclass that
// lives in sources/FileTransfer) publishes exactly these properties.
//
// The protocol is declared here, on the consuming side, rather than importing
// the producing type: the HUD has no reason to know about any particular
// transfer implementation, and this way the rendering code compiles on its own.
// The integrator may retrofit conformance onto the transfer class with an empty
// extension; if that never happens, the KVC path in
// +[iTermDownloadProgressSnapshot snapshotFromReporter:] still works, because
// every one of these members is an @objc property.
@objc(iTermDownloadProgressReporting)
protocol iTermDownloadProgressReporting {
    // Name of the file being transferred, without a directory.
    var name: String { get }

    // 0...100, or -1 when the total size is unknown and progress is
    // indeterminate.
    var percent: Int { get }

    // Human readable transfer rate such as 10.2MB/s. May be empty.
    var speed: String { get }

    // Human readable time remaining such as 00:12. May be empty.
    var eta: String { get }

    // One of starting, running, done, error. See
    // iTermDownloadProgressSnapshot.State.
    var state: String { get }

    // Set when state is error.
    var errorMessage: String? { get }
}

// An immutable copy of one transfer’s progress. The HUD renders snapshots, not
// live transfer objects, so that nothing in the view layer holds on to a
// TransferrableFile or has to reason about which thread mutated it.
@objc(iTermDownloadProgressSnapshot)
class iTermDownloadProgressSnapshot: NSObject {
    // Values the `state` field can take. These are wire values shared with the
    // producing side, so they are not localized.
    enum State {
        case starting
        case running
        case done
        case error

        init(stringValue: String) {
            switch stringValue {
            case "starting":
                self = .starting
            case "running":
                self = .running
            case "done":
                self = .done
            case "error":
                self = .error
            default:
                DLog("Unrecognized download progress state \(stringValue)")
                self = .running
            }
        }
    }

    // Posted on the main thread by the transfer object on every progress update
    // and once more on completion. The notification’s object is the transfer
    // itself; see sessionGUIDUserInfoKey for how it is routed to a session.
    @objc static let progressDidChangeNotificationName = "iTermTmuxSCPFileProgressDidChange"

    // userInfo key whose value is the guid of the PTYSession that started the
    // transfer, as an NSString. TransferrableFile has no back-pointer to a
    // session, so this is the only thing tying a transfer to the terminal that
    // should show the HUD. When it is absent no session shows the chip.
    @objc static let sessionGUIDUserInfoKey = "guid"

    @objc let name: String
    @objc let percent: Int
    @objc let speed: String
    @objc let eta: String
    @objc let state: String
    @objc let errorMessage: String?

    @objc(initWithName:percent:speed:eta:state:errorMessage:)
    init(name: String,
         percent: Int,
         speed: String,
         eta: String,
         state: String,
         errorMessage: String?) {
        self.name = name
        self.percent = percent
        self.speed = speed
        self.eta = eta
        self.state = state
        self.errorMessage = errorMessage
        super.init()
    }

    var parsedState: State {
        State(stringValue: state)
    }

    // True once the transfer can no longer make progress.
    @objc var isTerminal: Bool {
        switch parsedState {
        case .done, .error:
            return true
        case .starting, .running:
            return false
        }
    }

    // True when the total size is unknown, so the bar should animate rather
    // than fill.
    @objc var isIndeterminate: Bool {
        return percent < 0
    }

    override var description: String {
        return "<\(type(of: self)): \(it_addressString) name=\(name) percent=\(percent) speed=\(speed) eta=\(eta) state=\(state)>"
    }

    // Builds a snapshot from the object of an
    // iTermTmuxSCPFileProgressDidChange notification.
    //
    // Conformance to iTermDownloadProgressReporting is preferred because it is
    // checked by the compiler on the producing side, but it is not required:
    // the fallback reads the same members with key-value coding, guarded by
    // -respondsToSelector: so a partially implemented producer returns nil
    // instead of raising NSUndefinedKeyException. KVC is what makes this file
    // safe to merge ahead of the transfer implementation.
    @objc(snapshotFromReporter:)
    static func snapshot(fromReporter object: NSObject) -> iTermDownloadProgressSnapshot? {
        if let reporter = object as? iTermDownloadProgressReporting {
            return iTermDownloadProgressSnapshot(name: reporter.name,
                                                 percent: reporter.percent,
                                                 speed: reporter.speed,
                                                 eta: reporter.eta,
                                                 state: reporter.state,
                                                 errorMessage: reporter.errorMessage)
        }
        guard let name = object.it_string(forKey: "name"),
              let percent = object.it_number(forKey: "percent"),
              let state = object.it_string(forKey: "state") else {
            DLog("\(object) does not implement iTermDownloadProgressReporting")
            return nil
        }
        return iTermDownloadProgressSnapshot(name: name,
                                             percent: percent.intValue,
                                             speed: object.it_string(forKey: "speed") ?? "",
                                             eta: object.it_string(forKey: "eta") ?? "",
                                             state: state,
                                             errorMessage: object.it_string(forKey: "errorMessage"))
    }
}

private extension NSObject {
    func it_valueIfResponds(forKey key: String) -> Any? {
        guard responds(to: NSSelectorFromString(key)) else {
            return nil
        }
        return value(forKey: key)
    }

    func it_string(forKey key: String) -> String? {
        return it_valueIfResponds(forKey: key) as? String
    }

    func it_number(forKey key: String) -> NSNumber? {
        return it_valueIfResponds(forKey: key) as? NSNumber
    }
}
