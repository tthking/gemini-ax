import AppKit
import ApplicationServices

let menuBundleID = "local.geminiax.approval-helper"

final class GeminiMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum ApprovalTrigger {
        case automatic
        case user(remember: Bool)
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let status = NSMenuItem(title: "正在连接 Gemini…", action: nil, keyEquivalent: "")
    private let review = NSMenuItem(title: "审核当前命令…", action: #selector(reviewCurrent), keyEquivalent: "")
    private let allowAll = NSMenuItem(title: "自动允许所有命令（本地全放行）", action: #selector(toggleAllowAll), keyEquivalent: "")
    private let auto = NSMenuItem(title: "自动允许内置诊断命令", action: #selector(toggleAuto), keyEquivalent: "")
    private let jev = NSMenuItem(title: "未命中规则时由 Jev 审核", action: #selector(toggleJev), keyEquivalent: "")
    private let markedScripts = NSMenuItem(title: "自动接管 # gemini-ax:run 脚本", action: #selector(toggleMarkedScripts), keyEquivalent: "")
    private let openLastLog = NSMenuItem(title: "查看上次本机脚本日志…", action: #selector(openLastScriptLog), keyEquivalent: "")
    private var monitor: Monitor?
    private var activePID: pid_t?
    private var connection = UUID()
    private var rules: ApprovalRules?
    private var jevRequest: (id: UUID, candidate: CommandReview, task: Task<Void, Never>)?
    private var approving = false
    private var runningLocalScript = false
    private var manualReviewRequested = false
    private var unreadableNoticeDismissed = false
    private var unreadableNoticeWork: DispatchWorkItem?
    private var stabilityCheckWork: DispatchWorkItem?
    private var scriptStability: [String: Date] = [:]
    private var presentedReviews: [CommandReview] = []
    private var attemptedReviews: [CommandReview] = []
    private var panel: CommandReviewPanel?
    private var toastPanel: ScriptToastPanel?
    private var toastDismissWork: DispatchWorkItem?
    private lazy var reviewSound = NSSound(named: "Tink")
    private lazy var successSound = NSSound(named: "Hero")
    private lazy var failureSound = NSSound(named: "Basso")
    private lazy var idleIcon = NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: nil)
    private lazy var pendingIcon = NSImage(systemSymbolName: "exclamationmark.shield", accessibilityDescription: nil)
    private var pendingCount = 0
    private static let handledScriptHashesKey = "handledLocalScriptHashes"
    private var handledScriptHashes: [String] = UserDefaults.standard.stringArray(forKey: handledScriptHashesKey) ?? []

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        status.target = self
        review.target = self
        allowAll.target = self
        auto.target = self
        jev.target = self
        markedScripts.target = self
        openLastLog.target = self
        rules = try? ApprovalRules.loadOrMigrate()
        updateRuleMenu()
        allowAll.toolTip = "开启后自动放行所有未列入 reviewCommands 的 Gemini 命令与本机脚本，无需 Jev 审核。"
        auto.toolTip = "在 rules.json 的 allowedDiagnostics 里选择。"
        jev.toolTip = "rules.json 未命中时将命令发给 Jev 审核，通过则自动点「允许」，未通过再弹窗。"
        markedScripts.toolTip = "自动识别 Gemini 回复里以 # gemini-ax:run 开头的代码块，经 rules.json / Jev 审核后在本机执行。"
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(review)
        menu.addItem(openLastLog)
        let ruleSettings = NSMenuItem(title: "授权规则", action: nil, keyEquivalent: "")
        let ruleMenu = NSMenu(title: ruleSettings.title)
        ruleMenu.autoenablesItems = false
        let openRules = NSMenuItem(title: "编辑 rules.json…", action: #selector(openRulesFile), keyEquivalent: "")
        openRules.target = self
        ruleMenu.addItem(openRules)
        ruleMenu.addItem(.separator())
        ruleMenu.addItem(allowAll)
        ruleMenu.addItem(auto)
        ruleMenu.addItem(jev)
        ruleMenu.addItem(markedScripts)
        let chooseJevConfig = NSMenuItem(title: "选择 Jev 配置文件…", action: #selector(selectJevConfiguration), keyEquivalent: "")
        chooseJevConfig.target = self
        ruleMenu.addItem(chooseJevConfig)
        ruleSettings.submenu = ruleMenu
        menu.addItem(ruleSettings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Gemini AX", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusItem.menu = menu

        let notifications = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            notifications.addObserver(self, selector: #selector(workspaceChanged), name: name, object: nil)
        }
        connect()
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        jevRequest?.task.cancel()
        unreadableNoticeWork?.cancel()
        stabilityCheckWork?.cancel()
        monitor?.stopObserving()
    }

    func menuWillOpen(_ menu: NSMenu) {
        reloadRules()
        connect()
        monitor?.scheduleScan()
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == geminiBundleID else { return }
        DispatchQueue.main.async { [weak self] in self?.connect() }
    }

    @objc private func refreshConnection() {
        connect(force: true)
    }

    @objc private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"),
              NSWorkspace.shared.open(url) else {
            updateStatus("无法打开辅助功能设置，点此重试", action: #selector(openAccessibilitySettings))
            return
        }
    }

    @objc private func toggleAllowAll() {
        modifyRules { $0.autoAllowAllCommands = !$0.allowAllCommandsEnabled }
    }

    @objc private func toggleAuto() {
        modifyRules { $0.autoAllowBuiltInDiagnostics.toggle() }
    }

    @objc private func toggleJev() {
        modifyRules { $0.jevEnabled.toggle() }
    }

    @objc private func toggleMarkedScripts() {
        modifyRules { $0.autoRunMarkedScripts = !$0.markedScriptsEnabled }
    }

    @objc private func openLastScriptLog() {
        if FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path) {
            NSWorkspace.shared.open(LocalScriptRunner.logFile)
        } else {
            updateStatus("暂无本机脚本执行日志")
        }
    }

    @objc private func openRulesFile() {
        if !NSWorkspace.shared.open(ApprovalRules.file) {
            updateStatus("无法打开规则 JSON，请检查文件")
        }
    }

    @objc private func selectJevConfiguration() {
        let picker = NSOpenPanel()
        picker.message = "请选择含 TYPESAFE_API_KEY 的 .env 文件"
        picker.showsHiddenFiles = true
        guard picker.runModal() == .OK, let chosen = picker.url else { return }
        guard JevReview.apiKey(in: chosen) != nil else {
            let alert = NSAlert()
            alert.messageText = "此文件没有可读取的 TypeSafe key"
            alert.runModal()
            return
        }
        modifyRules { $0.jevConfigurationPath = chosen.path }
    }

    private func markScriptHandled(_ id: String) {
        guard !handledScriptHashes.contains(id) else { return }
        handledScriptHashes.append(id)
        if handledScriptHashes.count > 100 {
            handledScriptHashes = Array(handledScriptHashes.suffix(100))
        }
        UserDefaults.standard.set(handledScriptHashes, forKey: Self.handledScriptHashesKey)
    }

    private func updateRuleMenu() {
        allowAll.state = rules?.allowAllCommandsEnabled == true ? .on : .off
        auto.state = rules?.autoAllowBuiltInDiagnostics == true ? .on : .off
        jev.state = rules?.jevEnabled == true ? .on : .off
        markedScripts.state = rules?.markedScriptsEnabled == true ? .on : .off
    }

    private func reloadRules() {
        let current = try? ApprovalRules.load()
        if current != rules {
            cancelJev()
            rules = current
            updateRuleMenu()
        }
    }

    @discardableResult
    private func modifyRules(_ edit: (inout ApprovalRules) -> Void) -> Bool {
        reloadRules()
        guard var current = rules else {
            updateStatus("规则 JSON 无法读取")
            return false
        }
        edit(&current)
        do {
            try current.save()
            reloadRules()
            monitor?.scheduleScan()
            return true
        } catch {
            updateStatus("无法保存规则 JSON")
            return false
        }
    }

    private func cancelJev() {
        jevRequest?.task.cancel()
        jevRequest = nil
    }

    private func connect(force: Bool = false) {
        let trusted = AXIsProcessTrusted()
        let apps = trusted ? NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleID) : []
        let pid = apps.count == 1 ? apps.first?.processIdentifier : nil
        if !force && pid != nil && pid == activePID && monitor != nil { return }

        monitor?.stopObserving()
        cancelJev()
        monitor = nil
        activePID = nil
        pendingCount = 0
        presentedReviews.removeAll()
        attemptedReviews.removeAll()
        manualReviewRequested = false
        unreadableNoticeDismissed = false
        cancelUnreadableNotice()
        approving = false
        hideReview()
        connection = UUID()
        guard trusted else {
            updateStatus("打开辅助功能设置…", action: #selector(openAccessibilitySettings))
            return
        }
        guard let pid else {
            updateStatus("等待 Gemini 启动")
            return
        }

        let currentConnection = connection
        let newMonitor = Monitor(pid: pid, autoAllowReadOnly: false) { [weak self] count, reviews in
            guard let self, self.connection == currentConnection else { return }
            self.updatePending(count: count, reviews: reviews)
        }
        guard newMonitor.observe(pid: pid) else {
            updateStatus("连接失败，点此重连", action: #selector(refreshConnection))
            return
        }
        monitor = newMonitor
        activePID = pid
        updateStatus("正在检查 Gemini…")
        newMonitor.scheduleScan()
    }

    private func updateStatus(_ title: String, action: Selector? = nil) {
        if status.title != title { status.title = title }
        status.action = action
        status.isEnabled = action != nil
        let busy = approving || runningLocalScript
        review.isHidden = pendingCount == 0
        review.isEnabled = monitor != nil && !busy
        allowAll.isEnabled = !busy && rules != nil
        auto.isEnabled = !busy && rules != nil
        jev.isEnabled = !busy && rules != nil
        markedScripts.isEnabled = !busy && rules != nil
        openLastLog.isHidden = !FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path)
        guard let button = statusItem.button else { return }
        let icon = pendingCount > 0 ? pendingIcon : idleIcon
        if button.image !== icon { button.image = icon }
        let tooltip = "Gemini AX · \(title)"
        if button.toolTip != tooltip {
            button.toolTip = tooltip
            button.setAccessibilityLabel(title)
        }
    }

    private func scheduleStabilityCheck(after delay: TimeInterval) {
        stabilityCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.stabilityCheckWork = nil
            self?.monitor?.scheduleScan()
        }
        stabilityCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.2, delay), execute: work)
    }

    private func updatePending(count cardCount: Int, reviews allReviews: [CommandReview]) {
        if cardCount > 0 || !allReviews.isEmpty { reloadRules() }
        let allowMarked = rules?.markedScriptsEnabled ?? true
        let reviews = allReviews.filter { item in
            guard let script = item.localScript else { return true }
            return allowMarked && !handledScriptHashes.contains(script.id)
        }
        let cardReviews = reviews.filter { !$0.isLocalScript }
        let localScripts = reviews.filter { $0.isLocalScript }
        let activeScriptIDs = Set(localScripts.compactMap { $0.localScript?.id })
        scriptStability = scriptStability.filter { activeScriptIDs.contains($0.key) }
        if localScripts.isEmpty {
            stabilityCheckWork?.cancel()
            stabilityCheckWork = nil
        }
        pendingCount = cardCount + localScripts.count
        presentedReviews.removeAll { old in !reviews.contains(where: old.matches) }
        attemptedReviews.removeAll { old in !reviews.contains(where: old.matches) }
        let unreadable = cardCount > cardReviews.count
        if let request = jevRequest, !reviews.contains(where: request.candidate.matches) {
            cancelJev()
        }
        if !unreadable {
            unreadableNoticeDismissed = false
            cancelUnreadableNotice()
        }
        if let displayed = panel?.review, !reviews.contains(where: displayed.matches) {
            if !runningLocalScript { hideReview() }
        } else if panel != nil && panel?.review == nil && !unreadable {
            hideReview()
        }
        guard !approving && !runningLocalScript else { return }
        if rules == nil {
            updateStatus("规则 JSON 无法读取，自动放行已暂停")
        } else if unreadable {
            updateStatus("已检测到请求，暂时读不到命令正文")
        } else {
            let idleStatus = rules?.allowAllCommandsEnabled == true ? "正在监听 Gemini（全自动放行）" : "正在监听 Gemini"
            updateStatus(pendingCount > 0 ? "\(pendingCount) 条 Gemini 命令待审核" : idleStatus)
        }

        if manualReviewRequested {
            manualReviewRequested = false
            if pendingCount > 0 {
                showReview(reviews.first)
            } else {
                updateStatus("暂无待审核命令")
            }
            return
        }
        guard panel == nil else { return }
        if jevRequest != nil {
            updateStatus("Jev 正在审核命令…")
            return
        }
        if unreadable && !unreadableNoticeDismissed {
            scheduleUnreadableNotice()
            return
        }

        for candidate in reviews where !attemptedReviews.contains(where: candidate.matches) {
            if let script = candidate.localScript, !script.isComplete {
                let now = Date()
                let firstSeen = scriptStability[script.id] ?? now
                scriptStability[script.id] = firstSeen
                let elapsed = now.timeIntervalSince(firstSeen)
                if elapsed < 1.5 {
                    updateStatus("检测到 # gemini-ax:run 脚本，等待输出稳定…")
                    scheduleStabilityCheck(after: 1.5 - elapsed + 0.1)
                    continue
                }
            }
            if rules?.allows(candidate.command) == true {
                submitApproval(candidate, trigger: .automatic)
                return
            }
            if !presentedReviews.contains(where: candidate.matches) {
                if let rules, rules.shouldReviewWithJev(candidate.command) {
                    reviewWithJev(candidate, rules: rules)
                    return
                }
                showReview(candidate)
                return
            }
        }
    }

    private func cancelUnreadableNotice() {
        unreadableNoticeWork?.cancel()
        unreadableNoticeWork = nil
    }

    private func scheduleUnreadableNotice() {
        guard unreadableNoticeWork == nil else { return }
        let notice = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.unreadableNoticeWork = nil
            guard self.pendingCount > 0, !self.approving, !self.runningLocalScript, self.panel == nil,
                  !self.unreadableNoticeDismissed else { return }
            self.showReview(nil)
        }
        unreadableNoticeWork = notice
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700), execute: notice)
    }

