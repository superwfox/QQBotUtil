# QQBotUtil

单机器人 macOS 服务。Swift + Foundation + Network，无第三方依赖。

首次克隆后，在项目目录运行以下命令创建本机配置并生成随机令牌。已有 config.yaml 时会保留原文件。

```sh
if [ ! -e config.yaml ]; then
    (umask 077 && sed "s/^ws_token:.*/ws_token: \"$(openssl rand -hex 32)\"/" config.example.yaml > config.yaml)
fi
```

1. 在同目录 config.yaml 填 QQ 机器人 AppID 和 AppSecret（ClientSecret），保留随机生成的 ws_token。配置支持平铺的四个键、双引号字符串、十进制端口和整行 # 注释，不支持完整 YAML 语法。更改后重启。
2. 在 QQ 平台开通单聊、群聊与需要的全量权限，在目标群开启接收所有消息。按平台要求设置出口 IP 白名单。程序主动连接 QQ 的 WSS 网关，无需公网入站端口。
3. 双击 Start.command 或在终端运行 ./QQBotUtil。脚本仅在二进制缺失或源码更新时用本机 swiftc 编译。看到 READY 表示 QQ 登录成功。Ctrl+C 停止。同目录只运行一个实例。
4. 本机连接 ws://127.0.0.1:3001/ 。不要公开转发该端口。所有已认证客户端均可收到全部事件、修改绑定、代机器人发言，须保护配置和 CSV。

## 本机协议

每个 JSON 对象单独发一个文本帧。10 秒内先 auth，错误直接断开。请求 id 可选，响应回显 id 和 ok，失败附 error。online 是 QQ 网关当前连接状态。最多 32 个连接，鉴权消息上限 64 KiB，入站消息上限 12 MiB，积压超过 4 MiB 断开。无历史回放。

```jsonl
{"id":1,"action":"auth","token":"替换成配置中的 ws_token"}
{"id":2,"action":"status"}
{"id":3,"action":"send","scene":"private","user_openid":"U","content":"你好"}
{"id":4,"action":"send","scene":"group","group_openid":"G","content":"大家好"}
{"id":5,"action":"send","scene":"group","group_openid":"G","content":"收到","msg_id":"原消息的 data.id","msg_seq":1}
{"id":6,"action":"bind","group_openid":"G","member_openid":"M","user_openid":"U"}
{"id":7,"action":"lookup","group_openid":"G","member_openid":"M"}
{"id":8,"action":"lookup","user_openid":"U"}
{"id":9,"action":"send","scene":"private","group_openid":"G","member_openid":"M","content":"通过关联找到私聊目标"}
{"id":10,"action":"unbind","group_openid":"G","member_openid":"M"}
```

## 发送消息

所有示例在 auth 成功后使用，每行是一个完整的 JSON 文本帧。四类消息均可发往群聊或私聊。将示例中的 G、M、U 换成事件中的真实 OpenID，不能用数字群号或 QQ 号。

| 目标 | 字段 |
| --- | --- |
| 群聊 | `"scene":"group","group_openid":"G"` |
| 私聊 | `"scene":"private","user_openid":"U"` |
| 通过已关联的群成员发私聊 | `"scene":"private","group_openid":"G","member_openid":"M"` |

### 1. 图片 image

第一条示例使用 QQ 可访问的公网图片直链，第二条使用本地图片的标准 Base64 字符串。url 和 file_data 只能选一个。请替换示例地址或占位文字。不要传本机路径、换行或 data:image/png;base64, 前缀。原图本机限制 8 MiB，平台可能另有限制。可选 content 为图片说明。

```jsonl
{"id":11,"action":"send","type":"image","scene":"group","group_openid":"G","url":"https://example.com/status.png"}
{"id":12,"action":"send","type":"image","scene":"private","user_openid":"U","file_data":"替换为图片的Base64","msg_id":"MSG","msg_seq":1}
```

程序先向目标会话的 /files 上传，再用 file_info 发送富媒体消息。上传失败时不执行第二步。

### 2. 回复 reply 与引用框

普通回复使用同一会话原事件的 data.id 作为 msg_id。需要在 QQ 中显示引用框时，额外传 message_reference.message_id，使用原消息的 msg_idx 字符串。若 data.message_scene.ext 是数组，从中取带 msg_idx 的项；若是对象，取其中的 msg_idx。没有该索引就省略 message_reference。不要把本机请求 id 或 data.id 填入引用框字段。

```jsonl
{"id":13,"action":"send","type":"reply","scene":"private","user_openid":"U","msg_id":"MSG","content":"收到"}
{"id":14,"action":"send","type":"reply","scene":"group","group_openid":"G","msg_id":"MSG","msg_seq":1,"message_reference":{"message_id":"原消息的msg_idx"},"content":"服务器在线"}
```

