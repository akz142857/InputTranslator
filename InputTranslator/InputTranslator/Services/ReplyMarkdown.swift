import Foundation

nonisolated struct ReplyMarkdown: Sendable {
    struct Block: Sendable {
        let text: AttributedString
        let path: [PresentationIntent.IntentType]
    }

    let source: String
    private let attributed: AttributedString

    init(_ source: String, retainSourcePositions: Bool = true) {
        self.source = source
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full,
                                                               appliesSourcePositionAttributes: retainSourcePositions)
        let parsed = try? AttributedString(markdown: source, options: options)
        attributed = parsed.flatMap { $0.characters.isEmpty ? nil : $0 } ?? AttributedString(source)
    }

    var hasFormatting: Bool {
        attributed.runs.contains { run in
            run.link != nil || run.imageURL != nil || !styles(of: run).isEmpty
                || run.presentationIntent?.components.contains { $0.kind != .paragraph } == true
        }
    }

    var blocks: [Block] {
        let runs = attributed.runs
        guard let first = runs.first else { return [] }
        var blocks: [Block] = []
        var start = first.range.lowerBound
        var currentPath = first.presentationIntent?.components ?? []
        for run in runs.dropFirst() {
            let path = run.presentationIntent?.components ?? []
            if currentPath != path {
                let end = run.range.lowerBound
                blocks.append(Block(text: AttributedString(attributed[start..<end]), path: currentPath))
                start = end
                currentPath = path
            }
        }
        blocks.append(Block(text: AttributedString(attributed[start..<attributed.endIndex]), path: currentPath))
        return blocks
    }

    var fencedCodeRanges: [Range<String.Index>] {
        let lines = source.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
        var nextLine = lines.count + 1
        var ranges: [Range<String.Index>] = []
        for run in attributed.runs.reversed() {
            guard let position = run.markdownSourcePosition else { continue }
            // An unclosed fence can report the first line of the next block as its end.
            let lastLine = min(position.endLine - (position.endColumn == 0 ? 1 : 0), nextLine - 1)
            nextLine = position.startLine
            guard case .codeBlock = run.presentationIntent?.components.first?.kind,
                  position.startLine > 0, position.startColumn > 0,
                  lastLine >= position.startLine, lastLine <= lines.count else { continue }
            let firstLine = lines[position.startLine - 1]
            let opening = firstLine.utf8.dropFirst(position.startColumn - 1)
            guard opening.starts(with: "```".utf8) || opening.starts(with: "~~~".utf8) else { continue }
            // Include list and quote markers so restoring the block preserves its exact source.
            ranges.append(firstLine.startIndex..<lines[lastLine - 1].endIndex)
        }
        return ranges.reversed()
    }

    func translationRanges(in pair: TranslationPair) -> [Range<String.Index>] {
        Self.translationRanges(in: source[...], attributed: attributed, pair: pair, parseLinkLabels: true)
    }

    private static func translationRanges(in source: Substring, attributed: AttributedString,
                                          pair: TranslationPair, parseLinkLabels: Bool) -> [Range<String.Index>] {
        var upperBound = source.endIndex
        var ranges: [Range<String.Index>] = []
        let literal: InlinePresentationIntent = [.code, .inlineHTML, .blockHTML, .lineBreak, .softBreak]
        for run in attributed.runs.reversed() {
            guard let position = run.markdownSourcePosition, let range = Range(position, in: source),
                  range.lowerBound < upperBound else { continue }
            let text = source[range.lowerBound..<min(range.upperBound, upperBound)]
            upperBound = range.lowerBound
            if case .codeBlock = run.presentationIntent?.components.first?.kind { continue }
            guard (run.inlinePresentationIntent ?? []).isDisjoint(with: literal) else { continue }

            if let link = run.link {
                let label = String(attributed[run.range].characters)
                let address = link.absoluteString
                if [label, "mailto:\(label)", "http://\(label)", "https://\(label)"].contains(address)
                    || URL(string: label)?.absoluteString == address {
                    // Foundation's ranges for bare links can overlap the preceding prose.
                    upperBound = source.range(of: label, options: .literal, range: text.startIndex..<text.endIndex)?
                        .lowerBound ?? upperBound
                    continue
                }
                if parseLinkLabels, text != label {
                    // The outer parse flattens code and emphasis inside a link label.
                    let options = AttributedString.MarkdownParsingOptions(
                        interpretedSyntax: .inlineOnlyPreservingWhitespace, appliesSourcePositionAttributes: true
                    )
                    if let parsed = try? AttributedString(markdown: String(text), options: options),
                       String(parsed.characters) == label {
                        let labelRanges = translationRanges(in: text, attributed: parsed, pair: pair, parseLinkLabels: false)
                        ranges.append(contentsOf: labelRanges.reversed())
                    }
                    continue
                }
            }

            guard let start = text.firstIndex(where: { !$0.isWhitespace }),
                  let end = text.lastIndex(where: { !$0.isWhitespace }) else { continue }
            let trimmed = start..<source.index(after: end)
            if ProtectedPrompt.hasTranslatableProse(source[trimmed], in: pair) { ranges.append(trimmed) }
        }
        return ranges.reversed()
    }

    func replacingProse(at ranges: [Range<String.Index>], with translations: [Int: String]) -> String {
        var result = ""
        var cursor = source.startIndex
        for (index, range) in ranges.enumerated() {
            guard range.lowerBound >= cursor, let translation = translations[index] else { continue }
            let prose = translation.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prose.isEmpty else { continue }
            result += source[cursor..<range.lowerBound]
            // Each span stays inline. Escape characters that could create new Markdown syntax.
            for character in prose {
                if character.isNewline {
                    result.append(" ")
                } else {
                    if #"\`*_[]<>|~#"#.contains(character) { result.append("\\") }
                    result.append(character)
                }
            }
            cursor = range.upperBound
        }
        return result + source[cursor...]
    }

    private func styles(of run: AttributedString.Runs.Run) -> InlinePresentationIntent {
        (run.inlinePresentationIntent ?? []).intersection([.stronglyEmphasized, .emphasized, .code, .strikethrough])
    }
}
