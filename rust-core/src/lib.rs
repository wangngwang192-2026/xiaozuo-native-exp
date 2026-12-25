//! 小左实验版 · Muse 原生协议核心（最小子集，一期骨架）
//!
//! 协议结构依据逆向研究报告（~/workspace/native-protocol-research/REPORT.md），
//! 参考开源项目 ldjx7/multi-agent-account-manager（Apache-2.0）的公开协议描述，
//! 本文件代码为自写实现，未复制上游源码。
//!
//! 一期已写：Protobuf 手写编解码、应用帧/服务帧/分片帧构造、端点常量、结果类型、FFI 入口占位。
//! 一期未接通：HTTPS 引导（auth/check、lease、token）、Noise 握手、WebSocket 收发、
//!             chat subscribe/stream 流式解析、history、fs read/write。
//!             这些依赖 snow/tokio/reqwest，本机无 cargo 未编译验证，二期在 Codemagic
//!             mac 构建机上启用 Cargo.toml 中注释的依赖后逐项接通并以小号验收。

pub const MUSE_ORIGIN: &str = "https://muse.ai";
pub const DEFAULT_NOISE_WS: &str = "wss://hatch.metaaivm.com/v1/noise";
pub const NOISE_PATTERN: &str = "Noise_XX_25519_AESGCM_SHA256";
pub const MAX_CHUNK: usize = 60_000;
pub const SERVICE_DAEMON: u64 = 0;
pub const SERVICE_SENTINEL: u64 = 1;
pub const CREDS_CACHE_TTL_SECS: u64 = 240;

/// 与上游一致的四种结果：协议失败一律回退网页，绝不假装成功。
#[derive(Debug)]
pub enum Outcome<T> {
    Ok(T),
    NeedsAuth(String),
    NeedsApproval { partial_text: String },
    FallbackWebView(String),
}

// ---------- Protobuf 最小编解码（varint + length-delimited） ----------

#[derive(Default)]
pub struct PbWriter(pub Vec<u8>);

impl PbWriter {
    pub fn new() -> Self { Self(Vec::new()) }
    fn varint(&mut self, mut v: u64) {
        while v > 0x7f {
            self.0.push(((v & 0x7f) as u8) | 0x80);
            v >>= 7;
        }
        self.0.push(v as u8);
    }
    fn tag(&mut self, field: u32, wire: u32) { self.varint(((field << 3) | wire) as u64); }
    pub fn uint(mut self, field: u32, v: u64) -> Self { self.tag(field, 0); self.varint(v); self }
    pub fn bool(self, field: u32, v: bool) -> Self { self.uint(field, u64::from(v)) }
    pub fn bytes(mut self, field: u32, v: &[u8]) -> Self {
        self.tag(field, 2);
        self.varint(v.len() as u64);
        self.0.extend_from_slice(v);
        self
    }
    pub fn string(self, field: u32, v: &str) -> Self { self.bytes(field, v.as_bytes()) }
    pub fn finish(self) -> Vec<u8> { self.0 }
}

pub struct PbField<'a> {
    pub field: u32,
    pub int: Option<u64>,
    pub bytes: Option<&'a [u8]>,
}

pub fn pb_decode(buf: &[u8]) -> Result<Vec<PbField<'_>>, String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    let read_varint = |p: &mut usize| -> Result<u64, String> {
        let mut res = 0u64;
        let mut shift = 0u32;
        loop {
            if *p >= buf.len() { return Err("pb: truncated varint".into()); }
            let b = buf[*p];
            *p += 1;
            res |= ((b & 0x7f) as u64) << shift;
            if b & 0x80 == 0 { return Ok(res); }
            shift += 7;
            if shift > 63 { return Err("pb: varint overflow".into()); }
        }
    };
    while pos < buf.len() {
        let key = read_varint(&mut pos)? as u32;
        let (field, wire) = (key >> 3, key & 7);
        if field == 0 { return Err("pb: field 0".into()); }
        match wire {
            0 => { let v = read_varint(&mut pos)?;
                   out.push(PbField { field, int: Some(v), bytes: None }); }
            2 => { let len = read_varint(&mut pos)? as usize;
                   if pos + len > buf.len() { return Err("pb: truncated bytes".into()); }
                   out.push(PbField { field, int: None, bytes: Some(&buf[pos..pos + len]) });
                   pos += len; }
            1 => pos = (pos + 8).min(buf.len()),
            5 => pos = (pos + 4).min(buf.len()),
            _ => return Err(format!("pb: unsupported wire {wire}")),
        }
    }
    Ok(out)
}

