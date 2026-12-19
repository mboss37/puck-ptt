import Foundation
import AppKit
import CoreBluetooth
import CoreAudio
import ApplicationServices

// MARK: - Constants

private let lastUUIDDefaultsKey = "LastPuckPeripheralUUID"
private let muteFloorDefaultsKey = "MutedVolumeFloor"
private let defaultMutedFloor: Float32 = 0.005
private let defaultNameHint = "Puck.js"
private let maxRXBufferBytes = 4096

private let nusServiceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
private let nusTXUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E") // Write to Puck
private let nusRXUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E") // Notify from Puck

// Espruino JS snippet pushed to RAM on connect (non-destructive, does not call reset/save).
// Sends PTT:TAP on each button press; Mac manages toggle state and LED feedback.
private let puckSetupScript = """
\u{03}\u{10}try{if(global.__pttR)clearWatch(global.__pttR);}catch(e){}
\u{10}LED1.reset();LED2.reset();LED3.reset();
\u{10}global.__pttR=setWatch(function(e){Bluetooth.println(e.time-e.lastTime>=0.8?"PTT:HOLD":"PTT:TAP");},BTN,{edge:"falling",repeat:true,debounce:30});
\u{10}Bluetooth.println("PTT:READY");

"""

// Cleanup JS snippet sent on graceful exit so LEDs turn off and watches are removed.
private let puckCleanupScript = """
\u{03}\u{10}try{if(global.__pttR)clearWatch(global.__pttR);}catch(e){}
\u{10}LED2.reset();LED3.reset();

"""

// MARK: - Status Dot State

enum PTTVisualState {
    case connecting
    case muted
    case live
    case error
}

// MARK: - Menu Bar Status Dot Controller

final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let statusMenuItem: NSMenuItem
    private let toggleMenuItem: NSMenuItem
    private var floorItems: [(Float32, NSMenuItem)] = []
    private var cachedImages: [PTTVisualState: NSImage] = [:]

    private let onQuit: () -> Void
    private let onToggle: () -> Void
    private let onForgetDevice: () -> Void
    private let onSelectFloor: (Float32) -> Void
    private let statusText: () -> String
    private let agentLabel: () -> String?
    private let isToggleEnabled: () -> Bool

    init(
        currentFloor: Float32,
        onToggle: @escaping () -> Void,
        onSelectFloor: @escaping (Float32) -> Void,
        onForgetDevice: @escaping () -> Void,
        onQuit: @escaping () -> Void,
        statusText: @escaping () -> String,
        agentLabel: @escaping () -> String?,
        isToggleEnabled: @escaping () -> Bool
    ) {
        self.onToggle = onToggle
        self.onSelectFloor = onSelectFloor
        self.onForgetDevice = onForgetDevice
        self.onQuit = onQuit
        self.statusText = statusText
        self.agentLabel = agentLabel
        self.isToggleEnabled = isToggleEnabled
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusMenuItem = NSMenuItem(title: "Connecting...", action: nil, keyEquivalent: "")
        self.statusMenuItem.isEnabled = false
        self.toggleMenuItem = NSMenuItem(title: "Toggle Mic (or tap Puck.js)", action: nil, keyEquivalent: "t")

        super.init()

        let menu = NSMenu(title: "PuckPTT")
        menu.delegate = self
        menu.addItem(statusMenuItem)

        toggleMenuItem.target = self
        toggleMenuItem.action = #selector(handleToggle)
        menu.addItem(toggleMenuItem)

        // Mute floor submenu so users can balance silence vs. apps that warn on zero-amplitude mics
        let floorMenu = NSMenu(title: "Mute Floor")
        let presets: [(Float32, String)] = [
            (0.0, "0% — Full Silence"),
            (0.001, "0.1% — Near Silent"),
            (0.005, "0.5% — Balanced"),
            (0.01, "1% — Avoid Dead-Mic Warnings")
        ]
        for (value, label) in presets {
            let item = NSMenuItem(title: label, action: #selector(handleSelectFloor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: value)
            item.state = abs(currentFloor - value) < 0.0005 ? .on : .off
            floorMenu.addItem(item)
            floorItems.append((value, item))
        }
        let floorParent = NSMenuItem(title: "Mute Floor", action: nil, keyEquivalent: "")
        floorParent.submenu = floorMenu
        menu.addItem(floorParent)

        let forgetItem = NSMenuItem(title: "Forget Saved Puck.js & Re-scan", action: #selector(handleForget), keyEquivalent: "")
        forgetItem.target = self
        menu.addItem(forgetItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit (unmutes mic)", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu

        setState(.connecting)
    }

    func menuWillOpen(_ menu: NSMenu) {
        let text = statusText()
        statusMenuItem.title = text
        statusItem.button?.toolTip = text
        toggleMenuItem.isEnabled = isToggleEnabled()
    }

    func updateSelectedFloor(_ floor: Float32) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            for (val, item) in self.floorItems {
                item.state = abs(floor - val) < 0.0005 ? .on : .off
            }
        }
    }

    func setState(_ state: PTTVisualState) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let button = self.statusItem.button else { return }
            button.image = self.image(for: state)
            button.imagePosition = .imageLeft
            button.title = self.agentLabel().map { " \($0)" } ?? ""
            let text = self.statusText()
            button.toolTip = text
            self.statusMenuItem.title = text
            self.toggleMenuItem.isEnabled = self.isToggleEnabled()
        }
    }

    private func image(for state: PTTVisualState) -> NSImage {
        if let cached = cachedImages[state] {
            return cached
        }
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let dotRect = NSRect(x: 3.5, y: 3.5, width: 11, height: 11)
            let path = NSBezierPath(ovalIn: dotRect)

            switch state {
            case .live:
                NSColor(srgbRed: 0.16, green: 0.88, blue: 0.42, alpha: 1.0).setFill()
                path.fill()
                NSColor(srgbRed: 0.08, green: 0.55, blue: 0.24, alpha: 0.9).setStroke()
                path.lineWidth = 0.75
                path.stroke()
            case .muted:
                // Distinct hollow ring / slash feel for accessibility alongside red color
                NSColor(srgbRed: 0.90, green: 0.28, blue: 0.30, alpha: 0.95).setFill()
                path.fill()
                NSColor(srgbRed: 0.55, green: 0.12, blue: 0.15, alpha: 0.85).setStroke()
                path.lineWidth = 0.75
                path.stroke()
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: 5.5, y: 5.5))
                slash.line(to: NSPoint(x: 12.5, y: 12.5))
                NSColor.white.withAlphaComponent(0.9).setStroke()
                slash.lineWidth = 1.4
                slash.lineCapStyle = .round
                slash.stroke()
            case .connecting:
                NSColor(srgbRed: 0.96, green: 0.70, blue: 0.18, alpha: 0.95).setFill()
                path.fill()
                NSColor(srgbRed: 0.62, green: 0.42, blue: 0.06, alpha: 0.8).setStroke()
                path.lineWidth = 0.75
                path.stroke()
            case .error:
                NSColor(srgbRed: 0.55, green: 0.55, blue: 0.58, alpha: 0.95).setFill()
                path.fill()
                NSColor(srgbRed: 0.92, green: 0.30, blue: 0.30, alpha: 0.9).setStroke()
                path.lineWidth = 1.5
                path.stroke()
            }
            return true
        }
        image.isTemplate = false
        switch state {
        case .live: image.accessibilityDescription = "Microphone live"
        case .muted: image.accessibilityDescription = "Microphone muted"
        case .connecting: image.accessibilityDescription = "Connecting to Puck.js"
        case .error: image.accessibilityDescription = "Microphone control error"
        }
        cachedImages[state] = image
        return image
    }

    @objc private func handleToggle() { onToggle() }
    @objc private func handleForget() { onForgetDevice() }
    @objc private func handleQuit() { onQuit() }

    @objc private func handleSelectFloor(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        onSelectFloor(num.floatValue)
    }
}

