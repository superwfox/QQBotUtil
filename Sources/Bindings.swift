import Foundation

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

typealias JSON = [String: Any]
func identifier(_ value: Any?) throws -> String {
    guard let s = value as? String, !s.isEmpty, s.utf8.count <= 512,
          s.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
              (97...122).contains($0) || [45,46,95,61,43,47].contains($0) }),
          s != ".", s != ".." else { throw Failure("OpenID 缺失或格式错误") }
    return s
}

// Only restricted identifiers are written, so no CSV field needs quoting.
final class Bindings {
    struct Member: Hashable {
        let group: String
        let member: String
        init(_ group: Any?, _ member: Any?) throws {
            self.group = try identifier(group)
            self.member = try identifier(member)
        }
    }
    private struct Record {
        let base: Int
        var union: String?
        var manual: String?
    }
    let ids = IdentityIndex()
    private var awaitingFirstMessage = Set<String>()
    func isFirstPrivate(_ u:String) -> Bool { privateBases[u] == nil || awaitingFirstMessage.contains(u) }
    private var privateBases = [String:Int]()
    private var groups = [String:[String:Record]]()
    private var users = [String:String]()
    private var byUnion = [String:String]()
    // Pending group identities can arrive before the first private message.
    private var byMemberUnion = [String:Set<Member>]()
    private var claims = [String:Set<Member>]()
    private var manualByUnion = [String:String]()
    private var reverse = [String:Set<Member>]()
    private let root: URL
    private let app: String
    private let privateHeader = "app_id,user_openid,union_openid,base_uid,private_seen,group_uid"
    private var anchors = [String:Int]()
    private let groupHeader = "app_id,group_openid,member_openid,union_openid,manual_user_openid,base_uid"
    private var privateFile: URL { root.appendingPathComponent("private.csv") }

