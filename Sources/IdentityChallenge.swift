import Foundation

@MainActor final class IdentityChallenge {
    private struct Ticket {
        let user:String
        let expires:ContinuousClock.Instant
    }
    private var tickets = [String:Ticket]()
    private var latest = [String:String]()
    private struct Attempts {
        var count:Int
        let until:ContinuousClock.Instant
    }
    private var attempts = [Bindings.Member:Attempts]()

    func invalidate(_ code:String) {
        if let ticket = tickets.removeValue(forKey:code), latest[ticket.user] == code {
            latest[ticket.user] = nil
        }
    }

    func issue(for user:String) throws -> String {
        if let old = latest[user] { invalidate(old) }
        guard tickets.count < 4096 else { throw Failure("绑定请求繁忙，请稍后重试") }
        var code:String
        repeat { code = String(Int.random(in:100000...999999)) } while tickets[code] != nil
        let deadline = ContinuousClock.now.advanced(by:.seconds(300))
        tickets[code] = Ticket(user:user,expires:deadline)
        latest[user] = code
        let issued = code
        Task { [weak self] in
            try? await Task.sleep(until:deadline,clock:.continuous)
            if self?.tickets[issued]?.expires == deadline { self?.invalidate(issued) }
        }
        return code
    }

    func revoke(_ code:String, user:String) {
        if tickets[code]?.user == user { invalidate(code) }
    }

    // Consume before checking binding conflicts. A publicly submitted code
    // cannot be retried against another member after a rejected binding.
    func confirm(_ code:String, member:Bindings.Member, bindings:Bindings) -> String {
        let now = ContinuousClock.now
        if let window = attempts[member], window.until > now, window.count >= 5 {
            invalidate(code)
            return "尝试次数过多，请稍后重新私聊获取绑定码"
        }
        guard let ticket = tickets[code], ticket.expires > now else {
            invalidate(code)
            if let window = attempts[member], window.until > now {
                attempts[member]?.count += 1
            } else {
                let until = now.advanced(by:.seconds(60))
                attempts[member] = Attempts(count:1,until:until)
                Task { [weak self] in
                    try? await Task.sleep(until:until,clock:.continuous)
                    if self?.attempts[member]?.until == until { self?.attempts[member] = nil }
                }
            }
            return "绑定码无效或已过期，请私聊发送「绑定」重新获取"
        }
        invalidate(code)
        do {
            _ = try bindings.command("bind",["group_openid":member.group,
                "member_openid":member.member,"user_openid":ticket.user])
            attempts[member] = nil
            return "绑定成功，请重新发送原指令"
        } catch {
            return "绑定失败，请核对已有绑定或联系管理员。请勿重复使用该码"
        }
    }

    static func groupCode(_ content:String, isAt:Bool) -> String? {
        var text = content.trimmingCharacters(in:.whitespacesAndNewlines)
        if isAt {
            text = text.replacingOccurrences(of:"^<@!?[A-Za-z0-9_-]+>\\s*",with:"",options:.regularExpression)
        }
        let parts = text.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 2, parts[0] == "绑定", parts[1].utf8.count == 6,
              parts[1].utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return String(parts[1])
    }
}
