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

var pressed: [Agent] = []
var result = performSwitch(muted: [.claude: false, .chatgpt: true], current: .claude) { pressed.append($0); return true }
check(result == .success(.chatgpt) && pressed == [.claude, .chatgpt], "switch mutes Claude before unmuting ChatGPT")

pressed = []
result = performSwitch(muted: [.claude: false, .chatgpt: true], current: .claude) { pressed.append($0); return $0 != .claude }
check(result == .failure(.pressFailed(.claude)) && pressed == [.claude], "failed mute stops before unmuting the target")

pressed = []
result = performSwitch(muted: [.claude: false, .chatgpt: true], current: .claude) { pressed.append($0); return $0 != .chatgpt }
check(result == .failure(.pressFailed(.chatgpt)), "failed unmute is reported, not success")

result = performSwitch(muted: [.claude: false], current: .claude) { _ in true }
check(result == .failure(.onlyOneLive), "one live agent: no switch")

exit(failures == 0 ? 0 : 1)
