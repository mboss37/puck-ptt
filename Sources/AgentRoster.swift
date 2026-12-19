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

enum PuckEvent { case ready, tap, hold }

func parsePuckLine(_ line: String) -> PuckEvent? {
    switch line.trimmingCharacters(in: CharacterSet(charactersIn: "> \t\r\n")) {
    case "PTT:READY": return .ready
    case "PTT:TAP": return .tap
    case "PTT:HOLD": return .hold
    default: return nil
    }
}
