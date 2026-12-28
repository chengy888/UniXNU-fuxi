// SPDX-License-Identifier: BSD-2-Clause-Patent
import SwiftUI
import AppKit
import Foundation
import Security

// MARK: - Helper Utilities

enum ShellError: LocalizedError {
    case nonZero(Int32, String)
    case missingResource(String)
    case invalidInput(String)

    var errorDescription: String? {
        switch self {
        case .nonZero(let code, let msg):
            return "命令执行失败 (退出码 \(code)): \(msg)"
        case .missingResource(let name):
            return "缺少内置资源: \(name)"
        case .invalidInput(let msg):
            return msg
        }
    }
}

final class AskPassHelper {
    static func writeTempScript(password: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
        let url = dir.appendingPathComponent("fuxi_assistant_askpass_\(ProcessInfo.processInfo.processIdentifier)_\(UUID().uuidString).sh")
        let escaped = password.replacingOccurrences(of: "'", with: "'\\''")
        let script = "#!/bin/sh\nprintf '%s\\n' '\(escaped)'\n"
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    static func removeTempScript(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - ViewModel / Controller

@MainActor
final class FuxiAssistantModel: ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected(String)
    }

    @Published var connectionState: ConnectionState = .disconnected
    @Published var sshPort: String = "2222"
    @Published var sshUser: String = "root"
    @Published var sshPassword: String = "alpine"

    // Device status
    @Published var fairplayCredCount: Int = 0
    @Published var fairplayArmed: Bool = false
    @Published var apnsP12Installed: Bool = false
    @Published var apnsTokenInstalled: Bool = false

    // Apple ID Relay
    @Published var relayRunning: Bool = false
    @Published var relayPort: Int = 19836
    @Published var relayNonce: String = ""

    // Selected App Store (FairPlay) credentials
    @Published var selectedFairPlayFiles: [URL] = []

    // Selected APNs credentials
    @Published var selectedApnsP12: URL? = nil
    @Published var selectedApnsPassFile: URL? = nil
    @Published var apnsPasswordText: String = ""
    @Published var selectedApnsTokenFile: URL? = nil

    // Busy & Logs
    @Published var isBusy: Bool = false
    @Published var logs: [String] = []

    private var proxyProcess: Process?
    private var relayProcess: Process?
    private var tunnelProcess: Process?
    private var tunnelAskPassURL: URL?
    private var monitorTimer: Timer?
    private var isProbing: Bool = false

    var isConnected: Bool {
        if case .connected = connectionState { return true }
        return false
    }

    var canImportFairPlay: Bool {
        isConnected && !isBusy && !selectedFairPlayFiles.isEmpty
    }

    var canImportApns: Bool {
        isConnected && !isBusy && (selectedApnsP12 != nil || selectedApnsTokenFile != nil)
    }

    func log(_ message: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let line = "[\(fmt.string(from: Date()))] \(message)"
        logs.append(line)
        if logs.count > 300 {
            logs.removeFirst(logs.count - 300)
        }
    }

    // MARK: - Lifecycle & Auto SSH Connect

    func startAutoConnect() {
        log("启动 UniXNU Fuxi 助手，正在初始化 USB SSH 通道...")
        ensureUsbMuxProxy()
        Task { await probeConnectionAndStatus(verbose: true) }
        monitorTimer?.invalidate()
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.ensureUsbMuxProxy()
                await self.probeConnectionAndStatus(verbose: false)
            }
        }
    }

    func cleanupOnExit() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        stopRelaySyncCleanup()
        if let p = proxyProcess, p.isRunning {
            p.terminate()
        }
    }

    private func resourceURL(_ name: String) -> URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent(name),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        let fallback = URL(fileURLWithPath: "/Users/kerfand/UniXNU-Fuxi-iOS27/tools/\(name)")
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        return nil
    }

    private func isLocalPortListening(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private func ensureUsbMuxProxy() {
        let port = Int(sshPort) ?? 2222
        if isLocalPortListening(port) {
            return
        }
        if let p = proxyProcess, p.isRunning {
            return
        }
        guard let proxyScript = resourceURL("usbmux_proxy.py") else {
            log("警告: 未找到 usbmux_proxy.py，请确认 USB 转发已启动")
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [proxyScript.path, "\(port)", "22"]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            proxyProcess = proc
            log("已自动启动 USB SSH 端口转发 (127.0.0.1:\(port) -> 手机:22)")
        } catch {
            log("启动 usbmux_proxy.py 失败: \(error.localizedDescription)")
        }
    }

    // MARK: - SSH Execution

    private func runSSH(command: String, stdinData: Data? = nil, timeout: TimeInterval = 12.0) async throws -> String {
        let port = sshPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = sshPassword

        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var askpassURL: URL? = nil
                defer {
                    if let u = askpassURL { AskPassHelper.removeTempScript(u) }
                }
                do {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                    proc.arguments = [
                        "-T",
                        "-o", "StrictHostKeyChecking=no",
                        "-o", "UserKnownHostsFile=/dev/null",
                        "-o", "ConnectTimeout=4",
                        "-o", "ServerAliveInterval=5",
                        "-o", "NumberOfPasswordPrompts=1",
                        "-p", port,
                        "\(user)@127.0.0.1",
                        command
                    ]
                    var env = ProcessInfo.processInfo.environment
                    if !pass.isEmpty {
                        let script = try AskPassHelper.writeTempScript(password: pass)
                        askpassURL = script
                        env["SSH_ASKPASS"] = script.path
                        env["SSH_ASKPASS_REQUIRE"] = "force"
                        env["DISPLAY"] = ":0"
                    }
                    proc.environment = env

                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe

                    if let data = stdinData {
                        let inPipe = Pipe()
                        proc.standardInput = inPipe
                        try proc.run()
                        DispatchQueue.global(qos: .userInitiated).async {
                            try? inPipe.fileHandleForWriting.write(contentsOf: data)
                            try? inPipe.fileHandleForWriting.close()
                        }
                    } else {
                        proc.standardInput = FileHandle.nullDevice
                        try proc.run()
                    }

                    let deadline = Date().addingTimeInterval(timeout)
                    while proc.isRunning && Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                    if proc.isRunning {
                        proc.terminate()
                        cont.resume(throwing: ShellError.nonZero(-1, "SSH 执行超时"))
                        return
                    }

                    let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    if proc.terminationStatus == 0 {
                        cont.resume(returning: outStr)
                    } else {
                        let msg = errStr.trimmingCharacters(in: .whitespacesAndNewlines)
                        cont.resume(throwing: ShellError.nonZero(proc.terminationStatus, msg.isEmpty ? outStr : msg))
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func probeConnectionAndStatus(verbose: Bool) async {
        if isProbing { return }
        isProbing = true
        defer { isProbing = false }

        if verbose && !isConnected {
            connectionState = .connecting
        }
        do {
            let uname = try await runSSH(command: "uname -m", timeout: 5.0)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let wasConnected = isConnected
            connectionState = .connected(uname.isEmpty ? "arm64e" : uname)
            if !wasConnected || verbose {
                log("SSH 已连接 (root@127.0.0.1:\(sshPort), \(uname))")
            }
            await refreshDeviceAuthStatus()
        } catch {
            let wasConnected = isConnected
            connectionState = .disconnected
            if wasConnected || verbose {
                log("等待手机 USB SSH 连接... (\(error.localizedDescription))")
            }
        }
    }

    func refreshDeviceAuthStatus() async {
        guard isConnected else { return }
        // Keep remote shell commands simple for fuxi-sh compatibility (no remote pipes/redirections)
        if let fpList = try? await runSSH(command: "ls /private/var/db/unixnu-auth/fairplay", timeout: 5.0) {
            let bins = fpList.split(whereSeparator: \.isNewline).filter { $0.hasSuffix(".bin") }
            fairplayCredCount = bins.count
            fairplayArmed = fairplayCredCount > 0
        } else {
            fairplayCredCount = 0
            fairplayArmed = false
        }
        if let authList = try? await runSSH(command: "ls /private/var/db/unixnu-auth", timeout: 5.0) {
            let items = Set(authList.split(whereSeparator: \.isNewline).map(String.init))
            apnsP12Installed = items.contains("apns_identity.p12")
            apnsTokenInstalled = items.contains("apns_token.txt")
        }
    }

    // MARK: - Apple ID Login Relay

    private func randomNonce(length: Int = 32) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }

    func toggleRelay() {
        if relayRunning {
            Task { await stopRelay() }
        } else {
            Task { await startRelay() }
        }
    }

    func startRelay() async {
        guard isConnected else {
            log("错误: 请先连接手机 SSH")
            return
        }
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        do {
            guard let relayBin = resourceURL("macos_nac_relay") else {
                throw ShellError.missingResource("macos_nac_relay")
            }

            // Clean up any stale macos_nac_relay from a previous session
            if isLocalPortListening(relayPort) {
                let pkill = Process()
                pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
                pkill.arguments = ["-x", "macos_nac_relay"]
                try? pkill.run()
                pkill.waitUntilExit()
                try await Task.sleep(nanoseconds: 200_000_000)
            }

            // If 19836 is still occupied by another service, pick a free local port automatically
            var chosenPort = 19836
            while isLocalPortListening(chosenPort) && chosenPort < 19860 {
                chosenPort += 1
            }
            relayPort = chosenPort

            let nonce = randomNonce(length: 32)
            relayNonce = nonce

            // 1. Start local macos_nac_relay
            let rp = Process()
            let rpErrPipe = Pipe()
            rp.executableURL = relayBin
            rp.arguments = ["--bind", "127.0.0.1", "--port", "\(relayPort)", "--nonce", nonce]
            rp.standardOutput = Pipe()
            rp.standardError = rpErrPipe
            try rp.run()
            relayProcess = rp
            try await Task.sleep(nanoseconds: 350_000_000)
            guard rp.isRunning else {
                let errDetail = String(data: rpErrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw ShellError.nonZero(rp.terminationStatus, errDetail.isEmpty ? "本机 macos_nac_relay 启动失败" : errDetail)
            }
            log("本机 Apple ID 中继已启动 (127.0.0.1:\(relayPort))")

            // 2. Start SSH reverse tunnel
            let tp = Process()
            let tpErrPipe = Pipe()
            tp.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            tp.arguments = [
                "-N",
                "-o", "StrictHostKeyChecking=no",
                "-o", "UserKnownHostsFile=/dev/null",
                "-o", "ExitOnForwardFailure=yes",
                "-o", "ServerAliveInterval=10",
                "-R", "\(relayPort):127.0.0.1:\(relayPort)",
                "-p", sshPort,
                "\(sshUser)@127.0.0.1"
            ]
            var env = ProcessInfo.processInfo.environment
            if !sshPassword.isEmpty {
                let ask = try AskPassHelper.writeTempScript(password: sshPassword)
                tunnelAskPassURL = ask
                env["SSH_ASKPASS"] = ask.path
                env["SSH_ASKPASS_REQUIRE"] = "force"
                env["DISPLAY"] = ":0"
            }
            tp.environment = env
            tp.standardInput = FileHandle.nullDevice
            tp.standardOutput = Pipe()
            tp.standardError = tpErrPipe
            try tp.run()
            tunnelProcess = tp
            try await Task.sleep(nanoseconds: 700_000_000)
            guard tp.isRunning else {
                rp.terminate()
                relayProcess = nil
                let errDetail = String(data: tpErrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw ShellError.nonZero(tp.terminationStatus, errDetail.isEmpty ? "SSH 反向隧道建立失败" : errDetail)
            }
            log("SSH 反向隧道已打通 (手机:\(relayPort) -> Mac:\(relayPort))")

            // 3. Write /private/var/db/unixnu-auth/nac_signer.conf on device
            let conf = "endpoint=127.0.0.1:\(relayPort)\nnonce=\(nonce)\nenabled=1\n"
            await ensureRemoteDir("/private/var/db/unixnu-auth")
            try await uploadFileToDevice(
                data: Data(conf.utf8),
                remotePath: "/private/var/db/unixnu-auth/nac_signer.conf",
                mode: "0644"
            )
            _ = try? await runSSH(command: "killall akd")
            relayRunning = true
            log("Apple ID 登录中继已就绪！现在可以在手机「设置」中登录 Apple ID。")
        } catch {
            log("开启 Apple ID 登录中继失败: \(error.localizedDescription)")
            await stopRelay()
        }
    }

    func stopRelay() async {
        isBusy = true
        defer { isBusy = false }
        if let tp = tunnelProcess, tp.isRunning { tp.terminate() }
        tunnelProcess = nil
        if let u = tunnelAskPassURL {
            AskPassHelper.removeTempScript(u)
            tunnelAskPassURL = nil
        }
        if let rp = relayProcess, rp.isRunning { rp.terminate() }
        relayProcess = nil
        if isConnected {
            _ = try? await runSSH(command: "rm -f /private/var/db/unixnu-auth/nac_signer.conf")
            _ = try? await runSSH(command: "killall akd")
        }
        relayRunning = false
        relayNonce = ""
        log("Apple ID 登录中继已关闭，并已清理手机端临时配置。")
    }

    private func stopRelaySyncCleanup() {
        if let tp = tunnelProcess, tp.isRunning { tp.terminate() }
        if let rp = relayProcess, rp.isRunning { rp.terminate() }
        if let u = tunnelAskPassURL {
            AskPassHelper.removeTempScript(u)
            tunnelAskPassURL = nil
        }
        tunnelProcess = nil
        relayProcess = nil
    }

    // MARK: - File Pickers

    func pickFairPlayFiles() {
        let panel = NSOpenPanel()
        panel.title = "选择 App Store (FairPlay) 凭证文件 (.bin)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            selectedFairPlayFiles = panel.urls
            log("已选择 \(panel.urls.count) 个 App Store 凭证文件")
        }
    }

    func pickApnsP12File() {
        let panel = NSOpenPanel()
        panel.title = "选择 APNs 推送证书文件 (apns_identity.p12)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            selectedApnsP12 = panel.url
            if let u = panel.url { log("已选择 APNs 证书: \(u.lastPathComponent)") }
        }
    }

    func pickApnsPassFile() {
        let panel = NSOpenPanel()
        panel.title = "选择 APNs 证书密码文件 (apns_identity.pass)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            selectedApnsPassFile = panel.url
            if let u = panel.url { log("已选择 APNs 密码文件: \(u.lastPathComponent)") }
        }
    }

    func pickApnsTokenFile() {
        let panel = NSOpenPanel()
        panel.title = "选择 APNs Token 文件 (apns_token.txt)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK {
            selectedApnsTokenFile = panel.url
            if let u = panel.url { log("已选择 APNs Token: \(u.lastPathComponent)") }
        }
    }

    // MARK: - Upload Helpers & Importers

    private func ensureRemoteDir(_ path: String) async {
        // fuxi-sh `mkdir -p` calls mkdir("/private") on read-only rootfs and fails with EROFS;
        // create the target directory directly without -p and ignore EEXIST.
        let escapedPath = path.replacingOccurrences(of: "'", with: "'\\''")
        _ = try? await runSSH(command: "mkdir '\(escapedPath)'", timeout: 6.0)
    }

    private func uploadFileToDevice(data: Data, remotePath: String, mode: String) async throws {
        // Transfer raw binary via stdin to fuxi-sh built-in `cat > <remotePath>`
        let escapedPath = remotePath.replacingOccurrences(of: "'", with: "'\\''")
        _ = try await runSSH(command: "cat > '\(escapedPath)'", stdinData: data, timeout: 25.0)
        _ = try await runSSH(command: "chmod \(mode) '\(escapedPath)'", timeout: 6.0)
    }

    func importFairPlayCredentials() async {
        guard canImportFairPlay else {
            log("请先选择至少一个 App Store (FairPlay) 凭证文件再导入")
            return
        }
        isBusy = true
        defer { isBusy = false }

        do {
            await ensureRemoteDir("/private/var/db/unixnu-auth")
            await ensureRemoteDir("/private/var/db/unixnu-auth/fairplay")
            _ = try await runSSH(command: "chmod 0700 /private/var/db/unixnu-auth/fairplay")
            var imported = 0
            for url in selectedFairPlayFiles {
                let data = try Data(contentsOf: url)
                let safeName = url.lastPathComponent.replacingOccurrences(of: " ", with: "_")
                let remote = "/private/var/db/unixnu-auth/fairplay/\(safeName)"
                try await uploadFileToDevice(data: data, remotePath: remote, mode: "0600")
                imported += 1
                log("已导入 App Store 凭证: \(safeName) (\(data.count) B)")
            }
            _ = try? await runSSH(command: "killall unixnu-anisetted")
            await refreshDeviceAuthStatus()
            log("App Store 凭证导入完成，共导入 \(imported) 个文件到持久化分区 (/private/var/db/unixnu-auth/fairplay/)。")
        } catch {
            log("导入 App Store 凭证失败: \(error.localizedDescription)")
        }
    }

    func importApnsCredentials() async {
        guard canImportApns else {
            log("请先选择 APNs 证书 (.p12) 或 Token (.txt) 文件再导入")
            return
        }
        isBusy = true
        defer { isBusy = false }

        do {
            await ensureRemoteDir("/private/var/db/unixnu-auth")
            if let p12URL = selectedApnsP12 {
                let data = try Data(contentsOf: p12URL)
                try await uploadFileToDevice(data: data, remotePath: "/private/var/db/unixnu-auth/apns_identity.p12", mode: "0600")
                log("已导入 APNs 证书到持久化分区: /private/var/db/unixnu-auth/apns_identity.p12 (\(data.count) B)")
            }
            if let passURL = selectedApnsPassFile {
                let data = try Data(contentsOf: passURL)
                try await uploadFileToDevice(data: data, remotePath: "/private/var/db/unixnu-auth/apns_identity.pass", mode: "0600")
                log("已导入 APNs 密码文件: /private/var/db/unixnu-auth/apns_identity.pass")
            } else if !apnsPasswordText.isEmpty {
                let data = Data((apnsPasswordText + "\n").utf8)
                try await uploadFileToDevice(data: data, remotePath: "/private/var/db/unixnu-auth/apns_identity.pass", mode: "0600")
                log("已写入 APNs 证书密码到 /private/var/db/unixnu-auth/apns_identity.pass")
            }
            if let tokenURL = selectedApnsTokenFile {
                let data = try Data(contentsOf: tokenURL)
                try await uploadFileToDevice(data: data, remotePath: "/private/var/db/unixnu-auth/apns_token.txt", mode: "0644")
                log("已导入 APNs Token: /private/var/db/unixnu-auth/apns_token.txt (\(data.count) B)")
            }
            _ = try? await runSSH(command: "killall apsd")
            await refreshDeviceAuthStatus()
            log("APNs 推送凭证导入完成，已通知 apsd 重新加载。")
        } catch {
            log("导入 APNs 凭证失败: \(error.localizedDescription)")
        }
    }
}

