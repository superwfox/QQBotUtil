# QQBotUtil

QQBotUtil 在一台 Mac 上连接一个 QQ 官方机器人。它向 QQ 发起出站 WSS 连接，在本机监听 **`ws://127.0.0.1:3001/`**。插件作为 WebSocket 客户端连接，收取消息、发送回复、查询或绑定用户。默认使用本机令牌鉴权，也可显式关闭。插件不需要 QQ AppSecret。

**交接版本**　本文对应含 [IdentityChallenge.swift](Sources/IdentityChallenge.swift) 的源码。若检出版本没有这个文件，请先核对交付版本。旧版可能对群成员返回 null 或省略 `user_id`，协议没有版本协商。

| 你的任务 | 从这里开始 |
| --- | --- |
| 首次部署或更换 Mac | [安装与配置](#setup) · [CSV 与迁移](#storage) |
| 写一个插件 | [最小客户端](#client) · [连接协议](#wire) · [接收事件](#events) |
| 发送、回复和查服 | [发送消息](#send) · [查服的 3 秒规则](#fallback) |
| 接入用户系统 | [身份与绑定](#identity) · [查询和绑定示例](#binding-api) |
| 联调或维护 | [验收与排障](#ops) · [源码与参考](#refs) |

**先记住三个字段**。用事件顶层 `user_id` 识别用户，用事件 `data.id` 填回复的 `msg_id`，用插件自己生成的 `id` 匹配请求和响应。群回复还需要原事件的 `data.group_openid`。

<a id="setup"></a>
## 1. 安装与配置

服务端使用 macOS 的 Foundation、Network 和 Swift 并发，无第三方运行依赖。最低部署目标为 **macOS 15.0**。启动脚本按当前架构编译，使用 Swift 5 语言模式。开发机为 Apple Silicon、Swift 6.4.2，已核对 arm64 产物的最低系统版本，未在 macOS 15 真机或 Intel Mac 上运行验证。

1. 在 QQ 开放平台取得机器人 AppID 和 AppSecret，确认私聊、群聊、全量消息等所需能力及出口 IP 设置。确认机器人已加入目标群，群内接收模式符合预期。无需把本机 3001 端口映射到公网。
2. 用 `swiftc --version` 确认本机已有 Swift 工具链。没有时安装 Xcode 或 Command Line Tools。首次获取项目可以执行以下命令，已有项目直接进入项目目录。

```sh
git clone https://github.com/superwfox/QQBotUtil.git
cd QQBotUtil
```

3. 在项目目录从 [config.example.yaml](config.example.yaml) 生成配置。以下命令保留已有配置，生成的令牌不会打印到终端。

```sh
if [ ! -e config.yaml ]; then
    (
        set -e
        umask 077
        token=$(openssl rand -hex 32)
        sed "s/^ws_token:.*/ws_token: \"$token\"/" config.example.yaml > config.yaml
    )
fi
```

4. 编辑 `config.yaml`，填写前两项，建议保留随机令牌。配置与 CSV 都相对于可执行文件所在目录解析。配置变更需重启。

| 键 | 取值及用途 |
| --- | --- |
| `app_id` | 必填，数字组成的字符串，建议加双引号 |
| `app_secret` | 必填，非空，在 QQ 平台也称 ClientSecret，仅服务端持有 |
| `ws_port` | 1 至 65535 的十进制整数，省略时为 3001 |
| `ws_token` | 必须有此键。正常使用至少 24 个字符，插件作为 `token` 发送。只有显式双引号空字符串 `""` 才关闭本机 WS 鉴权 |

解析器只读平铺的四个键，允许空行和整行 `#` 注释。双引号值按 JSON 字符串解析。不要使用单引号、行尾注释、嵌套结构、重复或额外键。

5. 运行 `./Start.command` 或在 Finder 双击它。脚本检查当前架构对应的最低系统版本。产物不存在、架构不匹配、最低目标不是 15.0、脚本或源码较新时自动重新编译。需要强制重新编译时执行 `swiftc -target "$(uname -m)-apple-macosx15.0" -swift-version 5 -O Sources/*.swift -o QQBotUtil`。已编译时也可以直接运行 `./QQBotUtil`。在终端按 Ctrl+C 停止，同一目录只运行一个实例。

| 终端输出 | 含义 |
| --- | --- |
| `ws://127.0.0.1:3001` | 本机监听就绪，可连接插件 |
| `QQ READY` / `QQ RESUMED` | QQ 网关已登录或恢复会话 |
| `QQ 连接中断` | 查看后续错误。程序自动重连，等待间隔从 2 秒逐步增至最多 60 秒 |

**从 macOS 27 目标的旧版本升级**　若看到 `dyld: Symbol not found: _swift_coroFrameAlloc`，先在项目目录运行新版 `./Start.command`，不要直接运行旧二进制。仅改 YAML 无法解决加载错误。使用 `xcrun vtool -show-build ./QQBotUtil` 查看 `minos 15.0`。构建 SDK 版本可以更高。若只有二进制且没有编译工具，请使用同架构、以 macOS 15 为最低目标重新构建的产物。

### 可选的本机免鉴权模式

在现有 `config.yaml` 中**替换**令牌行，保留 QQ 凭据和端口，重启服务。

```yaml
ws_token: ""
```

- 连接建立后即可接收事件和调用所有 action，无需先发 auth，也没有 10 秒鉴权期限。旧客户端仍可发送 auth，此时服务端仅返回在线状态，不验证传入的令牌。此开关不影响机器人登录 QQ。
- 省略该键、只写 `ws_token:`、使用短令牌均会拒绝启动。恢复鉴权时填入新的随机令牌，重启并同步更新插件。
- 服务仍只监听 `127.0.0.1`，保留浏览器直连能力，不检查 Origin。**任何能连接该地址的本机进程或网页都可以收取消息、代发消息、修改绑定**。浏览器自身仍可能限制页面连接。不要把端口转发到公网。

**权限边界**　所有持有 `ws_token` 的客户端都能接收全部事件、查询和修改绑定、使用机器人发送消息。当前没有插件级别的权限划分。只给可信插件分发令牌，避免把配置、CSV、完整消息或图片 Base64 写入共享日志。轮换本机令牌后要重启服务并更新插件。

<a id="client"></a>
## 2. 最小客户端

下面是独立的 Node.js 示例，使用本机已有的 Node.js 26 内置 WebSocket，无需 npm 包。服务端自身不需要 Node.js。把代码放入插件工作目录的 `example.mjs`，用插件配置或进程环境注入 `QQBOT_WS_TOKEN`，运行 `node example.mjs`。服务端免鉴权时用 `QQBOT_WS_TOKEN="" node example.mjs`。自定义端口可设置 `QQBOT_WS_URL`。请勿将令牌写入代码仓库。

示例只对内容精确等于 `ping` 的消息回复 `pong`。在可控的测试会话运行一个实例即可。它不处理查服，也不会虚报业务服务器在线。

```js
const token = process.env.QQBOT_WS_TOKEN
if (token === undefined) throw new Error("缺少 QQBOT_WS_TOKEN")
const ws = new WebSocket(process.env.QQBOT_WS_URL ?? "ws://127.0.0.1:3001/")
let nextID = 0
let ready = false
const pending = new Map()

function request(action, fields = {}) {
  const id = ++nextID
  pending.set(id, action)
  ws.send(JSON.stringify({ id, action, ...fields }))
}

ws.onopen = () => {
  if (token === "") {
    ready = true
    request("status")
  } else {
    request("auth", { token })
  }
}
ws.onmessage = ({ data }) => {
  const m = JSON.parse(data)
  if (!m.event) {
    const action = pending.get(m.id)
    pending.delete(m.id)
    if (!m.ok) return console.error(action, m.error)
    if (action === "auth" || action === "status") {
      ready = true
      console.log("已连接，QQ 在线状态", m.online)
    } else {
      console.log(action, m.id, "请求成功")
    }
    return
  }

  if (!ready || m.binding_error) return
  const d = m.data
  if (d?.content !== "ping" || !d.id) return
  let target
  if (m.event === "C2C_MESSAGE_CREATE") {
    if (!m.user_openid) return
    target = { scene: "private", user_openid: m.user_openid }
  } else if (["GROUP_MESSAGE_CREATE", "GROUP_AT_MESSAGE_CREATE"].includes(m.event)
             && d.group_openid) {
    target = { scene: "group", group_openid: d.group_openid }
  } else return
  request("send", { ...target, type: "reply", msg_id: d.id, content: "pong" })
}
ws.onerror = () => console.error("WebSocket 连接出错")
ws.onclose = ({ code }) => {
  ready = false
  console.log("连接已关闭", code, "结果未知的请求数", pending.size)
  pending.clear()
}
```

正式插件还应实现请求超时、断线退避重连和按配置重新鉴权。断线时把未完成的发送标为结果未知。请先核对实际发送结果，避免自动重发造成重复消息。

<a id="wire"></a>
## 3. 连接协议

每条消息使用一个 UTF-8 WebSocket 文本消息，载荷为单个 JSON 对象。下文 `jsonl` 每行都是独立的消息，分别发送。不要把整段示例拼成一次请求，也不要把响应发回服务端。

| 方向 | 判别字段 | 处理方式 |
| --- | --- | --- |
| 插件 → 服务端 | `action` | `auth`、`status`、`send`、`lookup`、`bind`、`unbind`、`askForIdentity` |
| 服务端 → 请求方 | `ok` | 请求带 `id` 时原样回显。成功按操作返回 `online` 或 `data`，失败返回 `error` 字符串 |
| 服务端 → 所有已获准连接的插件 | `event` | QQ 异步事件，无需另发订阅请求，不用回 ACK |

### 鉴权与状态

启用鉴权时，连接后 10 秒内先发第一行，收到成功响应再发第二行。每个连接只鉴权一次。免鉴权时可直接发第二行，或不发请求直接接收事件。

```jsonl
{"id":1,"action":"auth","token":"替换成本机配置中的ws_token"}
{"id":2,"action":"status"}
```

可能收到以下响应。两次请求之间 QQ 网关刚好上线。

```jsonl
{"id":1,"ok":true,"online":false}
{"id":2,"ok":true,"online":true}
```

`ok` 表示这次本机请求成功，`online` 只表示 QQ 网关的连接状态。它不能说明游戏服务器是否在线。请求 `id` 可省略，建议每个在途请求使用不同的字符串或整数。服务端不按该字段去重。业务事件可能在响应之前到达。

| 限制 | 当前行为 |
| --- | --- |
| 连接数 | 最多 32 个，含尚未鉴权的连接 |
| 启用鉴权时 | 首次操作错误、令牌错误、超过 10 秒或鉴权消息超过 64 KiB 会断开，可能没有错误响应 |
| 消息大小 | 入站上限 12 MiB，使用文本消息。二进制消息会断开连接。协议层 Ping 自动回 Pong |
| 慢客户端 | 单连接待发数据累计超过 4 MiB 会断开。所有客户端独立接收，断线期间没有插件消息回放 |
| 同一连接的并发 | 服务端处理完当前请求才读取下一条。图片上传或接口等待可能阻塞后面的查服回复 |
| 多插件 | 所有已认证连接都会看到同一条事件，建议按命令指定唯一回复方，避免多个插件重复回复 |

<a id="events"></a>
## 4. 接收事件

QQBotUtil 订阅 `1 << 25`，将以下三类事件的 QQ 载荷 `d` 放入 `data`。字段随平台和消息类型变化，示例仅展示相关字段。示例中的 U、G、M、X、MSG 等均为占位符，使用时替换为事件里的实际值。

| 事件 | 消息来源 | 回复目标 |
| --- | --- | --- |
| `C2C_MESSAGE_CREATE` | 私聊 | `scene=private` 和顶层 `user_openid`，绑定后也可用 `user_id` |
| `GROUP_MESSAGE_CREATE` | 群全量，普通消息也可到达 | `scene=group` 和 `data.group_openid` |
| `GROUP_AT_MESSAGE_CREATE` | 群内 @ 机器人 | 包括从群全量消息识别的本机器人提及，保留机器人的 @ 标记，已知群成员的 @ 转为本地 UID |

**发送者昵称**　私聊、群全量、群 @ 事件均从 `data.author` 依次取 `nickname`、`username`、`nick` 中第一个去除首尾空白后非空的字符串。没有可用值时返回 `"nickname":null`。原始作者字段保留。顶层昵称只用于展示，可能重名或变化，不能用来识别账号或判断绑定。群成员首次发言就有数字 `user_id`，是否已关联私聊看群事件的 `user_openid`。正文中的 @ 昵称来自被提及成员，和发送者分开处理。

以下三条事件按首次接收顺序排列。第一条没有群关联，第二条匹配到相同的 X 后完成关联，之后 U 的私聊也会返回 10001。第三条只识别到群内身份。

```jsonl
{"event":"C2C_MESSAGE_CREATE","nickname":"小林","user_id":null,"user_openid":"U","data":{"id":"MSG1","author":{"user_openid":"U","union_openid":"X","nickname":"小林"},"content":"ping"}}
{"event":"GROUP_MESSAGE_CREATE","nickname":"小林","user_id":10002,"user_openid":"U","data":{"id":"MSG2","group_openid":"G","author":{"member_openid":"M","union_openid":"X","username":"小林"},"content":"查服"}}
{"event":"GROUP_AT_MESSAGE_CREATE","nickname":"小明","user_id":10003,"data":{"id":"MSG3","group_openid":"G","author":{"member_openid":"N","nickname":"小明"},"content":"ping"}}
```

| 字段 | 类型和用途 |
| --- | --- |
| `nickname` | 每条消息事件都包含此字段。发送者昵称为字符串，缺失时为 JSON `null`，与绑定状态无关 |
| `user_id` | 群消息使用本机分配的整数，私聊未关联群成员时为 JSON null。与真实 QQ 号无关，可能因合并而变化 |
| `user_openid` | 可选字符串。已知的私聊目标，群成员未关联时省略 |
| `data.id` | QQ 消息 ID，按字符串原样保留，回复时传入 `msg_id` |
| `data.group_openid` | 群会话标识。群路由必须使用这个值 |
| `data.author.user_openid` | 私聊发送者。该键缺失时服务端尝试使用 `author.id` |
| `data.author.member_openid` | 群内成员。该键缺失时尝试使用 `author.id`，与群标识组成一对 |
| `data.author.union_openid` | 可选，跨身份自动匹配依据，缺失或空字符串不会触发自动合并 |
| `data.content` / `data.attachments` | 群正文按下文转换成员 @，其余正文和附件沿用 QQ 原始值，可能缺失或为空。接收图片时读取附件，不会自动转成 Base64 |
| `binding_error` | 身份解析、冲突或写入失败。可能缺少顶层身份字段，跳过依赖身份的操作并排查错误 |

插件应容忍未知字段。服务端对带消息 ID 的事件做有限的内存去重，使用 `data.id`、`data.msg_seq` 和可读取的对象型 `data.message_scene.ext.msg_idx`。重启后该缓存清空。积分、购买或权限变更等操作需要插件自行持久化去重。

<a id="send"></a>
## 5. 发送消息

所有请求使用 `action: "send"`，选择一个目标和一种内容格式。以下发送示例彼此独立。仅在当前机器人有相应权限时尝试主动发送。带 `msg_id` 的消息需要与原会话一致，回复窗口和次数由 QQ 决定。

| 目标 | 字段 |
| --- | --- |
| 群聊 | `"scene":"group","group_openid":"G"` |
| 已绑定私聊 | `"scene":"private","user_id":10002`，需要已知私聊身份 |
| 私聊，含未绑定用户 | `"scene":"private","user_openid":"U"` |
| 通过群成员发私聊 | `"scene":"private","group_openid":"G","member_openid":"M"`，需要已关联 |

私聊三种写法只选一种。群消息的 ID 不能用于给群成员发私聊。服务端只负责组装请求，无法预先保证 QQ 一定接受目标或内容。

### 5.1 图片 image

第一条示例使用 QQ 可访问的公网图片直链，第二条使用本地图片的标准 Base64 字符串。url 和 file_data 只能选一个。请替换示例地址或占位文字。不要传本机路径、换行或 data:image/png;base64, 前缀。原图本机限制 8 MiB，平台可能另有限制。可选 content 为图片说明。

```jsonl
{"id":11,"action":"send","type":"image","scene":"group","group_openid":"G","url":"https://example.com/status.png"}
{"id":12,"action":"send","type":"image","scene":"private","user_id":10002,"file_data":"替换为图片的Base64","msg_id":"MSG1","msg_seq":1}
```

在第 2 节客户端中，可在文件顶部导入 `import { readFile } from "node:fs/promises"`，然后在已获准连接的异步业务处理函数里执行下列片段。使用插件自己生成的可信图片，先替换文件路径和目标 UID。

```js
const bytes = await readFile("./status.png")
if (!bytes.length || bytes.length > 8 * 1024 * 1024) throw new Error("图片大小超限")
request("send", {
  scene: "private", user_id: 10002, type: "image",
  file_data: bytes.toString("base64")
})
```

程序先向目标会话的 /files 上传，再用 file_info 发送富媒体消息。上传失败时不执行第二步。

### 5.2 回复 reply 与引用框

普通回复使用同一会话原事件的 data.id 作为 msg_id。需要在 QQ 中显示引用框时，额外传 message_reference.message_id，使用原消息的 msg_idx 字符串。若 data.message_scene.ext 是数组，从中取带 msg_idx 的项；若是对象，取其中的 msg_idx。没有该索引就省略 message_reference。不要把本机请求 id 或 data.id 填入引用框字段。

```jsonl
{"id":13,"action":"send","type":"reply","scene":"private","user_openid":"U","msg_id":"MSG","content":"收到"}
{"id":14,"action":"send","type":"reply","scene":"group","group_openid":"G","msg_id":"MSG","msg_seq":1,"message_reference":{"message_id":"原消息的msg_idx"},"content":"服务器在线"}
```

reply 是要求 msg_id 的文本回复。text、image、markdown 也能直接加 msg_id 回复，支持可选的 message_reference。对同一消息多次回复时手动递增 msg_seq，默认从 1 开始。群消息的 msg_id 不能用作私聊回复。查服计时在收到匹配且通过本地校验的请求时取消，包括图片上传之前。QQ 后续发送失败会返回错误，不重新计时。

### 5.3 普通文本 text

省略 type 默认发送文本，兼容原有请求。省略 msg_id 时尝试主动发送，权限和额度由 QQ 判断。

```jsonl
{"id":15,"action":"send","type":"text","scene":"group","group_openid":"G","content":"服务器已启动"}
{"id":16,"action":"send","scene":"private","user_openid":"U","content":"你好"}
```

### 5.4 Markdown

原文使用 content，模板使用平台提供的 custom_template_id 和对应的 params，两种格式互斥。模板参数 values 是字符串数组。原生 Markdown 与模板是否可用取决于机器人权限，失败时不自动改发纯文本。

```jsonl
{"id":17,"action":"send","type":"markdown","scene":"group","group_openid":"G","content":"# 服务器状态\n**在线**\n玩家数 8/16","msg_id":"MSG","msg_seq":1}
{"id":18,"action":"send","type":"markdown","scene":"private","user_openid":"U","custom_template_id":"替换为模板ID","params":[{"key":"title","values":["服务器状态"]},{"key":"status","values":["在线"]}]}
```

### 5.5 返回值

请求 id 由客户端自定，建议每次不同，用于从异步事件流中找到返回值。成功时 data 是 QQ 返回的对象，失败时 error 是错误说明。以下为简化示例，其中失败响应对应请求 `{"id":19,"action":"send","type":"reply","scene":"group","group_openid":"G","content":"收到"}`。超时不会自动重发。

```jsonl
{"id":15,"ok":true,"data":{"id":"QQ返回的消息ID"}}
{"id":19,"ok":false,"error":"回复需要原消息 msg_id"}
```

<a id="fallback"></a>
## 6. 查服的 3 秒规则

当且仅当 `data.content` 全文等于 `cf` 或 `查服`，并且消息 ID 和会话目标有效时，服务端从收到 QQ 消息开始独立计时。区分大小写，不去掉空格、换行或 @ 前缀。`CF`、`cf `、`查服一下` 都不触发。即使没有插件连接，计时也会开始。

以第 4 节的群全量事件 MSG2 为例。业务插件确认服务器在线后，应让服务端在 3 秒内处理到以下请求。

```json
{"id":30,"action":"send","scene":"group","group_openid":"G","type":"reply","msg_id":"MSG2","msg_seq":1,"content":"服务器在线，当前 8/16 人"}
```

1. 服务端按场景、实际目标和 `msg_id` 匹配。任一已获准连接的插件的合法回复均可取消该消息的计时。状态查询、主动推送、别的消息和跨会话回复无效。
2. 本地校验通过后立即取消，早于 QQ API 调用和图片上传。发送失败时插件会收到错误，服务端不会重启计时。
3. 未及时取消时，服务端直接向原会话回复 **服务器当前离线**，使用原消息 ID 和 `msg_seq=1`。失败只记终端日志，没有独立的 WS 超时通知。该提示表示未及时收到插件回复，不代表做过游戏服探测。
4. 超时后仍可能收到迟到的请求。插件应设置短于 3 秒的业务截止时间，放弃过期回复。为查服分配独立连接可以避免被大图上传阻塞。不要让其他连接也处理同一命令。

<a id="identity"></a>
## 7. 身份与绑定

### 用户自助绑定和 askForIdentity

**所有原始消息都广播**，包含私聊的“绑定”和群里的“绑定 六位码”。首次观察到群成员就分配数字 UID，普通群消息和群 @ 消息均携带它。未关联群成员的私聊返回 `"user_id":null`。遇到 `binding_error` 时跳过身份操作。插件不能把所有 null 当作一个用户，也不要用昵称推断身份。普通群功能仍可按原会话回复。已由相同 `union_openid` 自动关联的成员直接获得数字 ID。

群全量和群 @ 事件广播给插件时，仅改写 `data.content` 中的成员标记。假设群 G 中 M 的 UID 为 10002，N 的 UID 为 10003，BOT 是机器人，Z 没有 UID 但昵称为小明，Y 没有 UID 和昵称：

```text
QQ 原文    <@BOT> 查询 <@M>、<@!N>、<@M>、<@Z> 和 <@!Y>
插件正文   <@BOT> 查询 @10002、@10003、@10002、@小明 和 @null
```

按当前群查找已有映射，支持多人和重复提及。没有本地 UID 时，按顺序读取对应 `data.mentions` 条目的 `nickname`、`username`、`nick`，取首个非空名称显示为 `@昵称`，均缺失时显示 `@null`。昵称仅供显示，不能作为身份依据。机器人、普通文本和私聊保持原样。原始 `data.mentions`、发送者和顶层字段沿用原有规则。正文中的数字 @ 也可能由用户手动输入，代操作前仍需检查结构化提及信息和权限。

群消息中，QQBotUtil 根据 data.mentions 解析本群已知成员。单个可识别目标通过顶层 mentioned_user_id 返回。目标不明确时标记 unresolved_mention，插件应拒绝代操作。机器人自身的 @ 不作为代操作目标。

#### 插件什么时候提醒

群内查询积分可直接使用数字 UID。只有业务需要私聊关联时（例如私聊积分明细），才检查 `user_openid` 并按需提醒。

```json
{"event":"GROUP_MESSAGE_CREATE","nickname":null,"user_id":10003,"data":{"id":"MSG50","group_openid":"G","author":{"member_openid":"N"},"content":"私聊积分明细"}}
```

在第 2 节客户端的 `if (d?.content !== "ping" ...` 之前插入以下分支。

```js
if (["GROUP_MESSAGE_CREATE", "GROUP_AT_MESSAGE_CREATE"].includes(m.event)
    && d?.content === "私聊积分明细" && d.id && d.group_openid) {
  if (m.binding_error || !Number.isSafeInteger(m.user_id)) return
  if (!m.user_openid) {
    request("askForIdentity", { group_openid: d.group_openid, msg_id: d.id })
  } else {
    // 这里按 m.user_id 查询插件自己的积分数据并回复
  }
}
```

对应的 WS 请求如下。只有插件主动发这个 action，服务端才会对普通群消息发出绑定提醒。不要把它作为 send 的标记，也不要对所有 null 用户无条件调用。

```json
{"id":50,"action":"askForIdentity","group_openid":"G","msg_id":"MSG50"}
```

- 必须是近期收到的未绑定群消息，用群和原消息 ID 定位真实发言者。最多记住最近 4096 条候选消息，120 秒过期，重启清空。已绑定、过期、群号不符或重复请求会返回错误。群内提交验证码的消息不进入提醒缓存。
- 提醒文字只引导发言者私聊获取绑定码。服务端用原消息的回复序号 1 发送，插件不要再对同一条消息同时 send。成功返回 `{"id":50,"ok":true,"data":{"id":"QQ返回的消息ID"}}`（简化），仅表明提醒已发送，不能当作绑定成功。请求处理后即消费候选消息，发送失败也不自动重试。若原消息是查服命令，受理提醒时也取消其离线计时。
- 私聊不需要 askForIdentity。私聊没有绑定时，可直接用事件顶层 `user_openid` 回复。用户可从私聊开始整个流程，不要求先收到群提醒。

#### 用户如何完成绑定

1. 首次私聊自动收到六位码。之后私聊发送 `绑定` 重新获取，旧码立即失效。若没有收到码，发送 `绑定` 重试。首次普通私聊的自动回复使用 `msg_seq=2`，给插件保留序号 1。显式获取码时使用序号 1。
2. 在需要关联的群发送 `绑定 583921`（数字替换为本人收到的码）。仅接收 @ 的群需要按该群规则 @ 机器人。服务端检查原始发言成员，不使用插件指定的成员。绑定指令由服务端处理，插件不要重复处理或记录码。
3. 验证成功时，当前群消息使用关联后的 `user_id`，后续关联私聊和该群也使用该编号。服务端在群里提示重新发送原指令，不会重放先前的业务操作。需要绑定另一群时重新取码。解绑仍由可信插件使用 `unbind` 完成。

验证码仅在内存中保存，五分钟有效，重启失效。群里提交后先消耗再校验绑定冲突，失败也需重新获取。同一群成员在 60 秒窗口内输错五次后，窗口结束前不再接受尝试。请只使用自己私聊收到的码，勿转发。群消息公开，码在机器人收到之前仍可能泄露。绑定只能证明提交者持有码，涉及敏感操作还需业务侧核验。

### 编号如何变化

`base_uid` 是每条原始身份在磁盘上的基础编号。只要编号对应至少一名群成员，顶层 `user_id` 就显示数字。两者有时不同。编号在同一套 CSV 中从 10001 自增，不能据此推断用户数或要求连续。

| 顺序 | 服务端观察到的身份 | 结果 |
| --- | --- | --- |
| 1 | 私聊 U，统一标识 X | 私聊基础编号 10001，事件返回 null |
| 2 | 群 G 的 M，也携带 X | 群成员基础编号 10002，群与私聊都返回 10002 |
| 3 | 群 G 的 N，缺少统一标识 | 群消息返回 10003，暂时只能群聊 |
| 4 | 运营者核实 N 对应私聊 V，V 的基础编号为 10004，双方均无统一标识 | 手动绑定后 N 和 V 都返回 10003，用 10004 查询也解析到 10003 |
| 5 | 解除 N 的手动关联，且没有其他关联 | N 返回 10003，V 返回 null |

- 未关联私聊时，相同非空 `union_openid` 的群成员共用最小群基础编号，群与群之间也能关联。没有私聊身份时，即使两个群已识别出同一个人，仍不能向该用户发私聊。
- 首次关联时把群 UID 保存到私聊表的 `group_uid`，后续关联沿用该编号。原群解除关联后使用剩余群中最小的基础编号，无群时私聊恢复 null。有相同统一标识的群成员可共享这一关联。平台确认的私聊匹配优先于矛盾的手动绑定。若同一统一标识出现多个互相矛盾的手动目标，程序不会随意选择其中一个。
- 已有身份的统一标识发生变化，或同一个统一标识被不同私聊用户占用时，检查 `binding_error`。不要按昵称或数字 QQ 号推断关联，也不要依据未经核实的群消息执行绑定。
- 插件要按最新事件或 `lookup` 的结果更新用户索引。基础编号可用来查当前归属，解绑后归属可能再次变化。服务端不会广播独立的合并、解绑通知，也不会迁移插件的积分、存档或权限。涉及资产或权限时保留原始身份与变更记录，重新核验归属。

<a id="binding-api"></a>
## 8. 查询和绑定示例

以下示例延续上表。每组先给插件请求，再给服务端示例响应。已知群成员的 UID 为 JSON 数字，未知成员及未关联群的私聊返回 null，OpenID 都是字符串。不要同时提供 `user_id` 和 `user_openid`。

### 8.1 按成员查身份

```json
{"id":40,"action":"lookup","group_openid":"G","member_openid":"M"}
```

```json
{"id":40,"ok":true,"data":{"user_id":10002,"user_openid":"U","source":"union","manual_conflict":false}}
```

| 返回字段 | 含义 |
| --- | --- |
| `source: "union"` | 已通过统一标识匹配私聊 |
| `source: "manual"` | 有效手动关联，可能继承自同一统一标识的其他群成员 |
| `source: "none"` | 暂无私聊关联。群成员仍保留内部编号，对外返回 null |
| `manual_conflict: true` | 该行保存的手动目标与实际解析结果不符，核实后再解除或重绑 |

指定 `group_openid` 就进入成员查询分支，必须同时提供 `member_openid`。未知成员返回 `user_id:null`、`user_openid:null` 和 `source:"none"`，只读查询不会分配编号。

### 8.2 按 UID 或私聊 OpenID 反查所有群

```jsonl
{"id":41,"action":"lookup","user_id":10002}
{"id":42,"action":"lookup","user_openid":"U"}
```

```jsonl
{"id":41,"ok":true,"data":{"user_id":10002,"user_openid":"U","members":[{"group_openid":"G","member_openid":"M"}]}}
{"id":42,"ok":true,"data":{"user_id":10002,"user_openid":"U","members":[{"group_openid":"G","member_openid":"M"}]}}
```

`members` 顺序不固定，表示当前已记录的身份，不能据此判断用户是否仍在群内。未知数字 UID 会返回 `ok:false` 和 `未知 uid`。未知私聊 OpenID 则返回 `ok:true`，`data` 为 `{"members":[],"user_id":null}`。已知但只有群身份的 UID 可以反查群，私聊字段为 `null`。

### 8.3 手动绑定

先核实双方归属。以下示例用已知私聊 OpenID 绑定尚未关联的 V。

```json
{"id":43,"action":"bind","group_openid":"G","member_openid":"N","user_openid":"V"}
```

```json
{"id":43,"ok":true,"data":{"user_id":10003,"user_openid":"V","source":"manual","manual_conflict":false}}
```

若已通过其他群取得有效数字 UID，也可用 `"user_id":10003` 替换 `"user_openid":"V"`。直接给 OpenID 可以创建本地私聊记录，但不会验证该 OpenID 真实存在或可以接收消息。按 UID 绑定必须已能解析到私聊目标。重复绑定同一有效目标不覆盖已有记录，改绑到不同目标会报错。自动关联不能被手动覆盖。

### 8.4 解除手动绑定

```json
{"id":44,"action":"unbind","group_openid":"G","member_openid":"N"}
```

```json
{"id":44,"ok":true,"data":{"user_id":10003,"user_openid":null,"source":"none","manual_conflict":false}}
```

只移除指定行的手动记录。若该行没有手动记录，会返回 `没有手动绑定`。自动关联或其他群的有效手动关联仍可能生效，以响应中的 `source` 和 `user_id` 为准。

<a id="storage"></a>
## 9. CSV 与迁移

首次使用有效配置启动时创建 `private.csv`，记录群身份时创建 `group_<group_openid>.csv`。文件名里的斜杠编码为 `%2F`。程序只保存身份映射，不保存消息正文。示例对应第 7 节第 4 步，AppID 是占位值。

`private.csv`

```csv
app_id,user_openid,union_openid,base_uid,private_seen,group_uid
123456,U,X,10001,1,10002
123456,V,,10004,1,10003
```

`group_G.csv`

```csv
app_id,group_openid,member_openid,union_openid,manual_user_openid,base_uid
123456,G,M,X,,10002
123456,G,N,,V,10003
```

- 启动时扫描所有分群文件并重建内存索引。按 UID、群成员或私聊身份定位的平均时间为 O(1)，输出 k 条成员结果为 O(k)。首次发现、绑定或合并会更新相关索引并重写有变动的文件。单文件原子写入，多个文件之间没有事务。
- **升级前停服并备份整套 CSV 和配置**。旧表没有绑定顺序，首次加载按当前关联群中最小的基础编号恢复。旧私聊 UID 可能改变，升级前请核对 Courier 白名单和 RentLandPro 的 UID 配置。服务不会改写插件数据。旧表缺少 `base_uid` 时会自动补齐。`private_seen` 为 1 表示已收到私聊，0 表示仅由管理接口预建。旧私聊表没有该列时按已私聊处理，老用户可发送“绑定”获取码。若发现更早的 `bindings.csv`，程序会停止，需要先单独迁移，切勿直接删掉唯一副本。
- **换机时一起迁移**配置、所有 CSV 和插件业务数据，使用同一 AppID，确认没有第二个进程同时写入。更换机器人使用独立目录。重建空表会重新分配编号，可能与旧业务数据冲突。
- 文件按固定表头和逗号分隔，不能用带引号或多行字段的普通电子表格任意改写。不要手动修改基础编号或在服务运行时替换表。恢复后先检查典型用户的正反向 `lookup`，再开放涉及资产的插件。
- `.gitignore` 排除本机 `config.yaml`、`*.csv` 和 `QQBotUtil` 可执行文件。Git 仓库不包含用户映射备份。

<a id="ops"></a>
## 10. 联调与排障

### 建议交接验收顺序

下面是联调清单，尚未使用真实机器人逐项验收。请在授权的测试会话中操作，发消息和绑定都会产生实际影响。

| 步骤 | 操作 | 预期观察 |
| --- | --- | --- |
| 1 | 启动服务，按配置发送 auth 或跳过，随后发送 status | 请求返回 `ok:true`，QQ 就绪后 `online:true` |
| 2 | 运行最小客户端，私聊发 `ping` | 收到私聊事件及一次 `pong`，未绑定时 UID 为 null，首次私聊另收到绑定码 |
| 3 | 分别在群全量和群 @ 场景发消息 | 核对事件名、群标识、成员标识、实际正文；只有精确的 `ping` 会触发示例回复 |
| 3a | 未关联私聊的群成员触发需私聊的命令，插件发送 askForIdentity，私聊取码后在群中提交 | 群里只提示去私聊；绑定前群消息已有数字 UID，成功后群和私聊 UID 一致；旧码不能再次使用 |
| 4 | 用已核实的测试身份做 lookup、bind、反查、unbind | 确认编号、关联来源和解除结果，重启后再次核对 |
| 5 | 分别有、无业务插件响应时发送 `cf` | 有效回复及时取消计时；否则约 3 秒后尝试发送离线提示 |
| 6 | 用独立消息分别试 URL 图、Base64 图、文本引用和两种 Markdown | 检查 WS 响应与 QQ 实际显示，区分本地参数错误和 QQ 权限限制 |

### 常见故障

| 现象或错误 | 优先检查 |
| --- | --- |
| 连接被拒绝 | 是否已启动，地址是否为 IPv4 回环，端口是否与配置相同，有无端口占用 |
| 刚连接就断开 | 鉴权模式下是否先发 auth、令牌是否正确、是否用了文本消息、连接数和消息大小是否超限 |
| `ok:true` 但 `online:false` | 查看 QQ 登录日志、AppID、AppSecret、网络与平台出口设置 |
| 私聊正常但收不到普通群消息 | 核对群内接收模式、机器人权限与插件对两种群事件名的处理 |
| `user_id 暂无私聊身份` | 先按 UID 查询，确认收到过对应私聊或已完成可信绑定 |
| `未知 uid` 或 `uid 必须是数字` | 使用本机事件中的 JSON 整数，核对是否换过 AppID 或缺失 CSV |
| `binding_error` 或启动时 CSV 校验失败 | 停止依赖身份的业务，检查写权限、磁盘、表头、AppID、重复编号及统一标识冲突 |
| 发送失败或 `QQ HTTP … code=…` | 核对目标、原消息 ID、回复序号、时限、权限、图片来源与模板参数。保留脱敏错误及请求 ID |
| 收到离线提示后又收到业务回复 | 查插件是否超过 3 秒、同一连接是否正上传图片、是否有多个插件处理同一命令 |
| 断线后漏消息或重复入账 | 插件无历史回放，检查重连鉴权、业务幂等记录与结果未知的在途请求 |

错误按 `ok:false` 处理。`error` 是可读信息，当前没有独立的稳定机器错误码。QQ HTTP 请求的超时设置为 15 秒，图片上传、获取令牌和正式发送可能涉及多个请求，不能把单次超时当成整个操作的总时限。

<a id="refs"></a>
## 11. 源码与参考

本机 WS 字段、UID、CSV 和超时逻辑由此项目定义。排查协议问题时优先查看同一版本的下面几个文件。

| 文件 | 维护入口 |
| --- | --- |
| [Start.command](Start.command) · [config.example.yaml](config.example.yaml) | 编译、启动、配置模板 |
| [Server.swift](Sources/Server.swift) | 监听、鉴权、请求分发、事件广播、查服计时 |
| [QQ.swift](Sources/QQ.swift) | QQ 令牌、网关心跳与重连、事件去重、目标解析、上传和发送 |
| [Message.swift](Sources/Message.swift) | WS 消息参数校验与 QQ 请求体转换 |
| [Bindings.swift](Sources/Bindings.swift) | CSV 读写、迁移、绑定冲突和 lookup 返回值 |
| [IdentityChallenge.swift](Sources/IdentityChallenge.swift) | 一次性绑定码、过期清理、失败限次及群内确认 |
| [IdentityIndex.swift](Sources/IdentityIndex.swift) | 基础编号、统一身份、旧编号解析与反向索引 |

QQ 平台参考资料用于核对上游行为。其他项目的配置和调用格式不能直接作为本机 WS 请求。

- [腾讯 QQBot 插件](https://github.com/tencent-connect/openclaw-qqbot) 提供 QQ 网关接入与群消息模式的实践参考。
- [py-qqbot 的群消息接收说明](https://github.com/x7z-cc/py-qqbot/blob/main/user.md) 和 [GoQQBot 的群聊事件说明](https://programcx.github.io/GoQQBot/server-api/messages/group/) 对照群全量、群 @ 和群成员标识。
- [腾讯 QQBot 的消息引用说明](https://github.com/tencent-connect/openclaw-qqbot/discussions/167) 介绍消息索引和引用关系。[图片上传讨论](https://github.com/tencent-connect/openclaw-qqbot/issues/297) 记录了两步发送及长图压缩的实测差异。
- [PureChatNext 的 QQ 消息协议整理](https://next-docs.purechat.cn/docs/self-hosting/channels/qq/protocol) 可用于对照原生与模板 Markdown 的上游结构。实际权限、限制和显示效果以当前机器人平台配置和接口结果为准。
