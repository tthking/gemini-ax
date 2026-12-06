import CryptoKit
import Foundation

struct MarkedLocalScript: Equatable {
    let id: String
    let command: String
    let isComplete: Bool
}

struct LocalScriptResult {
    let exitCode: Int32
    let output: String
    let timedOut: Bool

    var succeeded: Bool { !timedOut && exitCode == 0 }
}

func localScriptHash(_ command: String) -> String {
    let digest = SHA256.hash(data: Data(command.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

func extractMarkedLocalScript(from text: String) -> MarkedLocalScript? {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard let firstIndex = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
        return nil
    }
    let header = lines[firstIndex].trimmingCharacters(in: .whitespaces)
    guard header == "# gemini-ax:run" || header.hasPrefix("# gemini-ax:run ") else {
        return nil
    }
    var bodyLines = Array(lines[(firstIndex + 1)...])
    var isComplete = false
    if let endIndex = bodyLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "# gemini-ax:end" }) {
        bodyLines = Array(bodyLines[..<endIndex])
        isComplete = true
    }
    let hasExecutableLine = bodyLines.contains { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !trimmed.hasPrefix("#")
    }
    guard hasExecutableLine else { return nil }
    let command = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !command.isEmpty else { return nil }
    return MarkedLocalScript(id: localScriptHash(command), command: command, isComplete: isComplete)
}

func extractMarkedLocalScripts(fromMarkdown markdown: String) -> [MarkedLocalScript] {
    let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var scripts: [MarkedLocalScript] = []
    var seenIDs: Set<String> = []
    var inFence = false
    var fenceBuffer: [String] = []
    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            if inFence {
                let block = fenceBuffer.joined(separator: "\n")
                if let script = extractMarkedLocalScript(from: block),
                   seenIDs.insert(script.id).inserted {
                    scripts.append(MarkedLocalScript(id: script.id, command: script.command, isComplete: true))
                }
                fenceBuffer.removeAll()
                inFence = false
            } else {
                inFence = true
                fenceBuffer.removeAll()
            }
        } else if inFence {
            fenceBuffer.append(line)
        }
    }
    if !scripts.isEmpty { return scripts }

    // Fallback: Copy response may copy plain text without ``` fences.
    var index = 0
    while index < lines.count {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        if trimmed == "# gemini-ax:run" || trimmed.hasPrefix("# gemini-ax:run ") {
            var end = index + 1
            while end < lines.count {
                if lines[end].trimmingCharacters(in: .whitespaces) == "# gemini-ax:end" {
                    let block = lines[index...end].joined(separator: "\n")
                    if let script = extractMarkedLocalScript(from: block),
                       seenIDs.insert(script.id).inserted {
                        scripts.append(MarkedLocalScript(id: script.id, command: script.command, isComplete: true))
                    }
                    index = end
                    break
                }
                end += 1
            }
        }
        index += 1
    }
    return scripts
}

enum LocalScriptRunner {
    static let logFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Gemini AX/last-run.log")

    static func run(_ command: String, timeout: TimeInterval = 180) async -> LocalScriptResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = executeSync(command, timeout: timeout)
                saveLog(command: command, result: result)
                continuation.resume(returning: result)
            }
        }
    }

    private static func executeSync(_ command: String, timeout: TimeInterval) -> LocalScriptResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]

        var env = ProcessInfo.processInfo.environment
        let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(extraPaths):\(existing)"
        } else {
            env["PATH"] = extraPaths
        }
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            return LocalScriptResult(exitCode: -1, output: "无法启动 /bin/zsh：\(error.localizedDescription)", timedOut: false)
        }

        let outputQueue = DispatchQueue(label: "GeminiAX.script-output")
        var collected = Data()
        let reader = DispatchGroup()
        reader.enter()
        outputQueue.async {
            collected = pipe.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }

        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
        }
        _ = reader.wait(timeout: .now() + 2)
        try? pipe.fileHandleForReading.close()

        let text = String(decoding: collected.prefix(16_384), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalScriptResult(exitCode: process.terminationStatus, output: text, timedOut: timedOut)
    }

    private static func saveLog(command: String, result: LocalScriptResult) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let status = result.timedOut ? "TIMEOUT" : "EXIT \(result.exitCode)"
        let entry = """
        [\(timestamp)] \(status)
        --- COMMAND ---
        \(command)
        --- OUTPUT ---
        \(result.output.isEmpty ? "(无输出)" : result.output)
        """
        do {
            try FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try (entry + "\n").write(to: logFile, atomically: true, encoding: .utf8)
        } catch {
            axLog.notice("Failed to write local script log")
        }
    }
}
