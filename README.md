# 小左实验版 v0.4.0 · 界面层推翻重写（2026-12-26）

协议核心保留（`MuseProtocol.swift`/`NoiseXX.swift` 未动：登录凭据、加密通道、
心跳不判死、流式接收、会话/历史、媒体去重）。界面层拆分重写：
`State/`（WebSession 登录态与头像探针、AvatarStore、Dictation、ChatModel）、
`Views/`（ChatView、LoginView、AvatarView、MessageRow/MessageSegments、
MediaViews、SettingsView、MarkdownText、GlassStyle）。
旧 2667 行巨型文件已删至 34 行入口。以下为历史记录。

# 小左实验版（XiaozuoNativeExp）v0.2.2 · 原生协议 + TLS 修复

独立实验工程，不覆盖主力「小左窗口」：bundle id `com.xiaozuo.nativeexp`，显示名「小左实验版」。
形态：默认单窗口（打开就是单个对话框），分屏在 dock 手动点才开；台前调度侧窗保留；不要额度、不要视频窗口。背景见 `~/workspace/native-protocol-research/REPORT.md`。


## 单账号与专属图标（老板 2026-12-26 要求）

- **只需登录一个账号**：实验版只有一个固定 UUID 的隔离 WKWebsiteDataStore，
  聊天网页回退与上半区浏览器共用同一容器/登录态；没有号1/号2/号3、
  没有多账号切换 UI 或逻辑。换账号只能在网页里退出后重新登录。
- **专属图标**：深色底 + 粉色「左」字 + 右上角 EXP 标签 + 右下角实验烧瓶，
  与主力版「小左窗口」的蓝紫粉渐变 + 白色四角火花官方风图标明显区分，
  桌面上一眼能分。图标已接入 `Assets.xcassets/AppIcon.appiconset`
  （含 1024x1024 无透明 PNG 与各 iPhone 尺寸），`project.yml` 的
  `ASSETCATALOG_COMPILER_APPICON_NAME=AppIcon` 与 `Info.plist` 的
  `CFBundleIcons` 已对齐。

## 路线选择：纯 Swift（不用 Rust 静态库）

二期评估后选纯 Swift 自写，理由：

- Codemagic 免费环境装 rustup + cargo 交叉编译 `aarch64-apple-ios`（snow/tokio/reqwest/rustls）
  再经 FFI 桥异步回调，失败点多、吃免费编译分钟，本机又无 cargo 无法预验证；
- CryptoKit 原生有 X25519 / AES-GCM / SHA256，URLSession 原生 WebSocket，
  Cookie 直接从隔离 WKWebView 容器取，单语言好调试；
- Noise_XX 状态机按规范自写，已用 flynn/noise `vectors.txt` 官方测试向量
  （Noise_XX_25519_AESGCM_SHA256）在本机以等价参考实现逐字节验证
  msg0/msg2/msg3 与传输加密一致。注意 AES-GCM 的 Noise nonce 是
  32 位零 + 64 位**大端**计数器（与 ChaChaPoly 小端不同），已按此实现。
- `rust-core/` 保留为一期骨架参考，不参与构建。

协议端点与帧布局参考 Apache-2.0 开源项目 ldjx7/multi-agent-account-manager
的公开协议描述交叉验证，未复制其源码，见 `NOTICE`。

## 已实现（二期，代码已写，未真机验证）

- **引导链**：隔离 WKWebView 容器取 muse.ai Cookie（只进内存、只发 muse.ai、不写日志）
  → `POST /api/auth/check`（401 过期 / 403+WAF 风控分别提示）
  → `POST /api/hatch/vm/wake` + `POST /api/hatch/lease-vm`（14 轮/50 秒，standard/hatch_vm）
  → `POST /api/hatch/token` → 必要时 `POST /api/hatch/noise-notary-token`；
  notary 以 `delegation.` 开头判定 CVM，明确提示并自动回退网页。
- **传输**：`wss://<gateway>/v1/noise?vm_id=&auth_token=&notary_token=&app_id=hatch-web&request_id=`
  Noise_XX 三段握手（临时静态密钥对），msg2 payload 含 `confidential` 同样判定 CVM 回退；
  传输态逐帧 AES-GCM、nonce 递增。