    @objc private func reviewCurrent() {
        guard let monitor, !approving, !runningLocalScript else { return }
        if let panel {
            panel.orderFrontRegardless()
            return
        }
        cancelJev()
        manualReviewRequested = true
        updateStatus("正在读取当前命令…")
        monitor.scheduleScan()
    }

    private func submitApproval(_ candidate: CommandReview, trigger: ApprovalTrigger) {
        if candidate.isLocalScript {
            executeLocalScript(candidate, trigger: trigger)
        } else {
            approve(candidate, trigger: trigger)
        }
    }

    private func reviewWithJev(_ candidate: CommandReview, rules initialRules: ApprovalRules) {
        let id = UUID()
        let configuration = JevReview.configurationURL(at: initialRules.jevConfigurationPath)
        let threshold = initialRules.effectiveJevThreshold
        let instructions = initialRules.jevInstructions
        updateStatus("Jev 正在审核命令…")
        let task = Task { @MainActor [weak self] in
            let decision = await JevReview.review(command: candidate.command, configuration: configuration,
                                                  threshold: threshold, instructions: instructions)
            guard let self, self.jevRequest?.id == id else { return }
            self.jevRequest = nil
            self.reloadRules()
            if self.rules?.allows(candidate.command) == true {
                self.submitApproval(candidate, trigger: .automatic)
            } else if case .approved(let score) = decision, let rules = self.rules,
                      rules.shouldReviewWithJev(candidate.command),
                      JevReview.configurationURL(at: rules.jevConfigurationPath) == configuration {
                axLog.notice("Jev approved command (score: \(score, privacy: .public))")
                self.submitApproval(candidate, trigger: .automatic)
            } else {
                let notice: String
                switch decision {
                case .rejected(let score):
                    axLog.notice("Jev rejected command (score: \(score, privacy: .public))")
                    notice = "Jev 未通过审核（安全分 \(String(format: "%.2f", score))），请人工核对下方命令。"
                case .unavailable(let reason):
                    axLog.notice("Jev review unavailable: \(reason, privacy: .public)")
                    notice = "Jev 审核未通过（\(reason)），请人工核对下方命令。"
                case .approved:
                    notice = "规则已变更，请人工核对下方命令。"
                }
                self.updateStatus("\(self.pendingCount) 条 Gemini 命令待审核")
                self.showReview(candidate, notice: notice)
            }
        }
        jevRequest = (id, candidate, task)
    }

