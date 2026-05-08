import Foundation
import CoreBluetooth
import Combine
import os.log

private let pcLog = Logger(subsystem: "com.jasonbrashear.xoome", category: "pendant")

@MainActor
final class PendantClient: NSObject, ObservableObject {
    enum State: String { case off, unauthorized, scanning, connecting, connected, disconnected }

    @Published var state: State = .off
    @Published var rssi: Int? = nil
    @Published var batteryPercent: Int? = nil
    @Published var lastEvent: String = ""

    /// Stream of fully-reassembled inner application-protobuf payloads
    /// from RX. Subscribers parse these per-mode (real-time vs storage).
    var onRxPayload: ((Data) -> Void)?

    /// Fired right after we discover characteristics and complete the
    /// initial TimeSync, signaling controllers that they may now write
    /// EnableDataStream / GetDeviceStatus / etc.
    var onSessionReady: ((CBPeripheral, CBCharacteristic) -> Void)?

    private var central: CBCentralManager?
    private var pendant: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var txChar: CBCharacteristic?
    private var batteryChar: CBCharacteristic?

    private let reassembler = OuterReassembler()
    private(set) var isEnabled: Bool = false

    override init() {
        super.init()
        // Defer CBCentralManager creation until enable() is called. Without
        // this, the BLE permission prompt fires for users who never wanted
        // pendant integration.
    }

    /// Enable pendant integration: instantiates CBCentralManager (which
    /// triggers the macOS BLE permission prompt on first call) and starts
    /// scanning. Idempotent.
    func enable() {
        guard !isEnabled else { return }
        isEnabled = true
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else if central?.state == .poweredOn {
            startScan()
        }
        log("pendant enabled")
    }

    /// Disable pendant integration: disconnect, stop scanning, mark off.
    /// We keep the CBCentralManager alive (can't really destroy it without
    /// re-prompting permission) but stop using it.
    func disable() {
        guard isEnabled else { return }
        isEnabled = false
        central?.stopScan()
        if let p = pendant {
            central?.cancelPeripheralConnection(p)
        }
        pendant = nil
        rxChar = nil
        txChar = nil
        batteryChar = nil
        state = .off
        rssi = nil
        batteryPercent = nil
        log("pendant disabled")
    }

    /// Send any encoded message to TX. Intended for SyncController.
    func writeTX(_ data: Data) {
        guard let peripheral = pendant, let tx = txChar else {
            log("writeTX: no TX char yet (state=\(state.rawValue))")
            return
        }
        guard peripheral.state == .connected else {
            log("writeTX: peripheral not connected (cb_state=\(peripheral.state.rawValue))")
            return
        }
        guard isEnabled else {
            log("writeTX: pendant disabled in settings")
            return
        }
        peripheral.writeValue(data, for: tx, type: .withResponse)
    }

    /// True iff we're actively connected with characteristics discovered.
    var isReady: Bool {
        return pendant != nil && txChar != nil && rxChar != nil && state == .connected
    }

    func startScan() {
        guard isEnabled else { return }
        guard let central, central.state == .poweredOn else {
            log("BLE not ready: \(central?.state.rawValue ?? -1)"); return
        }
        state = .scanning
        log("scanning for \(PendantUUIDs.advertisedName)…")
        central.scanForPeripherals(withServices: [PendantUUIDs.service], options: nil)
    }

    func disconnect() {
        if let p = pendant { central?.cancelPeripheralConnection(p) }
    }

    private func log(_ msg: String) {
        pcLog.info("\(msg, privacy: .public)")
        lastEvent = msg
    }
}

