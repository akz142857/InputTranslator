import AppKit

enum TerminalReplyReader {
    struct Location: Equatable, Sendable {
        let tty: String
        let job: TerminalJob
    }

    static func supports(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return [
            PasteDestination.terminal.rawValue,
            PasteDestination.iTerm.rawValue,
            PasteDestination.nodalStudio.rawValue
        ].contains(bundleIdentifier)
    }
    private static let queue = DispatchQueue(label: "com.claycosmos.InputTranslator.terminal-replies",
                                             qos: .userInitiated)
    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    static func latest(in terminal: NSRunningApplication?) async throws -> TerminalReply {
        guard let terminal, !terminal.isTerminated else { throw Failure.terminalRequired }
        if terminal.bundleIdentifier == PasteDestination.nodalStudio.bundleIdentifier {
            let pid = terminal.processIdentifier
            return try await runOnQueue { try readNodalStudio(pid: pid) }
        }
        let location = try await locate(in: terminal)
        guard let message = try TerminalReplyStore().latest(for: location.job) else { throw Failure.replyUnavailable }
        return message
    }

    static func locate(in terminal: NSRunningApplication?) async throws -> Location {
        guard let terminal, !terminal.isTerminated else { throw Failure.terminalRequired }
        switch terminal.bundleIdentifier {
        case PasteDestination.terminal.bundleIdentifier:
            let command = #"tell application id "com.apple.Terminal" to get tty of selected tab of front window"#
            return try await runOnQueue { try locate(command) }
        case PasteDestination.iTerm.bundleIdentifier:
            let command = #"tell application id "com.googlecode.iterm2" to get tty of current session of current window"#
            return try await runOnQueue { try locate(command) }
        case PasteDestination.nodalStudio.bundleIdentifier:
            let pid = terminal.processIdentifier
            return try await runOnQueue {
                guard let focus = try? NodalStudioAdapter.focus(for: pid),
                      let job = NodalStudioAdapter.terminalJob(for: focus) else {
                    throw Failure.sessionUnavailable
                }
                return Location(tty: focus.tty ?? "\(focus.window)/\(focus.terminal)", job: job)
            }
        default:
            throw Failure.terminalRequired
        }
    }

    private static func runOnQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            // AppleScript permits background use when all scripting work is serialized.
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    nonisolated private static func locate(_ command: String) throws -> Location {
        let script = NSAppleScript(source: "with timeout of 3 seconds\n" + command + "\nend timeout")
        var error: NSDictionary?
        let result = script?.executeAndReturnError(&error)
        if let code = error?[NSAppleScript.errorNumber] as? Int, code == -1743 || code == -1744 {
            throw Failure.automation
        }
        guard let tty = result?.stringValue, let job = TerminalJob.foreground(in: tty) else {
            throw Failure.sessionUnavailable
        }
        return Location(tty: tty, job: job)
    }

    nonisolated static func readNodalStudio(
        pid: pid_t,
        focusDirectory: URL? = nil,
        storeDirectory: URL? = nil,
        resolveJob: (NodalStudioFocus) -> TerminalJob? = NodalStudioAdapter.terminalJob(for:)
    ) throws -> TerminalReply {
        guard let focus = try? NodalStudioAdapter.focus(for: pid, in: focusDirectory),
              let job = resolveJob(focus) else {
            throw Failure.sessionUnavailable
        }
        guard let message = try TerminalReplyStore(directory: storeDirectory).latest(for: job) else {
            throw Failure.replyUnavailable
        }
        return message
    }

    nonisolated enum Failure: LocalizedError, Equatable {
        case terminalRequired, automation, sessionUnavailable, replyUnavailable

        var errorDescription: String? {
            switch self {
            case .terminalRequired: L10n.text("请回到 Terminal、iTerm2 或 Nodal Studio 的助手会话，再读取当前回复。")
            case .automation: L10n.text("请在系统设置的「隐私与安全性 → 自动化」允许 InputTranslator 读取当前终端会话。")
            case .sessionUnavailable: L10n.text("无法定位当前终端会话。请切回本机助手所在的标签页或分屏。")
            case .replyUnavailable: L10n.text("当前会话暂无可读回复。请等助手完成一轮回复后再试。")
            }
        }
    }
}
