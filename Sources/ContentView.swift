import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject private var bluetooth: SleepbudsBluetooth
    @State private var volume = 15.0
    @State private var minutes = 0
    @State private var lastCommand: String?
    @State private var diagnosticTarget: UUID?
    @State private var confirmDiagnostic = false

    private var connected: [Bud] { bluetooth.buds.filter(\.connected) }
    private var availableNames: [String] {
        let lists = connected.map { bud in Set(bud.sounds.compactMap { BudProtocol.names[$0] }) }
        guard var common = lists.first else { return [] }
        for list in lists.dropFirst() { common.formIntersection(list) }
        return common.sorted()
    }
    private func soundID(named name: String, for bud: Bud) -> UInt16? {
        bud.sounds.first { BudProtocol.names[$0] == name }
    }
    private func play(_ name: String) {
        for bud in connected {
            if let id = soundID(named: name, for: bud) {
                bluetooth.play(bud.id, sound: id, volume: UInt8(volume), seconds: UInt16(minutes * 60))
            }
        }
        lastCommand = "Sent: \(name). Listen to each bud to check."
    }
    // Likely Sleepbuds first, then strongest signal (nearest) first.
    private var sortedBuds: [Bud] {
        bluetooth.buds.sorted { a, b in
            if a.likely != b.likely { return a.likely }
            return (a.rssi ?? -200) > (b.rssi ?? -200)
        }
    }
    private func statusLine(_ bud: Bud) -> String {
        guard bud.connected else {
            let tag = bud.likely ? "" : "Probably not Sleepbuds. "
            let signal = bud.rssi.map { String($0) + " dBm · " } ?? ""
            return tag + signal + bud.message
        }
        var parts = ["Connected"]
        if let battery = bud.battery { parts.append("Battery \(battery)%") }
        parts.append(bud.message)
        return parts.joined(separator: " · ")
    }
    private func playOne(_ id: UInt16, on bud: Bud) {
        bluetooth.play(bud.id, sound: id, volume: UInt8(volume), seconds: UInt16(minutes * 60))
        lastCommand = "Sent sound #\(id) to \(bud.name) only."
    }
    var body: some View {
        NavigationStack {
            List {
                Section("Your earbuds") {
                    Text("Take both buds out of the case, then connect them to control them together.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button(bluetooth.scanning ? "Stop scanning" : "Scan for earbuds") {
                        if bluetooth.scanning { bluetooth.stopScan() } else { bluetooth.scan() }
                    }
                    Toggle("Also show other nearby Bluetooth devices", isOn: $bluetooth.showAllDevices)
                    if bluetooth.buds.filter(\.likely).count > 1 {
                        Button("Connect all Sleepbuds") { bluetooth.connectAll() }
                    }
                    if bluetooth.buds.isEmpty {
                        Text(bluetooth.scanning ? "Scanning…" : "No earbuds detected yet.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sortedBuds) { bud in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(bud.name).font(.headline)
                                Text(statusLine(bud))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(bud.connected ? "Disconnect" : "Connect") {
                                if bud.connected { bluetooth.disconnect(bud.id) } else { bluetooth.connect(bud.id) }
                            }.buttonStyle(.bordered)
                        }
                    }
                }
                if !connected.isEmpty {
                    Section {
                        Text("Experimental check of the free space on each bud. It sends no sounds and no delete commands. The values are not yet verified.")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(connected) { bud in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(bud.name).font(.subheadline.bold())
                                    Spacer()
                                    Button("Query") { diagnosticTarget = bud.id; confirmDiagnostic = true }
                                        .buttonStyle(.bordered)
                                        .disabled(!bud.diagnosticAvailable || bud.diagnosticAttempted || bluetooth.diagnosticInProgress)
                                }
                                if !bud.diagnosticAvailable { Text("Waiting for the diagnostic service…").font(.caption) }
                                if let message = bud.diagnosticMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                                if let capacity = bud.capacity {
                                    Text("Free: \(ByteCountFormatter.string(fromByteCount: Int64(capacity.freeBytes), countStyle: .decimal)) · Total: \(ByteCountFormatter.string(fromByteCount: Int64(capacity.totalBytes), countStyle: .decimal))")
                                        .font(.subheadline)
                                    Text("Max per file: \(ByteCountFormatter.string(fromByteCount: Int64(capacity.maxFileBytes), countStyle: .decimal)) · Max sounds: \(capacity.maxSounds)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: { Text("Storage check") }
                    Section("Playback") {
                        if connected.count < 2 {
                            Label("Only one bud is connected. Sound will play on that bud only.", systemImage: "exclamationmark.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack { Text("Volume"); Slider(value: $volume, in: 0...100, step: 1); Text("\(Int(volume))").monospacedDigit() }
                        Button("Apply volume to connected buds") {
                            for bud in connected { bluetooth.setVolume(bud.id, volume: UInt8(volume)) }
                            lastCommand = "Volume sent."
                        }
                        Picker("Turn off after", selection: $minutes) {
                            Text("Don't turn off").tag(0)
                            ForEach([15, 30, 45, 60], id: \.self) { Text("\($0) minutes").tag($0) }
                        }
                        Button("Stop sound", role: .destructive) {
                            for bud in connected { bluetooth.stop(bud.id) }
                            lastCommand = "Stop command sent."
                        }
                        if let lastCommand { Text(lastCommand).font(.caption).foregroundStyle(.secondary) }
                    }
                    Section {
                        if availableNames.isEmpty {
                            Text("Waiting for the sound list from the connected buds…").foregroundStyle(.secondary)
                        }
                        ForEach(availableNames, id: \.self) { name in
                            Button { play(name) } label: { Label(name, systemImage: "play.circle.fill") }
                        }
                    } header: { Text("Available sounds") } footer: {
                        Text("Shows known sounds present on all connected buds. The timer and volume apply when you pick a sound.")
                    }
                    // Sounds the app has no name for still play: each one goes to its own bud.
                    ForEach(connected) { bud in
                        let ids = bud.sounds.filter { BudProtocol.names[$0] == nil }
                        if !ids.isEmpty {
                            Section("Other sounds on \(bud.name)") {
                                ForEach(ids, id: \.self) { id in
                                    Button { playOne(id, on: bud) } label: { Label("Sound #\(id)", systemImage: "play.circle") }
                                }
                            }
                        }
                    }
                }
                Section {
                    Text(bluetooth.status).font(.caption)
                    Button("Copy log") { UIPasteboard.general.string = bluetooth.log.joined(separator: "\n") }
                    ForEach(Array(bluetooth.log.suffix(40).enumerated()), id: \.offset) { entry in
                        Text(entry.element).font(.system(.caption2, design: .monospaced))
                    }
                } header: { Text("Connection log") } footer: {
                    Text("If something doesn't work, tap Copy log and send it to whoever is helping you.")
                }
            }
            .navigationTitle("Sleepbuds")
            .confirmationDialog("An experimental capacity query will be sent over Bluetooth. No files and no delete commands are sent. Keep the bud out of your ear.", isPresented: $confirmDiagnostic, titleVisibility: .visible) {
                Button("Query capacity") { if let id = diagnosticTarget { bluetooth.queryCapacity(id) } }
                Button("Cancel", role: .cancel) { diagnosticTarget = nil }
            }
        }
    }
}