// MARK: - CoreAudio Microphone Controller

final class MicController {
    private struct SavedDeviceState {
        let deviceID: AudioDeviceID
        var previousMute: UInt32?
        var previousVolumes: [UInt32: Float32] = [:]
    }

    private var mutedDevices: [String: SavedDeviceState] = [:]
    private var lastLiveVolumes: [String: [UInt32: Float32]] = [:]
    private var lastWrittenLiveVolumes: [String: [UInt32: Float32]] = [:]
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var agcGuardTimer: DispatchSourceTimer?
    var mutedVolumeFloor: Float32
    var onDefaultDeviceChanged: (() -> Void)?

    init(mutedVolumeFloor: Float32 = defaultMutedFloor) {
        self.mutedVolumeFloor = min(max(mutedVolumeFloor, 0.0), 1.0)
        registerDefaultDeviceListener()
        startAGCGuard()
    }

    deinit {
        agcGuardTimer?.cancel()
        if let listener = defaultDeviceListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                listener
            )
        }
    }

    /// Prevents Chromium/WebRTC Automatic Gain Control (AGC) from dragging the
    /// macOS input volume slider back up while PuckPTT is muted.
    private func startAGCGuard() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self = self, self.currentMuted else { return }
            self.enforceMutedFloorSilently()
        }
        timer.resume()
        agcGuardTimer = timer
    }

    private func enforceMutedFloorSilently() {
        guard let device = defaultInputDevice(), mutedDevices[device.uid] != nil else { return }
        let hardMute = mutedVolumeFloor <= 0.0
        if hardMute {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var currentMute: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectHasProperty(device.id, &muteAddr),
               AudioObjectGetPropertyData(device.id, &muteAddr, 0, nil, &size, &currentMute) == noErr,
               currentMute == 0 {
                var one: UInt32 = 1
                AudioObjectSetPropertyData(device.id, &muteAddr, 0, nil, size, &one)
            }
        }
        for ch in inputChannelElements(for: device.id) {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: ch
            )
            var current: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectHasProperty(device.id, &volAddr),
                  AudioObjectGetPropertyData(device.id, &volAddr, 0, nil, &size, &current) == noErr else { continue }
            if current > mutedVolumeFloor + 0.005 {
                var floor = mutedVolumeFloor
                AudioObjectSetPropertyData(device.id, &volAddr, 0, nil, size, &floor)
            }
        }
    }

    private func registerDefaultDeviceListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self else { return }
            self.onDefaultDeviceChanged?()
        }
        defaultDeviceListener = block
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.main,
            block
        )
    }

    var currentMuted: Bool {
        return !mutedDevices.isEmpty
    }

    func defaultInputDevice() -> (id: AudioDeviceID, uid: String, name: String)? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr, 0, nil, &size, &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }

        let name = copyStringProperty(deviceID: deviceID, selector: kAudioObjectPropertyName) ?? "Unknown"
        let uid = copyStringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID) ?? "\(deviceID)"
        return (deviceID, uid, name)
    }

    private func copyStringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &addr) else { return nil }
        var cfValue: Unmanaged<CFString>? = nil
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfValue)
        guard status == noErr, let value = cfValue else { return nil }
        return value.takeRetainedValue() as String
    }

    private func inputChannelElements(for deviceID: AudioDeviceID) -> [UInt32] {
        var elements: [UInt32] = [0] // master element
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return [0, 1, 2]
        }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, buffer) == noErr else {
            return [0, 1, 2]
        }
        let abl = buffer.assumingMemoryBound(to: AudioBufferList.self)
        let list = UnsafeMutableAudioBufferListPointer(abl)
        let totalChannels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
        if totalChannels > 0 {
            for ch in 1...UInt32(totalChannels) {
                elements.append(ch)
            }
        } else {
            elements.append(contentsOf: [1, 2])
        }
        return elements
    }

    /// Applies mute (or floor) to the current default input device.
    /// Returns true if the requested state actually succeeded on CoreAudio.
    @discardableResult
    func setMuted(_ mute: Bool, log: Bool = true) -> Bool {
        if !mute {
            restoreAllMutedDevices(log: log)
            return true
        }

        guard let device = defaultInputDevice() else {
            fputs("[mic] No default input device found\n", stderr)
            return false
        }

        // If default input device changed while muted, restore the previous device first.
        let staleUIDs = mutedDevices.keys.filter { $0 != device.uid }
        for uid in staleUIDs {
            if let saved = mutedDevices.removeValue(forKey: uid) {
                restoreDevice(saved, log: log)
            }
        }

        var state = mutedDevices[device.uid] ?? SavedDeviceState(deviceID: device.id)
        var didChangeAny = false

        // 1. OS master mute flag (only enabled when floor is 0% to avoid dead-mic warnings)
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteSettable: DarwinBoolean = false
        if AudioObjectHasProperty(device.id, &muteAddr),
           AudioObjectIsPropertySettable(device.id, &muteAddr, &muteSettable) == noErr,
           muteSettable.boolValue {
            var size = UInt32(MemoryLayout<UInt32>.size)
            if state.previousMute == nil {
                var current: UInt32 = 0
                if AudioObjectGetPropertyData(device.id, &muteAddr, 0, nil, &size, &current) == noErr {
                    state.previousMute = current
                }
            }
            var target: UInt32 = mutedVolumeFloor <= 0.0 ? 1 : 0
            if AudioObjectSetPropertyData(device.id, &muteAddr, 0, nil, size, &target) == noErr {
                if target == 1 { didChangeAny = true }
            }
        }

        // 2. Input volume gain reduction
        var didVolume = false
        for ch in inputChannelElements(for: device.id) {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: ch
            )
            var volSettable: DarwinBoolean = false
            guard AudioObjectHasProperty(device.id, &volAddr),
                  AudioObjectIsPropertySettable(device.id, &volAddr, &volSettable) == noErr,
                  volSettable.boolValue else { continue }
            var size = UInt32(MemoryLayout<Float32>.size)
            if state.previousVolumes[ch] == nil {
                var current: Float32 = 0
                if AudioObjectGetPropertyData(device.id, &volAddr, 0, nil, &size, &current) == noErr {
                    // Prevent dB-quantization ratchet: CoreAudio USB mics often round a
                    // written scalar down by 1–2% on each restore. Only accept a fresh
                    // live volume if the user moved it significantly (> 5%) away from
                    // the value PuckPTT last wrote.
                    let savedKey = "LastLiveVol.\(device.uid).ch\(ch)"
                    let cached = lastLiveVolumes[device.uid]?[ch]
                        ?? (UserDefaults.standard.object(forKey: savedKey) as? NSNumber)?.floatValue
                    let lastWritten = lastWrittenLiveVolumes[device.uid]?[ch]

                    let targetLive: Float32
                    if let lastWritten = lastWritten, abs(current - lastWritten) < 0.05, let cached = cached, cached > 0.20 {
                        targetLive = cached
                    } else if current > 0.20 {
                        targetLive = current
                    } else if let cached = cached, cached > 0.20 {
                        targetLive = cached
                    } else {
                        targetLive = 0.74
                    }
                    state.previousVolumes[ch] = targetLive
                    lastLiveVolumes[device.uid, default: [:]][ch] = targetLive
                    UserDefaults.standard.set(targetLive, forKey: savedKey)
                }
            }
            var floor = mutedVolumeFloor
            if AudioObjectSetPropertyData(device.id, &volAddr, 0, nil, size, &floor) == noErr {
                didVolume = true
                didChangeAny = true
            }
        }

        guard didChangeAny else {
            fputs("[mic] ERROR: '\(device.name)' does not expose settable mute or input volume.\n", stderr)
            return false
        }

        mutedDevices[device.uid] = state
        if log {
            let pct = String(format: "%.1f%%", mutedVolumeFloor * 100.0)
            let mode = didVolume ? (mutedVolumeFloor <= 0 ? "mute+0%" : "vol→\(pct)") : "mute"
            print("[mic] MUTED   (\(device.name)) [\(mode)]")
            fflush(stdout)
        }
        return true
    }

    func restoreAllMutedDevices(log: Bool = true) {
        if mutedDevices.isEmpty { return }
        let entries = Array(mutedDevices.values)
        mutedDevices.removeAll()
        for saved in entries {
            restoreDevice(saved, log: log)
        }
    }

    private func restoreDevice(_ saved: SavedDeviceState, log: Bool) {
        // Restore OS mute flag
        if let prevMute = saved.previousMute {
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var isSettable: DarwinBoolean = false
            if AudioObjectHasProperty(saved.deviceID, &muteAddr),
               AudioObjectIsPropertySettable(saved.deviceID, &muteAddr, &isSettable) == noErr,
               isSettable.boolValue {
                var val = prevMute
                AudioObjectSetPropertyData(
                    saved.deviceID, &muteAddr, 0, nil,
                    UInt32(MemoryLayout<UInt32>.size), &val
                )
            }
        }

        // Restore captured per-channel volumes (never fabricate a default volume)
        for (ch, prevVol) in saved.previousVolumes {
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: ch
            )
            var isSettable: DarwinBoolean = false
            guard AudioObjectHasProperty(saved.deviceID, &volAddr),
                  AudioObjectIsPropertySettable(saved.deviceID, &volAddr, &isSettable) == noErr,
                  isSettable.boolValue else { continue }
            var val = prevVol
            AudioObjectSetPropertyData(
                saved.deviceID, &volAddr, 0, nil,
                UInt32(MemoryLayout<Float32>.size), &val
            )
            var actual: Float32 = prevVol
            var size = UInt32(MemoryLayout<Float32>.size)
            _ = AudioObjectGetPropertyData(saved.deviceID, &volAddr, 0, nil, &size, &actual)
            if let uid = copyStringProperty(deviceID: saved.deviceID, selector: kAudioDevicePropertyDeviceUID) {
                lastWrittenLiveVolumes[uid, default: [:]][ch] = actual
            }
        }

        if log {
            let name = copyStringProperty(deviceID: saved.deviceID, selector: kAudioObjectPropertyName) ?? "device \(saved.deviceID)"
            if let firstVol = saved.previousVolumes.values.first {
                let pct = String(format: "%.0f%%", firstVol * 100.0)
                print("[mic] LIVE    (\(name)) [restored \(pct)]")
            } else {
                print("[mic] LIVE    (\(name)) [restored]")
            }
            fflush(stdout)
        }
    }
}

