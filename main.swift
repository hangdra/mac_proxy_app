import Cocoa
import Darwin
import ServiceManagement

// MARK: - Configuration

let proxyHost = "127.0.0.1"
let proxyPort = 1080
let networksetupPath = "/usr/sbin/networksetup"
let scutilPath = "/usr/sbin/scutil"
let bypassDomains = [
    "localhost", "127.0.0.1", "::1", "*.local",
    "169.254.0.0/16", "10.0.0.0/8", "192.168.0.0/16", "172.16.0.0/12"
]

// MARK: - Small process helper

struct CommandResult {
    let status: Int32
    let output: String
}

@discardableResult
func runCommand(_ path: String, _ arguments: [String]) -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus,
                             output: String(data: data, encoding: .utf8) ?? "")
    } catch {
        return CommandResult(status: -1, output: error.localizedDescription)
    }
}

// MARK: - Reading / writing the system proxy

enum ProxyMode {
    case active     // HTTP + HTTPS -> 127.0.0.1:1080
    case other      // some proxy is on, but not our local mixed proxy
    case off
}

struct ProxySnapshot {
    let httpOn: Bool
    let httpsOn: Bool
    let host: String
    let port: String

    var mode: ProxyMode {
        if !httpOn && !httpsOn { return .off }
        if httpOn && httpsOn && host == proxyHost && port == String(proxyPort) {
            return .active
        }
        return .other
    }
}

func readProxySnapshot() -> ProxySnapshot {
    let out = runCommand(scutilPath, ["--proxy"]).output
    var values: [String: String] = [:]
    for rawLine in out.split(separator: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard let separator = line.range(of: " : ") else { continue }
        let key = String(line[..<separator.lowerBound]).trimmingCharacters(in: .whitespaces)
        let value = String(line[separator.upperBound...]).trimmingCharacters(in: .whitespaces)
        values[key] = value
    }
    return ProxySnapshot(
        httpOn: values["HTTPEnable"] == "1",
        httpsOn: values["HTTPSEnable"] == "1",
        host: values["HTTPProxy"] ?? values["HTTPSProxy"] ?? "",
        port: values["HTTPPort"] ?? values["HTTPSPort"] ?? ""
    )
}

func enabledNetworkServices() -> [String] {
    let result = runCommand(networksetupPath, ["-listallnetworkservices"])
    guard result.status == 0 else { return [] }
    let lines = result.output
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map { $0.trimmingCharacters(in: .whitespaces) }
    // 第一行是 "An asterisk (*) denotes that a network service is disabled."
    let services = lines.count > 1 ? Array(lines.dropFirst()) : lines
    return services.filter { !$0.isEmpty && !$0.hasPrefix("*") }
}

