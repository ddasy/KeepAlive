import Foundation
import Darwin

// Records what CageClient would execute. Runs on CageClient's detached tasks, hence the lock.
private final class CageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [CageInvocation] = []
    private var dirtyStarts: [String] = []   // working directories that were not empty when a command started
    private var active = 0
    private var peak = 0
    var delay: useconds_t = 0
    var timeOut = false

    var invocations: [CageInvocation] { lock.withLock { calls } }
    var dirty: [String] { lock.withLock { dirtyStarts } }
    var maxConcurrent: Int { lock.withLock { peak } }

    func reset() { lock.withLock { calls.removeAll(); dirtyStarts.removeAll(); peak = 0 } }

    func run(_ call: CageInvocation) -> (code: Int32, timedOut: Bool) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(atPath: call.workingDirectory)) ?? ["<missing>"]
        lock.withLock {
            calls.append(call)
            if !entries.isEmpty { dirtyStarts.append(call.workingDirectory) }
            active += 1
            peak = max(peak, active)
        }
        defer { lock.withLock { active -= 1 } }
        if delay > 0 { usleep(delay) }
        // Something written into the shared folder during a command must not survive it.
        try? Data("x".utf8).write(to: URL(fileURLWithPath: call.workingDirectory).appendingPathComponent("leftover"))
        if timeOut { return (-1, true) }
        let args = call.arguments
        let reply: String
        if args.starts(with: ["agent", "call", "status"]) {
            reply = #"{"status":"completed","data":{"ready":true,"network_open":true,"network_paused":false}}"#
        } else if args.starts(with: ["agent", "call", "claude-accounts.get"]) {
            reply = #"{"status":"completed","data":{"accounts":[{"id":"a","number":1,"name":"a","status":"ready"}]}}"#
        } else if args.contains("auth") {
            reply = #"{"loginExpiresAt":"2027-01-01T00:00:00Z"}"#
        } else if args.contains("stream-json") {
            reply = #"{"type":"control_response","response":{"subtype":"success","request_id":"keepalive_usage","response":{"rate_limits_available":true,"session":{"total_cost_usd":0,"model_usage":{}},"rate_limits":{"five_hour":{"utilization":4,"resets_at":"2027-01-01T00:00:00Z"}}}}}"#
        } else {
            reply = "OK"
        }
        try? Data(reply.utf8).write(to: URL(fileURLWithPath: call.stdoutPath))
        return (0, false)
    }
}