// MARK: - BLE Controller & App Delegate

final class PuckPTT: NSObject, NSApplicationDelegate, CBCentralManagerDelegate, CBPeripheralDelegate {
    private struct QueuedWrite {
        let data: Data
        let type: CBCharacteristicWriteType
    }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var txChar: CBCharacteristic?
    private var rxChar: CBCharacteristic?
    private var rxNotifying = false
    private let mic: MicController
    private let agents = AgentSwitcher()
    private var currentAgent: Agent?
    private var statusBar: StatusBarController?

    private var rxBuffer = ""
    private var writeQueue: [QueuedWrite] = []
    private var isWriting = false
    private var isReady = false
    private var shouldExit = false
    private var isTerminatingFromAppKit = false
    private var pendingExitCode: Int32 = 0

    private var connectTimeoutWork: DispatchWorkItem?
    private var handshakeTimeoutWork: DispatchWorkItem?
    private var reconnectWork: DispatchWorkItem?

    private let testMode: Bool
    private var targetUUID: UUID?
    private var connectedName: String = defaultNameHint
    private var agentError: String?

    init(testMode: Bool = false) {
        self.testMode = testMode
        let savedFloor: Float32
        if UserDefaults.standard.object(forKey: muteFloorDefaultsKey) != nil {
            savedFloor = min(max(UserDefaults.standard.float(forKey: muteFloorDefaultsKey), 0.0), 1.0)
        } else {
            savedFloor = defaultMutedFloor
        }
        self.mic = MicController(mutedVolumeFloor: savedFloor)

        if let saved = UserDefaults.standard.string(forKey: lastUUIDDefaultsKey) {
            self.targetUUID = UUID(uuidString: saved)
        }
        super.init()

        self.mic.onDefaultDeviceChanged = { [weak self] in
            guard let self = self else { return }
            if self.mic.currentMuted {
                let ok = self.mic.setMuted(true, log: true)
                self.statusBar?.setState(ok ? .muted : .error)
            } else {
                self.refreshStatusUI()
            }
        }

        if !testMode {
            statusBar = StatusBarController(
                currentFloor: savedFloor,
                onToggle: { [weak self] in self?.toggleMic() },
                onSelectFloor: { [weak self] floor in self?.setMuteFloor(floor) },
                onForgetDevice: { [weak self] in self?.forgetDeviceAndRescan() },
                onQuit: { [weak self] in self?.shutdown(exitCode: 0) },
                statusText: { [weak self] in self?.currentStatusText() ?? "PuckPTT" },
                agentLabel: { [weak self] in self?.currentAgent?.displayName },
                isToggleEnabled: { [weak self] in self?.isReady ?? false }
            )
            statusBar?.setState(.connecting)
        }

        if !testMode {
            agents.onCurrentAgentChange = { [weak self] agent in
                self?.currentAgent = agent
                self?.refreshStatusUI()
            }
            agents.start()
        }

        self.central = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: NSApplicationDelegate

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if shouldExit {
            return .terminateNow
        }
        isTerminatingFromAppKit = true
        shutdown(exitCode: 0)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        mic.restoreAllMutedDevices(log: false)
    }

