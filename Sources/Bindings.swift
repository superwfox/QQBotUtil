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
        var union: String?
        var manual: String?
    }
    private var groups = [String:[String:Record]]()
    private var users = [String:String]()
    private var byUnion = [String:String]()
    // Pending group identities can arrive before the first private message.
    private var byMemberUnion = [String:Set<Member>]()
    private var reverse = [String:Set<Member>]()
    private let root: URL
    private let app: String
    private let privateHeader = "app_id,user_openid,union_openid"
    private let groupHeader = "app_id,group_openid,member_openid,union_openid,manual_user_openid"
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
        guard lines.first.map(String.init) == header else { throw bad }
        let count = header.split(separator:",").count
        return try lines.dropFirst().map { line in
            let f = line.split(separator:",",omittingEmptySubsequences:false).map(String.init)
            guard f.count == count, f[0] == app else { throw bad }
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
        if fm.fileExists(atPath:privateFile.path) {
            for f in try rows(privateFile,privateHeader) {
                let u = try identifier(f[1]), value = try identifier(f[2])
                guard users[u] == nil, byUnion[value] == nil else { throw Failure("私聊身份重复") }
                users[u] = value
                byUnion[value] = u
            }
        } else {
            try write(privateHeader,[],privateFile)
        }
        for name in try fm.contentsOfDirectory(atPath:root.path)
            where name.hasPrefix("group_") && name.hasSuffix(".csv") {
            let group = try identifier(String(name.dropFirst(6).dropLast(4)).replacingOccurrences(of:"%2F",with:"/"))
            let file = try groupFile(group)
            guard file.lastPathComponent == name else { throw Failure("群文件名不规范") }
            for f in try rows(file,groupHeader) {
                let key = try Member(f[1],f[2])
                guard key.group == group, groups[group]?[key.member] == nil,
                      !f[3].isEmpty || !f[4].isEmpty else { throw Failure("群成员重复、为空或群不匹配") }
                var r = Record()
                if !f[3].isEmpty { r.union = try identifier(f[3]) }
                if !f[4].isEmpty { r.manual = try identifier(f[4]) }
                groups[group,default:[:]][key.member] = r
                if let value = r.union { byMemberUnion[value,default:[]].insert(key) }
                index(key)
            }
        }
    }
    private func write(_ header:String, _ rows:[String], _ file:URL) throws {
        let csv = ([header] + rows).joined(separator:"\n") + "\n"
        try Data(csv.utf8).write(to:file,options:.atomic)
    }
    private func record(_ key:Member) -> Record {
        groups[key.group]?[key.member] ?? Record()
    }
    private func conflict(_ r:Record) -> Bool {
        guard let value = r.union, let u = r.manual else { return false }
        return (users[u].map { $0 != value } ?? false) ||
               (byUnion[value].map { $0 != u } ?? false)
    }
    func lookup(_ key:Member) -> String? {
        let r = record(key)
        if let u = r.union.flatMap({ byUnion[$0] }) { return u }
        return conflict(r) ? nil : r.manual
    }
    private func index(_ key:Member) {
        if let u = lookup(key) { reverse[u,default:[]].insert(key) }
    }
    private func unindex(_ key:Member) {
        guard let u = lookup(key) else { return }
        reverse[u]?.remove(key)
        if reverse[u]?.isEmpty == true { reverse.removeValue(forKey:u) }
    }
    private func save(_ key:Member, _ r:Record) throws {
        var group = groups[key.group] ?? [:]
        group[key.member] = r.union == nil && r.manual == nil ? nil : r
        let lines = group.map { member, row in
            [app,key.group,member,row.union ?? "",row.manual ?? ""].joined(separator:",")
        }
        try write(groupHeader,lines,groupFile(key.group))
        unindex(key)
        groups[key.group] = group
        if let value = r.union { byMemberUnion[value,default:[]].insert(key) }
        index(key)
    }
    func observe(_ key:Member?, user:String?, union:String?) throws {
        guard let union, !union.isEmpty else { return }
        let value = try identifier(union)
        if let key {
            var r = record(key)
            if r.union == value { return }
            guard r.union == nil else { throw Failure("群成员 union_openid 发生变化") }
            r.union = value
            try save(key,r)
        } else if let user {
            let u = try identifier(user)
            if users[u] == value { return }
            guard users[u] == nil, byUnion[value] == nil else { throw Failure("私聊 union_openid 冲突") }
            var lines = users.map { [app,$0.key,$0.value].joined(separator:",") }
            lines.append([app,u,value].joined(separator:","))
            try write(privateHeader,lines,privateFile)
            // Re-evaluate both new automatic matches and existing manual links.
            let affected = (byMemberUnion[value] ?? []).union(reverse[u] ?? [])
            for key in affected { unindex(key) }
            users[u] = value
            byUnion[value] = u
            for key in affected { index(key) }
        }
    }
    func command(_ action:String, _ req:JSON) throws -> JSON {
        if action == "lookup", req["group_openid"] == nil {
            let u = try identifier(req["user_openid"])
            return ["members": (reverse[u] ?? []).map {
                ["group_openid":$0.group,"member_openid":$0.member]
            }]
        }
        let key = try Member(req["group_openid"],req["member_openid"])
        var r = record(key)
        if action == "bind" {
            let u = try identifier(req["user_openid"])
            if let old = lookup(key) {
                guard old == u else { throw Failure("成员已有其他绑定") }
            } else {
                guard r.manual == nil else { throw Failure("请先解除冲突的手动绑定") }
                r.manual = u
                guard !conflict(r) else { throw Failure("手动关联与 QQ 身份冲突") }
                try save(key,r)
            }
        } else if action == "unbind" {
            guard r.manual != nil else { throw Failure("没有手动绑定") }
            r.manual = nil
            try save(key,r)
        }
        let auto = r.union.flatMap { byUnion[$0] } != nil
        return ["user_openid":lookup(key) as Any? ?? NSNull(),
                "manual_conflict":conflict(r),
                "source":auto ? "union" : (lookup(key) == nil ? "none" : "manual")]
    }
}
