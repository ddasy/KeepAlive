import Foundation
import Darwin

// MARK: - 外部命令执行
enum Shell {
    static func run(_ launch: String, _ args: [String], env: [String: String]) -> (out: String, code: Int32) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch)
        p.arguments = args
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return ("launch error: \(error)", -1) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "", p.terminationStatus)
    }

    // 私有 API responsibility_spawnattrs_setdisclaim：让 spawn 出来的子进程“自负 TCC/钥匙串责任”，
    // 不再把访问算到本 App（ad-hoc 临时签名、macOS 认不出稳定身份 → 只给“允许”不给“始终允许”，每次都弹）头上。
    // 用 dlsym 运行时取符号：取不到就退化成普通 spawn（功能不受影响，只是可能仍弹框）。
    private typealias DisclaimFn = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    private static let setDisclaim: DisclaimFn? = {
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), "responsibility_spawnattrs_setdisclaim") else { return nil }
        return unsafeBitCast(sym, to: DisclaimFn.self)
    }()

    // 与 run 等价，但子进程“脱钩”——钥匙串/TCC 责任落到稳定的系统身份而非本 App。
    // 用于保活的 claude -p：避免因本 App 是 ad-hoc 签名而每次弹“允许访问钥匙串”框。
    static func runDisclaimed(_ launch: String, _ args: [String], env: [String: String]) -> (out: String, code: Int32) {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        _ = setDisclaim?(&attr, 1)                       // 关键：子进程自负钥匙串责任（取不到符号则跳过）

        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }

        var fds = [Int32](repeating: 0, count: 2)
        guard pipe(&fds) == 0 else { return ("pipe() failed", -1) }
        let readFD = fds[0], writeFD = fds[1]
        posix_spawn_file_actions_adddup2(&fa, writeFD, 1)  // 子进程 stdout → 管道
        posix_spawn_file_actions_adddup2(&fa, writeFD, 2)  // 子进程 stderr → 管道
        posix_spawn_file_actions_addclose(&fa, readFD)
        posix_spawn_file_actions_addclose(&fa, writeFD)

        var cArgs: [UnsafeMutablePointer<CChar>?] = ([launch] + args).map { strdup($0) }
        cArgs.append(nil)
        var cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { for p in cArgs where p != nil { free(p) }; for p in cEnv where p != nil { free(p) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, launch, &fa, &attr, cArgs, cEnv)
        close(writeFD)                                   // 父进程关写端 → 子进程退出后读到 EOF
        if rc != 0 { close(readFD); return ("posix_spawn failed (rc=\(rc))", -1) }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(readFD, &buf, buf.count)
            if n > 0 { out.append(buf, count: n) } else { break }   // 0=EOF, <0=错误 → 结束
        }
        close(readFD)

        var status: Int32 = 0
        waitpid(pid, &status, 0)
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1   // WIFEXITED ? WEXITSTATUS : 异常
        return (String(data: out, encoding: .utf8) ?? "", code)
    }

    // processGroup 模式下正在运行的子进程组（组号 = 子进程 pid）。App 退出时由 terminateTrackedGroups 结束，
    // 不留下孤儿进程继续占用外部环境（如 Cage 虚拟机里的会话）。
    private static let trackedLock = NSLock()
    nonisolated(unsafe) private static var trackedGroups: Set<pid_t> = []

    static var trackedGroupCount: Int {
        trackedLock.lock(); defer { trackedLock.unlock() }
        return trackedGroups.count
    }

    private static func track(_ group: pid_t, _ on: Bool) {
        trackedLock.lock(); defer { trackedLock.unlock() }
        if on { trackedGroups.insert(group) } else { trackedGroups.remove(group) }
    }

    // 退出前调用，与超时同一套收尾：先给每个仍在运行的子进程组发 SIGTERM，让 CLI 自己收尾（取消远端会话）；
    // 最多等 grace 秒，届时仍有成员的组整组 SIGKILL，不留后台进程。没有在运行的命令时立即返回。
    static func terminateTrackedGroups(grace: TimeInterval = 3) {
        trackedLock.lock()
        let groups = trackedGroups
        trackedLock.unlock()
        guard !groups.isEmpty else { return }
        for group in groups { kill(-group, SIGTERM) }
        let deadline = Date().addingTimeInterval(grace)
        func alive(_ group: pid_t) -> Bool { kill(-group, 0) == 0 }
        while Date() < deadline, groups.contains(where: alive) { usleep(50_000) }
        for group in groups where alive(group) { kill(-group, SIGKILL) }
    }

    // 只读查询用：子进程同样“脱钩”钥匙串责任，stdout 写进文件，并在 cwd 下运行。
    // stdin/stderr 默认接 /dev/null；需要输入或诊断时分别改为读、写指定文件。
    // 不用管道：CLI 若拉起继承 stdout 的后台进程，管道永远等不到 EOF；这里只等主进程退出。
    // 超时后 SIGKILL 主进程，返回 timedOut=true。
    // processGroup=true：子进程自成一个进程组并登记，超时先对整组发 SIGTERM，terminationGrace 秒后仍未退出
    // 再整组 SIGKILL，连同它拉起的子进程一起结束。
    static func runDisclaimedToFile(_ launch: String, _ args: [String], env: [String: String],
                                    cwd: String, stdoutPath: String,
                                    timeout: TimeInterval, stdinPath: String? = nil,
                                    stderrPath: String? = nil, processGroup: Bool = false,
                                    terminationGrace: TimeInterval = 5) -> (code: Int32, timedOut: Bool) {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        _ = setDisclaim?(&attr, 1)
        if processGroup {
            // 自成进程组；SIGTERM/SIGINT/SIGHUP 恢复默认处理，确保超时或退出时的 SIGTERM 能让它收尾退出。
            var defaults = sigset_t()
            sigemptyset(&defaults)
            for sig in [SIGTERM, SIGINT, SIGHUP] { sigaddset(&defaults, sig) }
            posix_spawnattr_setsigdefault(&attr, &defaults)
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF))
            posix_spawnattr_setpgroup(&attr, 0)
        }

        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_addopen(&fa, 0, stdinPath ?? "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fa, 1, stdoutPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if let stderrPath {
            posix_spawn_file_actions_addopen(&fa, 2, stderrPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        } else {
            posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        }
        posix_spawn_file_actions_addchdir_np(&fa, cwd)

        var cArgs: [UnsafeMutablePointer<CChar>?] = ([launch] + args).map { strdup($0) }
        cArgs.append(nil)
        var cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { for p in cArgs where p != nil { free(p) }; for p in cEnv where p != nil { free(p) } }

        var pid: pid_t = 0
        guard posix_spawn(&pid, launch, &fa, &attr, cArgs, cEnv) == 0 else { return (-1, false) }
        if processGroup { track(pid, true) }
        defer { if processGroup { track(pid, false) } }

        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) == 0 {
            if Date() >= deadline {
                guard processGroup else {
                    kill(pid, SIGKILL)
                    waitpid(pid, &status, 0)
                    return (-1, true)
                }
                kill(-pid, SIGTERM)
                let hardDeadline = Date().addingTimeInterval(terminationGrace)
                while waitpid(pid, &status, WNOHANG) == 0 {
                    if Date() >= hardDeadline {
                        kill(-pid, SIGKILL)
                        waitpid(pid, &status, 0)
                        break
                    }
                    usleep(100_000)
                }
                kill(-pid, SIGKILL)   // 主进程已退出时清掉组内残留的子进程；组已空则无效果
                return (-1, true)
            }
            usleep(200_000)
        }
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
        return (code, false)
    }
}
