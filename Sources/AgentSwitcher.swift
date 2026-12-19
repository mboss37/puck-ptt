import AppKit
import ApplicationServices
import CoreAudio

func axString(_ e: AXUIElement, _ attr: String) -> String {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success, let v = v else { return "" }
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n.stringValue }
    return ""
}

private func axChildren(_ e: AXUIElement) -> [AXUIElement] {
    var kids: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
          let arr = kids as? [AXUIElement] else { return [] }
    return arr
}

private func isControl(_ e: AXUIElement) -> Bool {
    let role = axString(e, kAXRoleAttribute)
    return role == kAXButtonRole || role == kAXCheckBoxRole || role == "AXToggle"
}

func axControls(in app: AXUIElement) -> [AXUIElement] {
    var found: [AXUIElement] = []
    func walk(_ e: AXUIElement, _ depth: Int) {
        guard depth < 60 else { return }
        if isControl(e) { found.append(e) }
        for k in axChildren(e) { walk(k, depth + 1) }
    }
    walk(app, 0)
    return found
}

/// Depth-first search that stops at the first control whose title is one of `titles`.
private func axFirstControl(in root: AXUIElement, titledAnyOf titles: Set<String>) -> AXUIElement? {
    func walk(_ e: AXUIElement, _ depth: Int) -> AXUIElement? {
        guard depth < 60 else { return nil }
        if isControl(e), titles.contains(axString(e, kAXTitleAttribute)) { return e }
        for k in axChildren(e) {
            if let hit = walk(k, depth + 1) { return hit }
        }
        return nil
    }
    return walk(root, 0)
}

/// Electron/Chromium apps build their accessibility tree only on request.
@discardableResult
func enableAccessibilityTree(_ app: AXUIElement) -> [String: AXError] {
    var results: [String: AXError] = [:]
    for attr in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
        results[attr] = AXUIElementSetAttributeValue(app, attr as CFString, kCFBooleanTrue)
    }
    return results
}

private extension Agent {
    var liveTitle: String {
        switch self {
        case .claude: return "Turn off microphone"
        case .chatgpt: return "Mute microphone"
        }
    }

    var mutedTitle: String {
        switch self {
        case .claude: return "Turn on microphone"
        case .chatgpt: return "Unmute microphone"
        }
    }
}

/// Accessibility calls are cross-process and can block for seconds on a stalled app, so they run on
/// their own serial queue with a short messaging timeout; results come back on the main queue.
final class AgentSwitcher {
    /// Called on the main queue with the agent that currently hears the user, nil when none is known.
    var onCurrentAgentChange: ((Agent?) -> Void)?

