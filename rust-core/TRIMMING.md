# Rust 协议核心裁剪清单

依据：逆向研究报告 + 上游 ldjx7/multi-agent-account-manager（Apache-2.0）公开结构。
本目录代码为自写最小实现，未复制上游源码；若二期引入上游代码片段，保留 Apache-2.0 许可声明与出处。

## 上游规模（观察）
- protocol_muse.rs 约 12317 行、direct_chat.rs 约 5673 行、protocol_client.rs 约 991 行
- 含多平台（Hark/Cue/豆包/Dot/Gemini）、代理池 sing-box、群聊编排、MCP、控电脑、云同步等与本实验无关模块

## 保留（最小子集）
| 模块 | 内容 | 一期状态 |
|---|---|---|
| Pb 编解码 | varint/length-delimited 手写 codec | ✅ 已写（lib.rs，含单测，未编译验证） |
| 帧构造 | 应用帧/服务帧/分片帧（60k） | ✅ 已写 |
| 端点常量 | auth/check、wake、lease、token、notary、chat/*、session/*、fs/*、approvals | ✅ 已列 |
| 结果类型 | Ok/NeedsAuth/NeedsApproval/FallbackWebView | ✅ 已写 |
| HTTPS 引导 | Cookie 鉴权、租 VM、换 token、CVM(delegation.*) 判定回退 | ⏳ 二期（reqwest） |
| Noise 握手 | Noise_XX_25519_AESGCM_SHA256 三段、临时密钥对 | ⏳ 二期（snow） |
| WS 收发 | wss 网关、nonce 递增、重连、心跳 | ⏳ 二期（tokio-tungstenite） |
| 聊天 | subscribe/stream 流式解析、history、session list/start | ⏳ 二期 |
| 文件通道 | fs/read、fs/write（浏览器指令队列与截图回传） | ⏳ 二期 |
| 审批 | sentinel approvals 列表/决定（不自动审批） | ⏳ 二期 |

## 砍掉（不进实验版）
额度解析（老板明确不要）、其他平台协议、代理池/sing-box、群聊编排、MCP 服务、控电脑、云同步、赞助商/Pro 模块、自动审批。

## 卡点
1. 本机 Linux 无 cargo/Xcode，Rust 与 Swift 均未本地编译验证；需 Codemagic mac 构建机。
2. 静态库嵌入：二期在 codemagic.yaml 加 rustup + cargo build --target aarch64-apple-ios，产物 libxiaozuo_muse_core.a 链入 Xcode 工程，Swift 侧经 C FFI 对接 NativeChatTransport。
3. 真机/账号验收：CVM 判定、风控指纹、流式完整性只能小号实测，主号不试。