    private func executeLocalScript(_ candidate: CommandReview, trigger: ApprovalTrigger) {
        guard let script = candidate.localScript, !runningLocalScript,
              !attemptedReviews.contains(where: candidate.matches) else { return }
        axLog.notice("Executing marked local script")
        runningLocalScript = true
        attemptedReviews.append(candidate)
        markScriptHandled(script.id)
        panel?.setProgress("正在本机 zsh 中执行脚本…", canApprove: false)
        updateStatus("正在本机执行脚本…")
        Task { @MainActor [weak self] in
            let result = await LocalScriptRunner.run(candidate.command)
            guard let self else { return }
            self.runningLocalScript = false
            self.pendingCount = max(0, self.pendingCount - 1)
            let summaryLine = result.output
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .last { !$0.isEmpty }
            if result.succeeded {
                self.hideReview()
                if case .user(let remember) = trigger {
                    _ = self.modifyRules { $0.recordManualApproval(candidate.command, remember: remember) }
                }
                self.successSound?.play()
                self.updateStatus("本机脚本执行成功")
                self.showToast(title: "本机脚本执行成功", subtitle: summaryLine ?? "点击查看完整日志", succeeded: true)
            } else {
                self.failureSound?.play()
                let reason = result.timedOut ? "执行超时（180s）" : "退出码 \(result.exitCode)"
                self.updateStatus("本机脚本执行失败（\(reason)）")
                self.showToast(title: "本机脚本执行失败（\(reason)）", subtitle: summaryLine ?? "点击查看错误日志", succeeded: false)
                if self.panel != nil {
                    let snippet = result.output.isEmpty ? "无输出" : String(result.output.suffix(240))
                    self.panel?.setProgress("执行失败（\(reason)）：\(snippet)", canApprove: false)
                }
            }
            self.monitor?.scheduleScan()
        }
    }