extension PendantClient: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            switch central.state {
            case .poweredOn:
                self.log("BLE powered on")
                self.startScan()
            case .unauthorized:
                self.state = .unauthorized
                self.log("BLE unauthorized — grant permission in System Settings → Privacy & Security → Bluetooth")
            case .poweredOff: self.state = .off; self.log("BLE off")
            case .resetting:  self.log("BLE resetting")
            case .unsupported: self.log("BLE unsupported on this Mac")
            case .unknown:    self.log("BLE state unknown")
            @unknown default: self.log("BLE state @unknown")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any],
                                    rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "?"
        Task { @MainActor in
            self.log("discovered \(name) (\(peripheral.identifier)) rssi=\(RSSI)")
            // Match either by service UUID (we already filter in scan) or by advertised name as a safety net.
            if name == PendantUUIDs.advertisedName || self.pendant == nil {
                self.pendant = peripheral
                peripheral.delegate = self
                self.state = .connecting
                self.rssi = RSSI.intValue
                central.stopScan()
                central.connect(peripheral, options: nil)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.state = .connected
            self.log("connected, discovering services…")
            peripheral.discoverServices([PendantUUIDs.service, PendantUUIDs.batteryService])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.log("connect failed: \(error?.localizedDescription ?? "nil") — rescanning in 2s")
            self.state = .disconnected
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self.state == .disconnected, self.isEnabled, self.central?.state == .poweredOn {
                self.startScan()
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.log("disconnected: \(error?.localizedDescription ?? "ok") — rescanning in 2s")
            self.state = .disconnected
            self.pendant = nil; self.rxChar = nil; self.txChar = nil; self.batteryChar = nil
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self.state == .disconnected, self.isEnabled, self.central?.state == .poweredOn {
                self.startScan()
            }
        }
    }
}

extension PendantClient: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        Task { @MainActor in
            self.log("services: \(services.map { $0.uuid.uuidString }.joined(separator: ", "))")
            for s in services {
                peripheral.discoverCharacteristics(nil, for: s)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        Task { @MainActor in
            for c in chars {
                self.log("  char \(service.uuid.uuidString)/\(c.uuid.uuidString) props=\(c.properties.rawValue)")
                switch c.uuid {
                case PendantUUIDs.rx:
                    self.rxChar = c
                    peripheral.setNotifyValue(true, for: c)
                case PendantUUIDs.tx:
                    self.txChar = c
                    // Writing to TX triggers LE Secure Connections pairing on
                    // first connect (the char requires encryption). On every
                    // connect, the Limitless app sends SetCurrentTime (tag 6)
                    // to align the pendant's RTC.
                    let payload = PendantWire.encodeTimeSync()
                    peripheral.writeValue(payload, for: c, type: .withResponse)
                    self.log("→ TimeSync (\(payload.count) B)")
                    // Hand off to controllers (sync controller writes
                    // EnableDataStream after this point).
                    self.onSessionReady?(peripheral, c)
                case PendantUUIDs.batteryLevel:
                    self.batteryChar = c
                    peripheral.readValue(for: c)
                    peripheral.setNotifyValue(true, for: c)
                default: break
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        Task { @MainActor in
            switch characteristic.uuid {
            case PendantUUIDs.batteryLevel:
                if let b = data.first { self.batteryPercent = Int(b); self.log("battery \(b)%") }
            case PendantUUIDs.rx:
                self.handleRxFragment(data)
            default:
                self.log("update \(characteristic.uuid.uuidString) \(data.count) B")
            }
        }
    }

    private func handleRxFragment(_ data: Data) {
        guard let frag = PendantWire.parseOuterFragment(data) else {
            log("rx \(data.count) B (unparseable outer)")
            return
        }
        if let assembled = reassembler.feed(frag) {
            onRxPayload?(assembled)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            self.log("notify \(characteristic.uuid.uuidString) on=\(characteristic.isNotifying) err=\(error?.localizedDescription ?? "nil")")
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        Task { @MainActor in
            if let error {
                self.log("write \(characteristic.uuid.uuidString) failed: \(error.localizedDescription)")
            } else {
                self.log("write \(characteristic.uuid.uuidString) ok")
            }
        }
    }
}
