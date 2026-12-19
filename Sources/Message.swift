import Foundation

struct Outgoing {
    var body:JSON = [:]
    var upload:JSON?
    var replyID:String?

    init(_ req:JSON) throws {
        guard let type = (req["type"] ?? "text") as? String else { throw Failure("type 格式错误") }
        switch type {
        case "text", "reply":
            guard let text = req["content"] as? String, !text.isEmpty else { throw Failure("content 不能为空") }
            body = ["content":text,"msg_type":0]
        case "image":
            var file:JSON = ["file_type":1,"srv_send_msg":false]
            if let url = req["url"] as? String, req["file_data"] == nil,
               let parts = URLComponents(string:url), ["http","https"].contains(parts.scheme?.lowercased() ?? ""),
               let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil {
                file["url"] = url
            } else if let base64 = req["file_data"] as? String, req["url"] == nil,
                      let bytes = Data(base64Encoded:base64), !bytes.isEmpty, bytes.count <= 8*1024*1024 {
                file["file_data"] = base64
            } else { throw Failure("图片需提供 HTTP(S) url 或不超过 8 MiB 的图片原始数据对应的 Base64 file_data，二选一") }
            upload = file
            body = ["msg_type":7]
            if let caption = req["content"] as? String, !caption.isEmpty { body["content"] = caption }
        case "markdown":
            body = ["msg_type":2]
            if let text = req["content"] as? String, !text.isEmpty,
               req["custom_template_id"] == nil, req["params"] == nil {
                body["markdown"] = ["content":text]
            } else if let template = req["custom_template_id"] as? String, !template.isEmpty,
                      req["content"] == nil, let params = (req["params"] ?? []) as? [JSON] {
                let values = try params.map { item -> JSON in
                    guard let key = item["key"] as? String, !key.isEmpty,
                          let entries = item["values"] as? [String], !entries.isEmpty else {
                        throw Failure("模板参数需要 key 和非空字符串数组 values")
                    }
                    return ["key":key,"values":entries]
                }
                body["markdown"] = ["custom_template_id":template,"params":values] as JSON
            } else { throw Failure("Markdown 需提供 content 或 custom_template_id 与模板参数") }
        default: throw Failure("type 仅支持 text、reply、image、markdown")
        }
        if let id = req["msg_id"] {
            guard let id = id as? String, !id.isEmpty, let seq = (req["msg_seq"] ?? 1) as? Int, seq > 0 else {
                throw Failure("msg_id 或 msg_seq 无效")
            }
            replyID = id
            body["msg_id"] = id
            body["msg_seq"] = seq
        } else if type == "reply" || req["msg_seq"] != nil {
            throw Failure("回复需要原消息 msg_id")
        }
        if let ref = req["message_reference"] {
            guard let obj = ref as? JSON, let id = obj["message_id"] as? String, !id.isEmpty else {
                throw Failure("引用需要 message_reference.message_id")
            }
            body["message_reference"] = ["message_id":id]
        }
    }
}