    private func showReview(_ candidate: CommandReview?, notice: String? = nil) {
        cancelUnreadableNotice()
        if let panel, (candidate == nil && panel.review == nil) ||
            (candidate.flatMap { panel.review?.matches($0) } == true) {
            panel.orderFrontRegardless()
            return
        }
        hideReview()
        let firstPresentation: Bool
        if let candidate, !presentedReviews.contains(where: candidate.matches) {
            presentedReviews.append(candidate)
            firstPresentation = true
        } else {
            firstPresentation = false
        }
        let isLocal = candidate?.isLocalScript == true
        let rememberAllowed = !isLocal && (candidate.map { rules?.requiresReview($0.command) == false } ?? false)
        let adbHost = rememberAllowed ? candidate.flatMap { adbConnectionHost($0.command, sdkRoots: rules?.sdkRoots ?? []) } : nil
        let canRememberParts = !isLocal && (candidate.flatMap { rules?.rememberableParts(in: $0.command) } != nil)
        let window = CommandReviewPanel(review: candidate, rememberAllowed: canRememberParts, adbHost: adbHost,
                                        notice: notice,
                                        onApprove: { [weak self] remember in
            guard let candidate else { return }
            self?.submitApproval(candidate, trigger: .user(remember: remember))
        }, onRetry: { [weak self] in
            self?.monitor?.scheduleScan()
        }, onDismiss: { [weak self] in
            if candidate == nil {
                self?.unreadableNoticeDismissed = true
            } else if let script = candidate?.localScript {
                self?.markScriptHandled(script.id)
            }
            self?.hideReview()
        })
        panel = window
        axLog.notice("Showing Gemini command review")
        window.center()
        window.orderFrontRegardless()
        if firstPresentation {
            reviewSound?.play()
        }
    }

