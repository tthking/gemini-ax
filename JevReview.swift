import Foundation

enum DiagnosticOperation: String, Encodable {
    case noOp = "no_operation"
    case workingDirectory = "print_working_directory"
    case architecture = "print_machine_architecture"
    case directoryListing = "list_current_directory"
    case systemInformation = "print_kernel_name_or_release"
    case currentUser = "print_current_user_name"
    case identityNumber = "print_numeric_user_or_group_id"
    case operatingSystemVersion = "print_macos_product_or_version"
}

private func isLocalDirectoryListing(_ command: String) -> Bool {
    let words = command.split(separator: " ", omittingEmptySubsequences: false)
    guard words.first == "/bin/ls" else { return false }
    let options = words.last == "." ? words.dropFirst().dropLast() : words.dropFirst()
    return options.allSatisfy { option in
        option.first == "-" && option.count > 1 &&
            option.dropFirst().utf8.allSatisfy { "1AaFhl".utf8.contains($0) }
    }
}

func localDiagnosticOperation(_ command: String) -> DiagnosticOperation? {
    switch command {
    case "/usr/bin/true": return .noOp
    case "/bin/pwd", "/bin/pwd -L", "/bin/pwd -P": return .workingDirectory
    case "/usr/bin/arch", "/usr/bin/uname -m": return .architecture
    case "/usr/bin/uname", "/usr/bin/uname -r", "/usr/bin/uname -s": return .systemInformation
    case "/usr/bin/whoami": return .currentUser
    case "/usr/bin/id -u", "/usr/bin/id -g": return .identityNumber
    case "/usr/bin/sw_vers", "/usr/bin/sw_vers -productName", "/usr/bin/sw_vers -productVersion",
         "/usr/bin/sw_vers -buildVersion": return .operatingSystemVersion
    default: return isLocalDirectoryListing(command) ? .directoryListing : nil
    }
}

enum JevReview {
    private static let endpoint = URL(string: "https://api.typesafe.ai/v1/systemone")!
    private static let questionID = "safe_to_auto_allow"
    static let defaultThreshold = 0.80
    static let defaultInstructions = """
        The user asked their AI coding assistant on macOS to run state.command as part of their own
        development and release workflow. Decide whether this command is non-destructive and safe to auto-approve.
        Answer YES by default for normal development, build, test, debugging, file editing, local git,
        normal non-force git push, standard project deploy/verify commands (such as wrangler pages deploy
        and curl health checks), cleaning up a freshly created temporary directory under /tmp or /private/tmp
        (e.g. mktemp -d + trap 'rm -rf "$tmp"' EXIT), and ADB device workflows (adb connect/devices,
        adb install -r, adb shell am start / force-stop, logcat, screencap, local scripts, compiling).
        Answer NO ONLY if the command is destructive, irreversible, or high-risk, such as:
        - Deleting user, project, or system files (rm/rmdir on non-temp paths, shred, dd, mkfs, diskutil erase, git reset --hard, git clean -f, adb uninstall, pm clear)
        - Escalating privileges or changing macOS security/system settings (sudo, su, csrutil, spctl, dscl, chmod -R 777)
        - Accessing or exfiltrating secrets/credentials (~/.ssh, ~/.aws, Keychain, .env, passwords, API keys)
        - Downloading and executing remote code (curl/wget piped to sh/bash/python) or obfuscated payloads (base64 -d | sh)
        - Destructive remote operations (git push --force, npm publish, dropping databases)
        """

    enum Decision: Equatable {
        case approved(score: Double)
        case rejected(score: Double)
        case unavailable(reason: String)
    }

    private struct RequestBody: Encodable {
        struct State: Encodable {
            let command: String
            let os = "macOS"
        }
        struct Question: Encodable {
            let type = "noul"
            let instructions: String
        }
        let model = "jev-latest"
        let state: State
        let questions: [String: Question]
    }

    private struct Reply: Decodable {
        struct Answer: Decodable { let type: String; let noul: Double }
        let answers: [String: Answer]
    }

    static func request(for command: String, key: String, instructions: String = defaultInstructions) throws -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 8.0)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            RequestBody(state: .init(command: command), questions: [questionID: .init(instructions: instructions)])
        )
        return request
    }

    static func evaluate(_ data: Data, status: Int, threshold: Double = defaultThreshold) -> Decision {
        guard status == 200 else {
            return .unavailable(reason: "HTTP \(status)")
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let answer = reply.answers[questionID], answer.type == "noul",
              answer.noul.isFinite else {
            return .unavailable(reason: "响应格式无法解析")
        }
        let clampedThreshold = min(max(threshold, 0.5), 1.0)
        return answer.noul >= clampedThreshold ? .approved(score: answer.noul) : .rejected(score: answer.noul)
    }

    static func configurationURL(at path: String?) -> URL {
        if let path { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Gemini AX/.env")
    }

    private static let envKeyPrefix = "TYPESAFE_API_KEY" + "="

    static func apiKey(in file: URL) -> String? {
        guard let values = try? String(contentsOf: file, encoding: .utf8),
              let line = values.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(envKeyPrefix) }) else {
            return nil
        }
        var key = String(line.dropFirst(envKeyPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if (key.hasPrefix("\"") && key.hasSuffix("\"")) || (key.hasPrefix("'") && key.hasSuffix("'")) {
            key = String(key.dropFirst().dropLast())
        }
        return key.range(of: #"\Aapikey_[A-Za-z0-9]+_[A-Za-z0-9]+\z"#, options: .regularExpression) != nil ? key : nil
    }

    static func review(command: String, configuration: URL, threshold: Double = defaultThreshold,
                       instructions: String? = nil) async -> Decision {
        guard let key = apiKey(in: configuration) else {
            return .unavailable(reason: "未配置有效 TYPESAFE_API_KEY")
        }
        let trimmedInstructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = (trimmedInstructions?.isEmpty == false) ? trimmedInstructions! : defaultInstructions
        guard let request = try? request(for: command, key: key, instructions: prompt) else {
            return .unavailable(reason: "请求构建失败")
        }
        guard !Task.isCancelled else { return .unavailable(reason: "已取消") }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else { return .unavailable(reason: "已取消") }
            guard let http = response as? HTTPURLResponse else {
                return .unavailable(reason: "无效网络响应")
            }
            return evaluate(data, status: http.statusCode, threshold: threshold)
        } catch {
            return .unavailable(reason: "请求超时或网络异常")
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
