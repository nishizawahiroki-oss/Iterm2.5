//
//  SSHLoginCommandInfo.swift
//  iTerm2SharedARC
//
//  Created by Claude on 8/1/26.
//

import Foundation

// Facts about an `ssh` command line that is expected to end in an interactive
// login shell on the far end. That is the only situation where the remote host
// is supposed to announce itself through Shell Integration, so it is the only
// situation where its silence tells us anything.
//
// Construction fails (returns nil) for ssh invocations that never get an
// interactive remote shell — a one-shot remote command, a port-forwarding
// tunnel, a control-socket command, and so on — because complaining about
// missing Shell Integration there would be pure noise.
@objc(iTermSSHLoginCommandInfo)
class SSHLoginCommandInfo: NSObject {
    // ssh options that take no argument. This is the same list Conductor and
    // NSDictionary+Conductor use; it was derived from the macOS ssh usage
    // string. It only has to be right for the local ssh binary since that is
    // the process whose argv we are reading.
    private static let booleanArgs = "46AaCfGgKkMNnqsTtVvXxYy"

    // Option letters that mean no interactive remote shell will ever exist:
    //   -N  do not execute a remote command (tunnels)
    //   -T  do not allocate a pty
    //   -W  forward stdio to host:port
    //   -O  send a control command to the master and exit
    //   -Q  query supported algorithms and exit
    //   -V  print the version and exit
    //   -G  print the effective configuration and exit
    // Some of these take an argument and some do not; we only care that the
    // letter appeared, so both forms are covered.
    private static let nonInteractiveOptionLetters = Set("NTWOQVG")

    // The destination exactly as the user typed it. It may be an ssh_config
    // alias and it may include a user@ prefix. Suitable for echoing back to
    // the user in a suggested it2ssh command line.
    @objc let destination: String

    // Stable identifier for the account being logged into, for a “never ask
    // again for this host” preference. Not for display.
    @objc let accountIdentifier: String

    private init(destination: String, accountIdentifier: String) {
        self.destination = destination
        self.accountIdentifier = accountIdentifier
        super.init()
    }

    // `commandLine` is a whole argv joined by spaces, argv[0] included, as
    // iTermProcessInfo.commandLine produces it. Returns nil when this is not
    // an ssh invocation that should produce an interactive login shell.
    @objc(infoForInteractiveLoginCommandLine:)
    static func infoForInteractiveLogin(commandLine: String) -> SSHLoginCommandInfo? {
        let argv = (commandLine as NSString).componentsInShellCommand()
        guard argv.count > 1 else {
            // Bare `ssh` with no destination prints usage and exits.
            return nil
        }
        // ParsedSSHArguments wants the arguments only, without argv[0].
        // Re-joining with spaces loses nothing that was not already lost:
        // iTermProcessInfo builds commandLine by joining argv with spaces in
        // the first place, so the quoting is long gone by the time we see it.
        let args = argv.dropFirst().joined(separator: " ")
        let parsed = ParsedSSHArguments(args,
                                        booleanArgs: booleanArgs,
                                        hostnameFinder: iTermHostnameFinder())
        guard !parsed.host.isEmpty else {
            DLog("No destination in \(commandLine)")
            return nil
        }
        guard parsed.commandArgs.isEmpty else {
            // `ssh host uptime` runs a command, not a login shell. Shell
            // Integration is irrelevant and would not run even if installed.
            DLog("Remote command \(parsed.commandArgs) in \(commandLine)")
            return nil
        }
        // Because there is no remote command, every remaining token belongs to
        // the ssh client, so it is safe to look for option letters that
        // preclude an interactive shell without worrying that we are reading
        // the remote command's own flags.
        for arg in argv.dropFirst() {
            guard arg.hasPrefix("-"), arg != "--", arg.count > 1 else {
                continue
            }
            if arg.dropFirst().contains(where: { nonInteractiveOptionLetters.contains($0) }) {
                DLog("Non-interactive option \(arg) in \(commandLine)")
                return nil
            }
        }
        let username = parsed.username ?? ""
        return SSHLoginCommandInfo(
            destination: parsed.host,
            accountIdentifier: "\(username)@\(parsed.hostname):\(parsed.port ?? 22)")
    }
}
