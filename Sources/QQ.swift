import Foundation

func object(_ data: Data) throws -> JSON {
    guard let result = try JSONSerialization.jsonObject(with:data) as? JSON else {
        throw Failure("需要 JSON 对象")
    }
    return result
}
func encode(_ json: JSON) throws -> Data {
    try JSONSerialization.data(withJSONObject:json)
}

@MainActor final class QQ {
    let app: String
    private let secret: String
    private var token = ""
    private var expiry = Date.distantPast
    private var refreshing: Task<String,Error>?
    private(set) var botID:String?
    private var session = ""
    private var sequence: Int?
    private var awaitingAck = false
    private var seen = Set<[String]>()
    private var previous = Set<[String]>()
    var online = false
    var event: (String,JSON) -> Void = { _,_ in }
    init(app:String, secret:String) { self.app = app; self.secret = secret }

    private func request(_ path:String, body:JSON? = nil, auth:String? = nil) async throws -> JSON {
        guard let url = URL(string:"https://api.bot.qq.com" + path) else { throw Failure("请求地址无效") }
        var r = URLRequest(url:url, timeoutInterval:15)
        if let auth {
            r.setValue("QQBot " + auth, forHTTPHeaderField:"Authorization")
            r.setValue(app, forHTTPHeaderField:"X-Union-Appid")
        }
        if let body {
            r.httpMethod = "POST"
            r.httpBody = try encode(body)
            r.setValue("application/json", forHTTPHeaderField:"Content-Type")
        }
        let (data,response) = try await URLSession.shared.data(for:r)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401, auth == token { expiry = .distantPast }
        let result = try object(data)
        let code = (result["code"] as? NSNumber)?.intValue ?? 0
        guard (200..<300).contains(status), code == 0 else {
            let reason = auth == nil ? "鉴权失败" : result["message"] as? String ?? "请求失败"
            throw Failure("QQ HTTP \(status) code=\(code) \(reason)")
        }
        return result
    }
    private func access() async throws -> String {
        if expiry > Date() { return token }
        if let refreshing { return try await refreshing.value }
        let task = Task<String,Error> {
            let j = try await request("/app/getAppAccessToken",body:["appId":app,"clientSecret":secret])
            guard let t = j["access_token"] as? String, !t.isEmpty else { throw Failure("QQ 未返回令牌") }
            let ttl = Double(String(describing:j["expires_in"] ?? 7200)) ?? 7200
            token = t
            expiry = Date().addingTimeInterval(max(1,ttl-55))
            return t
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }
    func send(_ req:JSON, bindings:Bindings, onReply: ((String,String,String) -> Void)? = nil) async throws -> JSON {
        let route:String, target:String
        switch req["scene"] as? String {
        case "private":
            route = "users"
            if let uid = req["user_id"] {
                guard req["member_openid"] == nil, req["user_openid"] == nil else {
                    throw Failure("请仅指定一种私聊目标")
                }
                target = try bindings.privateTarget(uid)
            } else if req["member_openid"] != nil {
                let key = try Bindings.Member(req["group_openid"],req["member_openid"])
                guard req["user_openid"] == nil, let user = bindings.lookup(key) else {
                    throw Failure("群成员未关联私聊身份或重复指定目标")
                }
                target = user
            } else { target = try identifier(req["user_openid"]) }
        case "group":
            route = "groups"
            target = try identifier(req["group_openid"])
        default: throw Failure("scene 应为 private 或 group")
        }
        var message = try Outgoing(req)
        if let id = message.replyID {
            onReply?(route == "groups" ? "group" : "private",target,id)
        }
        let escaped = target.replacingOccurrences(of:"/",with:"%2F")
        let base = "/v2/\(route)/\(escaped)"
        if let file = message.upload {
            let result = try await request(base + "/files",body:file,auth:try await access())
            guard let info = result["file_info"] as? String, !info.isEmpty else {
                throw Failure("图片上传未返回 file_info")
            }
            message.body["media"] = ["file_info":info]
        }
        return try await request(base + "/messages",body:message.body,auth:try await access())
    }

    func run() async {
        var delay:UInt64 = 2
        while !Task.isCancelled {
            do {
                let t = try await access()
                let result = try await request("/gateway",auth:t)
                guard let s = result["url"] as? String, let url = URL(string:s), url.scheme == "wss",
                      let host = url.host, host.hasSuffix(".qq.com") else { throw Failure("网关地址无效") }
                try await connect(url,t)
            } catch { print("QQ 连接中断", error.localizedDescription) }
            if online { delay = 2 }
            online = false
            try? await Task.sleep(nanoseconds:delay * 1_000_000_000)
            delay = min(60,delay*2)
        }
    }
    private func write(_ ws:URLSessionWebSocketTask,_ op:Int,_ d:Any) async throws {
        let data = try encode(["op":op,"d":d])
        try await ws.send(.string(String(decoding:data,as:UTF8.self)))
    }
    private func connect(_ url:URL,_ token:String) async throws {
        let ws = URLSession.shared.webSocketTask(with:url)
        var heartbeat:Task<Void,Never>?
        let timeout = Task {
            do { try await Task.sleep(nanoseconds:30_000_000_000) } catch { return }
            ws.cancel()
        }
        defer {
            timeout.cancel()
            heartbeat?.cancel()
            ws.cancel(with:.goingAway,reason:nil)
            if !online { session = ""; sequence = nil }
        }
        ws.resume()
        while true {
            let data:Data
            switch try await ws.receive() {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: continue
            }
            let packet = try object(data)
            let d = packet["d"] as? JSON ?? [:]
            switch packet["op"] as? Int {
            case 10:
                guard let ms = d["heartbeat_interval"] as? Int, (1000...300000).contains(ms) else {
                    throw Failure("无效心跳周期")
                }
                awaitingAck = false
                heartbeat?.cancel()
                heartbeat = Task {
                    do {
                        while true {
                            try await Task.sleep(nanoseconds:UInt64(ms)*1_000_000)
                            if awaitingAck { ws.cancel(); return }
                            awaitingAck = true
                            try await write(ws,1,sequence as Any? ?? NSNull())
                        }
                    } catch { if !Task.isCancelled { ws.cancel() } }
                }
                if !session.isEmpty, let sequence {
                    try await write(ws,6,["token":"QQBot "+token,"session_id":session,"seq":sequence])
                } else {
                    try await write(ws,2,["token":"QQBot "+token,"intents":1<<25,"shard":[0,1],
                        "properties":["$os":"macOS","$browser":"QQBotUtil","$device":"Mac"]])
                }
            case 11: awaitingAck = false
            case 1: try await write(ws,1,sequence as Any? ?? NSNull())
            case 7: return
            case 9: session = ""; sequence = nil; expiry = .distantPast; return
            case 0:
                sequence = packet["s"] as? Int ?? sequence
                guard let kind = packet["t"] as? String else { continue }
                if kind == "READY" || kind == "RESUMED" {
                    timeout.cancel()
                    if kind == "READY" { botID = (d["user"] as? JSON)?["id"] as? String }
                    online = true
                    if let id = d["session_id"] as? String { session = id }
                    print("QQ",kind)
                }
                guard ["C2C_MESSAGE_CREATE","GROUP_MESSAGE_CREATE","GROUP_AT_MESSAGE_CREATE"].contains(kind) else { continue }
                if let id = d["id"] as? String {
                    let ext = (d["message_scene"] as? JSON)?["ext"] as? JSON
                    let key = [id,String(describing:d["msg_seq"] ?? ""),String(describing:ext?["msg_idx"] ?? "")]
                    if previous.contains(key) || !seen.insert(key).inserted { continue }
                    if seen.count >= 2048 { previous = seen; seen = [] }
                }
                event(kind,d)
            default: break
            }
        }
    }
}
