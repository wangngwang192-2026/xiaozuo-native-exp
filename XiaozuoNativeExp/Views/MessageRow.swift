import SwiftUI

/// AI 思考占位：三圆点依次缩放/透明度真动画（TimelineView 驱动，无定时器）。
struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.05)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { i in
                    let phase = (sin(t * 5.2 - Double(i) * 0.9) + 1) / 2
                    Circle().fill(Color.secondary)
                        .frame(width: 8, height: 8)
                        .scaleEffect(0.75 + phase * 0.55)
                        .opacity(0.3 + phase * 0.7)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 18))
    }
}

struct MessageRow: View {
    let message: ChatMessage
    @ObservedObject var chat: ChatModel

    var body: some View {
        HStack(alignment: .top) {
            if message.mine { Spacer(minLength: 48) }
            VStack(alignment: message.mine ? .trailing : .leading, spacing: 8) {
                if let data = message.imageData, let img = UIImage(data: data) {
                    Image(uiImage: img)
                        .resizable().scaledToFit()
                        .frame(maxWidth: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                if !message.mine && message.text == "…" {
                    TypingDots()
                } else {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                        segmentView(seg)
                    }
                }
                if message.failed {
                    Button { chat.retry(message) } label: {
                        Label("发送失败，点按重试",
                              systemImage: "exclamationmark.circle.fill")
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            }
            if !message.mine { Spacer(minLength: 24) }
        }
    }

    private var segments: [MessageSegment] {
        MessageSegmentParser.parse(message.text)
    }

    @ViewBuilder
    private func segmentView(_ seg: MessageSegment) -> some View {
        switch seg {
        case .text(let t):
            if message.mine {
                MarkdownText(text: t)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Color(.systemGray5),
                                in: RoundedRectangle(cornerRadius: 20))
            } else {
                MarkdownText(text: t)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .options(let opts):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(opts, id: \.self) { opt in
                    Button { chat.sendOption(opt) } label: {
                        Text(opt)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .overlay(RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(style: StrokeStyle(
                                    lineWidth: 1, dash: [5, 4]))
                                .foregroundStyle(.secondary))
                    }
                    .buttonStyle(.plain)
                }
            }
        case .imageOptions(let cands):
            ImageOptionsGrid(cands: cands, chat: chat)
        case .placeholder:
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle")
                    .foregroundStyle(.secondary)
                Text("这里有一张卡片，暂时显示不出来")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Color(.secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 16))
        case .media(let kind, let name, let source):
            MediaView(kind: kind, name: name, source: source, chat: chat)
        }
    }
}

/// 头像候选等图片选择卡：网格渲染，点选后发送选择。
struct ImageOptionsGrid: View {
    let cands: [(label: String, source: String)]
    @ObservedObject var chat: ChatModel
    @State private var picked: String? = nil

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(Array(cands.enumerated()), id: \.offset) { _, cand in
                Button {
                    picked = cand.label
                    chat.sendOption(cand.label)
                } label: {
                    VStack(spacing: 6) {
                        if cand.source.isEmpty {
                            RoundedRectangle(cornerRadius: 14)
                                .fill(Color(.secondarySystemBackground))
                                .frame(height: 170)
                                .overlay(Image(systemName: "photo")
                                    .foregroundStyle(.secondary))
                        } else {
                            RemoteImageView(source: cand.source, chat: chat)
                                .frame(height: 170)
                                .frame(maxWidth: .infinity)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        Text(cand.label)
                            .font(.caption)
                            .foregroundStyle(picked == cand.label
                                             ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .padding(6)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16)
                        .stroke(picked == cand.label ? Color.primary : Color.clear,
                                lineWidth: 2))
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 340)
    }
}