/// 开启或关闭所有已启用网络服务的 HTTP/HTTPS 代理。
/// `enable == true` 时统一指向本机 Proxy Console 的 mixed 端口。
func applySystemProxy(enable: Bool) -> (ok: Bool, detail: String) {
    let services = enabledNetworkServices()
    guard !services.isEmpty else {
        return (false, "无法读取网络服务列表（networksetup 返回空）。")
    }

    var failures: [String] = []
    for service in services {
        if enable {
            let steps: [[String]] = [
                ["-setwebproxy", service, proxyHost, String(proxyPort)],
                ["-setsecurewebproxy", service, proxyHost, String(proxyPort)],
                ["-setwebproxystate", service, "on"],
                ["-setsecurewebproxystate", service, "on"],
                ["-setproxybypassdomains", service] + bypassDomains
            ]
            for arguments in steps {
                let result = runCommand(networksetupPath, arguments)
                if result.status != 0 {
                    failures.append("\(service): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
                    break
                }
            }
        } else {
            for arguments in [
                ["-setwebproxystate", service, "off"],
                ["-setsecurewebproxystate", service, "off"]
            ] {
                let result = runCommand(networksetupPath, arguments)
                if result.status != 0 {
                    failures.append("\(service): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
                }
            }
        }
    }

    if !failures.isEmpty {
        return (false, failures.joined(separator: "\n"))
    }

    let after = readProxySnapshot().mode
    if enable && after != .active {
        return (false, "命令已执行，但系统代理状态没有变为 127.0.0.1:1080（当前：\(after)）。")
    }
    if !enable && after != .off {
        return (false, "命令已执行，但系统代理仍然处于开启状态。")
    }
    return (true, enable ? "系统代理已开启（127.0.0.1:1080）" : "系统代理已关闭")
}

// MARK: - Menu bar app

let codexBundleID = "com.openai.codex"
let codexProxyArguments = [
    "--proxy-server=http://127.0.0.1:1080",
    "--proxy-bypass-list=localhost;127.0.0.1;::1"
]
/// 新版 ChatGPT 的 app-server-host / durable WebSocket 走 Node 网络栈，
/// 不读 Chromium 的 --proxy-server。给它带上代理环境变量，并打开
/// NODE_USE_ENV_PROXY，否则账号、额度、工作区等信息会因直连超时而加载失败。
let codexProxyEnvironment = [
    "HTTP_PROXY": "http://127.0.0.1:1080",
    "HTTPS_PROXY": "http://127.0.0.1:1080",
    "ALL_PROXY": "socks5h://127.0.0.1:1080",
    "NO_PROXY": "localhost,127.0.0.1,::1",
    "NODE_USE_ENV_PROXY": "1"
]
let autoCodexProxyKey = "autoProxyCodex"
let debugLogPath = NSHomeDirectory() + "/Library/Logs/ProxyToggle.log"
/// 新版 ChatGPT 正常退出大约需要 6 秒；必须等旧进程真正消失后再启动，
/// 否则 LaunchServices 会把新请求合并到旧实例上并丢弃 --proxy-server 参数。
let codexTerminationTimeout: TimeInterval = 30
/// 防止“没带代理参数 -> 重启 -> 又没带参数”的无限循环。
let codexRestartWindow: TimeInterval = 120
let maxCodexRestartsPerWindow = 4
/// 退出超时通常说明 ChatGPT 自己弹了退出确认框（例如有未发送的评审意见）。
/// 不要反复重启同一个卡住的实例。
let codexTerminationTimeoutCooldown: TimeInterval = 300

func processIsRunning(_ pid: pid_t) -> Bool {
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

func debugLog(_ message: String) {
    let formatter = ISO8601DateFormatter()
    let line = "\(formatter.string(from: Date())) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if FileManager.default.fileExists(atPath: debugLogPath) {
        if let handle = FileHandle(forWritingAtPath: debugLogPath) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        }
    } else {
        try? data.write(to: URL(fileURLWithPath: debugLogPath))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var timer: Timer?
    var temporaryHint: (text: String, until: Date)?
    var isWorking = false
    var codexFixInFlight = false
    var codexRestartAttempts: [Date] = []
    var codexRestartLoopWarned = false
    var codexSkipPIDs: [pid_t: Date] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        if UserDefaults.standard.object(forKey: autoCodexProxyKey) == nil {
            UserDefaults.standard.set(true, forKey: autoCodexProxyKey)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
        }
        refreshDisplay()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshDisplay()
            self?.ensureCodexUsesProxy()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        // Codex 桌面 App 的 Electron 界面不读 ~/.codex/.env，只认系统代理。
        // 这里监听 ChatGPT/Codex 的启动：如果它没带 --proxy-server，就自动重启并挂上代理参数。
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(workspaceDidLaunchApplication(_:)),
            name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.ensureCodexUsesProxy()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func stateTitle() -> String {
        switch readProxySnapshot().mode {
        case .active: return "系统代理：已开启（127.0.0.1:1080）"
        case .other: return "系统代理：已开启（其他代理设置）"
        case .off: return "系统代理：已关闭"
        }
    }

    func refreshDisplay() {
        guard let button = statusItem?.button else { return }
        let mode = readProxySnapshot().mode
        let symbolName = mode == .off ? "network.slash" : "network"
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "系统代理")
            ?? NSImage(systemSymbolName: mode == .off ? "power.circle" : "globe",
                       accessibilityDescription: "系统代理")
        if let image {
            image.isTemplate = true
            button.image = image
        }
        switch mode {
        case .active:
            button.toolTip = "系统代理已开启：127.0.0.1:1080\n左键单击关闭，右键单击显示菜单"
            button.contentTintColor = NSColor.systemGreen
        case .other:
            button.toolTip = "系统代理已开启（其他代理设置）\n左键单击改为本机 127.0.0.1:1080，右键单击显示菜单"
            button.contentTintColor = NSColor.systemOrange
        case .off:
            button.toolTip = "系统代理已关闭\n左键单击开启：127.0.0.1:1080，右键单击显示菜单"
            button.contentTintColor = nil
        }
        if let hint = temporaryHint, hint.until > Date() {
            button.toolTip = hint.text + "\n" + (button.toolTip ?? "")
        }
    }

    func flashHint(_ text: String) {
        temporaryHint = (text, Date().addingTimeInterval(1.6))
        refreshDisplay()
    }

    func showError(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "切换系统代理失败"
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.runModal()
    }

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) ?? false) {
            showMenu(from: sender)
        } else {
            toggleProxy()
        }
    }

    func toggleProxy() {
        if isWorking { return }
        isWorking = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let wasOn = readProxySnapshot().mode == .active
            let result = applySystemProxy(enable: !wasOn)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isWorking = false
                self.flashHint(result.ok ? (!wasOn ? "已开启" : "已关闭") : "失败")
                if !result.ok { self.showError(result.detail) }
            }
        }
    }

    @objc func toggleFromMenu() {
        toggleProxy()
    }

    @objc func openConsole() {
        NSWorkspace.shared.open(URL(string: "http://127.0.0.1:8080/")!)
    }

    func loginItemIsEnabled() -> Bool {
        return SMAppService.mainApp.status == .enabled
    }

    @objc func toggleLoginItem() {
        do {
            if loginItemIsEnabled() {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showError("登录项设置失败：\(error.localizedDescription)")
        }
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }

    @objc func workspaceDidLaunchApplication(_ notification: Notification) {
        let launched = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            ?? notification.object as? NSRunningApplication
        guard let app = launched,
              app.bundleIdentifier == codexBundleID else { return }
        debugLog("didLaunchApplication pid=\(app.processIdentifier)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.ensureCodexUsesProxy()
        }
    }

    /// 如果 ChatGPT/Codex 正以没有 --proxy-server 的方式运行，自动重启它并带上参数。
    func ensureCodexUsesProxy() {
        guard UserDefaults.standard.bool(forKey: autoCodexProxyKey) else { return }
        guard !codexFixInFlight else { return }
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == codexBundleID && !$0.isTerminated && $0.isFinishedLaunching
        }
        let now = Date()
        codexSkipPIDs = codexSkipPIDs.filter {
            now.timeIntervalSince($0.value) < codexTerminationTimeoutCooldown && processIsRunning($0.key)
        }
        guard let app = running.first(where: {
            codexHasProxyArgument($0) == false && codexSkipPIDs[$0.processIdentifier] == nil
        }) else { return }
        guard canAttemptCodexRestart() else {
            if !codexRestartLoopWarned {
                codexRestartLoopWarned = true
                debugLog("restart loop guard: too many attempts in \(Int(codexRestartWindow))s, pausing")
                flashHint("自动代理暂停")
            }
            return
        }
        debugLog("ensure pid=\(app.processIdentifier) hasProxyArg=false")
        restartCodexWithProxy(app)
    }

    /// 返回 nil 表示进程已经退出或 ps 读取失败，不能据此判断“没带代理参数”。
    func codexHasProxyArgument(_ app: NSRunningApplication) -> Bool? {
        let result = runCommand("/bin/ps", ["-p", String(app.processIdentifier), "-o", "command="])
        guard result.status == 0 else { return nil }
        let command = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return nil }
        return command.contains("--proxy-server=")
    }

    func runningCodexWithProxyArgument() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == codexBundleID && !$0.isTerminated && codexHasProxyArgument($0) == true
        }
    }

    func canAttemptCodexRestart() -> Bool {
        let cutoff = Date().addingTimeInterval(-codexRestartWindow)
        codexRestartAttempts.removeAll { $0 < cutoff }
        return codexRestartAttempts.count < maxCodexRestartsPerWindow
    }

    func restartCodexWithProxy(_ app: NSRunningApplication) {
        guard !codexFixInFlight else { return }
        codexFixInFlight = true
        codexRestartAttempts.append(Date())
        codexRestartLoopWarned = false
        let pid = app.processIdentifier
        debugLog("restartCodexWithProxy begin pid=\(pid) attempt=\(codexRestartAttempts.count)")
        flashHint("重启用代理")
        let requested = app.terminate()
        debugLog("terminate requested=\(requested) pid=\(pid)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let deadline = Date().addingTimeInterval(codexTerminationTimeout)
            while Date() < deadline && processIsRunning(pid) {
                Thread.sleep(forTimeInterval: 0.15)
            }
            let stillRunning = processIsRunning(pid)
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard !stillRunning else {
                    // 旧实例还在运行：此时启动新实例会被 LaunchServices 合并，参数也会丢失。
                    self.codexFixInFlight = false
                    self.codexSkipPIDs[pid] = Date()
                    debugLog("terminate timeout pid=\(pid), skip relaunch")
                    self.flashHint("等待退出超时")
                    return
                }
                let others = NSWorkspace.shared.runningApplications.filter {
                    $0.bundleIdentifier == codexBundleID && !$0.isTerminated
                        && $0.processIdentifier != pid && $0.isFinishedLaunching
                }
                if let existing = others.first(where: { self.codexHasProxyArgument($0) == true }) {
                    self.codexFixInFlight = false
                    debugLog("already running with proxy pid=\(existing.processIdentifier)")
                    self.flashHint("Codex 已走代理")
                    return
                }
                if !others.isEmpty {
                    // 等待旧实例退出期间用户又手动启动了 ChatGPT：不要往可能正在运行的实例上合并参数。
                    self.codexFixInFlight = false
                    debugLog("another instance appeared during wait, re-checking")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        self?.ensureCodexUsesProxy()
                    }
                    return
                }
                self.launchCodexWithProxy()
            }
        }
    }

    func launchCodexWithProxy() {
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: codexBundleID)
            ?? URL(fileURLWithPath: "/Applications/ChatGPT.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = codexProxyArguments
        configuration.environment = codexProxyEnvironment
        configuration.activates = true
        debugLog("calling openApplication with proxy args")
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { [weak self] _, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let error = error {
                    self.codexFixInFlight = false
                    debugLog("openApplication completion error=\(error.localizedDescription)")
                    self.flashHint("失败")
                    self.showError("以代理参数启动 Codex 失败：\(error.localizedDescription)")
                } else {
                    self.verifyCodexUsesProxy(attempt: 0)
                }
            }
        }
    }

    /// 启动完成后再确认一次，避免“以为成功、其实参数没生效”而留下一段没有代理的运行时间。
    func verifyCodexUsesProxy(attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }
            if let app = self.runningCodexWithProxyArgument() {
                self.codexFixInFlight = false
                debugLog("verified proxy pid=\(app.processIdentifier)")
                self.flashHint("Codex 已走代理")
            } else if attempt < 6 {
                self.verifyCodexUsesProxy(attempt: attempt + 1)
            } else {
                self.codexFixInFlight = false
                debugLog("verification failed: no process with proxy arg")
                self.flashHint("自动代理失败")
            }
        }
    }

    @objc func toggleAutoCodexProxy() {
        let next = !UserDefaults.standard.bool(forKey: autoCodexProxyKey)
        UserDefaults.standard.set(next, forKey: autoCodexProxyKey)
        debugLog("toggleAutoCodexProxy -> \(next)")
        if next {
            codexRestartAttempts.removeAll()
            codexRestartLoopWarned = false
            codexSkipPIDs.removeAll()
            ensureCodexUsesProxy()
        }
    }

    func showMenu(from sender: NSStatusBarButton) {
        refreshDisplay()
        let mode = readProxySnapshot().mode
        let menu = NSMenu()
        menu.autoenablesItems = false

        let state = NSMenuItem(title: stateTitle(), action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)

        let toggle = NSMenuItem(
            title: mode == .active ? "关闭系统代理" : "开启本机代理（127.0.0.1:1080）",
            action: #selector(toggleFromMenu), keyEquivalent: "")
        toggle.isEnabled = !isWorking
        toggle.target = self
        menu.addItem(toggle)

        let login = NSMenuItem(title: "登录时自动启动", action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = loginItemIsEnabled() ? .on : .off
        menu.addItem(login)

        let autoCodex = NSMenuItem(title: "Codex 自动走代理（重启并加 --proxy-server）",
                                   action: #selector(toggleAutoCodexProxy), keyEquivalent: "")
        autoCodex.target = self
        autoCodex.state = UserDefaults.standard.bool(forKey: autoCodexProxyKey) ? .on : .off
        menu.addItem(autoCodex)

        let console = NSMenuItem(title: "打开代理控制台（localhost:8080）",
                                 action: #selector(openConsole), keyEquivalent: "")
        console.target = self
        menu.addItem(console)

        menu.addItem(.separator())

        let hint = NSMenuItem(title: "左键单击图标：立即切换系统代理", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出代理开关", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: sender.bounds.height + 4),
                   in: sender)
    }
}

// MARK: - CLI mode (useful for testing / scripts)

let cliArguments = Array(CommandLine.arguments.dropFirst())
if let first = cliArguments.first, first.hasPrefix("--") {
    switch first {
    case "--status":
        switch readProxySnapshot().mode {
        case .active: print("on")
        case .other: print("other")
        case .off: print("off")
        }
    case "--on", "--enable":
        let result = applySystemProxy(enable: true)
        print(result.detail)
        exit(result.ok ? 0 : 1)
    case "--off", "--disable":
        let result = applySystemProxy(enable: false)
        print(result.detail)
        exit(result.ok ? 0 : 1)
    case "--toggle":
        let wasOn = readProxySnapshot().mode == .active
        let result = applySystemProxy(enable: !wasOn)
        print(result.detail)
        exit(result.ok ? 0 : 1)
    case "--login-status":
        print(SMAppService.mainApp.status == .enabled ? "on" : "off")
    case "--login-on":
        do {
            try SMAppService.mainApp.register()
            print("登录时自动启动已开启")
        } catch {
            print("登录时自动启动设置失败：\(error.localizedDescription)")
            exit(1)
        }
    case "--login-off":
        do {
            try SMAppService.mainApp.unregister()
            print("登录时自动启动已关闭")
        } catch {
            print("登录时自动启动设置失败：\(error.localizedDescription)")
            exit(1)
        }
    case "--help", "-h":
        print("""
        Usage: ProxyToggle [--status|--on|--off|--toggle|--login-on|--login-off|--login-status]

        Without arguments it starts the menu bar app.
        --status  print on / off / other and exit
        --on      enable HTTP + HTTPS system proxy -> 127.0.0.1:1080
        --off     disable HTTP + HTTPS system proxy
        --toggle  toggle the system proxy
        """)
    default:
        print("Unknown option: \(first)")
        exit(2)
    }
    exit(0)
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()
