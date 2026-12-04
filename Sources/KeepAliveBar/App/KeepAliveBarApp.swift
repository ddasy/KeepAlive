import SwiftUI
import AppKit

// AppDelegate：启动后开始监视菜单栏图标上的悬停；退出时结束仍在运行的外部命令（如 Cage 账号命令）：
// 先 SIGTERM 让它们收尾，最多等 3 秒，仍未退出的强制结束，不留孤儿进程继续占用 Cage 虚拟机里的会话。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { HoverSnapshot.shared.start(store: Store.shared) }
        // build-app.sh / pkill 用 SIGTERM 结束旧实例，默认处理会直接退出、来不及收尾。
        // 装一个空处理函数接住它，由下面的 DispatchSource 收尾。不能用 SIG_IGN：忽略状态会被
        // posix_spawn 出来的子进程（claude / codex / agy / cage）继承，它们就再也收不到 SIGTERM；
        // 被捕获的信号在子进程 exec 时自动恢复默认处理。
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            Shell.terminateTrackedGroups()
            exit(0)
        }
        source.resume()
        terminationSignal = source
    }

    func applicationWillTerminate(_ notification: Notification) {
        Shell.terminateTrackedGroups()
    }
}

// MARK: - App 入口（菜单栏）
@main
struct KeepAliveBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = Store.shared

    var body: some Scene {
        MenuBarExtra {
            ContentView().environmentObject(store)
        } label: {
            // 图标、时钟与倒计时合成成一张图交出去：MenuBarExtra 的 label 只渲染第一个 Image，
            // 分成两个 Image 时倒计时会被整段丢掉（见 MenuBarCountdown 的注释）。
            if let label = store.menuBarImage {
                Image(nsImage: label)
            } else {
                // 没有图标资源、又隐藏了倒计时：状态项宽度会变 0 就点不到了，兜个占位符
                Text("◷")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