    // MARK: Status & Controls

    private func currentStatusText() -> String {
        let micName = mic.defaultInputDevice()?.name ?? "No Input Device"
        if !isReady {
            return "Connecting (\(connectedName)) • \(micName) • \(mic.currentMuted ? "MUTED" : "LIVE")"
        }
        let state = mic.currentMuted ? "MUTED" : "LIVE"
        var text = "Connected (\(connectedName)) • \(micName) • \(state)"
        if let error = agentError {
            text += " • \(error)"
        } else if let agent = currentAgent {
            text += " • Agent: \(agent.displayName)"
        }
        return text
    }

    private func refreshStatusUI() {
        guard isReady else {
            statusBar?.setState(.connecting)
            return
        }
        statusBar?.setState(mic.currentMuted ? .muted : .live)
    }

    private func setMuteFloor(_ floor: Float32) {
        let clamped = min(max(floor, 0.0), 1.0)
        mic.mutedVolumeFloor = clamped
        UserDefaults.standard.set(clamped, forKey: muteFloorDefaultsKey)
        statusBar?.updateSelectedFloor(clamped)
        print(String(format: "[cfg] Mute floor set to %.1f%%", clamped * 100.0))
        fflush(stdout)
        if mic.currentMuted {
            let ok = mic.setMuted(true, log: true)
            statusBar?.setState(ok ? .muted : .error)
        }
    }

