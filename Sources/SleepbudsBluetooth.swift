import Foundation
import CoreBluetooth

struct Bud: Identifiable {
    let id: UUID
    var name: String
    var connected = false
    var battery: Int?
    var firmware = "—"
    var serial = "—"
    var sounds: [UInt16] = []
    var audio: Data?
    var settings: Data?
    var message = "Detected"
    var likely = true       // looks like Sleepbuds (name, services or Bose manufacturer ID)
    var rssi: Int?          // signal strength in dBm; closer to 0 means nearer the phone
    var capacity: TumbleDeviceProperties?
    var diagnosticMessage: String?
    var diagnosticAttempted = false
    var diagnosticAvailable = false
}

final class SleepbudsBluetooth: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var buds: [Bud] = []
    @Published var status = "Starting Bluetooth…"
    @Published var scanning = false
    @Published var showAllDevices = false
    @Published private(set) var log: [String] = []
    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var characteristics: [UUID: [CBUUID: CBCharacteristic]] = [:]
    private var pendingAudio: [UUID: Data] = [:]
    private var pendingServices: [UUID: Int] = [:]
    private var connectTimers: [UUID: DispatchWorkItem] = [:]
    private var connectAttempts: [UUID: Int] = [:]
    private var wantConnected: Set<UUID> = []
    private enum DiagnosticPhase { case subscribing, awaitingResponse }
    private var diagnosticPhase: DiagnosticPhase?
    private var diagnosticBud: UUID?
    private var diagnosticTimeout: DispatchWorkItem?
    @Published private(set) var diagnosticInProgress = false

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    override init() { super.init(); central = CBCentralManager(delegate: self, queue: .main) }

    // MARK: Helpers

    func addLog(_ text: String) {
        log.append("\(Self.timeFormat.string(from: Date())) \(text)")
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }
    private func label(_ id: UUID) -> String {
        "\(buds.first(where: { $0.id == id })?.name ?? "?") …\(id.uuidString.suffix(4))"
    }
    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    private func describe(_ p: CBCharacteristicProperties) -> String {
        var r: [String] = []
        if p.contains(.read) { r.append("read") }
        if p.contains(.write) { r.append("write") }
        if p.contains(.writeWithoutResponse) { r.append("writeNoResp") }
        if p.contains(.notify) { r.append("notify") }
        if p.contains(.indicate) { r.append("indicate") }
        return r.joined(separator: "/")
    }
    private func update(_ id: UUID, _ action: (inout Bud) -> Void) {
        guard let index = buds.firstIndex(where: { $0.id == id }) else { return }
        action(&buds[index])
    }
    private func isLegacy(_ id: UUID) -> Bool { buds.first(where: { $0.id == id })?.audio?.count == 8 }

    // MARK: Scanning and connecting

    func scan() {
        guard central.state == .poweredOn else {
            status = "Bluetooth unavailable. Check Settings > Privacy > Bluetooth."
            addLog("Scan refused: Bluetooth state \(central.state.rawValue)")
            return
        }
        scanning = true
        status = "Scanning… take both buds out of the case"
        addLog("Scan started")
        // Buds already connected to this phone don't advertise, so ask the system for them.
        for p in central.retrieveConnectedPeripherals(withServices: BudProtocol.knownServices) {
            consider(p, name: p.name ?? "", services: BudProtocol.knownServices, manufacturer: nil, rssi: nil)
        }
        central.scanForPeripherals(withServices: nil)
    }
    func stopScan() { central.stopScan(); scanning = false; status = "Scan stopped"; addLog("Scan stopped") }

    func connect(_ id: UUID) {
        wantConnected.insert(id)
        connectAttempts[id] = 0
        startConnect(id)
    }
    func connectAll() { for bud in buds where bud.likely && !bud.connected { connect(bud.id) } }
    private func startConnect(_ id: UUID) {
        guard let p = peripherals[id] else { return }
        let attempt = (connectAttempts[id] ?? 0) + 1
        connectAttempts[id] = attempt
        update(id) { $0.message = "Connecting (attempt \(attempt) of 2)…" }
        addLog("Connecting \(label(id)), attempt \(attempt)")
        central.connect(p, options: nil)
        connectTimers[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.connectFailed(id, reason: "timed out") }
        connectTimers[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
    }
    // Retry once; after that, tell the user what usually fixes it.
    private func connectFailed(_ id: UUID, reason: String) {
        connectTimers[id]?.cancel(); connectTimers[id] = nil
        guard let p = peripherals[id], p.state != .connected else { return }
        central.cancelPeripheralConnection(p)
        if (connectAttempts[id] ?? 0) < 2 {
            addLog("Connection \(reason); retrying")
            startConnect(id)
        } else {
            wantConnected.remove(id)
            addLog("Connection \(reason); giving up")
            update(id) { $0.message = "Could not connect (\(reason)). Put both buds in the case for 10 seconds, take them out, then tap Connect again." }
        }
    }
    func disconnect(_ id: UUID) {
        wantConnected.remove(id)
        connectTimers[id]?.cancel(); connectTimers[id] = nil
        if let p = peripherals[id] { central.cancelPeripheralConnection(p) }
    }
    func refresh(_ id: UUID) {
        guard let p = peripherals[id], p.state == .connected else { return }
        for c in characteristics[id, default: [:]].values where c.properties.contains(.read) { p.readValue(for: c) }
    }

    // MARK: Commands

    func play(_ id: UUID, sound: UInt16, volume: UInt8, seconds: UInt16) {
        writeAudio(id, data: BudProtocol.frame(playing: true, volume: volume, sound: sound, seconds: seconds, legacy: isLegacy(id)))
    }
    func stop(_ id: UUID) {
        writeAudio(id, data: BudProtocol.frame(playing: false, volume: 0, sound: 0xffa0, legacy: isLegacy(id)))
    }
    func setVolume(_ id: UUID, volume: UInt8) {
        guard let data = buds.first(where: { $0.id == id })?.audio, data.count >= 8 else { return }
        var bytes = [UInt8](data.prefix(data.count >= 12 ? 12 : 8)); bytes[1] = volume
        writeAudio(id, data: Data(bytes))
    }
    // Left and right buds can differ: one needs write-with-response, the other without.
    // Try with-response first; didWriteValueFor retries without response on any error.
    private func writeAudio(_ id: UUID, data: Data) {
        guard let p = peripherals[id], p.state == .connected, let c = characteristics[id]?[BudProtocol.audio] else {
            update(id) { $0.message = "Audio control not available" }
            addLog("Write skipped for \(label(id)): audio characteristic missing")
            return
        }
        addLog("Write \(label(id)) \(hex(data))")
        if c.properties.contains(.write) || !c.properties.contains(.writeWithoutResponse) {
            pendingAudio[id] = data
            p.writeValue(data, for: c, type: .withResponse)
            update(id) { $0.message = "Sending command…" }
        } else {
            p.writeValue(data, for: c, type: .withoutResponse)
            update(id) { $0.message = "Sent without confirmation; check the sound" }
        }
    }
    // Experimental: match the reference implementation, and read back immediately.
    func setPhoneFree(_ id: UUID, enabled: Bool) {
        guard let p = peripherals[id], p.state == .connected, let c = characteristics[id]?[BudProtocol.settings], c.properties.contains(.write) else { return }
        p.writeValue(Data([enabled ? 1 : 0, 0, 0, 0]), for: c, type: .withResponse)
        update(id) { $0.message = "Setting phone-free mode…" }
    }

    // MARK: Storage query (experimental)

    // One explicit query per connection. A timed-out request is never retried on
    // the same connection, avoiding attribution of a late reply to a new request.
    func queryCapacity(_ id: UUID) {
        guard diagnosticBud == nil, let bud = buds.first(where: { $0.id == id }),
              !bud.diagnosticAttempted, let p = peripherals[id], p.state == .connected,
              let c = characteristics[id]?[BudProtocol.controlPoint] else { return }
        guard c.properties.contains(.write), c.properties.contains(.notify) || c.properties.contains(.indicate) else {
            update(id) { $0.diagnosticAttempted = true; $0.diagnosticMessage = "This bud does not offer the permissions needed for the query." }
            return
        }
        diagnosticBud = id
        diagnosticInProgress = true
        diagnosticPhase = .subscribing
        update(id) { $0.diagnosticAttempted = true; $0.capacity = nil; $0.diagnosticMessage = "Preparing query…" }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.diagnosticBud == id else { return }
            self.finishDiagnostic(id, message: "The query got no response. Disconnect and reconnect before trying again.")
        }
        diagnosticTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
        if c.isNotifying { sendCapacityQuery(p, c) } else { p.setNotifyValue(true, for: c) }
    }
    private func sendCapacityQuery(_ p: CBPeripheral, _ c: CBCharacteristic) {
        guard diagnosticBud == p.identifier, diagnosticPhase == .subscribing else { return }
        diagnosticPhase = .awaitingResponse // Set before writing so fast notifications aren't lost.
        update(p.identifier) { $0.diagnosticMessage = "Querying capacity…" }
        p.writeValue(Data([0x01, 0x03]), for: c, type: .withResponse)
    }
    private func finishDiagnostic(_ id: UUID, message: String, capacity: TumbleDeviceProperties? = nil) {
        guard diagnosticBud == id else { return }
        diagnosticTimeout?.cancel(); diagnosticTimeout = nil
        diagnosticBud = nil; diagnosticPhase = nil; diagnosticInProgress = false
        update(id) { $0.diagnosticMessage = message; $0.capacity = capacity }
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        status = central.state == .poweredOn ? "Bluetooth ready" : "Bluetooth unavailable or permission denied (\(central.state.rawValue))"
        addLog(status)
        if central.state != .poweredOn { scanning = false }
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? ""
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let mfrData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let mfr: Int? = (mfrData?.count ?? 0) >= 2 ? Int(mfrData![mfrData!.startIndex]) | (Int(mfrData![mfrData!.startIndex + 1]) << 8) : nil
        consider(p, name: name, services: services, manufacturer: mfr, rssi: RSSI.intValue == 127 ? nil : RSSI.intValue)
    }
    // Recognise buds by name ("Bose" too, as the reference tool does), by the services they
    // advertise, or by Bose's Bluetooth company ID (0x009E) in the advertisement.
    private func consider(_ p: CBPeripheral, name: String, services: [CBUUID], manufacturer: Int?, rssi: Int?) {
        let lower = name.lowercased()
        let looksLikeBuds = ["sleepbud", "drowsy", "bose"].contains(where: { lower.contains($0) })
            || services.contains(where: { BudProtocol.knownServices.contains($0) })
            || manufacturer == 0x009E
        guard looksLikeBuds || showAllDevices else { return }
        peripherals[p.identifier] = p
        if !buds.contains(where: { $0.id == p.identifier }) {
            let tail = String(p.identifier.uuidString.suffix(4))
            let fallback = looksLikeBuds ? "Sleepbuds (unnamed)" : "Unnamed device …" + tail
            var bud = Bud(id: p.identifier, name: name.isEmpty ? fallback : name)
            bud.likely = looksLikeBuds
            bud.rssi = rssi
            buds.append(bud)
            let signal = rssi.map { String($0) + " dBm" } ?? "no signal info"
            let maker = manufacturer.map { String(format: "0x%04x", $0) } ?? "none"
            let flag = looksLikeBuds ? ", LIKELY BUDS" : ""
            addLog("Found \(bud.name) …\(tail) (\(signal), maker \(maker)\(flag))")
        }
    }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        connectTimers[p.identifier]?.cancel(); connectTimers[p.identifier] = nil
        addLog("Connected \(label(p.identifier))")
        update(p.identifier) { $0.connected = true; $0.message = "Connected; discovering services…" }
        p.delegate = self; p.discoverServices(nil)
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        addLog("Connect failed \(label(p.identifier)): \(error?.localizedDescription ?? "unknown")")
        update(p.identifier) { $0.connected = false }
        connectFailed(p.identifier, reason: error?.localizedDescription ?? "failed")
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        let id = p.identifier
        let detail = error.map { ": " + $0.localizedDescription } ?? ""
        addLog("Disconnected \(label(id))\(detail)")
        if diagnosticBud == id { finishDiagnostic(id, message: "Disconnected during the query.") }
        characteristics[id] = nil; pendingAudio[id] = nil; pendingServices[id] = nil
        update(id) { $0.connected = false; $0.diagnosticAttempted = false; $0.diagnosticAvailable = false; $0.message = error?.localizedDescription ?? "Disconnected" }
        // Dropped connection the user didn't ask for: try again.
        if wantConnected.contains(id) && connectTimers[id] == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self = self, self.wantConnected.contains(id), self.peripherals[id]?.state != .connected else { return }
                self.connectAttempts[id] = 0
                self.startConnect(id)
            }
        }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let id = p.identifier
        if let error {
            addLog("Service discovery failed: \(error.localizedDescription)")
            update(id) { $0.message = error.localizedDescription }
            return
        }
        let services = p.services ?? []
        addLog("Services: \(services.map { $0.uuid.uuidString }.joined(separator: ", "))")
        pendingServices[id] = services.count
        if services.isEmpty { finishDiscovery(id); return }
        for service in services { p.discoverCharacteristics(nil, for: service) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let id = p.identifier
        defer {
            pendingServices[id, default: 1] -= 1
            if pendingServices[id, default: 0] <= 0 { finishDiscovery(id) }
        }
        if let error {
            addLog("Characteristic discovery failed: \(error.localizedDescription)")
            update(id) { $0.message = error.localizedDescription }
            return
        }
        for c in service.characteristics ?? [] {
            if service.uuid == BudProtocol.updateService && c.uuid == BudProtocol.controlPoint {
                characteristics[id, default: [:]][c.uuid] = c
                update(id) { $0.diagnosticAvailable = true }
                continue // Never subscribe or send a command until the user requests it.
            }
            guard BudProtocol.readable.contains(c.uuid) else { continue }
            characteristics[id, default: [:]][c.uuid] = c
            if c.uuid == BudProtocol.audio { addLog("Audio characteristic: \(describe(c.properties))") }
            if c.properties.contains(.read) { p.readValue(for: c) }
            if c.properties.contains(.notify) { p.setNotifyValue(true, for: c) }
        }
    }
    private func finishDiscovery(_ id: UUID) {
        guard peripherals[id]?.state == .connected else { return }
        if characteristics[id]?[BudProtocol.audio] != nil {
            update(id) { $0.message = "Ready" }
        } else {
            update(id) { $0.message = "Connected, but no Sleepbuds audio control was found (unsupported firmware, or not a Sleepbuds II)." }
        }
        addLog("Discovery finished for \(label(id))")
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard c.uuid == BudProtocol.controlPoint, diagnosticBud == p.identifier, diagnosticPhase == .subscribing else { return }
        if let error { finishDiagnostic(p.identifier, message: "Could not prepare the query: \(error.localizedDescription)"); return }
        guard c.isNotifying else { finishDiagnostic(p.identifier, message: "Could not enable notifications."); return }
        sendCapacityQuery(p, c)
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        if c.uuid == BudProtocol.controlPoint {
            guard diagnosticBud == p.identifier, diagnosticPhase == .awaitingResponse else { return }
            if let error { finishDiagnostic(p.identifier, message: "Error receiving the response: \(error.localizedDescription)"); return }
            guard let data = c.value else { return }
            let bytes = [UInt8](data)
            // Ignore unrelated notifications, not a response to this command.
            guard bytes.count < 3 || (bytes[1] == 0x01 && bytes[2] == 0x03) else { return }
            do {
                let properties = try TumbleDeviceProperties.decode(data)
                finishDiagnostic(p.identifier, message: "Response received; interpretation is experimental.", capacity: properties)
            } catch {
                finishDiagnostic(p.identifier, message: "Unrecognised response: \(String(describing: error))")
            }
            return
        }
        if let error { update(p.identifier) { $0.message = "Read: \(error.localizedDescription)" }; return }
        guard let data = c.value else { return }
        if c.uuid == BudProtocol.audio || c.uuid == BudProtocol.sounds { addLog("Read \(label(p.identifier)) \(c.uuid.uuidString.prefix(4)): \(hex(data))") }
        update(p.identifier) { bud in
            switch c.uuid {
            case BudProtocol.battery: bud.battery = data.first.map(Int.init)
            case BudProtocol.firmware: bud.firmware = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) ?? "—"
            case BudProtocol.serial: bud.serial = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters) ?? "—"
            case BudProtocol.sounds: bud.sounds = BudProtocol.soundIDs(data)
            case BudProtocol.audio: bud.audio = data
            case BudProtocol.settings: bud.settings = data; if bud.battery == nil, data.count > 1 { bud.battery = Int(data[data.startIndex + 1]) }
            default: break
            }
        }
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        let id = p.identifier
        if c.uuid == BudProtocol.controlPoint {
            if diagnosticBud == id, diagnosticPhase == .awaitingResponse, let error {
                finishDiagnostic(id, message: "Could not send the query: \(error.localizedDescription)")
            }
            return // A successful BLE write is not the device's query response.
        }
        // A rejected write-with-response is how one of the buds says "use write-without-response".
        if c.uuid == BudProtocol.audio, let data = pendingAudio.removeValue(forKey: id), let error {
            addLog("Write rejected on \(label(id)) (\(error.localizedDescription)); retrying without response")
            p.writeValue(data, for: c, type: .withoutResponse)
            update(id) { $0.message = "Sent without response; check the sound" }
            if c.properties.contains(.read) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { p.readValue(for: c) }
            }
            return
        }
        pendingAudio[id] = nil
        update(id) { $0.message = error.map { "Write: \($0.localizedDescription)" } ?? "Write confirmed; checking state" }
        if error == nil, c.properties.contains(.read) { p.readValue(for: c) }
    }
}
