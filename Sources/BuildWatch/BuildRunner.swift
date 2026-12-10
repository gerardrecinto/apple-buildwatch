import Darwin
import Foundation

public struct BuildRunner: Sendable {
    public static let defaultTimeout: TimeInterval = 3_600
    public static let defaultMaximumLogBytes = 1_048_576

    public struct Result: Sendable {
        public let log: String
        public let exitCode: Int32
        public let duration: TimeInterval
        public let timedOut: Bool
    }

    public init() {}

    public func run(
        command: [String],
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        timeout: TimeInterval = Self.defaultTimeout,
        maxLogBytes: Int = Self.defaultMaximumLogBytes
    ) throws -> Result {
        guard !command.isEmpty else {
            throw BuildWatchError.invalidCommand
        }
        guard timeout.isFinite, timeout > 0 else {
            throw BuildWatchError.invalidRunnerLimit("timeout")
        }
        guard maxLogBytes > 0 else {
            throw BuildWatchError.invalidRunnerLimit("maximum log size")
        }

        let logPipe = try makeLogPipe()
        var writePipeOpen = true
        defer {
            close(logPipe.read)
            if writePipeOpen { close(logPipe.write) }
        }

        let start = ProcessInfo.processInfo.systemUptime
        let processID = try spawn(
            command: command,
            workingDirectory: workingDirectory,
            logPipe: logPipe
        )
        close(logPipe.write)
        writePipeOpen = false

        var capture = BoundedLogCapture(maximumBytes: maxLogBytes)
        var processStatus: Int32 = 0
        var exited = false
        var timedOut = false

        while !exited {
            drainAvailableOutput(from: logPipe.read, into: &capture)
            let waitResult = waitpid(processID, &processStatus, WNOHANG)
            if waitResult == processID {
                exited = true
                break
            }
            if waitResult == -1, errno != EINTR {
                throw BuildWatchError.processWaitFailed(String(cString: strerror(errno)))
            }

            if ProcessInfo.processInfo.systemUptime - start >= timeout {
                timedOut = true
                terminateProcessGroup(processID, status: &processStatus, exited: &exited, pipe: logPipe.read, capture: &capture)
                break
            }

            usleep(10_000)
        }

        let pipeClosed = drainAvailableOutput(from: logPipe.read, into: &capture)
        let duration = ProcessInfo.processInfo.systemUptime - start
        var log = capture.text()
        if !pipeClosed {
            log += "\n[buildwatch stopped capturing after the command exited; a descendant may still hold the output pipe]\n"
        }
        if timedOut {
            log += "\nCommand timed out after \(timeout) seconds and was terminated.\n"
        }

        let exitCode = timedOut ? 124 : normalizedExitCode(processStatus)
        return Result(log: log, exitCode: exitCode, duration: duration, timedOut: timedOut)
    }

