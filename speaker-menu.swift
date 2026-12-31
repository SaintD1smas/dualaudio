import AppKit
import ServiceManagement

// DualAudio's button on the second Mac: a menu bar icon that gets this Mac's sound back, or hands it to DualAudio
// again. It only creates and removes files, which DualAudioReceiver follows within about a second (see offFlag and
// takeFlag in receiver/main.swift).

let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dualaudio-mini")
let offFlag = folder.appendingPathComponent("off")
let takeFlag = folder.appendingPathComponent("take")

/// The language picked on the MacBook (`dualaudio.sh` puts it in this folder), else this Mac's own
func tr(_ uk: String, _ en: String) -> String {
    let picked = try? String(contentsOf: folder.appendingPathComponent("language"), encoding: .utf8)
    return (picked ?? Locale.preferredLanguages.first ?? "").hasPrefix("uk") ? uk : en
}

final class Button: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    var off: Bool { FileManager.default.fileExists(atPath: offFlag.path) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.image = NSImage(systemSymbolName: "hifispeaker.fill", accessibilityDescription: "DualAudio")
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        showState()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.showState() }
    }

    func marked(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }

    // Dimmed icon: DualAudio is not playing on this Mac
    func showState() { item.button?.appearsDisabled = off || marked("aside") || marked("alone") || marked("call") }

    func receiverRuns() -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-x", "DualAudioReceiver"]
        pgrep.standardOutput = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return false }
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        showState()
        menu.removeAllItems()
        let state = off ? tr("Вимкнено на цьому Mac", "Switched off on this Mac") : !receiverRuns() ? tr("DualAudio вимкнено на MacBook", "DualAudio is off on the MacBook")
            : marked("alone") ? tr("MacBook не на зв’язку", "The MacBook is not connected")
            : marked("call") ? tr("Дзвінок на цьому Mac: DualAudio чекає", "Call on this Mac: DualAudio waits")
            : marked("aside") ? tr("Мовчить: вибрано не «DualAudio Out»", "Silent: “DualAudio Out” is not selected")
            : marked("sound") ? tr("Грає звук із MacBook", "Playing the MacBook's sound") : tr("Чекає на звук із MacBook", "Waiting for the MacBook's sound")
        menu.addItem(withTitle: state, action: nil, keyEquivalent: "")              // no action: shown greyed out
        if !off && receiverRuns() && !marked("alone") && marked("aside") {
            menu.addItem(withTitle: tr("Грати тут", "Play here"), action: #selector(playHere), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: off ? tr("Увімкнути тут", "Switch on here") : tr("Вимкнути тут", "Switch off here"), action: #selector(toggle), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let login = menu.addItem(withTitle: tr("Запускати під час входу", "Start at login"), action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(withTitle: tr("Прибрати значок", "Remove this icon"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    @objc func toggle() {
        if off {
            try? FileManager.default.removeItem(at: offFlag)
            playHere()
        } else {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: offFlag.path, contents: nil)
        }
        showState()
    }

    @objc func playHere() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: takeFlag.path, contents: nil)
    }

    @objc func toggleLogin() {
        let service = SMAppService.mainApp
        if service.status == .enabled {
            try? service.unregister()
        } else {
            try? service.register()
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let button = Button()
app.delegate = button
app.run()