    private func hideReview() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func approve(_ candidate: CommandReview, trigger: ApprovalTrigger) {
        guard let monitor, !approving,
              !attemptedReviews.contains(where: candidate.matches) else { return }
        axLog.notice("Submitting Gemini command approval")
        approving = true
        attemptedReviews.append(candidate)
        panel?.setProgress("正在向 Gemini 发送允许…", canApprove: false)
        updateStatus("正在确认当前命令…")
        monitor.approveReview(candidate) { [weak self, weak monitor] result in
            guard let self, let monitor, self.monitor === monitor else { return }
            self.approving = false
            var refresh = true
            switch result {
            case .changed:
                self.panel?.setProgress("Gemini 的命令卡片已变化。请重新打开审核。", canApprove: false)
                self.updateStatus("当前命令已变化")
            case .pressed(_, true):
                self.hideReview()
                var saved = true
                if case .user(let remember) = trigger {
                    saved = self.modifyRules { rules in
                        rules.recordManualApproval(candidate.command, remember: remember)
                    }
                }
                self.pendingCount = max(0, self.pendingCount - 1)
                self.updateStatus(saved ? "已确认原命令卡片关闭" : "已允许，但审批记录未保存")
            case .pressed(let error, false):
                let uncertain = error == .success || error == .cannotComplete
                if !uncertain {
                    if self.panel == nil {
                        self.showReview(candidate)
                    }
                    self.attemptedReviews.removeAll(where: candidate.matches)
                    refresh = false
                }
                self.panel?.setProgress(uncertain
                    ? "已向 Gemini 发送允许，尚未确认关闭。请检查 Gemini。"
                    : "Gemini 未接受点击（\(error.rawValue)）。可再点一次。", canApprove: !uncertain)
                self.updateStatus("AXPress 返回 \(error.rawValue)，请查看 Gemini")
            }
            if refresh {
                monitor.scheduleScan()
            }
        }
    }
}

