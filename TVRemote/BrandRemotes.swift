//
//  BrandRemotes.swift
//  TVRemote
//
//  多品牌遥控协议栈（除 TCL 外的新增品牌）：
//   - 三星 Tizen：WebSocket v2（优先 8001 明文，回退 8002 TLS），首次连接电视弹「允许/拒绝」，
//     授权后返回 token，保存后免弹窗
//   - LG webOS：SSAP（WebSocket 3000），注册握手拿 client-key，按键走 button 消息，
//     文本走 ime/insertText，关机走 system/turnOff
//   - Roku / Roku TV 系统：ECP（HTTP 8060），POST /keypress/<Key>，无需授权
//
//  协议参考：
//   - xchwarze/samsung-tv-ws-api（LGPL-3.0）：SendRemoteKey / SendInputString
//   - renssies/lgtv ESP32 gist 与 lgtv2：SSAP 注册 manifest、client-key
//   - Roku ECP 公开文档：/keypress
//

import Foundation
import UIKit

// MARK: - 统一链路接口

/// 各品牌遥控链路的统一接口。
/// 连接失败的原因通过 onIncoming 输出（completion 只返回成功与否）。
protocol RemoteLink: AnyObject {
    /// 连接意外断开时回调（主动 disconnect 不触发），参数为原因
    var onDisconnect: ((String) -> Void)? { get set }
    /// 诊断信息回调
    var onIncoming: ((String) -> Void)? { get set }
    func connect(host: String, completion: @escaping (Bool) -> Void)
    func disconnect()
    /// 发送按键（入参为 Android TV 键码，实现内部自行映射到品牌键）
    func sendKey(googleCode: Int)
    /// 注入文本到电视输入框，返回是否已发出
    @discardableResult func sendText(_ text: String) -> Bool
    /// 回车 / 确认（搜索框触发搜索）
    func sendEnter()
}

extension TCLRemote: RemoteLink {
    // TCLRemote.connect 带默认 timeout 参数，Swift 视为不同签名，
    // 显式补一个与协议一致的入口。
    func connect(host: String, completion: @escaping (Bool) -> Void) {
        connect(host: host, timeout: 5, completion: completion)
    }

    func sendKey(googleCode: Int) {
        guard let key = GoogleKeyMap.toTCL[googleCode] else { return }
        sendKey(key)
    }
}

// MARK: - 键码映射（Android TV 键码 → 各品牌）

enum GoogleKeyMap {
    static let toTCL: [Int: TCLRemote.Key] = [
        19: .up, 20: .down, 21: .left, 22: .right, 23: .ok,
        4: .back, 3: .home, 82: .menu,
        24: .volUp, 25: .volDown, 164: .mute,
        166: .chUp, 167: .chDown,
        26: .power
    ]

    static let toSamsung: [Int: String] = [
        19: "KEY_UP", 20: "KEY_DOWN", 21: "KEY_LEFT", 22: "KEY_RIGHT", 23: "KEY_ENTER",
        4: "KEY_RETURN", 3: "KEY_HOME", 82: "KEY_MENU",
        24: "KEY_VOLUP", 25: "KEY_VOLDOWN", 164: "KEY_MUTE",
        166: "KEY_CHUP", 167: "KEY_CHDOWN",
        26: "KEY_POWEROFF"
    ]

    static let toLG: [Int: String] = [
        19: "UP", 20: "DOWN", 21: "LEFT", 22: "RIGHT", 23: "ENTER",
        4: "BACK", 3: "HOME", 82: "MENU",
        24: "VOLUMEUP", 25: "VOLUMEDOWN", 164: "MUTE",
        166: "CHANNELUP", 167: "CHANNELDOWN"
        // 26（电源）特殊处理：走 ssap://system/turnOff
    ]

    static let toRoku: [Int: String] = [
        19: "Up", 20: "Down", 21: "Left", 22: "Right", 23: "Select",
        4: "Back", 3: "Home", 82: "*",
        24: "VolumeUp", 25: "VolumeDown", 164: "VolumeMute",
        166: "ChannelUp", 167: "ChannelDown",
        26: "Poweroff"
    ]
}

