import AppKit
import SwiftUI

/// The relay's setup guide, `relay/README.md` bundled with the app, in a window of its own, so it
/// reads the same as on GitHub and works without internet.
enum RelayGuideWindow {
    private static var window: NSWindow?
    static let onGitHub = URL(string: "https://github.com/Briantoma/DITMonitor/blob/main/relay/README.md")!

    static func show() {
        if window == nil {
            let text = Bundle.main.url(forResource: "RelaySetup", withExtension: "md")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "# DIT Monitor relay\n\nThe guide is missing from this copy of the app. Read it on GitHub."
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 720),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Relay Setup Guide"
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: MarkdownGuide(blocks: MarkdownBlock.parse(text)))
            window.setContentSize(NSSize(width: 620, height: 720))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Just enough Markdown for the guide: headings, paragraphs, lists, code blocks and tables.
enum MarkdownBlock: Equatable {
    case heading(Int, String)
    case paragraph(String)
    case item(marker: String, text: String)
    case code(String)
    case table([[String]])

    static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var code: [String]?
        var table: [[String]] = []
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
            if !table.isEmpty { blocks.append(.table(table)) }
            table = []
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let lines = code {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    code = nil
                } else {
                    flush()
                    code = []
                }
                continue
            }
            if code != nil { code?.append(line); continue }
            if line.isEmpty { flush(); continue }
            if line.hasPrefix("|") {
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "|")).components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                // The row of dashes under the header.
                if !cells.allSatisfy({ $0.allSatisfy { "-: ".contains($0) } }) { table.append(cells) }
                continue
            }
            if let level = line.firstIndex(where: { $0 != "#" }).map({ line.distance(from: line.startIndex, to: $0) }),
               level > 0, level <= 4, line.dropFirst(level).hasPrefix(" ") {
                flush()
                blocks.append(.heading(level, String(line.dropFirst(level + 1))))
                continue
            }
            if line.hasPrefix("- ") {
                flush()
                blocks.append(.item(marker: "•", text: String(line.dropFirst(2))))
                continue
            }
            if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy(\.isNumber), !line[..<dot].isEmpty,
               line[line.index(after: dot)...].hasPrefix(" ") {
                flush()
                blocks.append(.item(marker: String(line[...dot]), text: String(line[line.index(dot, offsetBy: 2)...])))
                continue
            }
            // A paragraph under a list item continues that item.
            if paragraph.isEmpty, raw.hasPrefix("   "), case .item(let marker, let text)? = blocks.last {
                blocks[blocks.count - 1] = .item(marker: marker, text: text + "\n\n" + line)
                continue
            }
            paragraph.append(line)
        }
        flush()
        return blocks
    }
}

struct MarkdownGuide: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in view(block) }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            Divider()
            HStack {
                Link("Open on GitHub", destination: RelayGuideWindow.onGitHub)
                Spacer()
            }
            .padding(.horizontal, 24).padding(.vertical, 10)
        }
    }

    @ViewBuilder private func view(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(text).font(level == 1 ? .title.bold() : level == 2 ? .title3.bold() : .headline)
                .padding(.top, level == 1 ? 0 : 8)
        case .paragraph(let text):
            Text(inline(text)).fixedSize(horizontal: false, vertical: true)
        case .item(let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker).monospacedDigit().frame(minWidth: 16, alignment: .trailing)
                Text(inline(text)).fixedSize(horizontal: false, vertical: true)
            }
        case .code(let text):
            Text(text).font(.system(.body, design: .monospaced))
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.12)).cornerRadius(6)
                .padding(.leading, 24)
        case .table(let rows):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack(alignment: .top) {
                        ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                            Text(inline(cell)).fontWeight(index == 0 ? .semibold : .regular)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if index == 0 { Divider() }
                }
            }
        }
    }

    /// Bold, code and links inside a line.
    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