    private var active: Agent?
    private var watchedProcesses: Set<AudioObjectID> = []
    private lazy var audioListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.audioChanged() }

    private let queue = DispatchQueue(label: "io.github.mboss37.puckptt.agents")
    private let messagingTimeout: Float = 0.5
    private var enabledPIDs: Set<pid_t> = []
    private var cachedButtons: [Agent: (pid: pid_t, element: AXUIElement)] = [:]

    private static let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private static var processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private static var runningInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioProcessPropertyIsRunningInput,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private func processObjects() -> [AudioObjectID] {
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(Self.systemObject, &Self.processListAddress, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(Self.systemObject, &Self.processListAddress, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private func recordingAgent(forProcess id: AudioObjectID) -> Agent? {
        var bundleAddr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfValue: Unmanaged<CFString>?
        var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &bundleAddr, 0, nil, &bundleSize, &cfValue) == noErr,
              let bundleID = cfValue?.takeRetainedValue() as String? else { return nil }
        return agent(forRecorderBundleID: bundleID)
    }

    private func isRunningInput(_ id: AudioObjectID) -> Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &Self.runningInputAddress, 0, nil, &size, &running) == noErr && running != 0
    }

    func liveAgents() -> Set<Agent> {
        Set(processObjects().filter(isRunningInput).compactMap { recordingAgent(forProcess: $0) })
    }

    /// Watches Core Audio so the current agent is known from launch and follows voice sessions starting and ending.
    func start() {
        AudioObjectAddPropertyListenerBlock(Self.systemObject, &Self.processListAddress, DispatchQueue.main, audioListener)
        audioChanged()
    }

    private func audioChanged() {
        let agentProcesses = Set(processObjects().filter { recordingAgent(forProcess: $0) != nil })
        for id in agentProcesses.subtracting(watchedProcesses) {
            AudioObjectAddPropertyListenerBlock(id, &Self.runningInputAddress, DispatchQueue.main, audioListener)
        }
        for id in watchedProcesses.subtracting(agentProcesses) {
            AudioObjectRemovePropertyListenerBlock(id, &Self.runningInputAddress, DispatchQueue.main, audioListener)
        }
        watchedProcesses = agentProcesses
        queue.async { [self] in publishCurrent() }
    }

    /// Runs on `queue`. With one live session that agent hears the user; with several, the last switch target,
    /// or failing that the single agent unmuted in its app.
    private func publishCurrent() {
        let live = liveAgents()
        if live.count <= 1 {
            active = live.first
        } else if active.map({ !live.contains($0) }) ?? true {
            let unmuted = AXIsProcessTrusted() ? live.filter { micButton(for: $0)?.1 == false } : []
            active = unmuted.count == 1 ? unmuted.first : nil
        }
        let current = active
        DispatchQueue.main.async { self.onCurrentAgentChange?(current) }
    }

    /// Turns on the agents' accessibility trees ahead of the first hold.
    func prepare() {
        queue.async { [self] in
            guard AXIsProcessTrusted() else { return }
            for agent in liveAgents() { _ = axApp(for: agent) }
        }
    }

    func switchToNext(completion: @escaping (Result<Agent, AgentSwitchError>) -> Void) {
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        queue.async { [self] in
            let result = performSwitchOnQueue(frontmostBundleID: frontmost)
            if case .success(let target) = result {
                active = target
                publishCurrent()
            }
            DispatchQueue.main.async {
                if case .success(let target) = result {
                    NSRunningApplication.runningApplications(withBundleIdentifier: target.appBundleID).first?.activate()
                }
                completion(result)
            }
        }
    }

    private func performSwitchOnQueue(frontmostBundleID: String?) -> Result<Agent, AgentSwitchError> {
        guard AXIsProcessTrusted() else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            return .failure(.notTrusted)
        }
        let live = liveAgents()
        guard live.count >= 2 else { return .failure(.onlyOneLive) }

        var buttons: [Agent: AXUIElement] = [:]
        var muted: [Agent: Bool] = [:]
        for agent in live {
            guard let (element, isMuted) = micButton(for: agent) else { return .failure(.muteButtonMissing(agent)) }
            buttons[agent] = element
            muted[agent] = isMuted
        }

        let unmuted = muted.filter { !$0.value }.map(\.key)
        let frontmost = frontmostBundleID.flatMap(agent(forRecorderBundleID:)).flatMap { live.contains($0) ? $0 : nil }
        let current = unmuted.count == 1 ? unmuted[0] : frontmost
        return performSwitch(muted: muted, current: current) { agent in
            guard let element = buttons[agent] else { return false }
            return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
        }
    }

    private func axApp(for agent: Agent) -> (pid: pid_t, element: AXUIElement)? {
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: agent.appBundleID).first else { return nil }
        let pid = running.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        if !enabledPIDs.contains(pid) {
            enableAccessibilityTree(app)
            enabledPIDs.insert(pid)
        }
        return (pid, app)
    }

    private func micButton(for agent: Agent) -> (AXUIElement, Bool)? {
        guard let (pid, app) = axApp(for: agent) else { return nil }
        let titles: Set<String> = [agent.liveTitle, agent.mutedTitle]

        if let cached = cachedButtons[agent], cached.pid == pid {
            let title = axString(cached.element, kAXTitleAttribute)
            if titles.contains(title) { return (cached.element, title == agent.mutedTitle) }
        }
        // A freshly enabled Chromium tree fills in over a moment; this queue can afford to wait.
        for attempt in 0..<4 {
            if let element = axFirstControl(in: app, titledAnyOf: titles) {
                AXUIElementSetMessagingTimeout(element, messagingTimeout)
                cachedButtons[agent] = (pid, element)
                return (element, axString(element, kAXTitleAttribute) == agent.mutedTitle)
            }
            if attempt < 3 { Thread.sleep(forTimeInterval: 0.5) }
        }
        cachedButtons[agent] = nil
        return nil
    }
}