private final class CommandReviewPanel: NSPanel, NSWindowDelegate {
    let review: CommandReview?
    private let onApprove: (Bool) -> Void
    private let onRetry: () -> Void
    private let onDismiss: () -> Void
    private let progress = NSTextField(wrappingLabelWithString: "")
    private var approvalButtons: [NSButton] = []

    init(review: CommandReview?, rememberAllowed: Bool, adbHost: String?, notice: String? = nil,
         onApprove: @escaping (Bool) -> Void, onRetry: @escaping () -> Void,
         onDismiss: @escaping () -> Void) {
        self.review = review
        self.onApprove = onApprove
        self.onRetry = onRetry
        self.onDismiss = onDismiss
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: review == nil ? 440 : 620, height: review == nil ? 120 : 390),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        title = review?.isLocalScript == true ? "审核本机执行脚本" : "审核 Gemini 命令"
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        delegate = self

        guard let review else {
            let message = NSTextField(wrappingLabelWithString: "检测到待审请求，但 Gemini 暂未提供可读的命令正文。")
            let dismiss = ReviewButton(title: "关闭", target: self, action: #selector(dismiss))
            let retry = ReviewButton(title: "重新读取", target: self, action: #selector(retry))
            let buttons = NSStackView(views: [dismiss, retry])
            buttons.spacing = 8
            let stack = addContent([message, buttons])
            message.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return
        }

        let defaultDescription = review.isLocalScript
            ? "核对下方带 # gemini-ax:run 标记的脚本，再决定是否在本机执行。"
            : "核对下方命令，再决定是否允许这次执行。"
        let description = NSTextField(wrappingLabelWithString: notice ?? defaultDescription)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let command = NSTextView(frame: NSRect(x: 0, y: 0, width: 578, height: 240))
        command.autoresizingMask = [.width]
        command.isEditable = false
        command.isVerticallyResizable = true
        command.textContainer?.widthTracksTextView = true
        command.textContainerInset = NSSize(width: 10, height: 8)
        command.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        command.string = review.displayCommand
        command.setAccessibilityLabel("Gemini 命令内容")
        scroll.documentView = command

        let rememberable = rememberAllowed
        let later = ReviewButton(title: "稍后", target: self, action: #selector(dismiss))
        let allowTitle = review.isLocalScript ? "在本机执行" : (rememberable ? "允许并记住" : "允许")
        let allow = ReviewButton(title: allowTitle, target: self,
                                 action: rememberable ? #selector(rememberAndAllow) : #selector(allowOnce))
        approvalButtons.append(allow)
        let buttons = NSStackView(views: [later, allow])
        buttons.spacing = 8

        if review.isLocalScript {
            progress.stringValue = "将在本机 zsh 中执行（支持联网），输出记录在 last-run.log。"
        } else if let adbHost {
            let rememberDevice = ReviewButton(title: "允许并记住设备地址", target: self, action: #selector(rememberAndAllow))
            buttons.addArrangedSubview(rememberDevice)
            approvalButtons.append(rememberDevice)
            progress.stringValue = "记住 \(adbHost) 的 ADB 连接和设备列表，端口变化后仍可放行。"
        } else {
            progress.stringValue = rememberable
                ? "会分别记住每条完整命令，下次组合时仍可复用。"
                : "适用于当前这张命令卡片。"
        }
        progress.textColor = .secondaryLabelColor
        let stack = addContent([description, scroll, progress, buttons])
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            progress.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 220),
        ])
    }

    private func addContent(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let contentView {
            contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
                stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18),
                stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -18),
            ])
        }
        return stack
    }

    func setProgress(_ message: String, canApprove: Bool) {
        progress.stringValue = message
        approvalButtons.forEach { $0.isEnabled = canApprove }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onDismiss()
        return false
    }

    @objc private func dismiss() { onDismiss() }
    @objc private func retry() { onRetry() }
    @objc private func allowOnce() { onApprove(false) }
    @objc private func rememberAndAllow() { onApprove(true) }
}