- **帧**：手写 Protobuf；应用帧 verb/path/headers/body/end，服务帧 stream_id，
  外层分片 chunk_id/index/total/data（单片 60000 字节），收端分片重组；
  响应帧 status/body/end、BodyChunk、Reset 均解析。
- **聊天**：`POST /chat/subscribe`（delta_stream，ack 等 1.2 秒超时视为已订阅，与上游一致）
  → `POST /chat/stream`（items/node_id/capabilities=["delta_stream"]/session_id）
  → 逐行 JSON 事件解析 `delta.text_append`（增量/累计都兼容）、
  `delta.message_done` / `message.assistant` 定稿、`agent.status` 状态；
  子代理 lane 事件过滤；流式没拿到文本时用 `/chat/history` 兜底找新回复；
  硬超时 240 秒。
- **会话**：`GET /api/session/list` 会话列表（横向 chips 点选）、
  `GET /chat/history?limit=&session_id=` 历史（chat_events 解析，过滤子代理）、
  `POST /session/start` 新会话。
- **界面状态**：原生页顶部状态行明示连接中/已连接/等回复/失败原因；
  连接或发送失败自动切回网页版并在网页上方横幅写明原因，登录态不丢；
  头像状态机随输入/发送联动。
- **一期形态保留**：上浏览器下对话框分屏可拖、左侧台前调度斜窗点跳前台、
  顶部大头像、底部 dock、浏览器指令队列执行器。无额度、无视频。
- 版本 0.2.1（build 3）；`Info.plist` 保留 `CFBundleExecutable` 与
  `CFBundleInfoDictionaryVersion`（一期导入不了的坑，勿删）。

## 未实测项（实事求是，不声称已连通）

1. **未真机、未登录任何账号验证**：本机 Linux 无 Swift/Xcode 工具链，
   Swift 代码未本地编译；首次编译在 Codemagic，编译错误需看构建日志修。
2. Noise 算法已用官方向量验证等价参考实现，但 Swift 版 CryptoKit 调用
   （nonce 编码、SealedBox 拆 tag 等）未运行验证。
3. 引导链各端点返回字段、UA 改 iOS Safari 后是否触发风控、账号是否 CVM，
   只能老板小号真机验。
4. 流式事件字段以 delta.text_append/message_done 为主，服务端若改字段名，
   历史兜底仍可能拿到最终文本，但逐字流式可能不显示。
5. 浏览器指令通道仍是本地队列，未联网（协议 /fs/read 轮询为后续期）；
   原生头像素材仍占位；审批（sentinel）未做，不自动审批。
6. 断线自动重连未做：连接断开后关开原生开关重连。

## 老板真机验收步骤（细到点哪里）

前提：固定出口（别跳 IP）、只用小号、主号不试。

1. 全能签导入新 `XiaozuoNativeExp-unsigned.ipa`（v0.2.1）→ 签名覆盖安装实验版
   （与主力版并存，不覆盖主力）。
2. 打开「小左实验版」，下半区对话框保持网页版，先在网页里登录**小号**
   （登不上就停，先解决登录，别开原生开关）。
3. 点对话框右上角「原生」开关打开：顶部状态行应依次显示
   「连接中…」→「已连接（原生协议）」，下方出现会话 chips，消息区加载历史。
   - 若自动跳回网页版且上方橙色横幅写原因：截图发我，照原因分流
     （未登录/过期→网页重登；CVM→这个号协议不可用；403 风控→查出口；超时→重试一次）。
4. 点任意会话 chip：历史应切换到该会话；点「新会话」：消息区清空。
5. 输入框打一句话点「发送」：顶部头像变「干活中…」，回复应逐字/逐段流式出现，
   完成后状态回「已连接（原生协议）」。
6. 切回网页版（关原生开关）打开同一会话：刚才那轮问答应在网页版可见（同步验证）。
7. 再开原生开关重连一次：应能再次连上（重连验证）；飞行模式下开原生开关：
   应失败回退网页并写明原因，关飞行模式后网页登录态还在。

五项（连上非 CVM / 会话列表 / 历史 / 流式回复且网页可见 / 失败回退不丢登录）
全过算二期验收通过；任一不过截图+状态行原文发我，不拿主号试错。

## 构建

Codemagic 工作流 `ios-unsigned-exp`（mac_mini_m2，未签名 IPA），仓库
`wangngwang192-2026/xiaozuo-native-exp` 已授权。推送 main 后在 Codemagic
应用页点 Start new build 选该工作流，或由父代理浏览器任务触发。
产物 `XiaozuoNativeExp-unsigned.ipa`。

