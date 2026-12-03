import Foundation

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
    var errorDescription: String? {
        switch self {
        case .unavailable: return "未找到 Cage"
        case .invalidReply: return "Cage 返回的账号列表无效"
        case .invalidUsage: return "Claude Code 未返回额度数据"
        case .noSubscriptionUsage: return "该账号没有订阅额度数据"
        case .unexpectedInference: return "额度查询意外产生了模型调用，已丢弃结果"
        case let .command(reason): return reason
        }
    }
}

protocol CageServing {
    // Read-only account list: which accounts exist and whether they are signed in.
    func accounts() async throws -> [CageAccount]
    // The account's own Claude Code reads /api/oauth/usage inside that account's Cage environment.
    func usage(_ id: String) async throws -> UsageResponse
    func loginExpiry(_ id: String) async throws -> Date?
    func send(_ id: String) async throws
}

// Cage is used only as the door into an account's environment. `cage account run <id>` enters that
// account's network namespace (its own exit node and time zone) and its CLAUDE_CONFIG_DIR, then
// runs Claude Code there. Credentials stay in the VM and every request leaves through the
// account's own route; this app never reads a Cage token or sends a Cage account's request itself.
struct CageClient: CageServing {
    struct Roster: Decodable { let accounts: [CageAccount] }
    struct Reply: Decodable {
        struct Failure: Decodable { let code: String }
        let status: String
        let data: Roster?
        let error: Failure?
    }

    static let usageRequestID = "keepalive_usage"
    // Claude Code's structured /usage request: a control message only, no prompt and no inference.
    static var usageRequest: Data {
        let request: [String: Any] = ["type": "control_request", "request_id": usageRequestID,
                                      "request": ["subtype": "get_usage", "skip_behaviors": true]]
        return (try! JSONSerialization.data(withJSONObject: request)) + Data("\n".utf8)
    }

    // Use argument arrays and an empty working directory. Never share the project or inherit a host API key.
    private func run(_ args: [String], input: Data? = nil, timeout: TimeInterval = 45) async throws -> Data {
        try await Task.detached {
            let fm = FileManager.default
            let candidates = [NSHomeDirectory() + "/.local/bin/cage", "/Applications/Cage.app/Contents/Resources/cage"]
            guard let bin = candidates.first(where: fm.isExecutableFile(atPath:)) else { throw CageError.unavailable }
            let dir = fm.temporaryDirectory.appendingPathComponent("KeepAliveCage-" + UUID().uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: dir) }
            let output = dir.appendingPathComponent("output")
            let errors = dir.appendingPathComponent("errors")
            var inputPath: String?
            if let input {
                let url = dir.appendingPathComponent("input")
                try input.write(to: url)
                inputPath = url.path
            }
            let env = ProcessInfo.processInfo.environment.filter {
                ["HOME", "PATH", "TMPDIR", "LANG", "CLAUDE_CAGE_CONFIG"].contains($0.key)
            }
            let work = dir.appendingPathComponent("work")
            try fm.createDirectory(at: work, withIntermediateDirectories: false)
            let r = Shell.runDisclaimedToFile(bin, args, env: env, cwd: work.path, stdoutPath: output.path,
                                               timeout: timeout, stdinPath: inputPath, stderrPath: errors.path)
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
        let data = try await run(["agent", "call", "claude-accounts.get"], timeout: 20)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard reply.status == "completed", let rows = reply.data?.accounts,
              rows.allSatisfy({ !$0.id.isEmpty }), Set(rows.map(\.id)).count == rows.count else {
            throw CageError.invalidReply
        }
        return rows
    }

    func usage(_ id: String) async throws -> UsageResponse {
        let data = try await run(["account", "run", id, "--", "-p", "--input-format", "stream-json",
                                  "--output-format", "stream-json", "--verbose", "--no-session-persistence",
                                  "--strict-mcp-config", "--tools", "", "--setting-sources", "user",
                                  "--settings", #"{"disableAllHooks":true}"#],
                                 input: Self.usageRequest, timeout: 60)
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
        let data = try await run(["account", "run", id, "--", "auth", "status"])
        return parseISO(try JSONDecoder().decode(Auth.self, from: data).loginExpiresAt)
    }

    // Same request as the local CLI keepalive (one Haiku "Reply OK"), run in the account's environment.
    func send(_ id: String) async throws {
        _ = try await run(["account", "run", id, "--", "-p", "Reply OK", "--model",
                           "claude-haiku-4-5-20251001", "--tools", "", "--strict-mcp-config",
                           "--system-prompt", "Reply OK.", "--no-session-persistence"], timeout: 120)
    }
}