    private func toggleMic() {
        guard isReady else { return }
        if mic.currentMuted {
            mic.setMuted(false, log: true)
            statusBar?.setState(.live)
            sendPuckCommand("LED2.set();")
        } else {
            let ok = mic.setMuted(true, log: true)
            statusBar?.setState(ok ? .muted : .error)
            sendPuckCommand(ok ? "LED2.reset();" : "LED2.set();")
        }
    }

    private func switchAgent() {
        guard isReady else { return }
        agents.switchToNext { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let agent):
                self.agentError = nil
                print("[agent] Switched to \(agent.displayName)")
                self.sendPuckCommand("LED3.set();setTimeout(function(){LED3.reset();},200);")
            case .failure(let error):
                self.agentError = error.message
                print("[agent] Switch failed: \(error.message)")
                self.sendPuckCommand("LED1.set();setTimeout(function(){LED1.reset();},200);")
            }
            fflush(stdout)
            self.refreshStatusUI()
        }
    }

    private func forgetDeviceAndRescan() {
        print("[ble] Forgetting saved Puck.js and re-scanning...")
        fflush(stdout)
        UserDefaults.standard.removeObject(forKey: lastUUIDDefaultsKey)
        targetUUID = nil
        connectedName = defaultNameHint
        cancelTimers()
        if let p = peripheral {
            central?.cancelPeripheralConnection(p)
        }
        resetBLEState()
        mic.setMuted(false, log: true)
        statusBar?.setState(.connecting)
        if central?.state == .poweredOn {
            startScanning()
        }
    }

    private func preferredWriteType(for char: CBCharacteristic) -> CBCharacteristicWriteType {
        return char.properties.contains(.write) ? .withResponse : .withoutResponse
    }

    private func sendPuckCommand(_ js: String) {
        guard let p = peripheral, let tx = txChar, p.state == .connected else { return }
        enqueueWrite("\u{10}\(js)\n", to: p, char: tx, type: preferredWriteType(for: tx))
    }

    private func resetBLEState() {
        txChar = nil
        rxChar = nil
        rxNotifying = false
        rxBuffer = ""
        writeQueue.removeAll()
        isWriting = false
        isReady = false
    }

    private func cancelTimers() {
        connectTimeoutWork?.cancel()
        connectTimeoutWork = nil
        handshakeTimeoutWork?.cancel()
        handshakeTimeoutWork = nil
        reconnectWork?.cancel()
        reconnectWork = nil
    }

    func shutdown(exitCode: Int32 = 0) {
        guard !shouldExit else { return }
        shouldExit = true
        pendingExitCode = exitCode
        cancelTimers()

        print("\n[ptt] Shutting down — unmuting microphone...")
        fflush(stdout)
        mic.restoreAllMutedDevices(log: true)

        if let p = peripheral, let tx = txChar, p.state == .connected {
            writeQueue.removeAll()
            isWriting = false
            enqueueWrite(puckCleanupScript, to: p, char: tx, type: preferredWriteType(for: tx))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { exit(exitCode) }
                self.central?.cancelPeripheralConnection(p)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.finishExit()
                }
            }
        } else {
            finishExit()
        }
    }

    private func finishExit() {
        if !testMode && isTerminatingFromAppKit {
            NSApp.reply(toApplicationShouldTerminate: true)
        } else {
            exit(pendingExitCode)
        }
    }

    private func showFatalAlert(title: String, message: String) {
        guard !testMode else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Quit")
        alert.runModal()
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            statusBar?.setState(.connecting)
            if let uuid = targetUUID {
                let known = central.retrievePeripherals(withIdentifiers: [uuid])
                if let first = known.first {
                    connectedName = first.name ?? defaultNameHint
                    print("[ble] Connecting to known \(connectedName) (\(uuid.uuidString))...")
                    fflush(stdout)
                    peripheral = first
                    first.delegate = self
                    central.connect(first, options: nil)
                    scheduleConnectTimeout(fallbackToScan: true)
                    return
                }
            }
            startScanning()
        case .poweredOff:
            fputs("[ble] Bluetooth is powered off. Unmuting microphone safely.\n", stderr)
            cancelTimers()
            resetBLEState()
            mic.restoreAllMutedDevices(log: true)
            statusBar?.setState(.connecting)
            if testMode { shutdown(exitCode: 1) }
        case .unauthorized:
            fputs("[ble] ERROR: Bluetooth permission denied.\n", stderr)
            mic.restoreAllMutedDevices(log: true)
            statusBar?.setState(.error)
            showFatalAlert(
                title: "Bluetooth Permission Required",
                message: "Allow PuckPTT in System Settings → Privacy & Security → Bluetooth, then relaunch."
            )
            shutdown(exitCode: 2)
        case .unsupported:
            fputs("[ble] ERROR: Bluetooth LE unsupported.\n", stderr)
            mic.restoreAllMutedDevices(log: true)
            statusBar?.setState(.error)
            showFatalAlert(
                title: "Bluetooth LE Unsupported",
                message: "This Mac does not support Bluetooth Low Energy."
            )
            shutdown(exitCode: 3)
        default:
            break
        }
    }

    private func startScanning() {
        guard !shouldExit, let central = central, central.state == .poweredOn else { return }
        print("[ble] Scanning for any Puck.js...")
        fflush(stdout)
        statusBar?.setState(.connecting)
        central.scanForPeripherals(withServices: [nusServiceUUID], options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
    }

    private func scheduleConnectTimeout(fallbackToScan: Bool) {
        connectTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.shouldExit, let p = self.peripheral, p.state != .connected else { return }
            print("[ble] Connection timed out — canceling and scanning...")
            fflush(stdout)
            self.central?.cancelPeripheralConnection(p)
            self.resetBLEState()
            if fallbackToScan {
                self.startScanning()
            }
        }
        connectTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: work)
    }

    private func scheduleHandshakeTimeout() {
        handshakeTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.shouldExit, !self.isReady, let p = self.peripheral else { return }
            fputs("[ble] Handshake timed out waiting for PTT:READY — reconnecting...\n", stderr)
            self.central?.cancelPeripheralConnection(p)
        }
        handshakeTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12.0, execute: work)
    }

    private func scheduleReconnect(delay: TimeInterval = 1.5) {
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.shouldExit, let central = self.central, central.state == .poweredOn else { return }
            if let p = self.peripheral {
                central.connect(p, options: nil)
                self.scheduleConnectTimeout(fallbackToScan: true)
            } else {
                self.startScanning()
            }
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        // Ignore queued discoveries once we're already connecting or connected
        if let active = self.peripheral, active.state == .connecting || active.state == .connected {
            return
        }
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = localName ?? peripheral.name ?? ""
        let lower = name.lowercased()
        let matchesUUID = (targetUUID != nil && peripheral.identifier == targetUUID)
        let matchesName = lower.contains("puck.js") || lower.contains("espruino")
        guard matchesUUID || matchesName else { return }

        connectedName = name.isEmpty ? defaultNameHint : name
        targetUUID = peripheral.identifier
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: lastUUIDDefaultsKey)
        print("[ble] Found \(connectedName) (RSSI \(RSSI) dBm) — connecting...")
        fflush(stdout)
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
        scheduleConnectTimeout(fallbackToScan: true)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectTimeoutWork?.cancel()
        resetBLEState()
        connectedName = peripheral.name ?? connectedName
        print("[ble] Connected to \(connectedName). Discovering Nordic UART service...")
        fflush(stdout)
        peripheral.discoverServices([nusServiceUUID])
        scheduleHandshakeTimeout()
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        connectTimeoutWork?.cancel()
        resetBLEState()
        fputs("[ble] Failed to connect: \(error?.localizedDescription ?? "unknown").\n", stderr)
        statusBar?.setState(.connecting)
        if testMode { shutdown(exitCode: 4); return }
        scheduleReconnect(delay: 2.0)
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        if shouldExit { return }
        cancelTimers()
        resetBLEState()
        print("[ble] Disconnected (\(error?.localizedDescription ?? "no error")). Unmuting mic safely and reconnecting...")
        fflush(stdout)
        mic.restoreAllMutedDevices(log: true)
        statusBar?.setState(.connecting)
        scheduleReconnect(delay: 1.5)
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            fputs("[ble] Service discovery error: \(error.localizedDescription)\n", stderr)
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        guard let services = peripheral.services,
              let nus = services.first(where: { $0.uuid == nusServiceUUID }) else {
            fputs("[ble] Nordic UART service not found — disconnecting.\n", stderr)
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([nusTXUUID, nusRXUUID], for: nus)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error = error {
            fputs("[ble] Characteristic discovery error: \(error.localizedDescription)\n", stderr)
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        guard let chars = service.characteristics else { return }
        for c in chars {
            if c.uuid == nusTXUUID { txChar = c }
            if c.uuid == nusRXUUID {
                rxChar = c
                peripheral.setNotifyValue(true, for: c)
            }
        }
        maybeUploadSetup(to: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == nusRXUUID else { return }
        if let error = error {
            fputs("[ble] Notification error: \(error.localizedDescription)\n", stderr)
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        rxNotifying = characteristic.isNotifying
        maybeUploadSetup(to: peripheral)
    }

    private func maybeUploadSetup(to peripheral: CBPeripheral) {
        guard !isReady, rxNotifying, let tx = txChar, writeQueue.isEmpty, !isWriting else { return }
        print("[ble] Uploading tap-to-toggle handler to Puck.js RAM...")
        fflush(stdout)
        enqueueWrite(puckSetupScript, to: peripheral, char: tx, type: preferredWriteType(for: tx))
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == nusTXUUID else { return }
        isWriting = false
        if let error = error {
            fputs("[ble] Write error: \(error.localizedDescription) — clearing write queue.\n", stderr)
            writeQueue.removeAll()
            return
        }
        drainWriteQueue(peripheral: peripheral, char: characteristic)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let tx = txChar else { return }
        drainWriteQueue(peripheral: peripheral, char: tx)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard characteristic.uuid == nusRXUUID,
              let data = characteristic.value,
              let chunk = String(data: data, encoding: .utf8) else { return }
        rxBuffer.append(chunk)
        if rxBuffer.count > maxRXBufferBytes {
            rxBuffer = String(rxBuffer.suffix(maxRXBufferBytes))
        }
        let lines = rxBuffer.components(separatedBy: CharacterSet.newlines)
        rxBuffer = lines.last ?? ""
        for raw in lines.dropLast() {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            handleLine(line)
        }
    }

    private func handleLine(_ line: String) {
        switch parsePuckLine(line) {
        case .ready:
            handshakeTimeoutWork?.cancel()
            isReady = true
            print("[ptt] READY! Tap to mute/unmute, hold to switch voice agent.")
            if let device = mic.defaultInputDevice() {
                print("[ptt] Active microphone: \(device.name)")
            }
            print("[ptt] Click the menu bar dot for Mute Floor or Quit (unmutes mic).")
            fflush(stdout)
            if testMode {
                print("[test] Handshake succeeded.")
                fflush(stdout)
                shutdown(exitCode: 0)
            } else {
                let ok = mic.setMuted(true, log: true)
                statusBar?.setState(ok ? .muted : .error)
                agents.prepare()
            }
        case .tap:
            toggleMic()
        case .hold:
            switchAgent()
        case nil:
            let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: "> \t\r\n"))
            if !isReady && !cleaned.isEmpty {
                print("[ble:rx] \(cleaned)")
                fflush(stdout)
            }
        }
    }

    // MARK: Chunked UART writes

    private func enqueueWrite(_ text: String,
                              to peripheral: CBPeripheral,
                              char: CBCharacteristic,
                              type: CBCharacteristicWriteType) {
        guard let data = text.data(using: .utf8) else { return }
        // Puck.js / Espruino Nordic UART expects standard 20-byte ATT payloads;
        // CoreBluetooth's maximumWriteValueLength(for: .withResponse) can return
        // 512 bytes and trigger an ATT error on Puck.js.
        let chunkSize = 20
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            writeQueue.append(QueuedWrite(data: data.subdata(in: offset..<end), type: type))
            offset = end
        }
        drainWriteQueue(peripheral: peripheral, char: char)
    }

    private func drainWriteQueue(peripheral: CBPeripheral, char: CBCharacteristic) {
        while !isWriting, let next = writeQueue.first {
            if next.type == .withResponse {
                writeQueue.removeFirst()
                isWriting = true
                peripheral.writeValue(next.data, for: char, type: .withResponse)
                return
            } else {
                guard peripheral.canSendWriteWithoutResponse else { return }
                writeQueue.removeFirst()
                peripheral.writeValue(next.data, for: char, type: .withoutResponse)
            }
        }
    }
}