// MARK: - SwiftUI Views

struct ContentView: View {
    @ObservedObject var model: FuxiAssistantModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerCard
            relayCard
            HStack(alignment: .top, spacing: 14) {
                fairPlayCard
                apnsCard
            }
            logCard
        }
        .padding(16)
        .frame(minWidth: 760, minHeight: 620)
    }

    private var headerCard: some View {
        GroupBox {
            HStack(spacing: 12) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 12, height: 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text("小米 13 (fuxi) · UniXNU iOS 27 USB SSH")
                        .font(.headline)
                    Text(statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                HStack(spacing: 8) {
                    Text("端口")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("2222", text: $model.sshPort)
                        .frame(width: 56)
                        .textFieldStyle(.roundedBorder)
                    Text("密码")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    SecureField("root 密码", text: $model.sshPassword)
                        .frame(width: 100)
                        .textFieldStyle(.roundedBorder)
                    Button("重连/刷新") {
                        Task { await model.probeConnectionAndStatus(verbose: true) }
                    }
                    .disabled(model.isBusy)
                }
            }
            .padding(4)
        }
    }

    private var relayCard: some View {
        GroupBox(label: Label("Apple ID 登录中继 (原生 macos_nac_relay)", systemImage: "person.crop.circle.badge.checkmark")) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.relayRunning ? "中继运行中 (127.0.0.1:\(model.relayPort) <-> 手机)" : "未开启 · 仅在首次登录 Apple ID / iCloud 时临时开启")
                        .font(.subheadline)
                        .foregroundColor(model.relayRunning ? .green : .secondary)
                    Text("开启后将自动启动本机签名中继、建立 SSH 反向隧道并配置 /private/var/db/unixnu-auth/nac_signer.conf；关闭或退出软件自动清理。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button(action: { model.toggleRelay() }) {
                    Label(model.relayRunning ? "停止登录中继" : "一键开启登录中继",
                          systemImage: model.relayRunning ? "stop.circle.fill" : "play.circle.fill")
                        .frame(minWidth: 150)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.relayRunning ? .red : .accentColor)
                .disabled(!model.isConnected || model.isBusy)
            }
            .padding(6)
        }
    }

    private var fairPlayCard: some View {
        GroupBox(label: Label("App Store 凭证导入 (FairPlay)", systemImage: "bag.badge.plus")) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("机内持久化状态：")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(model.fairplayArmed ? "已就绪 (\(model.fairplayCredCount) 个 .bin)" : "未导入")
                        .font(.caption.bold())
                        .foregroundColor(model.fairplayArmed ? .green : .orange)
                }
                Text("目标路径：/private/var/db/unixnu-auth/fairplay/")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Divider()

                HStack {
                    Button("选择凭证文件 (.bin)...") {
                        model.pickFairPlayFiles()
                    }
                    if !model.selectedFairPlayFiles.isEmpty {
                        Button("清除") { model.selectedFairPlayFiles = [] }
                            .buttonStyle(.borderless)
                            .foregroundColor(.secondary)
                    }
                }

                if model.selectedFairPlayFiles.isEmpty {
                    Text("尚未选择凭证文件（需先选择后才能导入）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.selectedFairPlayFiles, id: \.self) { url in
                            Text("• \(url.lastPathComponent)")
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Spacer(minLength: 8)

                Button(action: { Task { await model.importFairPlayCredentials() } }) {
                    Label("一键导入 App Store 凭证", systemImage: "square.and.arrow.down.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canImportFairPlay)
            }
            .padding(6)
            .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        }
    }

    private var apnsCard: some View {
        GroupBox(label: Label("APNs 消息推送凭证导入", systemImage: "bell.badge.fill")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("机内状态：")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("P12 \(model.apnsP12Installed ? "已安装" : "未安装") · Token \(model.apnsTokenInstalled ? "已安装" : "未安装")")
                        .font(.caption.bold())
                        .foregroundColor(model.apnsP12Installed ? .green : .orange)
                }
                Text("目标路径：/private/var/db/unixnu-auth/apns_identity.p12")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Divider()

                HStack {
                    Button("选择 P12 证书...") { model.pickApnsP12File() }
                    Text(model.selectedApnsP12?.lastPathComponent ?? "未选择")
                        .font(.caption)
                        .foregroundColor(model.selectedApnsP12 == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack {
                    Button("选择密码文件...") { model.pickApnsPassFile() }
                    if let p = model.selectedApnsPassFile {
                        Text(p.lastPathComponent).font(.caption).lineLimit(1)
                    } else {
                        SecureField("或直接输入 P12 密码(可选)", text: $model.apnsPasswordText)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                    }
                }

                HStack {
                    Button("选择 Token (.txt)...") { model.pickApnsTokenFile() }
                    Text(model.selectedApnsTokenFile?.lastPathComponent ?? "可选")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Button(action: { Task { await model.importApnsCredentials() } }) {
                    Label("一键导入 APNs 推送凭证", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canImportApns)
            }
            .padding(6)
            .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        }
    }

    private var logCard: some View {
        GroupBox(label: HStack {
            Label("运行日志", systemImage: "terminal")
            Spacer()
            Button("清空") { model.logs.removeAll() }
                .buttonStyle(.borderless)
                .font(.caption)
        }) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(model.logs.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .id(idx)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }
                .onChange(of: model.logs.count) { _, newCount in
                    if newCount > 0 {
                        proxy.scrollTo(newCount - 1, anchor: .bottom)
                    }
                }
            }
            .frame(minHeight: 130, maxHeight: 200)
        }
    }

    private var statusColor: Color {
        switch model.connectionState {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .red
        }
    }

    private var statusText: String {
        switch model.connectionState {
        case .connected(let arch):
            return "已自动连接 · 架构 \(arch) · 持久化分区 /private/var/db/unixnu-auth"
        case .connecting:
            return "正在自动连接 USB SSH..."
        case .disconnected:
            return "未连接 · 请用数据线连接小米 13（将每 4 秒自动重试）"
        }
    }
}

// MARK: - App Delegate & Main

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    let model = FuxiAssistantModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let contentView = ContentView(model: model)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "UniXNU Fuxi 助手"
        win.center()
        win.contentView = NSHostingView(rootView: contentView)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win
        model.startAutoConnect()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.cleanupOnExit()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
}

@main
@MainActor
struct FuxiAssistantMain {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