reply 是要求 msg_id 的文本回复。text、image、markdown 也能直接加 msg_id 回复，支持可选的 message_reference。对同一消息多次回复时手动递增 msg_seq，默认从 1 开始。群消息的 msg_id 不能用作私聊回复。查服计时在收到匹配且通过本地校验的请求时取消，包括图片上传之前。QQ 后续发送失败会返回错误，不重新计时。

### 3. 普通文本 text

省略 type 默认发送文本，兼容原有请求。省略 msg_id 时尝试主动发送，权限和额度由 QQ 判断。

```jsonl
{"id":15,"action":"send","type":"text","scene":"group","group_openid":"G","content":"服务器已启动"}
{"id":16,"action":"send","scene":"private","user_openid":"U","content":"你好"}
```

### 4. Markdown

原文使用 content，模板使用平台提供的 custom_template_id 和对应的 params，两种格式互斥。模板参数 values 是字符串数组。原生 Markdown 与模板是否可用取决于机器人权限，失败时不自动改发纯文本。

```jsonl
{"id":17,"action":"send","type":"markdown","scene":"group","group_openid":"G","content":"# 服务器状态\n**在线**\n玩家数 8/16","msg_id":"MSG","msg_seq":1}
{"id":18,"action":"send","type":"markdown","scene":"private","user_openid":"U","custom_template_id":"替换为模板ID","params":[{"key":"title","values":["服务器状态"]},{"key":"status","values":["在线"]}]}
```

### 返回值

请求 id 由客户端自定，建议每次不同，用于从异步事件流中找到返回值。成功时 data 是 QQ 返回的对象，失败时 error 是错误说明。以下为简化示例。超时不会自动重发。

```jsonl
{"id":15,"ok":true,"data":{"id":"QQ返回的消息ID"}}
{"id":13,"ok":false,"error":"回复需要原消息 msg_id"}
```

## 事件与绑定

认证后自动推送 C2C_MESSAGE_CREATE、GROUP_MESSAGE_CREATE 和 GROUP_AT_MESSAGE_CREATE。保留 QQ 事件 d 的原始字段到 data，除查服超时提示外不自动回复。下面是简化示例。

```json
{"event":"GROUP_MESSAGE_CREATE","user_openid":"U","data":{"id":"MSG","group_openid":"G","author":{"member_openid":"M","union_openid":"X"},"content":"你好"}}
```

私聊取 data.author.user_openid，群内取 data.group_openid 与 data.author.member_openid。收到两侧相同且非空的 author.union_openid 后自动匹配。群事件顶层 user_openid 仅在已关联时提供，写入失败或身份异常时检查 binding_error。缺少统一标识时请先核实双方身份再 bind。手动绑定不能覆盖已有关联。若后来平台信息与手动绑定冲突，优先使用平台匹配，无可靠匹配时停用矛盾的手动记录。lookup 返回 source 和 manual_conflict。unbind 只清除手动记录。

### 同目录身份文件

首次启动创建 `private.csv`，保存私聊用户与 union_openid。各群第一次保存成员身份时创建 `group_<group_openid>.csv`，记录该群成员、统一标识和手动绑定。群标识取自 QQ 事件，其中的斜杠编码为 %2F。仅原子重写变动的文件，不保存聊天正文。请勿在运行中修改文件。更换机器人前先停服并备份移走所有身份 CSV。检测到旧 bindings.csv 会停止启动，避免静默忽略旧数据。

启动时加载所有文件，建立双向索引。按群成员查私聊和按私聊定位跨群成员集合均为平均 O(1)，输出 k 条结果为 O(k)。直接用原有 lookup 和 user_openid 即可跨群查询，结果顺序不固定。成员变更写入成本随该群记录数增长，私聊变更写入成本随私聊记录数增长。

协议参考 [py-qqbot](https://github.com/x7z-cc/py-qqbot/blob/main/user.md)、[GoQQBot](https://programcx.github.io/GoQQBot/server-api/messages/group/)、[腾讯 QQBot 插件](https://github.com/tencent-connect/openclaw-qqbot)。

## 查服超时回复

私聊、群全量或群 @ 事件的 data.content 严格等于 `cf` 或 `查服` 时，从收到事件开始等待 3 秒。区分大小写，不去除空白或 @ 前缀。即使没有本机客户端连接，也会计时。

已认证客户端应在 3 秒内发出有效的 send 请求，scene 和目标必须与原会话一致，msg_id 必须是原事件的 data.id。收到请求即取消该条消息的计时，不等待 QQ 返回。其他消息、status、未带 msg_id 的主动发送均不算响应。超时后机器人直接向原会话回复「服务器当前离线」，使用 msg_seq 1。客户端应避免超时后继续回复。