private final class ReviewButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private extension GeminiMenu {
    func showToast(title: String, subtitle: String, succeeded: Bool) {
        toastDismissWork?.cancel()
        toastPanel?.orderOut(nil)
        let toast = ScriptToastPanel(title: title, subtitle: subtitle, succeeded: succeeded) { [weak self] in
            self?.dismissToast()
            if FileManager.default.fileExists(atPath: LocalScriptRunner.logFile.path) {
                NSWorkspace.shared.open(LocalScriptRunner.logFile)
            }
        }
        toastPanel = toast
        toast.showAnimated()
        let duration: TimeInterval = succeeded ? 3.8 : 5.8
        let work = DispatchWorkItem { [weak self] in
            self?.dismissToast()
        }
        toastDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func dismissToast() {
        toastDismissWork?.cancel()
        toastDismissWork = nil
        guard let toast = toastPanel else { return }
        toastPanel = nil
        toast.fadeOutAndClose()
    }
}

private final class ScriptToastPanel: NSPanel {
    private let onClick: () -> Void

    init(title: String, subtitle: String, succeeded: Bool, onClick: @escaping () -> Void) {
        self.onClick = onClick
        let width: CGFloat = 340
        let height: CGFloat = 76
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        let symbolName = succeeded ? "checkmark.circle.fill" : "xmark.circle.fill"
        let iconView = NSImageView()
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
            iconView.image = img.withSymbolConfiguration(config)
        }
        iconView.contentTintColor = succeeded ? .systemGreen : .systemRed
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        let titleField = NSTextField(labelWithString: title)
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail

        let subtitleField = NSTextField(wrappingLabelWithString: subtitle)
        subtitleField.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleField.textColor = .secondaryLabelColor
        subtitleField.maximumNumberOfLines = 2
        subtitleField.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [titleField, subtitleField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let row = NSStackView(views: [iconView, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: effect.topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -12),
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(handleClick))
        effect.addGestureRecognizer(click)
        contentView = effect
    }

    func showAnimated() {
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let origin = NSPoint(x: visible.maxX - frame.width - 16, y: visible.maxY - frame.height - 14)
            setFrameOrigin(origin)
        }
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            animator().alphaValue = 1
        }
    }

    func fadeOutAndClose() {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            self?.orderOut(nil)
        })
    }

    @objc private func handleClick() { onClick() }
}
