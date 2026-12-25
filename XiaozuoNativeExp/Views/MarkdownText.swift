import SwiftUI

/// 轻量 Markdown：标题/段落/代码块 + 行内粗斜体链接列表。
struct MarkdownText: View {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .textSelection(.enabled)
    }

    private enum Block { case para(String), code(String), heading(String) }
    private var blocks: [Block] {
        var out: [Block] = []
        let parts = text.components(separatedBy: "```")
        for (i, part) in parts.enumerated() {
            if i % 2 == 1 {
                var code = part
                if let nl = code.firstIndex(of: "\n") {
                    code = String(code[code.index(after: nl)...])
                }
                out.append(.code(code.trimmingCharacters(in: .newlines)))
            } else {
                for para in part.components(separatedBy: "\n\n") {
                    let t = para.trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.isEmpty { continue }
                    if t.hasPrefix("#") {
                        out.append(.heading(t.trimmingCharacters(
                            in: CharacterSet(charactersIn: "# "))))
                    } else {
                        out.append(.para(t))
                    }
                }
            }
        }
        return out
    }

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        switch block {
        case .heading(let t):
            Text(inline(t)).font(.headline)
        case .code(let t):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(t).font(.system(.footnote, design: .monospaced)).padding(10)
            }
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 12))
        case .para(let t):
            Text(inline(t)).font(.body)
        }
    }

    private func inline(_ t: String) -> AttributedString {
        var s = t
        s = s.replacingOccurrences(of: "\n- ", with: "\n• ")
        if s.hasPrefix("- ") { s = "• " + String(s.dropFirst(2)) }
        let opts = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: s, options: opts))
            ?? AttributedString(s)
    }
}