    private func groupFile(_ group: String) throws -> URL {
        let name = "group_" + group.replacingOccurrences(of:"/",with:"%2F") + ".csv"
        guard name.utf8.count <= 255 else { throw Failure("群标识超过文件名长度限制") }
        let url = root.appendingPathComponent(name)
        // Do not overwrite a differently cased group on case-insensitive volumes.
        if FileManager.default.fileExists(atPath:url.path),
           try url.resourceValues(forKeys:[.nameKey]).name != name {
            throw Failure("群文件名大小写冲突")
        }
        return url
    }
    private func rows(_ url:URL, _ header:String) throws -> [[String]] {
        let lines = try String(contentsOf:url,encoding:.utf8).split(whereSeparator:{ $0.isNewline })
        let bad = Failure("\(url.lastPathComponent) 格式错误或 AppID 不一致")
        let previous = String(privateHeader.dropLast(",group_uid".count))
        let withID = header == privateHeader ? String(previous.dropLast(",private_seen".count)) : header
        let missingAnchor = header == privateHeader && lines.first.map(String.init) == previous
        let legacy = lines.first == withID.dropLast(",base_uid".count)
        let missingSeen = header == privateHeader && lines.first.map(String.init) == withID
        guard legacy || missingAnchor || missingSeen || lines.first.map(String.init) == header else { throw bad }
        let count = header.split(separator:",").count
        return try lines.dropFirst().map { line in
            var f = line.split(separator:",",omittingEmptySubsequences:false).map(String.init)
            if legacy { f.append("") }
            if header == privateHeader && (legacy || missingSeen) { f.append("1") }
            if header == privateHeader && (legacy || missingSeen || missingAnchor) { f.append("") }
            guard f.count == count, f[0] == app else { throw bad }
            if !legacy {
                guard let id = Int(f[header == privateHeader ? 3 : 5]) else { throw bad }
                try ids.reserve(id)
            }
            return f
        }
    }
    init(_ root: URL, app: String) throws {
        self.root = root
        self.app = app
        let fm = FileManager.default
        if fm.fileExists(atPath:root.appendingPathComponent("bindings.csv").path) {
            throw Failure("检测到旧 bindings.csv，请先迁移身份数据")
        }
        // Reserve all persisted numbers before allocating for any old-format file.
        let exists = fm.fileExists(atPath:privateFile.path)
        let priv = exists ? try rows(privateFile,privateHeader) : []
        var files = [String:[[String]]]()
        for name in try fm.contentsOfDirectory(atPath:root.path)
            where name.hasPrefix("group_") && name.hasSuffix(".csv") {
            let group = try identifier(String(name.dropFirst(6).dropLast(4)).replacingOccurrences(of:"%2F",with:"/"))
            let file = try groupFile(group)
            guard file.lastPathComponent == name else { throw Failure("群文件名不规范") }
            files[group] = try rows(file,groupHeader)
        }
        var savePrivate = !exists
        var migrate = Set<String>()
        for f in priv {
            let u = try identifier(f[1])
            guard privateBases[u] == nil else { throw Failure("私聊身份重复") }
            if !f[2].isEmpty {
                let value = try identifier(f[2])
                guard byUnion[value] == nil else { throw Failure("私聊统一身份重复") }
                users[u] = value
                byUnion[value] = u
            }
            guard f[4] == "0" || f[4] == "1" else { throw Failure("private_seen 应为 0 或 1") }
            if f[4] == "0" { awaitingFirstMessage.insert(u) }
            if f[3].isEmpty { savePrivate = true }
            let base = try Int(f[3]) ?? ids.allocate()
            if !f[5].isEmpty {
                guard let anchor = Int(f[5]) else { throw Failure("group_uid 格式错误") }
                anchors[u] = anchor
            }
            privateBases[u] = base
            try ids.register(base,user:u,union:users[u])
        }
        for group in files.keys.sorted() {
            for f in files[group] ?? [] {
                let key = try Member(f[1],f[2])
                guard key.group == group, groups[group]?[key.member] == nil else { throw Failure("群成员重复或群不匹配") }
                if f[5].isEmpty { migrate.insert(group) }
                var r = Record(base:try Int(f[5]) ?? ids.allocate())
                if !f[3].isEmpty { r.union = try identifier(f[3]) }
                if !f[4].isEmpty {
                    let u = try identifier(f[4])
                    r.manual = u
                    if privateBases[u] == nil {
                        let base = try ids.allocate()
                        awaitingFirstMessage.insert(u)
                        privateBases[u] = base
                        try ids.register(base,user:u,union:nil)
                        savePrivate = true
                    }
                }
                try ids.register(r.base,member:key,union:r.union)
                if let u = r.manual { claims[u,default:[]].insert(key) }
                groups[group,default:[:]][key.member] = r
                if let value = r.union { byMemberUnion[value,default:[]].insert(key) }
            }
        }
        for value in byMemberUnion.keys { refreshManual(value) }
        for (group,records) in groups {
            for member in records.keys { index(try Member(group,member)) }
        }
        try reconcile(Set(privateBases.keys), forceWrite:savePrivate, startup:true)
        for g in migrate { try writeGroup(g,groups[g] ?? [:]) }
    }
    private func write(_ header:String, _ rows:[String], _ file:URL) throws {
        let csv = ([header] + rows).joined(separator:"\n") + "\n"
        try Data(csv.utf8).write(to:file,options:.atomic)
    }
    private func writePrivate(_ bases:[String:Int], _ values:[String:String], _ pending:Set<String>) throws {
        let rows = bases.map { user, base in
            let anchor = anchors[user].map { String($0) } ?? ""
            return [app,user,values[user] ?? "",String(base),pending.contains(user) ? "0" : "1",anchor].joined(separator:",")
        }
        try write(privateHeader,rows,privateFile)
    }
    private func writeGroup(_ group:String,_ records:[String:Record]) throws {
        let lines = records.map { member,row in
            [app,group,member,row.union ?? "",row.manual ?? "",String(row.base)].joined(separator:",")
        }
        try write(groupHeader,lines,groupFile(group))
    }
    private func record(_ key:Member) -> Record? { groups[key.group]?[key.member] }
    private func conflict(_ r:Record) -> Bool {
        guard let value = r.union, let u = r.manual else { return false }
        return (users[u].map { $0 != value } ?? false) ||
               (byUnion[value].map { $0 != u } ?? false)
    }
    // A verified shared union also links group-only identities. Never choose
    // arbitrarily between contradictory manual claims on the same union.
    private func refreshManual(_ value:String) {
        var candidate:String?
        for key in byMemberUnion[value] ?? [] {
            guard let r = record(key), let user = r.manual, !conflict(r) else { continue }
            if let candidate, candidate != user {
                manualByUnion[value] = nil
                return
            }
            candidate = user
        }
        manualByUnion[value] = candidate
    }
    func lookup(_ key:Member) -> String? {
        guard let r = record(key) else { return nil }
        if let value = r.union { return byUnion[value] ?? manualByUnion[value] }
        return r.manual
    }
    private func index(_ key:Member) {
        guard let r = record(key) else { return }
        let u = lookup(key)
        if let u { reverse[u,default:[]].insert(key) }
        ids.route(key,base:r.base,union:r.union,user:u)
    }
    private func unindex(_ key:Member) {
        guard let u = lookup(key) else { return }
        reverse[u]?.remove(key)
        if reverse[u]?.isEmpty == true { reverse.removeValue(forKey:u) }
    }
    // Keep the first linked group across restarts, even if a later group has a lower base.
    private func reconcile(_ touched:Set<String>, forceWrite:Bool = false, startup:Bool = false) throws {
        var changed = forceWrite
        for user in touched {
            let members = reverse[user] ?? []
            let bases = members.compactMap { record($0)?.base }
            let old = anchors[user]
            let anchor = old.flatMap { bases.contains($0) ? $0 : nil } ?? bases.min()
            ids.refresh(user,anchor:anchor)
            if old != anchor {
                anchors[user] = anchor
                changed = true
            }
            if startup || old != anchor { for key in members { index(key) } }
        }
        if changed { try writePrivate(privateBases,users,awaitingFirstMessage) }
    }
    private func save(_ key:Member, _ r:Record) throws {
        var group = groups[key.group] ?? [:]
        group[key.member] = r
        try writeGroup(key.group,group)
        var affected:Set<Member> = [key]
        if let value = r.union {
            if let others = byMemberUnion[value] { affected.formUnion(others) }
            if let u = byUnion[value], let others = reverse[u] { affected.formUnion(others) }
        }
        var touched = Set(affected.compactMap { lookup($0) })
        for k in affected { unindex(k) }
        if let old = record(key)?.manual { claims[old]?.remove(key) }
        if let u = r.manual { claims[u,default:[]].insert(key) }
        groups[key.group] = group
        try ids.register(r.base,member:key,union:r.union)
        if let value = r.union {
            byMemberUnion[value,default:[]].insert(key)
            refreshManual(value)
        }
        for k in affected { index(k) }
        touched.formUnion(affected.compactMap { lookup($0) })
        try reconcile(touched)
    }
    private func ensurePrivate(_ u:String,_ value:String?, received:Bool = false) throws {
        var pending = awaitingFirstMessage
        if received { pending.remove(u) }
        else if privateBases[u] == nil { pending.insert(u) }
        if privateBases[u] != nil && (value == nil || users[u] == value) {
            if received && awaitingFirstMessage.contains(u) {
                try writePrivate(privateBases,users,pending)
                awaitingFirstMessage = pending
            }
            return
        }
        if let value, users[u] != nil || byUnion[value] != nil { throw Failure("私聊 union_openid 冲突") }
        let base = try privateBases[u] ?? ids.allocate()
        var bases = privateBases, values = users
        bases[u] = base
        values[u] = value
        try writePrivate(bases,values,pending)
        awaitingFirstMessage = pending
        var affected = (reverse[u] ?? []).union(claims[u] ?? [])
        if let value, let others = byMemberUnion[value] { affected.formUnion(others) }
        let linked = Set(affected.compactMap { record($0)?.union })
        for link in linked { affected.formUnion(byMemberUnion[link] ?? []) }
        var touched = Set(affected.compactMap { lookup($0) })
        for k in affected { unindex(k) }
        privateBases = bases
        users = values
        if let value { byUnion[value] = u }
        try ids.register(base,user:u,union:value)
        touched.insert(u)
        for link in linked { refreshManual(link) }
        for k in affected { index(k) }
        touched.formUnion(affected.compactMap { lookup($0) })
        try reconcile(touched)
    }
    func observe(_ key:Member?, user:String?, union:String?) throws {
        let value = try union.flatMap { $0.isEmpty ? nil : try identifier($0) }
        if let key {
            let current = record(key)
            if let current, value == nil || current.union == value { return }
            guard current?.union == nil else { throw Failure("群成员 union_openid 发生变化") }
            var r = try current ?? Record(base:ids.allocate())
            r.union = value
            try save(key,r)
        } else if let user { try ensurePrivate(identifier(user),value,received:true) }
    }
    func publicID(_ uid:Int?) -> Any {
        guard let uid, !ids.members(uid).isEmpty else { return NSNull() }
        return uid
    }
    func privateTarget(_ value:Any?) throws -> String {
        let uid = try ids.resolve(value)
        guard let user = ids.user(uid) else { throw Failure("user_id 暂无私聊身份") }
        return user
    }
    func command(_ action:String, _ req:JSON) throws -> JSON {
        if req["user_id"] != nil && req["user_openid"] != nil {
            throw Failure("请只提供 user_id 或 user_openid")
        }
        if action == "lookup", req["group_openid"] == nil {
            let uid:Int?
            if let value = req["user_id"] { uid = try ids.resolve(value) }
            else { uid = ids.uid(try identifier(req["user_openid"])) }
            guard let uid else { return ["members":[],"user_id":NSNull()] }
            return ["user_id":publicID(uid),"user_openid":ids.user(uid) as Any? ?? NSNull(),
                    "members":ids.members(uid).map { ["group_openid":$0.group,"member_openid":$0.member] }]
        }
        let key = try Member(req["group_openid"],req["member_openid"])
        if action == "bind" {
            let u = try req["user_id"] != nil ? privateTarget(req["user_id"]) : identifier(req["user_openid"])
            if let old = lookup(key) {
                guard old == u else { throw Failure("成员已有其他绑定") }
            } else {
                var r = try record(key) ?? Record(base:ids.allocate())
                guard r.manual == nil else { throw Failure("请先解除冲突的手动绑定") }
                r.manual = u
                guard !conflict(r) else { throw Failure("手动关联与 QQ 身份冲突") }
                try ensurePrivate(u,nil)
                try save(key,r)
            }
        } else if action == "unbind" {
            guard var r = record(key), r.manual != nil else { throw Failure("没有手动绑定") }
            r.manual = nil
            try save(key,r)
        }
        let auto = record(key)?.union.flatMap { byUnion[$0] } != nil
        return ["user_id":publicID(ids.uid(key)),"user_openid":lookup(key) as Any? ?? NSNull(),
                "manual_conflict":record(key)?.manual.map { lookup(key) != $0 } ?? false,
                "source":auto ? "union" : (lookup(key) == nil ? "none" : "manual")]
    }
}
