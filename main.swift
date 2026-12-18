import AppKit
import ApplicationServices

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty && Bundle.main.bundleIdentifier == menuBundleID {
    let app = NSApplication.shared
    let menu = GeminiMenu()
    app.setActivationPolicy(.accessory)
    app.delegate = menu
    withExtendedLifetime(menu) { app.run() }
    exit(0)
}

switch arguments {
case ["--help"]:
    log("用法：\n  ./script/build_and_run.sh                   持续监听，提示人工审核\n  ./script/build_and_run.sh --scan            单次检查当前弹窗\n  ./script/build_and_run.sh --approve-once    在终端审核并用 AXPress 确认当前卡片\n  ./script/build_and_run.sh --allow-read-only 持续监听，自动放行内置诊断命令及其组合：\(readOnlyCommands.joined(separator: "、"))")
    exit(0)
case ["--check"]:
    precondition(readOnlyCommands.allSatisfy { allowsReadOnlyCommand($0) })
    for command in [nil, "pwd", "/bin/pwd\n", "/bin/pwd && id", "/usr/bin/uname -a", "adb devices"] {
        precondition(!allowsReadOnlyCommand(command))
    }
    for batch in ["/bin/pwd && /usr/bin/uname -m", "/bin/pwd; /usr/bin/true",
                  "/bin/pwd\n/usr/bin/true", "/bin/pwd&&/usr/bin/uname -m ; /usr/bin/true"] {
        precondition(allowsReadOnlyCommand(batch))
    }
    for batch in ["/bin/pwd; /usr/bin/uname -m > report.txt", "/bin/pwd && echo $HOME",
                  "/bin/pwd | /usr/bin/true", "/bin/pwd && ; /usr/bin/true",
                  "/bin/pwd && /usr/bin/true &&", "/bin/pwd; /usr/bin/uname -m extra",
                  "/bin/pwd\r\n/usr/bin/true"] {
        precondition(!allowsReadOnlyCommand(batch))
    }
    for command in ["/usr/bin/sw_vers -productVersion", "/bin/pwd -L",
                    "adb -s 192.0.2.1:5555 get-state", "adb -s 192.0.2.1:5555 shell wm size"] {
        precondition(canRememberCommand(command))
    }
    for command in ["/bin/pwd\n", "/bin/pwd && id", "adb devices",
                    "adb -s 192.0.2.1:5555 shell wm size 1080x1920",
                    "adb -s 192.0.2.1:5555 exec-out screencap -p > photo.png",
                    "adb -s 192.0.2.999:5555 get-state", "adb -s 192.0.2.1:+5555 get-state"] {
        precondition(!canRememberCommand(command))
    }
    let directoryBatch = "/bin/ls -la && /bin/pwd"
    var jevRules = ApprovalRules()
    precondition(!jevRules.shouldReviewWithJev(directoryBatch))
    precondition(!jevRules.shouldReviewWithJev("git status"))
    jevRules.jevEnabled = true
    precondition(jevRules.shouldReviewWithJev(directoryBatch))
    precondition(jevRules.shouldReviewWithJev("git status"))
    precondition(jevRules.shouldReviewWithJev("rm -rf /tmp/test"))
    precondition(jevRules.allows("/bin/pwd") && !jevRules.shouldReviewWithJev("/bin/pwd"))
    jevRules.allowedCommands = ["/bin/ls -la"]
    precondition(jevRules.allows(directoryBatch) && !jevRules.shouldReviewWithJev(directoryBatch))
    jevRules.reviewCommands = ["git status"]
    precondition(!jevRules.shouldReviewWithJev("git status"))
    jevRules.autoAllowBuiltInDiagnostics = false
    precondition(!jevRules.allows("/bin/pwd") && jevRules.shouldReviewWithJev("/bin/pwd"))
    let saved = Set(rememberableCommandParts(directoryBatch) ?? [])
    precondition(saved == ["/bin/ls -la", "/bin/pwd"])
    precondition(isRememberedCommand("/bin/pwd; /bin/ls -la", remembered: saved, builtIns: []))
    precondition(!isRememberedCommand("/bin/ls -l", remembered: saved, builtIns: defaultReadOnlyCommands))
    precondition(!isRememberedCommand("/bin/ls -la; git status", remembered: saved, builtIns: defaultReadOnlyCommands))
    let jevRequest = try JevReview.request(for: "git status", key: "offline-test-key")
    let payload = String(decoding: jevRequest.httpBody!, as: UTF8.self)
    precondition(payload.contains("git status") && payload.contains("safe_to_auto_allow"))
    precondition(!payload.contains("offline-test-key"))
    let positive = Data(#"{"answers":{"safe_to_auto_allow":{"type":"noul","noul":0.95}}}"#.utf8)
    let uncertain = Data(#"{"answers":{"safe_to_auto_allow":{"type":"noul","noul":0.79}}}"#.utf8)
    precondition(JevReview.evaluate(positive, status: 200) == .approved(score: 0.95))
    precondition(JevReview.evaluate(positive, status: 503) == .unavailable(reason: "HTTP 503"))
    precondition(JevReview.evaluate(uncertain, status: 200) == .rejected(score: 0.79))
    precondition(JevReview.evaluate(uncertain, status: 200, threshold: 0.75) == .approved(score: 0.79))
    let host = "192.0.2.1"
    let setup = [
        #"export ANDROID_HOME="$HOME/android-sdk""#,
        #"export ANDROID_USER_HOME="$HOME/.android""#,
        "unset ANDROID_PREFS_ROOT",
        #"export PATH="$ANDROID_HOME/platform-tools:$PATH""#,
    ]
    let deviceAndDiagnostic = (setup + ["adb devices", "/usr/bin/whoami"]).joined(separator: "\n")
    precondition(jevRules.shouldReviewWithJev(deviceAndDiagnostic))
    jevRules.trustedADBHosts = [host]
    precondition(jevRules.shouldReviewWithJev(deviceAndDiagnostic))
    precondition(jevRules.shouldReviewWithJev("adb connect \(host):41327 && /usr/bin/whoami"))
    precondition(!jevRules.shouldReviewWithJev("adb connect \(host):41327"))
    for separator in ["\n", "; ", "  "] {
        let workflow = (setup + ["adb connect \(host):41327 || true", "adb devices"]).joined(separator: separator)
        precondition(adbConnectionHost(workflow) == host)
        precondition(isTrustedADBConnection(workflow, hosts: [host]))
        precondition(!isTrustedADBConnection(workflow, hosts: ["192.0.2.2"]))
        let listing = (setup + ["adb devices"]).joined(separator: separator)
        precondition(isTrustedADBConnection(listing, hosts: [host]))
        precondition(!isTrustedADBConnection(listing, hosts: []))
        precondition(!isTrustedADBConnection(listing, hosts: [host], sdkRoots: ["Library/Android/sdk"]))
    }
    precondition(isTrustedADBConnection("adb connect \(host):5555 && adb devices -l", hosts: [host]))
    precondition(isTrustedADBConnection("adb devices", hosts: [host]))
    for command in [
        "adb connect \(host):0", "adb connect \(host):70000", "adb connect 192.0.2.01:5555",
        "adb connect \(host):5555; adb shell id",
        "adb connect \(host):5555 || /usr/bin/true",
        "adb connect \(host):5555 && adb connect 192.0.2.2:5555",
        "export PATH=/tmp:$PATH; adb connect \(host):5555",
        "adb connect \(host):5555 > result.txt", "adb pair \(host):5555 123456",
    ] {
        precondition(!isTrustedADBConnection(command, hosts: [host]))
    }
    var policy = ApprovalRules()
    precondition(policy.trustedADBHosts.isEmpty && policy.jevConfigurationPath == nil)
    policy.allowedDiagnostics = ["/bin/pwd"]
    policy.allowedCommands = ["/bin/ls -la", "git status"]
    policy.reviewCommands = ["/bin/pwd"]
    precondition(policy.allows("/bin/ls -la"))
    precondition(!policy.allows("/bin/pwd; /bin/ls -la"))
    precondition(!policy.allows("git status") && !policy.allows("/usr/bin/true"))
    policy.trustedADBHosts = [host]
    policy.adbSDKRoots = ["Android/local-sdk"]
    var customSDK = setup
    customSDK[0] = #"export ANDROID_HOME="$HOME/Android/local-sdk""#
    precondition(policy.allows((customSDK + ["adb connect \(host):5555"]).joined(separator: "\n")))
    precondition(!policy.allows((setup + ["adb connect \(host):5555"]).joined(separator: "\n")))
    policy.reviewCommands.append("adb devices")
    precondition(!policy.allows((customSDK + ["adb connect \(host):5555 || true", "adb devices"]).joined(separator: "  ")))
    var composed = ApprovalRules()
    composed.trustedADBHosts = [host]
    composed.allowedCommands = ["/bin/ls -la"]
    let mixed = "/bin/pwd && /bin/ls -la;\n adb connect \(host):41327 || true\n adb devices"
    let withSetup = (setup + ["adb connect \(host):5555 || true", "adb devices", "/bin/ls -la"])
        .joined(separator: ";\n")
    precondition(composed.allows(mixed) && composed.allows(withSetup))
    let listWithSetup = (setup + ["adb devices", "/bin/ls -la"]).joined(separator: ";\n")
    precondition(composed.allows(listWithSetup))
    precondition(!composed.allows("/bin/pwd && adb connect 192.0.2.2:5555"))
    precondition(!composed.allows(mixed + "\n adb shell id"))
    let newListing = "adb connect \(host):41327 && /bin/ls -l"
    precondition(!composed.allows(newListing))
    composed.recordManualApproval(newListing, remember: true)
    precondition(composed.allowedCommands.contains("/bin/ls -l") && composed.allows(newListing))
    composed.reviewCommands = [setup[3]]
    precondition(!composed.allows(withSetup))
    composed.reviewCommands = ["adb devices"]
    precondition(!composed.allows(mixed) && !composed.allows(withSetup) && !composed.allows(listWithSetup))
    composed.recordManualApproval(mixed, remember: true)
    composed.recordManualApproval(mixed, remember: false)
    precondition(composed.approvalHistory == [newListing, mixed, mixed])
    precondition(!composed.allows(mixed))
    let encodedRules = try JSONEncoder().encode(policy)
    let decodedRules = try JSONDecoder().decode(ApprovalRules.self, from: encodedRules)
    precondition(decodedRules == policy)
    precondition(decodedRules.markedScriptsEnabled)
    precondition(extractMarkedLocalScript(from: "请加上 # gemini-ax:run 标记\ngit push") == nil)
    precondition(extractMarkedLocalScript(from: "# gemini-ax:run\n# only comment") == nil)
    let partialScript = extractMarkedLocalScript(from: "# gemini-ax:run\ngit push origin main\n")
    precondition(partialScript?.command == "git push origin main" && partialScript?.isComplete == false)
    let completeScript = extractMarkedLocalScript(from: "# gemini-ax:run\ngit push origin main\n# gemini-ax:end\n")
    precondition(completeScript?.command == "git push origin main" && completeScript?.isComplete == true)
    precondition(partialScript?.id == completeScript?.id)
    let mdSample = """
    下面这条 # gemini-ax:run 脚本将自动执行：

    ```bash
    # gemini-ax:run
    echo "hello"
    # gemini-ax:end
    ```

    ```bash
    echo "normal example"
    ```
    """
    let mdScripts = extractMarkedLocalScripts(fromMarkdown: mdSample)
    precondition(mdScripts.count == 1 && mdScripts[0].command == #"echo "hello""# && mdScripts[0].isComplete)
    var allowAllPolicy = ApprovalRules()
    precondition(!allowAllPolicy.allowAllCommandsEnabled)
    precondition(!allowAllPolicy.allows("git push origin main"))
    allowAllPolicy.autoAllowAllCommands = true
    allowAllPolicy.jevEnabled = true
    precondition(allowAllPolicy.allowAllCommandsEnabled)
    precondition(allowAllPolicy.allows("git push origin main"))
    precondition(allowAllPolicy.allows("brew install jq && npm install"))
    precondition(allowAllPolicy.allows("rm -rf /tmp/test"))
    precondition(!allowAllPolicy.shouldReviewWithJev("git push origin main"))
    allowAllPolicy.reviewCommands = ["sudo rm -rf /"]
    precondition(!allowAllPolicy.allows("sudo rm -rf /"))
    let encodedAllowAll = try JSONEncoder().encode(allowAllPolicy)
    let decodedAllowAll = try JSONDecoder().decode(ApprovalRules.self, from: encodedAllowAll)
    precondition(decodedAllowAll == allowAllPolicy && decodedAllowAll.allowAllCommandsEnabled)
    log("命令匹配测试通过。")
    exit(0)
case ["--approve-once"]:
    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
        log("单次确认需要交互式终端。")
        exit(64)
    }
case [], ["--scan"], ["--allow-read-only"], ["--inspect-ax"]:
    break
default:
    log("未知参数，请运行 --help。")
    exit(64)
}

guard AXIsProcessTrusted() else {
    log("当前进程没有 macOS 辅助功能权限。请在「系统设置 → 隐私与安全性 → 辅助功能」为启动本工具的终端开启权限，然后重试。")
    exit(77)
}
let apps = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID)
guard apps.count == 1, let gemini = apps.first else {
    log("需要一个正在运行的 Gemini 桌面版实例。")
    exit(69)
}

let monitor = Monitor(pid: gemini.processIdentifier, autoAllowReadOnly: arguments == ["--allow-read-only"])
if arguments == ["--approve-once"] {
    exit(monitor.approveOnce())
} else if arguments == ["--inspect-ax"] {
    monitor.inspectRecentAX()
} else if arguments == ["--scan"] {
    monitor.scan()
} else {
    guard monitor.observe(pid: gemini.processIdentifier) else { exit(70) }
    monitor.scan()
    withExtendedLifetime(monitor) { CFRunLoopRun() }
}