// ---------- 帧构造：应用帧 → 服务帧 → 分片帧（加密在 Noise 传输态完成） ----------

/// 应用帧：HTTP 语义塞进 Protobuf（1=verb 2=path 3=header 4=body 5=end）
pub fn app_frame(verb: &str, path: &str, body: &[u8]) -> Vec<u8> {
    let mut w = PbWriter::new()
        .string(1, verb)
        .string(2, path)
        .bytes(3, &PbWriter::new().string(1, "Accept-Encoding").string(2, "identity").finish());
    if verb != "GET" || !body.is_empty() {
        w = w.bytes(3, &PbWriter::new()
            .string(1, "content-type").string(2, "application/json").finish());
    }
    if !body.is_empty() { w = w.bytes(4, body); }
    w.bool(5, true).finish()
}

/// 服务帧：1=service(0 省略) 2=(1=stream_id 2=app_frame)
pub fn service_frame(service: u64, stream_id: u64, app: &[u8]) -> Vec<u8> {
    let inner = PbWriter::new().uint(1, stream_id).bytes(2, app).finish();
    let mut w = PbWriter::new();
    if service != 0 { w = w.uint(1, service); }
    w.bytes(2, &inner).finish()
}

/// 分片帧：1=chunk_id 2=index 3=total 4=data，单片上限 MAX_CHUNK。
/// 返回明文字节序列，调用方逐帧经 Noise transport 加密后发 WebSocket。
pub fn chunk_frames(service_req: &[u8], chunk_id: u64) -> Vec<Vec<u8>> {
    let total = ((service_req.len() + MAX_CHUNK - 1) / MAX_CHUNK).max(1);
    (0..total).map(|i| {
        let start = i * MAX_CHUNK;
        let end = ((i + 1) * MAX_CHUNK).min(service_req.len());
        PbWriter::new()
            .uint(1, chunk_id)
            .uint(2, i as u64)
            .uint(3, total as u64)
            .bytes(4, &service_req[start..end])
            .finish()
    }).collect()
}

// ---------- 已逆向端点（二期接通清单） ----------
pub mod paths {
    pub const AUTH_CHECK: &str = "/api/auth/check";              // POST, Cookie
    pub const VM_WAKE: &str = "/api/hatch/vm/wake";              // POST
    pub const LEASE_VM: &str = "/api/hatch/lease-vm";            // POST
    pub const HATCH_TOKEN: &str = "/api/hatch/token";            // POST
    pub const NOTARY_TOKEN: &str = "/api/hatch/noise-notary-token"; // POST, delegation.* = CVM 回退
    pub const CHAT_SUBSCRIBE: &str = "/chat/subscribe";          // Noise 内 POST
    pub const CHAT_STREAM: &str = "/chat/stream";                // Noise 内 POST
    pub const CHAT_HISTORY: &str = "/chat/history";              // Noise 内 GET ?limit=&session_id=
    pub const SESSION_LIST: &str = "/api/session/list";          // Noise 内 GET
    pub const SESSION_START: &str = "/session/start";            // Noise 内 POST
    pub const FS_READ: &str = "/fs/read";
    pub const FS_WRITE: &str = "/fs/write";
    pub const FS_LIST: &str = "/fs/list";
    pub const APPROVALS: &str = "/approvals";                    // sentinel 服务
}

// ---------- FFI 入口（Swift 侧 NativeChatTransport 二期对接） ----------

/// 一期占位：恒返回 0 表示未接通，Swift 侧据此回退网页版。
#[no_mangle]
pub extern "C" fn xiaozuo_core_connected() -> i32 { 0 }

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn app_frame_roundtrip() {
        let f = app_frame("POST", "/chat/stream", b"{}");
        let fields = pb_decode(&f).unwrap();
        assert_eq!(fields[0].bytes, Some(b"POST".as_slice()));
        assert_eq!(fields[1].bytes, Some(b"/chat/stream".as_slice()));
    }
    #[test]
    fn chunking() {
        let data = vec![7u8; MAX_CHUNK * 2 + 5];
        assert_eq!(chunk_frames(&data, 42).len(), 3);
        assert_eq!(chunk_frames(b"", 42).len(), 1);
    }
}
