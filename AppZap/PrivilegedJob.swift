import Foundation
import Security
import ServiceManagement

// Runs AppZap's root script as a one-time launchd job in the system domain, after one administrator
// password. Sparkle installs updates that need an administrator the same way.
//
// The password dialog belongs to AppZap's own right, whose description macOS shows as the dialog's
// headline. SMJobSubmit then needs com.apple.ServiceManagement.daemons.modify, which accepts the
// administrator credential the dialog just put in the same authorization for 30 seconds, so there
// is no second dialog. (Asking for both rights at once with kAuthorizationFlagPreAuthorize grants
// AppZap's right without a password and shows the daemons.modify dialog, "AppZap is trying to add
// a new helper tool.") The job runs the script with a fixed environment and then removes itself.
// A watchdog removes it after five minutes, which sends SIGTERM to everything still running in it;
// the script turns that into a normal exit, so it still hands its Trash folder to the user. AppZap
// waits until the job is gone and the folder is handed over, then checks the results on disk (see
// AdminMove).
//
// `do shell script ... with administrator privileges` needs less code, but macOS 27 shows its
// dialog as "a script started by AppZap" that "Apple could not verify ... is free of malware",
// and leaves out AppZap's own message.
enum PrivilegedJob {
    // macOS keeps a right's description from the first time it is defined, so new wording needs a
    // new right name.
    static let rightName = "com.motomatic.AppZap.zap.1"
    static let rightDescription = "AppZap wants to move an app and its files to the Trash."
    static let labelPrefix = "com.motomatic.AppZap.zap."
    static let watchdogSeconds = 300

    static let runner: AdminMove.Runner = { request in run(request) }

