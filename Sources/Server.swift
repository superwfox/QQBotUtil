import Foundation
import Network
import Darwin

@main @MainActor final class Server {
    private static let colorLogs = isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["TERM"] != "dumb"
    private static let wsOut = colorLogs ? "\u{001B}[33m[WS 出]\u{001B}[0m" : "[WS 出]"
    private static let wsIn = colorLogs ? "\u{001B}[34m[WS 收]\u{001B}[0m" : "[WS 收]"

    final class Peer {
        let socket:NWConnection
        var authenticated = false
        var pending = 0
        init(_ socket:NWConnection) { self.socket = socket }
    }
    let listener:NWListener
    let token:String
    let qq:QQ
    let bindings:Bindings
    private let challenge = IdentityChallenge()
    var peers = [UUID:Peer]()
    static var current:Server?
    static func main() {
        umask(0o077)
        do {
            let root = URL(fileURLWithPath:CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
            let config = try String(contentsOf:root.appendingPathComponent("config.yaml"), encoding:.utf8)
            var fields = [String:String]()
            for line in config.split(whereSeparator: { $0.isNewline }) {
                let s = line.trimmingCharacters(in:.whitespaces)
                if s.isEmpty || s.hasPrefix("#") { continue }
                let pair = s.split(separator:":",maxSplits:1,omittingEmptySubsequences:false)
                let k = String(pair[0])
                guard pair.count == 2, ["app_id","app_secret","ws_port","ws_token"].contains(k),
                      fields[k] == nil else { throw Failure("config.yaml 字段不正确或重复") }
                let v = pair[1].trimmingCharacters(in:.whitespaces)
                if k == "ws_token" && v.isEmpty {
                    throw Failure("ws_token 不能留白。如需关闭鉴权，请显式填写 ws_token: \"\"")
                }
                if v.hasPrefix("\"") {
                    fields[k] = try JSONDecoder().decode(String.self,from:Data(v.utf8))
                } else { fields[k] = v }
            }
            guard let app = fields["app_id"], !app.isEmpty, app.allSatisfy({ $0.isNumber }),
                  let secret = fields["app_secret"], !secret.isEmpty,
                  let token = fields["ws_token"], token.isEmpty || token.count >= 24,
                  let p = UInt16(fields["ws_port"] ?? "3001"), p > 0,
                  let port = NWEndpoint.Port(rawValue:p) else {
                throw Failure("请填写 config.yaml 中的 app_id 和 app_secret，检查端口及 ws_token（至少 24 个字符，显式空字符串可关闭鉴权）")
            }
            current = try Server(port,token,QQ(app:app,secret:secret),
                Bindings(root,app:app))
            dispatchMain()
        } catch { print(error.localizedDescription); exit(1) }
    }

    init(_ port:NWEndpoint.Port,_ token:String,_ qq:QQ,_ bindings:Bindings) throws {
        self.qq = qq
        self.token = token
        self.bindings = bindings
        let options = NWProtocolWebSocket.Options()
        if token.isEmpty {
            print("警告：本机 WebSocket 免鉴权，能连接此端口的进程和网页均可读取消息、发送消息和修改绑定。")
        }
        options.autoReplyPing = true
        options.maximumMessageSize = 12 * 1024 * 1024
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(options,at:0)
        params.requiredLocalEndpoint = .hostPort(host:.ipv4(.loopback),port:port)
        listener = try NWListener(using:params)
        listener.newConnectionHandler = { [weak self] c in
            Task { @MainActor in self?.accept(c) }
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: print("ws://127.0.0.1:\(port)")
            case .failed(let error): print(error); exit(1)
            default: break
            }
        }
        qq.event = { [weak self] kind,d in self?.broadcast(kind,d) }
        listener.start(queue:.main)
        Task { await qq.run() }
    }

