import Foundation
import CryptoKit

// One row of Cage's account list. Only identity and sign-in state are read from Cage;
// usage never comes from Cage's own quota cache (see CageServing.usage).
struct CageAccount: Decodable, Identifiable, Equatable {
    let id: String
    let number: Int?
    let name: String?
    let label: String?
    let status: String?

    var title: String {
        let prefix = number.map { String(format: "#%02d ", $0) } ?? ""
        return prefix + ([label, name].compactMap { $0 }.first { !$0.isEmpty } ?? id)
    }
    var shortName: String { number.map { String(format: "#%02d", $0) } ?? String(id.prefix(6)) }
    var ready: Bool { status == "ready" }
}

enum CageError: LocalizedError, Equatable {
    case unavailable, invalidReply, invalidUsage, noSubscriptionUsage, unexpectedInference, command(String)
    // Cage reported that its environment or network is not ready; the account command was not run.
    case environment(String)
    // The fixed working folder failed its safety check; nothing was run and nothing was deleted.
    case workdir(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: return "未找到 Cage"
        case .invalidReply: return "Cage 返回的账号列表无效"
        case .invalidUsage: return "Claude Code 未返回额度数据"
        case .noSubscriptionUsage: return "该账号没有订阅额度数据"
        case .unexpectedInference: return "额度查询意外产生了模型调用，已丢弃结果"
        case let .command(reason): return reason
        case let .environment(reason): return reason
        case let .workdir(reason): return reason
        }
    }
}

// Cage's own readiness, from the read-only `cage agent call status`.
struct CageEnvironment: Equatable {
    let ready: Bool
    let reason: String?   // why account commands should wait; nil when ready
}

protocol CageServing {
    // Read-only account list: which accounts exist and whether they are signed in.
    func accounts() async throws -> [CageAccount]
    // Read-only readiness check. Management command: it never shares a folder and never enters an account.
    func environment() async throws -> CageEnvironment
    // The account's own Claude Code reads /api/oauth/usage inside that account's Cage environment.
    func usage(_ id: String) async throws -> UsageResponse
    func loginExpiry(_ id: String) async throws -> Date?
    func send(_ id: String) async throws
}

// `cage account run` is a Cage project command: Cage shares the caller's working directory into the VM,
// records it in its project list (~/.claude-cage/projects.json) and keeps an sshfs mount, with an SSH
// connection of its own, for as long as the environment runs. v1.3.0 ran every call from a new temporary
// directory: each call left one more share behind, and after about an hour the VM's SSH channel failed.
//
// Each account therefore has one fixed, empty directory that all of its commands reuse, so Cage holds at
// most one share per account and accounts never share a working directory. The directories are kept:
// deleting a shared folder would leave Cage with a registration that points nowhere. The path must not
// contain spaces, quotes, backslashes or control characters, which Cage refuses to share.
struct CageWorkdirs {
    let root: URL