## 风险

- 账号：协议直连为逆向私有协议，灰色地带；小号先行、固定出口、主号不试、
  不开自动审批；CVM 账号协议不可用只能网页版。
- 协议变动：官方改版可能断连，网页回退永远保留。
- Cookie 即账号：只用自己编译的包，登录态只存本机隔离容器，Cookie 不进日志/仓库。
- 成本：0 元，未绑卡未付费；占一个自签名额，编译吃 Codemagic 免费分钟。

## 文件清单

- `XiaozuoNativeExp/XiaozuoNativeExpApp.swift` 主体（分屏/台前调度/头像/指令队列/聊天双模式）
- `XiaozuoNativeExp/NoiseXX.swift` Noise_XX 发起方状态机（CryptoKit）
- `XiaozuoNativeExp/MuseProtocol.swift` 引导链 + WS + Protobuf 帧 + 会话/历史/流式
- `XiaozuoNativeExp/Info.plist`、`Assets.xcassets/`
- `project.yml` XcodeGen 工程（v0.2.0，bundle id 与主力版隔离）
- `codemagic.yaml` 未签名 IPA 云编译配置
- `NOTICE` 协议参考与许可说明；`rust-core/` 一期骨架（不参与构建）


## 0.2.1 首测修复（2026-12-26）
- 真机首测原生开关误报「登录已过期」：根因是 URLSession 默认自动处理 Cookie，
  用空 storage 覆盖手动 Cookie 头，auth/check 实际没带登录态。已设
  `httpShouldHandleCookies=false`；浏览器与聊天改用同一 WKWebsiteDataStore 实例
  与同一 Safari UA；Cookie 提取加域名归一、去重、过期过滤、取空重试。
- 失败横幅显示 HTTP 状态码与 Cookie 数量/名字（只名字不值）供截图定位。
- 默认单窗口：打开就是单个对话框，浏览器点 dock 切单个窗口，分屏手动点才开。

## 0.2.2 TLS 修复（2026-12-26）

0.2.1 真机：auth/check 已过，Noise 连接报 TLS error。根因：连了 lease-vm
返回的每 VM 子域名 `wss://<vm>.metaaivm.com/`，其证书与主机名不匹配。
BotArk/muse2api 均固定连 `wss://hatch.metaaivm.com/v1/noise`，gatewayUrl
只作 token 的 vmAddress；叠号重试也回落固定地址。0.2.2 改固定网关、
WS 握手带 Origin+登录同款 UA、失败刷新凭据重试一次，横幅诊断含
目标 host/路径/错误码/HTTP 状态（不含 token）。

## v0.3.0 真 App 界面
- 全屏单聊天，悬浮固定大头像（消息从头像下方穿过，键盘打开不缩小）
- 原生登录页：未登录全屏登录页 -> 官方登录层 -> 成功自动关闭、自动连接、自动同步头像
- 头像同步：上游叠号同款选择器从官方页面提取头像帧（video 采样 6 帧动画），60 秒+回前台刷新，本地缓存
- 隐藏浏览器/分屏/dock/开关等第三方痕迹；会话抽屉、选项按钮、文件/图片卡片、审批弹窗、发图、语音听写


## v0.3.1
- 头像悬浮锚定顶部安全区，键盘开合不动；输入框随键盘高度丝滑贴键盘上方（手动键盘帧驱动，兼容第三方键盘）。
- 底部透明玻璃 dock（聊天/空间/动态/想法/目标），空间页走协议 /spaces 真实列表，其余干净空状态；键盘打开 dock 隐藏。
- 会话抽屉弹簧滑入+遮罩淡入+拖拽关闭，顶部留安全区；抽屉显示最近时间/未读（协议有数据时）。
- 设置页：账号信息、退出登录、重置账号（只清本机，二次确认）、清除缓存、重新同步头像、检查更新、版本号。
- 头像动画：探针强制 video 播放并等 currentTime 推进，采 16 帧验帧间差异拼 animatedImage；直链视频用 AVPlayer 循环裁圆；帧无差异不冒充动画、换元素重试。
- 深色跟随系统、时间分隔、发送状态/失败重试、下拉加载更早历史、回到底部按钮、思考/回复头像光环。
