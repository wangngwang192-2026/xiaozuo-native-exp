import Foundation

/// 消息文本分段：正文 / 选项 / 图片候选卡 / 媒体附件 / 占位卡。
/// UI 层去重：同一图不同表示只渲染一次，候选卡图不重复进附件。
enum MessageSegment {
    case text(String)
    case options([String])
    case imageOptions([(label: String, source: String)])
    case media(kind: String, name: String, source: String)
    case placeholder
}

enum MessageSegmentParser {
    static func parse(_ raw: String) -> [MessageSegment] {
        var out: [MessageSegment] = []
        var rest = raw
        while !rest.isEmpty {
            if let s = rest.range(of: "[[muse_media]]"),
               let e = rest.range(of: "[[/muse_media]]",
                                  range: s.upperBound..<rest.endIndex) {
                out.append(contentsOf: textSegments(String(rest[..<s.lowerBound])))
                let body = String(rest[s.upperBound..<e.lowerBound])
                for line in body.split(separator: "\n") {
                    let parts = line.split(separator: "\t", maxSplits: 2)
                    if parts.count == 3 {
                        out.append(.media(kind: String(parts[0]),
                                          name: String(parts[1]),
                                          source: String(parts[2])))
                    }
                }
                rest = String(rest[e.upperBound...])
            } else if let s = rest.range(of: "[[muse_image_options]]"),
               let e = rest.range(of: "[[/muse_image_options]]",
                                  range: s.upperBound..<rest.endIndex) {
                out.append(contentsOf: textSegments(String(rest[..<s.lowerBound])))
                let body = String(rest[s.upperBound..<e.lowerBound])
                let cands: [(label: String, source: String)] = body
                    .split(separator: "\n").enumerated().map { i, line in
                        let parts = line.split(separator: "\t", maxSplits: 1)
                        let label = parts.first.map(String.init) ?? "选项 \(i + 1)"
                        let source = parts.count > 1 ? String(parts[1]) : ""
                        return (label.isEmpty ? "选项 \(i + 1)" : label, source)
                    }
                if !cands.isEmpty { out.append(.imageOptions(cands)) }
                rest = String(rest[e.upperBound...])
            } else if let s = rest.range(of: "[[muse_widget_placeholder]]") {
                out.append(contentsOf: textSegments(String(rest[..<s.lowerBound])))
                out.append(.placeholder)
                rest = String(rest[s.upperBound...])
            } else if let s = rest.range(of: "[[muse_options]]"),
               let e = rest.range(of: "[[/muse_options]]",
                                  range: s.upperBound..<rest.endIndex) {
                out.append(contentsOf: textSegments(String(rest[..<s.lowerBound])))
                let body = String(rest[s.upperBound..<e.lowerBound])
                let opts = body.split(separator: "\n").compactMap { line -> String? in
                    var t = line.trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("- ") { t = String(t.dropFirst(2)) }
                    return t.isEmpty ? nil : t
                }
                if !opts.isEmpty { out.append(.options(opts)) }
                rest = String(rest[e.upperBound...])
            } else {
                out.append(contentsOf: textSegments(rest))
                rest = ""
            }
        }
        var candKeys = Set<String>()
        for seg in out {
            if case .imageOptions(let cands) = seg {
                for c in cands {
                    candKeys.insert(MuseProtocolClient.canonicalMediaKey(c.source))
                }
            }
        }
        var seenMedia = Set<String>()
        return out.filter { seg in
            guard case .media(_, _, let src) = seg else { return true }
            let key = MuseProtocolClient.canonicalMediaKey(src)
            if candKeys.contains(key) { return false }
            return seenMedia.insert(key).inserted
        }
    }

    private static func textSegments(_ raw: String) -> [MessageSegment] {
        var out: [MessageSegment] = []
        var text = MuseProtocolClient.cleanImageMarkers(raw)
        while let m = text.range(of: #"!\[([^\]]*)\]\(([^)\s]+)\)"#,
                                 options: .regularExpression) {
            let before = String(text[..<m.lowerBound])
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.text(before))
            }
            let inner = String(text[m])
            let alt = inner.dropFirst(2).prefix { $0 != "]" }
            let url = String(inner.split(separator: "(").last?.dropLast() ?? "")
            out.append(mediaSegment(name: String(alt), source: url))
            text = String(text[m.upperBound...])
        }
        while let m = text.range(of: #"sandbox://[^\s\)\]]+"#,
                                 options: .regularExpression) {
            let before = String(text[..<m.lowerBound])
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.text(before))
            }
            let link = String(text[m])
            let path = String(link.dropFirst("sandbox://".count))
            out.append(mediaSegment(name: (path as NSString).lastPathComponent,
                                    source: path))
            text = String(text[m.upperBound...])
        }
        let tail = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            let exts = ["md", "txt", "pdf", "zip", "mp3", "m4a", "wav", "mp4",
                        "mov", "m4v", "webm", "jpg", "jpeg", "png", "webp",
                        "gif", "docx", "xlsx", "pptx"]
            let ext = (tail as NSString).pathExtension.lowercased()
            if !tail.contains(" ") && !tail.contains("\n") && exts.contains(ext) {
                out.append(mediaSegment(name: tail, source: tail))
            } else {
                out.append(.text(tail))
            }
        }
        return out
    }

    private static func mediaSegment(name: String, source: String) -> MessageSegment {
        let kind = MuseProtocolClient.mediaKind(source: source, mime: nil, type: nil)
        let nm = name.isEmpty ? (source as NSString).lastPathComponent : name
        return .media(kind: kind, name: nm, source: source)
    }
}
