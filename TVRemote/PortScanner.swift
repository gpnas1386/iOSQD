//
//  PortScanner.swift
//  TVRemote
//
//  TCP 端口探测：拿到电视 IP 后，判断它开放了哪些遥控端口，
//  据此决定该用哪种协议（Google TV / TCL / Roku / LG / ADB …）。
//

import Foundation
import Network

enum PortScanner {
    /// 已知端口 → 协议名
    static let knownPorts: [(port: UInt16, name: String)] = [
        (6553, "TCL 遥控"),
        (6466, "Google TV 遥控"),
        (6467, "Google TV 配对"),
        (8060, "Roku ECP"),
        (3000, "LG webOS"),
        (3001, "LG webOS"),
        (8001, "三星 WS"),
        (8002, "三星 Tizen"),
        (55000, "三星旧协议"),
        (36866, "三星旧遥控"),
        (50001, "索尼 IRCC"),
        (8009, "Chromecast"),
        (5555, "ADB 调试"),
        (9080, "DIAL 投屏")
    ]

    static func probe(host: String,
                      timeout: TimeInterval = 1.2,
                      completion: @escaping ([UInt16]) -> Void) {
        let ports = knownPorts.map { $0.port }
        let group = DispatchGroup()
        let lock = NSLock()
        var opened: [UInt16] = []
        let queue = DispatchQueue(label: "tvremote.portscan", attributes: .concurrent)

        for port in ports {
            group.enter()
            probeOne(host: host, port: port, timeout: timeout, queue: queue) { ok in
                if ok {
                    lock.lock()
                    opened.append(port)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion(opened.sorted())
        }
    }

    static func describe(_ ports: [UInt16]) -> String {
        guard !ports.isEmpty else { return "" }
        return ports.compactMap { p in
            knownPorts.first(where: { $0.port == p }).map { "\(p)(\($0.name))" }
        }.joined(separator: " ")
    }

    /// 根据开放端口推断协议
    static func inferProtocol(_ ports: [UInt16]) -> String {
        if ports.contains(6553) { return "TCL" }
        if ports.contains(6466) { return "Google TV" }
        if ports.contains(8060) { return "Roku" }
        if ports.contains(3000) || ports.contains(3001) { return "LG webOS" }
        if ports.contains(8002) || ports.contains(8001) || ports.contains(55000) || ports.contains(36866) { return "三星" }
        if ports.contains(50001) { return "索尼 IRCC" }
        if ports.contains(5555) { return "Android ADB" }
        if ports.contains(8009) { return "Chromecast" }
        if ports.contains(9080) { return "DLNA" }
        return "未知"
    }

    static func probeOne(host: String,
                                 port: UInt16,
                                 timeout: TimeInterval,
                                 queue: DispatchQueue,
                                 completion: @escaping (Bool) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(false)
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let lock = NSLock()
        var done = false

        func finish(_ ok: Bool) {
            lock.lock()
            if done {
                lock.unlock()
                return
            }
            done = true
            lock.unlock()
            conn.cancel()
            completion(ok)
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                finish(true)
            case .failed, .cancelled, .waiting:
                finish(false)
            default:
                break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
    }
}

// MARK: - 全网段扫描兜底
//
// 常规发现（SSDP / 品牌广播 / Bonjour）会被「AP 隔离」挡掉，
// 而且广播包可能被路由器丢弃。这条兜底路径直接对手机所在网段的
// 每个地址（x.x.x.1–254）逐个探测遥控端口，不依赖任何广播。
// 无论家里网关是 192.168.1.x / 10.0.0.x / 172.16.x.x 都能覆盖。

enum SubnetScanner {
    /// 探测的遥控端口
    static let ports: [UInt16] = [6553, 6466, 8060, 3000, 3001, 8002, 8001]

    /// 扫描本机所有接口所在的 /24 网段。
    /// 返回至少开放一个遥控端口的主机及端口列表。
    static func scan(timeout: TimeInterval = 0.8,
                     maxConcurrent: Int = 160,
                     log: @escaping (String) -> Void,
                     completion: @escaping ([(host: String, ports: [UInt16])]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var hosts: Set<String> = []
            let interfaces = NetworkInfo.localInterfaces()
            for itf in interfaces {
                let parts = itf.address.components(separatedBy: ".")
                guard parts.count == 4 else { continue }
                let base = "\(parts[0]).\(parts[1]).\(parts[2])."
                for i in 1...254 {
                    hosts.insert(base + String(i))
                }
                log("网段扫描 → \(base)0/24（接口 \(itf.name)）")
            }
            // 排除本机自己的地址
            hosts.subtract(Set(interfaces.map { $0.address }))
            guard !hosts.isEmpty else {
                DispatchQueue.main.async { completion([]) }
                return
            }

            let sem = DispatchSemaphore(value: maxConcurrent)
            let group = DispatchGroup()
            let lock = NSLock()
            var results: [String: [UInt16]] = [:]
            let queue = DispatchQueue(label: "tvremote.subnetscan", attributes: .concurrent)

            for host in hosts {
                for port in ports {
                    sem.wait()
                    group.enter()
                    PortScanner.probeOne(host: host, port: port, timeout: timeout, queue: queue) { ok in
                        if ok {
                            lock.lock()
                            results[host, default: []].append(port)
                            lock.unlock()
                        }
                        sem.signal()
                        group.leave()
                    }
                }
            }
            _ = group.wait(timeout: .now() + 120)

            let found = results
                .map { (host: $0.key, ports: $0.value.sorted()) }
                .sorted { $0.host < $1.host }
            log("网段扫描完成：命中 \(found.count) 个地址，共探测 \(hosts.count * ports.count) 个端口")
            DispatchQueue.main.async { completion(found) }
        }
    }
}
