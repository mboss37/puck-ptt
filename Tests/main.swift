import Foundation

var failures = 0

func check(_ ok: Bool, _ name: String) {
    print(ok ? "PASS \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}

check(agent(forRecorderBundleID: "com.openai.codex.helper") == .chatgpt, "ChatGPT helper maps to ChatGPT")
check(agent(forRecorderBundleID: "com.anthropic.claudefordesktop.helper") == .claude, "Claude helper maps to Claude")
check(agent(forRecorderBundleID: "com.apple.CoreSpeech") == nil, "unknown recorder maps to nothing")

check(nextAgent(after: .claude, live: [.claude, .chatgpt]) == .chatgpt, "Claude → ChatGPT")
check(nextAgent(after: .chatgpt, live: [.claude, .chatgpt]) == .claude, "ChatGPT wraps to Claude")
check(nextAgent(after: .claude, live: [.claude]) == nil, "one live agent: no switch")
check(nextAgent(after: .chatgpt, live: [.claude]) == nil, "active agent's session ended, one left: no switch")
check(nextAgent(after: nil, live: [.claude, .chatgpt]) == .claude, "no active agent: first live one")

check(parsePuckLine(">PTT:HOLD\r") == .hold, "hold line with prompt and CR")
check(parsePuckLine("PTT:TAP") == .tap, "tap line")
check(parsePuckLine("PTT:READY") == .ready, "ready line")
check(parsePuckLine("junk") == nil, "unknown line")

exit(failures == 0 ? 0 : 1)