    private func makeLogPipe() throws -> (read: Int32, write: Int32) {
        var descriptors: [Int32] = [0, 0]
        let pipeStatus = descriptors.withUnsafeMutableBufferPointer { buffer in
            pipe(buffer.baseAddress!)
        }
        guard pipeStatus == 0 else {
            throw BuildWatchError.processLaunchFailed("could not create output pipe: \(String(cString: strerror(errno)))")
        }

        // Keep pipe descriptors away from stdin/stdout/stderr so the child
        // file actions can dup2 them and then close the originals safely.
        for index in descriptors.indices where descriptors[index] <= STDERR_FILENO {
            let replacement = fcntl(descriptors[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
            guard replacement >= 0 else {
                let message = String(cString: strerror(errno))
                close(descriptors[0])
                close(descriptors[1])
                throw BuildWatchError.processLaunchFailed("could not prepare output pipe: \(message)")
            }
            close(descriptors[index])
            descriptors[index] = replacement
        }

        let flags = fcntl(descriptors[0], F_GETFL)
        guard flags >= 0, fcntl(descriptors[0], F_SETFL, flags | O_NONBLOCK) == 0 else {
            let message = String(cString: strerror(errno))
            close(descriptors[0])
            close(descriptors[1])
            throw BuildWatchError.processLaunchFailed("could not prepare output reader: \(message)")
        }

        return (descriptors[0], descriptors[1])
    }

    private func spawn(command: [String], workingDirectory: URL, logPipe: (read: Int32, write: Int32)) throws -> pid_t {
        let executable = command[0]
        var actions: posix_spawn_file_actions_t?
        let actionInit = posix_spawn_file_actions_init(&actions)
        guard actionInit == 0 else {
            throw BuildWatchError.processLaunchFailed(String(cString: strerror(actionInit)))
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attributes: posix_spawnattr_t?
        let attributeInit = posix_spawnattr_init(&attributes)
        guard attributeInit == 0 else {
            throw BuildWatchError.processLaunchFailed(String(cString: strerror(attributeInit)))
        }
        defer { posix_spawnattr_destroy(&attributes) }

        var status = posix_spawn_file_actions_adddup2(&actions, logPipe.write, STDOUT_FILENO)
        if status == 0 { status = posix_spawn_file_actions_adddup2(&actions, logPipe.write, STDERR_FILENO) }
        if status == 0 { status = posix_spawn_file_actions_addclose(&actions, logPipe.read) }
        if status == 0 { status = posix_spawn_file_actions_addclose(&actions, logPipe.write) }
        if status == 0 {
            status = workingDirectory.path.withCString { path in
                posix_spawn_file_actions_addchdir_np(&actions, path)
            }
        }
        guard status == 0 else {
            throw BuildWatchError.processLaunchFailed(String(cString: strerror(status)))
        }

        status = posix_spawnattr_setpgroup(&attributes, 0)
        if status == 0 { status = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP)) }
        guard status == 0 else {
            throw BuildWatchError.processLaunchFailed(String(cString: strerror(status)))
        }

        let argumentPointers = command.map { strdup($0) }
        guard argumentPointers.allSatisfy({ $0 != nil }) else {
            argumentPointers.forEach { if let pointer = $0 { free(pointer) } }
            throw BuildWatchError.processLaunchFailed("could not allocate command arguments")
        }
        defer { argumentPointers.forEach { if let pointer = $0 { free(pointer) } } }

        var argv = argumentPointers.map { Optional($0!) }
        argv.append(nil)
        var processID: pid_t = 0
        status = executable.withCString { path in
            argv.withUnsafeMutableBufferPointer { buffer in
                posix_spawnp(&processID, path, &actions, &attributes, buffer.baseAddress!, environ)
            }
        }
        guard status == 0 else {
            throw BuildWatchError.processLaunchFailed("\(executable): \(String(cString: strerror(status)))")
        }
        return processID
    }

    @discardableResult
    private func drainAvailableOutput(from descriptor: Int32, into capture: inout BoundedLogCapture) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer in
                read(descriptor, rawBuffer.baseAddress!, rawBuffer.count)
            }
            if bytesRead > 0 {
                buffer.withUnsafeBytes { rawBuffer in
                    capture.append(Data(bytes: rawBuffer.baseAddress!, count: bytesRead))
                }
            } else if bytesRead == 0 {
                return true
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return false
            } else {
                return true
            }
        }
    }

    private func terminateProcessGroup(
        _ processID: pid_t,
        status: inout Int32,
        exited: inout Bool,
        pipe: Int32,
        capture: inout BoundedLogCapture
    ) {
        _ = kill(-processID, SIGTERM)
        let graceDeadline = ProcessInfo.processInfo.systemUptime + 1
        while !exited, ProcessInfo.processInfo.systemUptime < graceDeadline {
            drainAvailableOutput(from: pipe, into: &capture)
            let waitResult = waitpid(processID, &status, WNOHANG)
            if waitResult == processID {
                exited = true
                break
            }
            usleep(10_000)
        }

        // The command may have spawned children that outlive its leader.
        // Signal the process group again after the grace period.
        _ = kill(-processID, SIGKILL)
        let killDeadline = ProcessInfo.processInfo.systemUptime + 1
        while !exited, ProcessInfo.processInfo.systemUptime < killDeadline {
            drainAvailableOutput(from: pipe, into: &capture)
            let waitResult = waitpid(processID, &status, WNOHANG)
            if waitResult == processID {
                exited = true
                break
            }
            usleep(10_000)
        }

        if !exited {
            // Reap asynchronously rather than letting an uninterruptible
            // kernel wait keep the CLI itself blocked past its deadline.
            DispatchQueue.global(qos: .utility).async {
                var ignoredStatus: Int32 = 0
                while waitpid(processID, &ignoredStatus, 0) == -1, errno == EINTR {}
            }
        }
    }

    private func normalizedExitCode(_ status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }
}

private struct BoundedLogCapture {
    private let maximumBytes: Int
    private var chunks: [Data] = []
    private var byteCount = 0
    private(set) var truncated = false

    init(maximumBytes: Int) {
        self.maximumBytes = maximumBytes
    }

    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        if data.count >= maximumBytes {
            chunks = [Data(data.suffix(maximumBytes))]
            byteCount = maximumBytes
            truncated = true
            return
        }

        chunks.append(data)
        byteCount += data.count
        while byteCount > maximumBytes {
            let excess = byteCount - maximumBytes
            if chunks[0].count <= excess {
                byteCount -= chunks.removeFirst().count
            } else {
                chunks[0].removeFirst(excess)
                byteCount -= excess
            }
            truncated = true
        }
    }

    func text() -> String {
        var bytes = Data(capacity: byteCount)
        chunks.forEach { bytes.append($0) }
        let output = String(decoding: bytes, as: UTF8.self)
        guard truncated else { return output }
        return "[buildwatch output truncated; showing the last \(maximumBytes) bytes]\n" + output
    }
}

public enum BuildWatchError: Error, LocalizedError, Sendable {
    case invalidCommand
    case invalidRunnerLimit(String)
    case processLaunchFailed(String)
    case processWaitFailed(String)
    case missingArgument(String)
    case fileNotFound(String)
    case notAFile(String)
    case usage(String)
    case unknownCommand(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCommand:
            return "No command was provided."
        case .invalidRunnerLimit(let name):
            return "The build runner's \(name) must be greater than zero."
        case .processLaunchFailed(let message):
            return "Could not start the build command: \(message)."
        case .processWaitFailed(let message):
            return "Could not wait for the build command: \(message)."
        case .missingArgument(let name):
            return "Missing required argument: \(name)."
        case .fileNotFound(let path):
            return "File not found: \(path)."
        case .notAFile(let path):
            return "\(path) is a directory. Pass the path of a build log file."
        case .usage(let message):
            return message
        case .unknownCommand(let name):
            return "Unknown command: \(name). Run `buildwatch help` for usage."
        }
    }
}