// MARK: - 品牌选择

enum TVBrand: String, CaseIterable, Identifiable {
    case auto = "auto"
    case tcl = "tcl"
    case googleTV = "google"
    case samsung = "samsung"
    case lg = "lg"
    case roku = "roku"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动检测"
        case .tcl: return "TCL / 雷鸟"
        case .googleTV: return "Android TV"
        case .samsung: return "三星"
        case .lg: return "LG"
        case .roku: return "Roku"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "扫描到什么协议就用什么协议，推荐保持默认"
        case .tcl: return "T-Cast 直连，无需授权，实测可用"
        case .googleTV: return "Google/Android TV 官方协议，首次连接需在电视上确认配对码"
        case .samsung: return "Tizen 系统（2016 年后机型）。首次连接电视会弹「允许/拒绝」，点允许后记住授权"
        case .lg: return "webOS 系统。首次连接电视会弹「允许此设备控制电视」"
        case .roku: return "Roku 系统 / 海外流媒体电视。HTTP 直连无需授权"
        }
    }

    /// 强制指定品牌时对应的协议；auto 返回 nil
    var kind: RemoteController.ProtocolKind? {
        switch self {
        case .auto: return nil
        case .tcl: return .tcl
        case .googleTV: return .googleTV
        case .samsung: return .samsung
        case .lg: return .lg
        case .roku: return .roku
        }
    }
}

// MARK: - Roku（ECP，HTTP 8060）

final class RokuRemote: RemoteLink {
    var onDisconnect: ((String) -> Void)?
    var onIncoming: ((String) -> Void)?

    private var host = ""

    func connect(host: String, completion: @escaping (Bool) -> Void) {
        self.host = host
        guard let url = URL(string: "http://\(host):8060/query/device-info") else {
            onIncoming?("Roku ✗ URL 无效")
            completion(false)
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4
        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            guard let self = self else { return }
            if let error = error {
                self.onIncoming?("Roku ✗ 8060 无响应：\(error.localizedDescription)")
                completion(false)
                return
            }
            guard let data = data, let xml = String(data: data, encoding: .utf8) else {
                self.onIncoming?("Roku ✗ 8060 有响应但读不到设备信息")
                completion(false)
                return
            }
            let name = Self.firstTag(xml, "device-name")
                ?? Self.firstTag(xml, "friendly-device-name")
                ?? Self.firstTag(xml, "model-name") ?? host
            self.onIncoming?("Roku ✓ 设备：\(name)")
            completion(true)
        }.resume()
    }

    func disconnect() {
        // ECP 是无状态 HTTP，无需清理
    }

    func sendKey(googleCode: Int) {
        guard let key = GoogleKeyMap.toRoku[googleCode] else { return }
        post("keypress/\(key)")
    }

    func sendText(_ text: String) -> Bool {
        let enc = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
        return post("keypress/Lit_%\(enc)")
    }

    func sendEnter() {
        post("keypress/Enter")
    }

    @discardableResult
    private func post(_ path: String) -> Bool {
        guard let url = URL(string: "http://\(host):8060/\(path)") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        URLSession.shared.dataTask(with: req) { [weak self] _, _, error in
            if let error = error {
                self?.onIncoming?("Roku ✗ \(path) 失败：\(error.localizedDescription)")
            }
        }.resume()
        return true
    }