extension TestSuite {
    func testCageClient() async {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("KeepAliveBarTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("state/cage", isDirectory: true)
        let scratch = base.appendingPathComponent("tmp", isDirectory: true)
        try! fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        let recorder = CageRecorder()
        var client = CageClient()
        client.workdirs = CageWorkdirs(root: root)
        client.scratchRoot = scratch
        client.binary = { "/usr/bin/true" }
        client.runner = { recorder.run($0) }

        _ = try? await client.usage("a")
        _ = try? await client.usage("a")
        _ = try? await client.loginExpiry("a")
        try? await client.send("a")
        _ = try? await client.usage("b")
        let rows = try? await client.accounts()
        let state = try? await client.environment()
        let calls = recorder.invocations
        check(calls.count == 7 && rows?.map(\.id) == ["a"] && state == CageEnvironment(ready: true, reason: nil),
              "the fake runner answers every Cage command")
        let accountA = root.appendingPathComponent("account-a").path
        let accountB = root.appendingPathComponent("account-b").path
        let management = root.appendingPathComponent("agent").path
        check(calls.prefix(4).allSatisfy { $0.workingDirectory == accountA },
              "every command of one account runs from that account's single fixed folder")
        check(calls[4].workingDirectory == accountB && accountA != accountB,
              "each account has its own folder, so accounts never share a working directory")
        check(calls.suffix(2).allSatisfy { $0.workingDirectory == management },
              "management commands use their own stable folder, apart from the account folders")
        check(Set(calls.map(\.workingDirectory)).count == 3, "seven calls touch only three stable folders")
        check(calls.allSatisfy { !$0.workingDirectory.contains(" ") && $0.workingDirectory.hasPrefix(root.path + "/") },
              "working folders stay under the root and avoid spaces, which Cage refuses to share")
        check(recorder.dirty.isEmpty, "a working folder is empty whenever a command starts")
        check([accountA, accountB, management].allSatisfy {
            ((try? fm.contentsOfDirectory(atPath: $0)) ?? ["<missing>"]).isEmpty
        }, "the folders are kept but emptied again after each command")
        check(calls.allSatisfy { !$0.stdoutPath.hasPrefix(root.path) && !$0.stderrPath.hasPrefix(root.path)
                                 && !($0.stdinPath ?? "").hasPrefix(root.path) },
              "input and output files never live in a shared folder")
        check(((try? fm.contentsOfDirectory(atPath: scratch.path)) ?? ["<missing>"]).isEmpty,
              "per-call scratch files are removed after every command")
        let modes = [root.path, accountA].compactMap {
            (try? fm.attributesOfItem(atPath: $0)[.posixPermissions] as? NSNumber)?.intValue
        }
        check(modes == [0o700, 0o700], "the working folders are private to the user")

        let odd = CageWorkdirs.folderName(account: "x y/../z")
        check(odd.hasPrefix("account-h") && !odd.contains("/") && !odd.contains(" ") && !odd.contains("."),
              "an account id that is not a plain name maps to a hashed folder name")
        check(CageWorkdirs.folderName(account: "x y/../z") == odd && CageWorkdirs.folderName(account: "x y/../w") != odd,
              "hashed folder names are stable per account and distinct between accounts")

        // A planted symbolic link is refused instead of followed, so emptying never reaches its target.
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try! fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try! Data("keep".utf8).write(to: outside.appendingPathComponent("file"))
        try! fm.createSymbolicLink(at: root.appendingPathComponent("account-evil"), withDestinationURL: outside)
        recorder.reset()
        let refused: Bool
        do { _ = try await client.usage("evil"); refused = false } catch { refused = true }
        check(refused && recorder.invocations.isEmpty && fm.fileExists(atPath: outside.appendingPathComponent("file").path),
              "a symbolic link in place of an account folder stops the command and is not emptied")

        // One Cage command at a time, even when two accounts are queried together.
        recorder.reset()
        recorder.delay = 200_000
        let shared = client
        async let first: UsageResponse? = try? shared.usage("a")
        async let second: UsageResponse? = try? shared.usage("b")
        _ = await (first, second)
        recorder.delay = 0
        check(recorder.invocations.count == 2 && recorder.maxConcurrent == 1, "Cage commands never overlap")

        recorder.timeOut = true
        var timeoutError: CageError?
        do { _ = try await client.usage("a") } catch { timeoutError = error as? CageError }
        recorder.timeOut = false
        check(timeoutError == .command("Cage 调用超时") && timeoutError?.mayIndicateEnvironmentFault == true,
              "a timed-out command counts as a possible environment fault")
        check(CageError.invalidUsage.mayIndicateEnvironmentFault == false
              && CageError.environment("x").mayIndicateEnvironmentFault == false,
              "parse failures and skipped commands do not trip the environment check")

        // Scratch folders of interrupted calls (and of v1.3.0) are swept once they are old.
        let old = scratch.appendingPathComponent(CageClient.scratchPrefix + "old")
        let fresh = scratch.appendingPathComponent(CageClient.scratchPrefix + "fresh")
        let foreign = scratch.appendingPathComponent("Other-old")
        for dir in [old, fresh, foreign] { try! fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        for dir in [old, foreign] {
            try! fm.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: dir.path)
        }
        CageClient.removeStaleScratch(in: scratch)
        check(!fm.fileExists(atPath: old.path) && fm.fileExists(atPath: fresh.path) && fm.fileExists(atPath: foreign.path),
              "only old KeepAliveCage scratch folders are swept")

        let throttle = Throttle(interval: 3600)
        let t0 = Date()
        check(throttle.claim(now: t0) && !throttle.claim(now: t0.addingTimeInterval(1800))
              && throttle.claim(now: t0.addingTimeInterval(3601)), "the scratch sweep runs at once, then at most hourly")

        testCageEnvironmentParsing()
        testProcessGroupTimeout(base)
    }

    private func testCageEnvironmentParsing() {
        func parse(_ body: String) -> CageEnvironment { CageClient.parseEnvironment(Data(body.utf8)) }
        check(parse(#"{"status":"completed","data":{"ready":true,"network_open":true,"network_paused":false}}"#).ready,
              "a ready environment with open network allows account commands")
        let closed = parse(#"{"status":"completed","data":{"ready":true,"network_open":false,"network_error":"联网检查未通过"}}"#)
        check(!closed.ready && closed.reason == "联网检查未通过", "a closed network gate holds account commands with Cage's reason")
        check(!parse(#"{"status":"completed","data":{"ready":true,"network_open":true,"network_paused":true}}"#).ready,
              "a paused network holds account commands")
        check(!parse(#"{"status":"completed","data":{"ready":false}}"#).ready, "an environment that is not ready holds commands")
        check(!parse(#"{"status":"completed","data":{"ready":true,"account_locked":true}}"#).ready,
              "a locked Cage account (no network fields) holds commands")
        check(!parse("not json").ready, "an unreadable status holds commands")
    }

    // Timeout ends the command's whole process group, including what it started in the background.
    private func testProcessGroupTimeout(_ base: URL) {
        let pidFile = base.appendingPathComponent("background.pid")
        let output = base.appendingPathComponent("group.out")
        let start = Date()
        let result = Shell.runDisclaimedToFile("/bin/sh", ["-c", "sleep 30 & echo $! > '\(pidFile.path)'; wait"],
                                               env: ["PATH": "/usr/bin:/bin"], cwd: base.path,
                                               stdoutPath: output.path, timeout: 0.6,
                                               processGroup: true, terminationGrace: 1)
        let background = (try? String(contentsOf: pidFile, encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        var gone = false
        for _ in 0..<30 {
            if let background, kill(background, 0) != 0 { gone = true; break }
            usleep(100_000)
        }
        check(result.timedOut && Date().timeIntervalSince(start) < 5 && background != nil && gone,
              "a timeout terminates the command together with its background children")
        check(Shell.trackedGroupCount == 0, "finished commands leave no tracked process group behind")

        // Even if this process ignored SIGTERM, the child gets the default action back, so the timeout's
        // SIGTERM ends it at once instead of waiting for the SIGKILL after the grace period.
        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        let ignoredStart = Date()
        let ignored = Shell.runDisclaimedToFile("/bin/sleep", ["30"], env: [:], cwd: base.path,
                                                stdoutPath: output.path, timeout: 0.3,
                                                processGroup: true, terminationGrace: 4)
        check(ignored.timedOut && Date().timeIntervalSince(ignoredStart) < 2,
              "a child restores SIGTERM's default action and stops on the first SIGTERM")
    }
}