// MARK: - Agent probe (Accessibility)

private let probeAgentIDs = ["com.anthropic.claudefordesktop", "com.openai.codex"]

private func axApp(for bundleID: String) -> AXUIElement? {
    guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else { return nil }
    let app = AXUIElementCreateApplication(running.processIdentifier)
    for (attr, r) in enableAccessibilityTree(app).sorted(by: { $0.key < $1.key }) {
        print("[probe] \(bundleID): set \(attr) → \(r.rawValue)")
    }
    return app
}

private func controlsWhenReady(in app: AXUIElement) -> [AXUIElement] {
    var controls: [AXUIElement] = []
    for _ in 0..<8 {
        controls = axControls(in: app)
        if controls.count > 3 { break }
        Thread.sleep(forTimeInterval: 1.0)
    }
    return controls
}

private func describe(_ e: AXUIElement) -> String {
    "role=\(axString(e, kAXRoleAttribute)) title='\(axString(e, kAXTitleAttribute))' desc='\(axString(e, kAXDescriptionAttribute))' value='\(axString(e, kAXValueAttribute))' help='\(axString(e, kAXHelpAttribute))' id='\(axString(e, "AXIdentifier"))'"
}

private func runProbe(arguments: [String]) -> Never {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    guard AXIsProcessTrustedWithOptions(options) else {
        print("[probe] grant Accessibility to PuckPTT, then rerun")
        exit(7)
    }
    let pressTarget = arguments.firstIndex(of: "--probe-press").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    let only = pressTarget ?? arguments.firstIndex(of: "--only").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    let ids = probeAgentIDs.filter { only == nil || $0 == only }
    let apps = ids.compactMap { id in axApp(for: id).map { (id, $0) } }

    if let i = arguments.firstIndex(of: "--probe-press"), arguments.count > i + 2 {
        let bundleID = arguments[i + 1], needle = arguments[i + 2].lowercased()
        guard let app = apps.first(where: { $0.0 == bundleID })?.1 else { print("[probe] \(bundleID) not running"); exit(8) }
        guard let target = controlsWhenReady(in: app).first(where: {
            (axString($0, kAXTitleAttribute) + " " + axString($0, kAXDescriptionAttribute)).lowercased().contains(needle)
        }) else { print("[probe] no control matching '\(needle)'"); exit(9) }
        print("[probe] before: \(describe(target))")
        print("[probe] AXPress → \(AXUIElementPerformAction(target, kAXPressAction as CFString).rawValue)")
        Thread.sleep(forTimeInterval: 0.5)
        print("[probe] after:  \(describe(target))")
        exit(0)
    }

    for (bundleID, app) in apps {
        let controls = controlsWhenReady(in: app)
        print("[probe] \(bundleID): \(controls.count) controls")
        for c in controls { print("  \(describe(c))") }
    }
    exit(0)
}

// MARK: - Main

let args = CommandLine.arguments
if args.contains("--probe-agents") || args.contains("--probe-press") {
    runProbe(arguments: args)
}
let testMode = args.contains("--test")

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let ptt = PuckPTT(testMode: testMode)
app.delegate = ptt

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)

let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigintSource.setEventHandler { ptt.shutdown(exitCode: 0) }
sigintSource.resume()

let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigtermSource.setEventHandler { ptt.shutdown(exitCode: 0) }
sigtermSource.resume()

if testMode {
    DispatchQueue.main.asyncAfter(deadline: .now() + 15.0) {
        fputs("[test] Timed out waiting for PTT:READY\n", stderr)
        ptt.shutdown(exitCode: 5)
    }
    RunLoop.main.run()
} else {
    app.run()
}