    static var standard: CageWorkdirs {
        CageWorkdirs(root: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".local/state/keepalivebar/cage", isDirectory: true))
    }

    static func folderName(account id: String) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        if (1...64).contains(id.count), id.unicodeScalars.allSatisfy(plain.contains) { return "account-" + id }
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return "account-h" + digest.prefix(32)
    }

    func account(_ id: String) -> URL { root.appendingPathComponent(Self.folderName(account: id), isDirectory: true) }
    // Management commands (account list, status) do not share their folder; they still get a stable one.
    var management: URL { root.appendingPathComponent("agent", isDirectory: true) }

    // Before a command. The folder and the app's own folders above it (root and its parent) must be real
    // folders owned by this user: a symbolic link anywhere in them, which could redirect the folder somewhere
    // else, stops the command. The folder must be empty, since this app never puts anything in it. Content
    // that a command of ours left when it was interrupted (its marker is still there) is removed; anything
    // else is reported and left untouched. Then the marker is written and the command may run.
    func begin(_ dir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for folder in [root.deletingLastPathComponent(), root, dir] { try Self.verifyOwned(folder) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let marker = marker(for: dir)
        let items = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])
        if !items.isEmpty {
            guard fm.fileExists(atPath: marker.path) else {
                throw CageError.workdir("Cage 工作目录里有不明文件，已停止调用且未删除，请检查：\(dir.path)")
            }
            for item in items { try fm.removeItem(at: item) }   // removes links themselves, never their targets
        }
        try Data().write(to: marker)
    }

    // After a command. The folder was empty when it started, so everything in it now came from the command.
    // The marker goes only once the folder is empty again, so a failed cleanup is retried by the next begin.
    func finish(_ dir: URL) {
        let fm = FileManager.default
        guard (try? Self.verifyOwned(dir)) != nil,
              let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) else { return }
        for item in items { try? fm.removeItem(at: item) }
        if ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? ["?"]).isEmpty {
            try? fm.removeItem(at: marker(for: dir))
        }
    }

    // Kept in the root, which is never a working folder and so never shared into the VM.
    private func marker(for dir: URL) -> URL {
        root.appendingPathComponent("." + dir.lastPathComponent + ".running")
    }

    // lstat semantics: a symbolic link is reported as a link, never followed.
    private static func verifyOwned(_ folder: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw CageError.workdir("Cage 工作目录不是本用户的普通文件夹（可能被替换成了链接），已停止调用：\(folder.path)")
        }
    }
}

// Everything one Cage process needs. Tests replace the runner and check what would be executed.
struct CageInvocation {
    let binary: String
    let arguments: [String]
    let environment: [String: String]
    let workingDirectory: String
    let stdinPath: String?
    let stdoutPath: String
    let stderrPath: String
    let timeout: TimeInterval
}