    private static func firstTag(_ xml: String, _ tag: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex)
        else { return nil }
        return String(xml[start.upperBound..<end.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 三星（Tizen，WebSocket v2）

/// 每次连接尝试独立的完成标记：三星会连续尝试 8001 → 8002 → 重授权，
/// completion 必须严格只回调一次。
private final class AttemptState {
    private let lock = NSLock()
    private var completed = false

    /// 标记完成；返回 true 表示本次是首次标记（可以回调 completion）
    func markCompleted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        return true
    }
}

final class SamsungRemote: NSObject, RemoteLink, URLSessionWebSocketDelegate {
    var onDisconnect: ((String) -> Void)?
    var onIncoming: ((String) -> Void)?

    private var host = ""
    private var ws: URLSessionWebSocketTask?
    private var session: URLSession?
    private var pingTimer: DispatchSourceTimer?
    private var connected = false
    private var intentionalClose = false
    private var timeoutWork: DispatchWorkItem?
    private var attemptState = AttemptState()
    private let lock = NSLock()

    // MARK: token 持久化

    static func savedToken(host: String) -> String? {
        UserDefaults.standard.string(forKey: "samsung.token.\(host)")
    }

    static func storeToken(_ token: String, host: String) {
        UserDefaults.standard.set(token, forKey: "samsung.token.\(host)")
    }

    static func clearToken(host: String) {
        UserDefaults.standard.removeObject(forKey: "samsung.token.\(host)")
    }

    // MARK: 连接

    func connect(host: String, completion: @escaping (Bool) -> Void) {
        self.host = host
        let token = Self.savedToken(host: host)
        if let token = token {
            onIncoming?("三星 → 使用已保存的授权 token 连接 \(host)")
            open(host: host, token: token) { [weak self] ok in
                guard let self = self else { return }
                if ok {
                    completion(true)
                } else {
                    // token 可能已被电视轮换掉：清除后重走授权流程（电视会弹「允许」）
                    Self.clearToken(host: host)
                    self.onIncoming?("三星 → 旧 token 已失效，重新请求授权（请在电视上点「允许」）")
                    self.open(host: host, token: nil, completion: completion)
                }
            }
        } else {
            onIncoming?("三星 → 首次连接 \(host)，请在电视上点「允许」")
            open(host: host, token: nil, completion: completion)
        }
    }

    private func open(host: String, token: String?, completion: @escaping (Bool) -> Void) {
        let name = "TV Remote".data(using: .utf8)?.base64EncodedString() ?? "VFJlbW90ZQ=="
        var urlString = "ws://\(host):8001/api/v2/channels/samsung.remote.control?name=\(name)"
        if let token = token { urlString += "&token=\(token)" }

        // 先试 8001 明文；失败回退 8002 TLS（自签名证书需放行校验）
        attempt(urlString: urlString) { [weak self] ok in
            guard let self = self else { return }
            if ok {
                completion(true)
                return
            }
            guard urlString.hasPrefix("ws://") else {
                completion(false)
                return
            }
            self.onIncoming?("三星 → 8001 明文失败，回退 8002 TLS")
            let wssURL = urlString.replacingOccurrences(of: "ws://", with: "wss://")
                .replacingOccurrences(of: ":8001", with: ":8002")
            self.attempt(urlString: wssURL, completion: completion)
        }
    }

    private func attempt(urlString: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: urlString) else {
            completion(false)
            return
        }
        let state = AttemptState()
        attemptState = state
        lock.lock()
        connected = false
        lock.unlock()

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.ws = task
        task.resume()

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard state.markCompleted() else { return }
            self.onIncoming?("三星 ✗ 连接超时：电视无响应（确认电视已开机、未被路由器拦截）")
            completion(false)
        }
        lock.lock()
        timeoutWork = work
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)

