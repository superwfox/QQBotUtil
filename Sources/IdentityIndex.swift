import Foundation

// Each identity keeps its original number on disk. Merges only change the
// in-memory routing, so an unbind can never reassign a number to a stranger.
final class IdentityIndex {
    typealias Member = Bindings.Member
    private var origins = [Int:Member]()
    private var privateOrigins = [Int:String]()
    private var owners = [String:Int]()
    private var memberIDs = [Member:Int]()
    private var byID = [Int:Set<Member>]()
    private var currentPrivate = [String:Int]()
    private var privateByID = [Int:String]()
    private var unionIDs = [String:Int]()
    private var privateUnions = [String:String]()
    private(set) var next = 10001

    func reserve(_ id:Int) throws {
        guard id >= 10001, id < 9007199254740991 else { throw Failure("CSV 中的 UID 超出范围") }
        next = max(next,id+1)
    }
    func allocate() throws -> Int {
        let id = next
        try reserve(id)
        return id
    }
    func register(_ id:Int, member:Member? = nil, user:String? = nil, union:String?) throws {
        guard (origins[id] == member && privateOrigins[id] == user)
            || (origins[id] == nil && privateOrigins[id] == nil) else { throw Failure("CSV 身份编号重复") }
        if let member { origins[id] = member }
        if let user {
            privateOrigins[id] = user
            owners[user] = id
            privateUnions[user] = union
        }
        if let union { unionIDs[union] = min(unionIDs[union] ?? id,id) }
    }
    func refresh(_ user:String) {
        guard let uid = uid(user) else { return }
        if let old = currentPrivate[user] { privateByID[old] = nil }
        currentPrivate[user] = uid
        privateByID[uid] = user
    }
    func uid(_ user:String) -> Int? {
        privateUnions[user].flatMap { unionIDs[$0] } ?? owners[user]
    }
    func uid(_ key:Member) -> Int? { memberIDs[key] }
    func route(_ key:Member, base:Int, union:String?, user:String?) {
        let id = user.flatMap { uid($0) } ?? union.flatMap { unionIDs[$0] } ?? base
        if let old = memberIDs[key], old != id {
            byID[old]?.remove(key)
            if byID[old]?.isEmpty == true { byID.removeValue(forKey:old) }
        }
        memberIDs[key] = id
        byID[id,default:[]].insert(key)
    }
    func resolve(_ value:Any?) throws -> Int {
        guard let id = value as? Int else { throw Failure("uid 必须是数字") }
        if let key = origins[id], let actual = uid(key) { return actual }
        if let u = privateOrigins[id], let actual = uid(u) { return actual }
        throw Failure("未知 uid")
    }
    func user(_ uid:Int) -> String? { privateByID[uid] }
    func members(_ uid:Int) -> Set<Member> { byID[uid] ?? [] }
}