// One Cage command at a time across all accounts: Cage serializes environment operations behind its own
// lock, so overlapping calls only queue inside Cage and stretch its operation lock.
actor CageCommandGate {
    static let shared = CageCommandGate()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

// Cage is used only as the door into an account's environment. `cage account run <id>` enters that
// account's network namespace (its own exit node and time zone) and its CLAUDE_CONFIG_DIR, then
// runs Claude Code there. Credentials stay in the VM and every request leaves through the
// account's own route; this app never reads a Cage token or sends a Cage account's request itself.
struct CageClient: CageServing {
    typealias Runner = @Sendable (CageInvocation) -> (code: Int32, timedOut: Bool)

    struct Roster: Decodable { let accounts: [CageAccount] }
    struct Reply: Decodable {
        struct Failure: Decodable { let code: String }
        let status: String
        let data: Roster?
        let error: Failure?
    }

    static let usageRequestID = "keepalive_usage"
    // Per-call input and output files live here, outside the shared folders, and are removed afterwards.
    static let scratchPrefix = "KeepAliveCage-"
    // Claude Code's structured /usage request: a control message only, no prompt and no inference.
    static var usageRequest: Data {
        let request: [String: Any] = ["type": "control_request", "request_id": usageRequestID,
                                      "request": ["subtype": "get_usage", "skip_behaviors": true]]
        return (try! JSONSerialization.data(withJSONObject: request)) + Data("\n".utf8)
    }

    var workdirs = CageWorkdirs.standard
    var scratchRoot = FileManager.default.temporaryDirectory
    var binary: @Sendable () -> String? = { CageClient.installedBinary() }
    var runner: Runner = CageClient.spawn

    // 找到后按真实路径调用：~/.local/bin/cage 是指向 App 内可执行文件的链接，而 cage 按自身路径找同目录的
    // 代理核心 mihomo。经链接拉起的 Cage 后台服务找不到它，之后每次启动环境都会失败。
    static func installedBinary(candidates: [String] = [NSHomeDirectory() + "/.local/bin/cage",
                                                        "/Applications/Cage.app/Contents/Resources/cage"]) -> String? {
        candidates.first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    }

    // Own process group: a timeout sends SIGTERM to cage and anything it started, so cage can close the
    // session in the VM, and SIGKILL follows only if it does not exit. Quitting the app ends it the same way.
    static let spawn: Runner = { call in
        Shell.runDisclaimedToFile(call.binary, call.arguments, env: call.environment, cwd: call.workingDirectory,
                                  stdoutPath: call.stdoutPath, timeout: call.timeout, stdinPath: call.stdinPath,
                                  stderrPath: call.stderrPath, processGroup: true)
    }

    // Scratch folders left by calls interrupted when the app quit, and by v1.3.0, which ran Cage inside them.
    // Swept on the first call and then at most hourly. Ten minutes is well past the longest command plus
    // its termination grace.
    static func removeStaleScratch(in directory: URL, olderThan age: TimeInterval = 600, now: Date = Date()) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        for item in items where item.lastPathComponent.hasPrefix(scratchPrefix) {
            let modified = (try? item.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > age { try? fm.removeItem(at: item) }
        }
    }

    private static let sweepThrottle = Throttle(interval: 3600)

    private enum Place { case management, account(String) }

    // Use argument arrays and a fixed, empty working directory. Never inherit a host API key.
    private func run(_ args: [String], in place: Place, input: Data? = nil,
                     timeout: TimeInterval = 45) async throws -> Data {
        await CageCommandGate.shared.enter()
        do {
            let data = try await execute(args, in: place, input: input, timeout: timeout)
            await CageCommandGate.shared.leave()
            return data
        } catch {
            await CageCommandGate.shared.leave()
            throw error
        }
    }

    private func execute(_ args: [String], in place: Place, input: Data?, timeout: TimeInterval) async throws -> Data {
        let workdirs = workdirs, scratchRoot = scratchRoot, binary = binary, runner = runner
        return try await Task.detached {
            if Self.sweepThrottle.claim() { Self.removeStaleScratch(in: scratchRoot) }
            guard let bin = binary() else { throw CageError.unavailable }
            let fm = FileManager.default
            let work: URL
            switch place {
            case .management: work = workdirs.management
            case let .account(id): work = workdirs.account(id)
            }
            try workdirs.begin(work)
            defer { workdirs.finish(work) }   // leave the shared folder empty again
            let scratch = scratchRoot.appendingPathComponent(Self.scratchPrefix + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: scratch) }
            let output = scratch.appendingPathComponent("output")
            let errors = scratch.appendingPathComponent("errors")
            var inputPath: String?
            if let input {
                let url = scratch.appendingPathComponent("input")
                try input.write(to: url)
                inputPath = url.path
            }
            let env = ProcessInfo.processInfo.environment.filter {
                ["HOME", "PATH", "TMPDIR", "LANG", "CLAUDE_CAGE_CONFIG"].contains($0.key)
            }
            let r = runner(CageInvocation(binary: bin, arguments: args, environment: env, workingDirectory: work.path,
                                          stdinPath: inputPath, stdoutPath: output.path, stderrPath: errors.path,
                                          timeout: timeout))
            if r.timedOut { throw CageError.command("Cage 调用超时") }
            let data = (try? Data(contentsOf: output)) ?? Data()
            guard r.code == 0 else {
                if let code = (try? JSONDecoder().decode(Reply.self, from: data))?.error?.code {
                    throw CageError.command("Cage " + code)
                }
                let detail = String(decoding: (try? Data(contentsOf: errors)) ?? Data(), as: UTF8.self)
                    .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty }.map { "：" + String($0.prefix(120)) } ?? ""
                throw CageError.command("Cage 命令退出码 \(r.code)\(detail)")
            }
            return data
        }.value
    }

    func accounts() async throws -> [CageAccount] {
        let data = try await run(["agent", "call", "claude-accounts.get"], in: .management, timeout: 20)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard reply.status == "completed", let rows = reply.data?.accounts,
              rows.allSatisfy({ !$0.id.isEmpty }), Set(rows.map(\.id)).count == rows.count else {
            throw CageError.invalidReply
        }
        return rows
    }

    func environment() async throws -> CageEnvironment {
        Self.parseEnvironment(try await run(["agent", "call", "status"], in: .management, timeout: 20))
    }

    // Account commands need a ready environment with its network gate open. A locked Cage account
    // returns only readiness, without network fields, and is treated as not ready.
    static func parseEnvironment(_ data: Data) -> CageEnvironment {
        struct Status: Decodable {
            struct Body: Decodable {
                let ready: Bool?
                let network_open: Bool?
                let network_paused: Bool?
                let network_error: String?
            }
            let status: String
            let data: Body?
        }
        guard let reply = try? JSONDecoder().decode(Status.self, from: data), reply.status == "completed",
              let body = reply.data else {
            return CageEnvironment(ready: false, reason: "无法读取 Cage 环境状态")
        }
        if body.ready != true { return CageEnvironment(ready: false, reason: "Cage 环境未就绪") }
        if body.network_paused == true { return CageEnvironment(ready: false, reason: "Cage 外网已暂停") }
        guard body.network_open == true else {
            let detail = body.network_error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return CageEnvironment(ready: false, reason: detail.isEmpty ? "Cage 外网尚未放行" : String(detail.prefix(120)))
        }
        return CageEnvironment(ready: true, reason: nil)
    }

    func usage(_ id: String) async throws -> UsageResponse {
        let data = try await run(["account", "run", id, "--", "-p", "--input-format", "stream-json",
                                  "--output-format", "stream-json", "--verbose", "--no-session-persistence",
                                  "--strict-mcp-config", "--tools", "", "--setting-sources", "user",
                                  "--settings", #"{"disableAllHooks":true}"#],
                                 in: .account(id), input: Self.usageRequest, timeout: 60)
        return try Self.parseUsage(data)
    }

    // The stream must hold the successful control response and no conversation. Its rate_limits
    // object is the /api/oauth/usage body, so the local UsageResponse decodes it unchanged.
    static func parseUsage(_ data: Data) throws -> UsageResponse {
        var report: [String: Any]?
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let message = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            let type = message["type"] as? String
            if type == "user" || type == "assistant" { throw CageError.unexpectedInference }
            if type == "result", (message["num_turns"] as? Int ?? 0) != 0 { throw CageError.unexpectedInference }
            guard type == "control_response", let response = message["response"] as? [String: Any],
                  response["request_id"] as? String == usageRequestID else { continue }
            guard report == nil, response["subtype"] as? String == "success",
                  let body = response["response"] as? [String: Any] else { throw CageError.invalidUsage }
            report = body
        }
        guard let report else { throw CageError.invalidUsage }
        if let session = report["session"] as? [String: Any] {
            let cost = (session["total_cost_usd"] as? NSNumber)?.doubleValue ?? 0
            let models = session["model_usage"] as? [String: Any] ?? [:]
            guard cost == 0, models.isEmpty else { throw CageError.unexpectedInference }
        }
        guard report["rate_limits_available"] as? Bool == true else { throw CageError.noSubscriptionUsage }
        guard let limits = report["rate_limits"] as? [String: Any] else { throw CageError.invalidUsage }
        return try JSONDecoder().decode(UsageResponse.self, from: JSONSerialization.data(withJSONObject: limits))
    }

    func loginExpiry(_ id: String) async throws -> Date? {
        struct Auth: Decodable { let loginExpiresAt: String? }
        let data = try await run(["account", "run", id, "--", "auth", "status"], in: .account(id))
        return parseISO(try JSONDecoder().decode(Auth.self, from: data).loginExpiresAt)
    }

    // Same request as the local CLI keepalive (one Haiku "Reply OK"), run in the account's environment.
    func send(_ id: String) async throws {
        _ = try await run(["account", "run", id, "--", "-p", "Reply OK", "--model",
                           "claude-haiku-4-5-20251001", "--tools", "", "--strict-mcp-config",
                           "--system-prompt", "Reply OK.", "--no-session-persistence"],
                          in: .account(id), timeout: 120)
    }
}

// Thread-safe "at most once per interval" gate for housekeeping: the first caller runs it right away,
// later callers only after the interval has passed.
final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: TimeInterval
    private var last: Date?

    init(interval: TimeInterval) { self.interval = interval }

    func claim(now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let last, now.timeIntervalSince(last) < interval { return false }
        last = now
        return true
    }
}
