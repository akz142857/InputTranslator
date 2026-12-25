import Darwin
import Foundation

nonisolated struct NodalStudioFocus: Equatable, Sendable {
    let pid: pid_t
    let window: String
    let terminal: String
    let tty: String?
    let shellPID: pid_t?
}

/// Nodal Studio publishes its active terminal pane through a private atomic JSON file
/// in the user's temporary directory, avoiding AppleScript and process-spawn overhead.
nonisolated enum NodalStudioAdapter {
    static let directoryName = "com.claycosmos.nodalstudio.terminal-focus"
    static let fileName = "focus.json"
    static let schemaVersion = 1
    static let maximumBytes = 64 * 1024

    enum Failure: Error, Equatable { case unavailable }

    static var defaultDirectory: URL {
        TerminalReplyStore.userTemporaryDirectory().appendingPathComponent(directoryName, isDirectory: true)
    }

    static func focus(for processIdentifier: pid_t, in directory: URL? = nil) throws -> NodalStudioFocus {
        let directoryURL = directory ?? defaultDirectory
        let fd = try openDirectory(at: directoryURL)
        defer { close(fd) }
        guard let snapshot = try LocalFile.read(at: fd, name: fileName, limit: maximumBytes) else {
            throw Failure.unavailable
        }
        return try decodeFocus(snapshot.data, expectedPID: processIdentifier)
    }

    static func decodeFocus(_ data: Data, expectedPID: pid_t) throws -> NodalStudioFocus {
        struct Payload: Decodable {
            let version: Int
            let pid: pid_t
            let window: String
            let terminal: String
            let tty: String?
            let shell_pid: pid_t?
            let focused: Bool
            let overlay: Bool?
        }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw Failure.unavailable
        }
        guard payload.version == schemaVersion,
              payload.pid == expectedPID,
              payload.focused,
              payload.overlay != true,
              !payload.window.isEmpty,
              !payload.terminal.isEmpty else {
            throw Failure.unavailable
        }

        let normalizedTTY: String?
        if let tty = payload.tty, !tty.isEmpty {
            guard tty.range(of: #"^/dev/ttys[0-9A-Za-z]+$"#, options: .regularExpression) != nil else {
                throw Failure.unavailable
            }
            normalizedTTY = tty
        } else {
            normalizedTTY = nil
        }

        let normalizedShellPID: pid_t?
        if let shellPID = payload.shell_pid {
            guard shellPID > 1 else { throw Failure.unavailable }
            normalizedShellPID = shellPID
        } else {
            normalizedShellPID = nil
        }

        return NodalStudioFocus(
            pid: payload.pid,
            window: payload.window,
            terminal: payload.terminal,
            tty: normalizedTTY,
            shellPID: normalizedShellPID
        )
    }

    static func terminalJob(for focus: NodalStudioFocus) -> TerminalJob? {
        if let tty = focus.tty {
            return TerminalJob.foreground(in: tty)
        }
        if let shellPID = focus.shellPID {
            return TerminalJob.foreground(forProcess: shellPID)
        }
        return nil
    }

    @MainActor
    static func observeChanges(
        in directory: URL? = nil,
        _ didChange: @escaping @MainActor () -> Void
    ) -> DispatchSourceFileSystemObject? {
        let directoryURL = directory ?? defaultDirectory
        guard let fd = try? openDirectory(at: directoryURL) else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { didChange() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private static func openDirectory(at url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }
}
