import AppKit
import ApplicationServices
import CoreAudio

enum AgentSwitchError: Error {
    case notTrusted
    case onlyOneLive
    case muteButtonMissing(Agent)

    var message: String {
        switch self {
        case .notTrusted: return "Allow PuckPTT under Accessibility"
        case .onlyOneLive: return "Only one voice session open"
        case .muteButtonMissing(let agent): return "\(agent.displayName) mute button not found"
        }
    }
}

func axString(_ e: AXUIElement, _ attr: String) -> String {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success, let v = v else { return "" }
    if let s = v as? String { return s }
    if let n = v as? NSNumber { return n.stringValue }
    return ""
}

func axControls(in app: AXUIElement) -> [AXUIElement] {
    var found: [AXUIElement] = []
    func walk(_ e: AXUIElement, _ depth: Int) {
        guard depth < 60 else { return }
        let role = axString(e, kAXRoleAttribute)
        if role == kAXButtonRole || role == kAXCheckBoxRole || role == "AXToggle" { found.append(e) }
        var kids: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
           let arr = kids as? [AXUIElement] {
            for k in arr { walk(k, depth + 1) }
        }
    }
    walk(app, 0)
    return found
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

private struct MicControl {
    let element: AXUIElement
    let isMuted: Bool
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

final class AgentSwitcher {
    private(set) var active: Agent?

    func liveAgents() -> Set<Agent> {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }

        var live: Set<Agent> = []
        for id in ids {
            var inputAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningInput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &inputAddr, 0, nil, &runningSize, &running) == noErr, running != 0 else { continue }

            var bundleAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfValue: Unmanaged<CFString>?
            var bundleSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &bundleAddr, 0, nil, &bundleSize, &cfValue) == noErr,
                  let bundleID = cfValue?.takeRetainedValue() as String?,
                  let agent = agent(forRecorderBundleID: bundleID) else { continue }
            live.insert(agent)
        }
        return live
    }

    /// Turns on the agents' accessibility trees ahead of a switch, so the first hold finds the buttons.
    func prepare() {
        guard AXIsProcessTrusted() else { return }
        for agent in liveAgents() {
            if let app = axApp(for: agent) { enableAccessibilityTree(app) }
        }
    }

    func switchToNext() -> Result<Agent, AgentSwitchError> {
        guard AXIsProcessTrusted() else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            return .failure(.notTrusted)
        }
        let live = liveAgents()
        guard live.count >= 2 else { return .failure(.onlyOneLive) }

        var controls: [Agent: MicControl] = [:]
        for agent in live {
            guard let control = micControl(for: agent) else { return .failure(.muteButtonMissing(agent)) }
            controls[agent] = control
        }

        let unmuted = controls.filter { !$0.value.isMuted }.map(\.key)
        let current = unmuted.count == 1 ? unmuted[0] : frontmostAgent(in: live)
        guard let target = nextAgent(after: current, live: live) else { return .failure(.onlyOneLive) }

        // Mute before unmuting so two agents never hear you at once.
        for (agent, control) in controls where agent != target && !control.isMuted {
            AXUIElementPerformAction(control.element, kAXPressAction as CFString)
        }
        if let control = controls[target], control.isMuted {
            AXUIElementPerformAction(control.element, kAXPressAction as CFString)
        }
        NSRunningApplication.runningApplications(withBundleIdentifier: target.appBundleID).first?.activate()
        active = target
        return .success(target)
    }

    private func axApp(for agent: Agent) -> AXUIElement? {
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: agent.appBundleID).first else { return nil }
        return AXUIElementCreateApplication(running.processIdentifier)
    }

    private func micControl(for agent: Agent) -> MicControl? {
        guard let app = axApp(for: agent) else { return nil }
        enableAccessibilityTree(app)
        let controls = axControls(in: app)
        for element in controls {
            switch axString(element, kAXTitleAttribute) {
            case agent.liveTitle: return MicControl(element: element, isMuted: false)
            case agent.mutedTitle: return MicControl(element: element, isMuted: true)
            default: continue
            }
        }
        return nil
    }

    private func frontmostAgent(in live: Set<Agent>) -> Agent? {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let agent = agent(forRecorderBundleID: id), live.contains(agent) else { return nil }
        return agent
    }
}