    func accept(_ c:NWConnection) {
        guard peers.count < 32 else { c.cancel(); return }
        let id = UUID()
        let peer = Peer(c)
        peer.authenticated = token.isEmpty
        peers[id] = peer
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { @MainActor in self?.drop(id) }
            default: break
            }
        }
        c.start(queue:.main)
        receive(id)
        guard !token.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline:.now()+10) { [weak self] in
            if self?.peers[id]?.authenticated == false { self?.drop(id) }
        }
    }
    func drop(_ id:UUID) { peers.removeValue(forKey:id)?.socket.cancel() }
    func receive(_ id:UUID) {
        peers[id]?.socket.receiveMessage { [weak self] data,ctx,_,error in
            let meta = ctx?.protocolMetadata(definition:NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            Task { @MainActor in
                guard let self else { return }
                guard error == nil, let op = meta?.opcode, op != .close else { self.drop(id); return }
                if op == .ping || op == .pong { self.receive(id); return }
                guard op == .text, let data else { self.drop(id); return }
                await self.handle(id,data)
                self.receive(id)
            }
        }
    }
    private func requestSummary(_ req:JSON) -> String {
        let action = req["action"] as? String ?? ""
        let known = ["auth","status","askForIdentity","send","lookup","bind","unbind"]
        let label = known.contains(action) ? action : "unknown"
        let raw = (req["id"] as? String) ?? (req["id"] as? NSNumber)?.stringValue ?? "-"
        let ref = raw.range(of:"^[A-Za-z0-9_.:-]{1,64}$", options:.regularExpression) == nil ? "-" : raw
        return "\(label) id=\(ref)"
    }

    private func messageLine(_ content:String?) -> String {
        guard let content, !content.isEmpty else { return "" }
        let safe = token.isEmpty ? content : content.replacingOccurrences(of:token,with:"[hidden]")
        let text = safe.replacingOccurrences(of:"(绑定\\s*|验证码[：: ]*|^\\s*)[0-9]{6}(?![0-9])",
                                             with:"$1******",options:.regularExpression)
        let line = text.components(separatedBy:"\r\n").joined(separator:"\n")
            .components(separatedBy:.newlines).joined(separator:"\\n")
            .components(separatedBy:.controlCharacters).joined(separator:" ")
        return "\nrawMsg : " + line
    }

    func send(_ id:UUID,_ data:Data, summary:String, bodyLine:String = "") {
        guard let peer = peers[id] else { return }
        guard peer.pending + data.count <= 4*1024*1024 else {
            print("\(Server.wsOut) \(id.uuidString.prefix(6)) \(summary) 队列已满\(bodyLine)")
            drop(id)
            return
        }
        peer.pending += data.count
        let ctx = NWConnection.ContentContext(identifier:"json", metadata:[NWProtocolWebSocket.Metadata(opcode:.text)])
        peer.socket.send(content:data,contentContext:ctx,isComplete:true,completion:.contentProcessed { [weak self] err in
            Task { @MainActor in
                let state = err == nil ? "已发送" : "发送失败"
                print("\(Server.wsOut) \(id.uuidString.prefix(6)) \(summary) \(state)\(bodyLine)")
                self?.peers[id]?.pending -= data.count
                if err != nil { self?.drop(id) }
            }
        })
    }
    func handle(_ id:UUID,_ data:Data) async {
        guard let peer = peers[id] else { return }
        guard peer.authenticated || data.count <= 65536 else { drop(id); return }
        var response:JSON = ["ok":false]
        var summary = "invalid"
        do {
            let req = try object(data)
            summary = requestSummary(req)
            let bodyLine = peer.authenticated && (req["action"] as? String) == "send" ? messageLine(req["content"] as? String) : ""
            print("\(Server.wsIn) \(id.uuidString.prefix(6)) \(summary) \(data.count)B\(bodyLine)")
            response["id"] = req["id"]
            let action = req["action"] as? String ?? ""
            if !peer.authenticated {
                guard action == "auth", req["token"] as? String == token else {
                    print("\(Server.wsIn) \(id.uuidString.prefix(6)) 鉴权失败")
                    drop(id)
                    return
                }
                peer.authenticated = true
                response["online"] = qq.online
            } else {
                switch action {
                case "auth" where token.isEmpty: response["online"] = qq.online
                case "status": response["online"] = qq.online
                case "askForIdentity":
                    response["data"] = try await askForIdentity(req)
                case "send":
                    response["data"] = try await qq.send(req,bindings:bindings) { scene,target,message in
                        let key = Query(scene:scene,target:target,message:message)
                        self.queries.removeValue(forKey:key)?.cancel()
                    }
                case "lookup","bind","unbind": response["data"] = try bindings.command(action,req)
                default: throw Failure("未知 action")
                }
            }
            response["ok"] = true
        } catch { response["error"] = error.localizedDescription }
        if summary == "invalid" { print("\(Server.wsIn) \(id.uuidString.prefix(6)) 无效请求") }
        var status = response["ok"] as? Bool == true ? "ok" : "error"
        if let error = response["error"] as? String,
           let range = error.range(of:"^QQ HTTP [0-9]+ code=-?[0-9]+", options:.regularExpression) {
            status += " " + String(error[range])
        }
        if let result = try? encode(response) { send(id,result,summary:"\(summary) \(status)") }
        else { print("\(Server.wsOut) \(summary) 编码失败") }
    }
    private struct Query: Hashable {
        let scene: String
        let target: String
        let message: String
    }
    private var queries = [Query:Task<Void,Never>]()

    // Remember only the sender and routing key. Keep no message content.
    private struct Recent {
        let key:Query
        let member:Bindings.Member
        let expires:ContinuousClock.Instant
    }
    private var recent = [Query:Recent]()
    private var slots = [Recent?](repeating:nil,count:4096)
    private var cursor = 0

    private func remember(_ member:Bindings.Member, message:String) {
        let key = Query(scene:"group",target:member.group,message:message)
        guard recent[key] == nil else { return }
        if let old = slots[cursor], recent[old.key]?.expires == old.expires {
            recent[old.key] = nil
        }
        let item = Recent(key:key,member:member,expires:ContinuousClock.now.advanced(by:.seconds(120)))
        slots[cursor] = item
        cursor = (cursor + 1) % slots.count
        recent[key] = item
    }

    private func askForIdentity(_ req:JSON) async throws -> JSON {
        let group = try identifier(req["group_openid"])
        guard let message = req["msg_id"] as? String, !message.isEmpty else {
            throw Failure("askForIdentity 需要原群消息 msg_id")
        }
        let key = Query(scene:"group",target:group,message:message)
        guard let item = recent.removeValue(forKey:key), item.expires > ContinuousClock.now else {
            throw Failure("找不到待提醒的群消息，可能已处理或过期")
        }
        guard bindings.lookup(item.member) == nil else { throw Failure("该群成员已绑定") }
        queries.removeValue(forKey:key)?.cancel()
        let reply:JSON = ["scene":"group","group_openid":group,"msg_id":message,
                           "content":"此功能需要绑定身份。请私聊机器人发送「绑定」，再回本群发送「绑定 六位码」。请只使用自己收到的码。"]
        return try await qq.send(reply,bindings:bindings)
    }

    private func scheduleFallback(_ kind:String, _ d:JSON, _ author:JSON) {
        guard let content = d["content"] as? String, content == "cf" || content == "查服",
              let message = d["id"] as? String, !message.isEmpty else { return }
        let direct = kind == "C2C_MESSAGE_CREATE"
        let field = direct ? "user_openid" : "group_openid"
        let recipient = direct ? (author["user_openid"] ?? author["id"]) : d["group_openid"]
        guard let target = try? identifier(recipient) else { return }
        let key = Query(scene:direct ? "private" : "group",target:target,message:message)
        guard queries[key] == nil else { return }
        let deadline = ContinuousClock.now.advanced(by:.seconds(3))
        queries[key] = Task { [weak self] in
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            guard !Task.isCancelled, let self, self.queries.removeValue(forKey:key) != nil else { return }
            let reply:JSON = ["scene":key.scene,field:target,"msg_id":message,
                              "msg_seq":1,"content":"服务器当前离线"]
            do { _ = try await self.qq.send(reply,bindings:self.bindings) }
            catch { print("查服超时回复失败",error.localizedDescription) }
        }
    }

    private func issuePrivateCode(user:String, message:String, explicit:Bool) {
        let code:String
        do { code = try challenge.issue(for:user) }
        catch { print("无法生成绑定码",error.localizedDescription); return }
        let content = "请在需要绑定的群发送「绑定 " + code + "」，5 分钟内有效，仅可使用一次。只使用自己收到的码。重新获取请私聊发送「绑定」。"
        // Leave sequence 1 available for plugin replies to the first ordinary message.
        let reply:JSON = ["scene":"private","user_openid":user,"msg_id":message,
                          "msg_seq":explicit ? 1 : 2,"content":content]
        Task {
            do { _ = try await qq.send(reply,bindings:bindings) }
            catch {
                challenge.revoke(code,user:user)
                print("绑定码发送失败，请私聊发送「绑定」重试")
            }
        }
    }

    private func confirmGroupCode(_ code:String, key:Bindings.Member, message:String) {
        let result = challenge.confirm(code,member:key,bindings:bindings)
        let reply:JSON = ["scene":"group","group_openid":key.group,"msg_id":message,"content":result]
        Task {
            do { _ = try await qq.send(reply,bindings:bindings) }
            catch { print("绑定结果通知发送失败") }
        }
    }

    private static let memberTag = try! NSRegularExpression(pattern: #"<@!?([A-Za-z0-9_.=+/-]+)>"#)

    private func nickname(_ person:JSON) -> String? {
        for field in ["nickname", "username", "nick"] {
            guard let raw = person[field] as? String else { continue }
            let name = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return nil
    }

    private func pluginGroupData(_ data:JSON, group:String, content:String) -> JSON {
        guard content.contains("<@") else { return data }
        var bots = Set<String>()
        if let id = qq.botID { bots.insert(id) }
        var aliases = [String:String]()
        var names = [String:String]()
        for item in data["mentions"] as? [JSON] ?? [] {
            let ids = [item["member_openid"] as? String, item["id"] as? String].compactMap { $0 }
            if item["is_you"] as? Bool == true || item["bot"] as? Bool == true ||
                ids.contains(where: { $0 == qq.botID }) {
                bots.formUnion(ids)
            } else if let member = ids.first {
                for id in ids { aliases[id] = member }
                if let name = nickname(item) { names[member] = name }
            }
        }
        let text = content as NSString
        var output = ""
        var cursor = 0
        for match in Self.memberTag.matches(in:content,range:NSRange(location:0,length:text.length)) {
            let id = text.substring(with:match.range(at:1))
            let member = aliases[id] ?? id
            guard !bots.contains(id), !bots.contains(member) else { continue }
            let key = try? Bindings.Member(group,member)
            let uid = key.flatMap { bindings.ids.uid($0) }
            let label = uid.map(String.init) ?? names[member] ?? "null"
            output += text.substring(with:NSRange(location:cursor,length:match.range.location-cursor))
            output += "@" + label
            cursor = NSMaxRange(match.range)
        }
        guard cursor > 0 else { return data }
        var result = data
        result["content"] = output + text.substring(from:cursor)
        return result
    }

    private func resolveMention(_ data:JSON, group:String, content:String, payload:inout JSON) {
        let mentions = data["mentions"] as? [JSON] ?? []
        let prefix = content.trimmingCharacters(in:.whitespacesAndNewlines)
        guard prefix.hasPrefix("<@") || !mentions.isEmpty else { return }
        var targets = Set<String>()
        for item in mentions {
            if item["is_you"] as? Bool == true || item["bot"] as? Bool == true { continue }
            guard let id = (item["member_openid"] ?? item["id"]) as? String else {
                payload["unresolved_mention"] = true
                return
            }
            if id != qq.botID { targets.insert(id) }
        }
        if targets.isEmpty && (!mentions.isEmpty || qq.botID.map({
            prefix.hasPrefix("<@\($0)>") || prefix.hasPrefix("<@!\($0)>")
        }) == true) && prefix.filter({ $0 == "@" }).count <= 1 { return }
        guard targets.count == 1, let id = targets.first,
              let member = try? Bindings.Member(group,id), let uid = bindings.ids.uid(member) else {
            payload["unresolved_mention"] = true
            return
        }
        payload["mentioned_user_id"] = uid
    }

    private func mentionsSelf(_ data:JSON) -> Bool {
        let mentions = data["mentions"] as? [JSON] ?? []
        if mentions.contains(where: { $0["is_you"] as? Bool == true }) { return true }
        guard let id = qq.botID, !id.isEmpty else { return false }
        if !mentions.isEmpty {
            return mentions.contains { item in
                guard item["is_you"] as? Bool != false else { return false }
                return (item["id"] as? String) == id || (item["member_openid"] as? String) == id
            }
        }
        let content = data["content"] as? String ?? ""
        return content.contains("<@\(id)>") || content.contains("<@!\(id)>")
    }

    func broadcast(_ rawKind:String,_ d:JSON) {
        let kind = rawKind == "GROUP_MESSAGE_CREATE" && mentionsSelf(d)
            ? "GROUP_AT_MESSAGE_CREATE" : rawKind
        let author = d["author"] as? JSON ?? [:]
        scheduleFallback(kind,d,author)
        let union = author["union_openid"] as? String
        let content = d["content"] as? String ?? ""
        let message = d["id"] as? String ?? ""
        let direct = kind == "C2C_MESSAGE_CREATE"
        let code = direct ? nil : IdentityChallenge.groupCode(content,isAt:kind == "GROUP_AT_MESSAGE_CREATE")
        var payload:JSON = ["event":kind,"data":d,"user_id":NSNull(),
                            "nickname":nickname(author) as Any? ?? NSNull()]
        do {
            if kind == "C2C_MESSAGE_CREATE" {
                let user = try identifier(author["user_openid"] ?? author["id"])
                let first = bindings.isFirstPrivate(user)
                try bindings.observe(nil,user:user,union:union)
                let explicit = content.trimmingCharacters(in:.whitespacesAndNewlines) == "绑定"
                if (first || explicit) && !message.isEmpty {
                    issuePrivateCode(user:user,message:message,explicit:explicit)
                }
                payload["user_id"] = bindings.publicID(bindings.ids.uid(user))
                payload["user_openid"] = user
            } else {
                let key = try Bindings.Member(d["group_openid"],author["member_openid"] ?? author["id"])
                try bindings.observe(key,user:nil,union:union)
                if let code {
                    if !message.isEmpty { confirmGroupCode(code,key:key,message:message) }
                    else { challenge.invalidate(code) }
                }
                payload["user_id"] = bindings.publicID(bindings.ids.uid(key))
                resolveMention(d,group:key.group,content:content,payload:&payload)
                payload["data"] = pluginGroupData(d,group:key.group,content:content)
                if let user = bindings.lookup(key) {
                    payload["user_openid"] = user
                } else if code == nil && !message.isEmpty {
                    remember(key,message:message)
                }
            }
        } catch {
            if let code {
                challenge.invalidate(code)
                print("群绑定身份校验失败")
            }
            payload["binding_error"] = error.localizedDescription
        }
        guard let bytes = try? encode(payload) else { return }
        let summary = payload["binding_error"] == nil ? kind : kind + " binding_error"
        let bodyLine = messageLine(content)
        for (id,peer) in peers where peer.authenticated { send(id,bytes,summary:summary,bodyLine:bodyLine) }
    }
}