        receive(task: task, completion: completion, state: state)
    }

    private func receive(task: URLSessionWebSocketTask, completion: @escaping (Bool) -> Void,
                         state: AttemptState) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleMessage(text, completion: completion, state: state)
                }
                self.lock.lock()
                let closed = self.intentionalClose
                self.lock.unlock()
                if closed { return }
                self.receive(task: task, completion: completion, state: state)
            case .failure(let error):
                self.lock.lock()
                let wasConnected = self.connected
                let intentional = self.intentionalClose
                self.lock.unlock()
                if intentional { return }
                if wasConnected {
                    self.stopPing()
                    self.onDisconnect?("三星 WebSocket 断开：\(error.localizedDescription)")
                } else if state.markCompleted() {
                    self.timeoutWork?.cancel()
                    self.onIncoming?("三星 ✗ WebSocket 失败：\(error.localizedDescription)")
                    completion(false)
                }
            }
        }
    }

    private func handleMessage(_ text: String, completion: @escaping (Bool) -> Void,
                               state: AttemptState) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = obj["event"] as? String else { return }

        switch event {
        case "ms.channel.connect":
            if let token = (obj["data"] as? [String: Any])?["token"] as? String {
                Self.storeToken(token, host: host)
                onIncoming?("三星 ✓ 已授权，token 已保存（下次免弹窗）")
            } else {
                onIncoming?("三星 ✓ 通道已建立")
            }
            lock.lock()
            connected = true
            lock.unlock()
            timeoutWork?.cancel()
            if state.markCompleted() { completion(true) }
            startPing()

        case "ms.channel.unauthorized":
            lock.lock()
            let wasConnected = connected
            lock.unlock()
            timeoutWork?.cancel()
            if wasConnected {
                stopPing()
                onDisconnect?("三星授权被撤销（电视上取消了允许）")
            } else if state.markCompleted() {
                onIncoming?("三星 ✗ 电视拒绝了授权（需在电视上点「允许」）")
                completion(false)
            }

        default:
            break
        }
    }

    // MARK: 保活

    private func startPing() {
        stopPing()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tvremote.samsung.ping"))
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self = self, let task = self.ws else { return }
            task.sendPing { [weak self] error in
                guard let self = self, let error = error else { return }
                guard !self.intentionalClose else { return }
                self.onDisconnect?("三星 WebSocket ping 失败：\(error.localizedDescription)")
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func stopPing() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    // MARK: 命令

    func disconnect() {
        intentionalClose = true
        stopPing()
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        session?.invalidateAndCancel()
        session = nil
        connected = false
    }

    func sendKey(googleCode: Int) {
        guard let key = GoogleKeyMap.toSamsung[googleCode] else { return }
        sendJSON([
            "method": "ms.remote.control",
            "params": [
                "Cmd": "Click",
                "DataOfCmd": key,
                "Option": "false",
                "TypeOfRemote": "SendRemoteKey"
            ]
        ])
    }

    func sendText(_ text: String) -> Bool {
        guard let payload = text.data(using: .utf8)?.base64EncodedString(),
              connected, let task = ws, task.state == .running else { return false }
        // 部分机型要求先广播 textReceived 才接受文本
        sendJSON([
            "method": "ms.channel.emit",
            "params": ["event": "custom.remote.textReceived", "to": "broadcast"]
        ])
        sendJSON([
            "method": "ms.remote.control",
            "params": [
                "Cmd": payload,          // 内容用 base64 编码放在 Cmd
                "DataOfCmd": "base64",
                "TypeOfRemote": "SendInputString"
            ]
        ])
        return true
    }

    func sendEnter() {
        sendJSON(["method": "ms.remote.control", "params": ["TypeOfRemote": "SendInputEnd"]])
        sendKey(googleCode: 23)
    }

    private func sendJSON(_ object: [String: Any]) {
        guard let task = ws, task.state == .running,
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            onIncoming?("三星 ✗ 无法发送（连接不可用）")
            return
        }
        task.send(.string(text)) { [weak self] error in
            if let error = error {
                self?.onIncoming?("三星 ✗ 发送失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: TLS（8002 自签名证书）

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - LG（webOS，SSAP）

final class LGRemote: NSObject, RemoteLink, URLSessionWebSocketDelegate {
    var onDisconnect: ((String) -> Void)?
    var onIncoming: ((String) -> Void)?

    private var host = ""
    private var ws: URLSessionWebSocketTask?
    private var session: URLSession?
    private var pingTimer: DispatchSourceTimer?
    private var connected = false
    private var registered = false
    private var completed = false    // 本次 connect 的 completion 是否已回调（一次性）
    private var intentionalClose = false
    private var timeoutWork: DispatchWorkItem?
    private var msgID = 0
    private let lock = NSLock()

    // MARK: client-key 持久化

    static func savedKey(host: String) -> String? {
        UserDefaults.standard.string(forKey: "lg.clientkey.\(host)")
    }

    static func storeKey(_ key: String, host: String) {
        UserDefaults.standard.set(key, forKey: "lg.clientkey.\(host)")
    }

    // MARK: SSAP 注册 manifest（lgtv2 的公开标准签名，仅声明权限用）

    private static let manifestPermissions = [
        "LAUNCH", "LAUNCH_WEBAPP", "APP_TO_APP", "CLOSE", "TEST_OPEN", "TEST_PROTECTED",
        "CONTROL_AUDIO", "CONTROL_DISPLAY", "CONTROL_INPUT_JOYSTICK",
        "CONTROL_INPUT_MEDIA_RECORDING", "CONTROL_INPUT_MEDIA_PLAYBACK",
        "CONTROL_INPUT_TV", "CONTROL_POWER", "READ_APP_STATUS",
        "READ_CURRENT_CHANNEL", "READ_INPUT_DEVICE_LIST", "READ_INSTALLED_APPS",
        "READ_RUNNING_APPS", "READ_TV_CHANNEL_LIST", "READ_WIFI_SETTINGS",
        "READ_UPDATE_INFO", "WRITE_NOTIFICATION_TOAST", "WRITE_SETTINGS", "WRITE_STORAGE"
    ]

    private static let manifestSignature =
        "eyJhbGdvcml0aG0iOiJSU0EtU0hBMjU2Iiwia2V5SWQiOiJ0ZXN0LXNpZ25pbmctY2VydCIsInNpZ25hdHVyZVZlcnNpb24iOjF9"
        + ".hrVRgjCwXVvE2OOSpDZ58hR+59aFNwYDyjQgKk3auukd7pcegmE2CzPCa0bJ0ZsRAcKkCTJrWo5iDzNhMBWRyaMOv5zWSrthlf7G128qvIlpMT0YNY+n/FaO/Khtp1yeLSN4N1J9vNJhtQiQi32WTB2nGdKsqHA7i1nhk3tLIjKy55FdQliv0wZgovDt7clEjUKwiKfE8+SbdG+EowW3t3BMH+fYe6vnV+LDlZhWJKl2ha1IsPFOThAmdQzTZvBB2t1UW4mBGgkECiY7tSHmh2SsWjbhaUhSTvmNwUedJkYQ1mqk4o6NJPtEboTFmY0fDVMmRDSFfa0+lURhJktMihlctvUV6Iz6rW0Q=="

    // MARK: 连接

    func connect(host: String, completion: @escaping (Bool) -> Void) {
        self.host = host
        let key = Self.savedKey(host: host)
        if key != nil {
            onIncoming?("LG → 使用已保存的 client-key 连接 \(host):3000")
        } else {
            onIncoming?("LG → 首次连接 \(host)，请在电视上点「允许此设备控制电视」")
        }
        registered = false
        connected = false
        intentionalClose = false

        guard let url = URL(string: "ws://\(host):3000") else {
            onIncoming?("LG ✗ URL 无效")
            completion(false)
            return
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.ws = task
        task.resume()

        sendRegister(clientKey: key)

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            guard !self.completed else {
                self.lock.unlock()
                return
            }
            self.completed = true
            self.lock.unlock()
            self.onIncoming?("LG ✗ 配对超时：电视上未点「允许」或电视无响应")
            completion(false)
        }
        lock.lock()
        timeoutWork = work
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)

        receive(task: task, completion: completion)
    }

    private func sendRegister(clientKey: String?) {
        var payload: [String: Any] = [
            "forcePairing": false,
            "pairingType": "PROMPT"
        ]
        if let key = clientKey {
            payload["client-key"] = key
        }
        payload["manifest"] = [
            "manifestVersion": 1,
            "permissions": Self.manifestPermissions,
            "signatures": [[
                "signatureVersion": 1,
                "signature": Self.manifestSignature
            ]]
        ]
        send(["type": "register", "id": "register_0", "payload": payload])
    }

    private func receive(task: URLSessionWebSocketTask, completion: @escaping (Bool) -> Void) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleMessage(text, completion: completion)
                }
                self.lock.lock()
                let closed = self.intentionalClose
                self.lock.unlock()
                if closed { return }
                self.receive(task: task, completion: completion)
            case .failure(let error):
                self.lock.lock()
                let wasConnected = self.connected
                let intentional = self.intentionalClose
                var shouldFail = false
                if !intentional && !self.completed {
                    self.completed = true
                    shouldFail = !wasConnected
                }
                self.lock.unlock()
                if intentional { return }
                if wasConnected {
                    self.stopPing()
                    self.onDisconnect?("LG WebSocket 断开：\(error.localizedDescription)")
                } else if shouldFail {
                    self.timeoutWork?.cancel()
                    self.onIncoming?("LG ✗ WebSocket 失败：\(error.localizedDescription)")
                    completion(false)
                }
            }
        }
    }

    private func handleMessage(_ text: String, completion: @escaping (Bool) -> Void) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let type = obj["type"] as? String ?? ""

        switch type {
        case "registered":
            let key = (obj["payload"] as? [String: Any])?["client-key"] as? String
            if let key = key {
                Self.storeKey(key, host: host)
                onIncoming?("LG ✓ 已授权，client-key 已保存（下次免确认）")
            } else {
                onIncoming?("LG ✓ 已注册")
            }
            lock.lock()
            registered = true
            connected = true
            let alreadyCompleted = completed
            completed = true
            timeoutWork?.cancel()
            lock.unlock()
            if !alreadyCompleted { completion(true) }
            startPing()

        case "error":
            lock.lock()
            let alreadyRegistered = registered
            let alreadyCompleted = completed
            if !alreadyCompleted { completed = true }
            lock.unlock()
            if alreadyRegistered || alreadyCompleted { return }
            timeoutWork?.cancel()
            let msg = (obj["error"] as? String) ?? (obj["message"] as? String) ?? "电视拒绝配对"
            onIncoming?("LG ✗ \(msg)")
            completion(false)

        default:
            break
        }
    }

    // MARK: 保活

    private func startPing() {
        stopPing()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tvremote.lg.ping"))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self = self, let task = self.ws else { return }
            task.sendPing { [weak self] error in
                guard let self = self, let error = error, !self.intentionalClose else { return }
                self.stopPing()
                self.onDisconnect?("LG WebSocket ping 失败：\(error.localizedDescription)")
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func stopPing() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    // MARK: 命令

    func disconnect() {
        intentionalClose = true
        timeoutWork?.cancel()
        stopPing()
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        session?.invalidateAndCancel()
        session = nil
        connected = false
    }

    func sendKey(googleCode: Int) {
        if googleCode == 26 {
            // 关机走 SSAP，比 POWER 按钮在各代 webOS 上兼容性更好
            request(uri: "ssap://system/turnOff", payload: ["power": true])
            return
        }
        guard let name = GoogleKeyMap.toLG[googleCode] else { return }
        send(["type": "button", "name": name])
    }

    func sendText(_ text: String) -> Bool {
        guard connected else { return false }
        request(uri: "ssap://com.webos.service.ime/insertText",
                payload: ["replaceExistingText": false, "text": text])
        return true
    }

    func sendEnter() {
        request(uri: "ssap://com.webos.service.ime/sendEnterKey", payload: [:])
    }

    private func request(uri: String, payload: [String: Any]) {
        lock.lock()
        msgID += 1
        let id = "req_\(msgID)"
        lock.unlock()
        var obj: [String: Any] = ["type": "request", "id": id, "uri": uri]
        if !payload.isEmpty {
            obj["payload"] = payload
        }
        send(obj)
    }

    private func send(_ object: [String: Any]) {
        guard let task = ws, task.state == .running,
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            onIncoming?("LG ✗ 无法发送（连接不可用）")
            return
        }
        task.send(.string(text)) { [weak self] error in
            if let error = error {
                self?.onIncoming?("LG ✗ 发送失败：\(error.localizedDescription)")
            }
        }
    }
}
