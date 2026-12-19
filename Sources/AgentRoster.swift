import Foundation

enum Agent: CaseIterable {
    case claude, chatgpt

    var appBundleID: String {
        switch self {
        case .claude: return "com.anthropic.claudefordesktop"
        case .chatgpt: return "com.openai.codex"
        }
    }

    var recorderBundleIDs: Set<String> {
        [appBundleID, appBundleID + ".helper"]
    }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .chatgpt: return "ChatGPT"
        }
    }
}

func agent(forRecorderBundleID id: String) -> Agent? {
    Agent.allCases.first { $0.recorderBundleIDs.contains(id) }
}

func nextAgent(after current: Agent?, live: Set<Agent>) -> Agent? {
    guard live.count >= 2 else { return nil }
    let order = Agent.allCases.filter(live.contains)
    guard let current = current, let i = order.firstIndex(of: current) else { return order.first }
    return order[(i + 1) % order.count]
}

enum AgentSwitchError: Error, Equatable {
    case notTrusted
    case onlyOneLive
    case muteButtonMissing(Agent)
    case pressFailed(Agent)

    var message: String {
        switch self {
        case .notTrusted: return "Allow PuckPTT under Accessibility"
        case .onlyOneLive: return "Need two voice sessions open"
        case .muteButtonMissing(let agent): return "\(agent.displayName) mute button not found"
        case .pressFailed(let agent): return "\(agent.displayName) mute button didn't respond"
        }
    }
}

/// `muted` holds every live agent and whether it is muted in its app. Mutes go first so two agents never hear the user at once;
/// any failed press stops the switch.
func performSwitch(muted: [Agent: Bool], current: Agent?, press: (Agent) -> Bool) -> Result<Agent, AgentSwitchError> {
    guard let target = nextAgent(after: current, live: Set(muted.keys)) else { return .failure(.onlyOneLive) }
    for agent in Agent.allCases where agent != target && muted[agent] == false {
        guard press(agent) else { return .failure(.pressFailed(agent)) }
    }
    if muted[target] == true, !press(target) { return .failure(.pressFailed(target)) }
    return .success(target)
}

enum PuckEvent { case ready, tap, hold }

func parsePuckLine(_ line: String) -> PuckEvent? {
    switch line.trimmingCharacters(in: CharacterSet(charactersIn: "> \t\r\n")) {
    case "PTT:READY": return .ready
    case "PTT:TAP": return .tap
    case "PTT:HOLD": return .hold
    default: return nil
    }
}