    // Runs the script and its arguments as root. In the user's own launchd domain the job runs as
    // the current user and needs no password. includePrompt adds the request's own sentence to the
    // dialog.
    static func run(_ request: AdminMove.Request, domain: CFString = kSMDomainSystemLaunchd,
                    timeout: Duration = .seconds(900), includePrompt: Bool = false) -> AdminMove.Outcome {
        let label = labelPrefix + UUID().uuidString
        // The outer shell starts the watchdog, runs the script, then takes the job out of launchd.
        // Removing the job sends SIGTERM to every process in it, the watchdog included.
        let wrapper = """
        label=$1 script=$2
        shift 2
        { /bin/sleep \(watchdogSeconds); /bin/launchctl remove "$label"; } >/dev/null 2>&1 &
        /bin/sh -c "$script" "$@"
        /bin/launchctl remove "$label" >/dev/null 2>&1
        """
        let job: [String: Any] = [
            "Label": label,
            "ProgramArguments": ["/bin/sh", "-c", wrapper, "appzap", label, request.script, "appzap"] + request.arguments,
            "RunAtLoad": true,
            "LaunchOnlyOnce": true,
            "EnableTransactions": false,
            "ProcessType": "Interactive",
            "EnvironmentVariables": ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"],
        ]
        if let outcome = submit(job, domain: domain, prompt: includePrompt ? request.prompt : nil) { return outcome }

        // The job is done once launchd no longer has it. A process that cannot see the job at all
        // falls back to the new folder: the script makes it owned by root and, when it ends, gives
        // it to the user or removes it. The clock does not count time the Mac spends asleep.
        let clock = SuspendingClock()
        let start = clock.now
        var seen = false
        while true {
            let job = SMJobCopyDictionary(domain, label as CFString)?.takeRetainedValue()
            if job != nil {
                seen = true
            } else if seen {
                break
            } else if clock.now - start > .seconds(5), !folderInUse(request.folder) {
                break
            }
            if clock.now - start > timeout {
                return .unfinished("The administrator step did not finish, so AppZap stopped waiting for it.")
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // A stopped script can still be handing over its folder when the job is gone.
        let handover = clock.now
        while folderInUse(request.folder), clock.now - handover < .seconds(5) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        return .finished
    }

    // Whether the script still holds the new folder: it exists and root owns it.
    private static func folderInUse(_ folder: URL?) -> Bool {
        guard let folder else { return false }
        var metadata = stat()
        let found = folder.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &metadata) == 0 } ?? false
        }
        return found && metadata.st_uid == 0
    }

    // Asks for the password and submits the job. Returns an outcome only when the job did not start.
    private static func submit(_ job: [String: Any], domain: CFString, prompt: String?) -> AdminMove.Outcome? {
        let system = CFEqual(domain, kSMDomainSystemLaunchd)
        var created: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &created) == errAuthorizationSuccess, let authorization = created else {
            return .failed("macOS could not start an administrator request.")
        }
        // Destroying the rights right after the submit keeps the password from covering anything else.
        defer { AuthorizationFree(authorization, [.destroyRights]) }
        if system {
            // A right that someone else defined differently could skip the password or block AppZap,
            // so AppZap then asks for daemons.modify directly. Its dialog reads "AppZap is trying to
            // add a new helper tool."
            let right = ownRight(authorization) ? rightName : kSMRightModifySystemDaemons
            switch authorize(authorization, right: right, prompt: prompt) {
            case errAuthorizationSuccess: break
            case errAuthorizationCanceled: return .canceled
            case let status: return .failed("macOS did not grant administrator access (error \(status)).")
            }
        }
        var error: Unmanaged<CFError>?
        guard SMJobSubmit(domain, job as CFDictionary, system ? authorization : nil, &error) else {
            let reason = error.map { ($0.takeRetainedValue() as Error).localizedDescription } ?? "unknown error"
            return .failed("macOS could not start the administrator step: \(reason)")
        }
        return nil
    }

    // AppZap's right, as AppZap defines it. Anyone can add a right, so AppZap defines it if it is
    // missing and then checks the parts that decide who may use it and what the dialog says.
    nonisolated(unsafe) private static let rule: [String: Any] = [
        "class": "user",
        "group": "admin",
        "authenticate-user": true,
        "shared": false,
        "timeout": 0,
        "allow-root": false,
        "session-owner": false,
        "comment": "Used by AppZap to move apps and their files to the Trash as an administrator.",
    ]

    // Keys authd adds to a right on its own.
    private static let bookkeeping: Set<String> = ["created", "modified", "version", "identifier", "requirement", "tries"]

    private static func ownRight(_ authorization: AuthorizationRef) -> Bool {
        if AuthorizationRightGet(rightName, nil) != errAuthorizationSuccess {
            _ = AuthorizationRightSet(authorization, rightName, rule as CFDictionary, rightDescription as CFString, nil, nil)
        }
        var stored: CFDictionary?
        guard AuthorizationRightGet(rightName, &stored) == errAuthorizationSuccess,
              let definition = stored as? [String: Any] else { return false }
        // Any other key, such as a mechanism, an entitlement rule or a button title, changes the right.
        let known = Set(rule.keys).union(bookkeeping).union(["default-prompt"])
        guard Set(definition.keys).isSubset(of: known) else { return false }
        for key in rule.keys where key != "comment" {
            guard let expected = rule[key] as? NSObject, let actual = definition[key] as? NSObject,
                  expected.isEqual(actual) else { return false }
        }
        return definition["default-prompt"] as? [String: String] == ["": rightDescription]
    }

    private static func authorize(_ authorization: AuthorizationRef, right: String, prompt: String?) -> OSStatus {
        let name = strdup(right)!
        let promptKey = strdup(kAuthorizationEnvironmentPrompt)!
        defer {
            free(name)
            free(promptKey)
        }
        var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
        let flags: AuthorizationFlags = [.interactionAllowed, .extendRights]
        return withUnsafeMutablePointer(to: &item) { itemPointer in
            var rights = AuthorizationRights(count: 1, items: itemPointer)
            guard let prompt else { return AuthorizationCopyRights(authorization, &rights, nil, flags, nil) }
            var promptBytes = Array(prompt.utf8)
            return promptBytes.withUnsafeMutableBytes { promptBuffer in
                var promptItem = AuthorizationItem(name: promptKey, valueLength: promptBuffer.count,
                                                   value: promptBuffer.baseAddress, flags: 0)
                return withUnsafeMutablePointer(to: &promptItem) { promptPointer in
                    var environment = AuthorizationEnvironment(count: 1, items: promptPointer)
                    return AuthorizationCopyRights(authorization, &rights, &environment, flags, nil)
                }
            }
        }
    }
}
