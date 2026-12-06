import CoreBluetooth
import Foundation

enum PrinterError: LocalizedError {
    case bluetoothOff, bluetoothDenied, bluetoothUnavailable
    case notFound, connectionFailed, disconnected
    case coverOpen, noPaper, busy

    var errorDescription: String? {
        switch self {
        case .bluetoothOff: return "Le Bluetooth est désactivé."
        case .bluetoothDenied: return "C80 Print n'a pas accès au Bluetooth. Autorise-le dans Réglages > C80 Print."
        case .bluetoothUnavailable: return "Bluetooth indisponible sur cet appareil."
        case .notFound: return "Imprimante introuvable. Vérifie qu'elle est allumée et que l'app du fabricant n'y est pas connectée."
        case .connectionFailed: return "Connexion à l'imprimante impossible."
        case .disconnected: return "L'imprimante s'est déconnectée."
        case .coverOpen: return "Le capot de l'imprimante est ouvert."
        case .noPaper: return "Plus de papier dans l'imprimante."
        case .busy: return "L'imprimante est occupée, réessaie dans un instant."
        }
    }
}

/// BLE client for the C80 and its siblings (`PrinterModel`). Data goes to FF02, replies come on FF01 and FF03 grants one credit per packet.
@MainActor
final class C80Printer: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle
        case connecting
        case printing(page: Int, of: Int, progress: Double)
        case finishing
        case done
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var printerName: String?
    @Published private(set) var battery: Int?

    private static let service = CBUUID(string: "FF00")
    private static let replyUUID = CBUUID(string: "FF01")
    private static let dataUUID = CBUUID(string: "FF02")
    private static let creditUUID = CBUUID(string: "FF03")
    private static let savedIDKey = "printerIdentifier"
    private static let savedModelKey = "printerModel"

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var model = PrinterModel.c80
    private var dataChar: CBCharacteristic?
    private var credits = 0
    private var packetSize = 20
    private var pushedError: PrinterError?

    private var stateWaiter: CheckedContinuation<Void, Error>?
    private var scanWaiter: CheckedContinuation<CBPeripheral, Error>?
    private var connectWaiter: CheckedContinuation<Void, Error>?
    private var subscribeWaiter: CheckedContinuation<Void, Error>?
    private var pendingSubscriptions = 0
    private var creditWaiter: CheckedContinuation<Bool, Never>?
    private var readyWaiter: CheckedContinuation<Void, Never>?
    private var ackWaiter: CheckedContinuation<Void, Error>?
    private var replyWaiter: (match: ([UInt8]) -> Bool, cont: CheckedContinuation<[UInt8]?, Never>)?

    var isBusy: Bool {
        switch phase {
        case .connecting, .printing, .finishing: return true
        default: return false
        }
    }

    func print(_ pages: [RasterPage], darkness: Darkness) async {
        guard !isBusy, !pages.isEmpty else { return }
        phase = .connecting
        pushedError = nil
        do {
            try await connect()
            try await waitUntilReady()
            battery = await query(C80Job.batteryQuery) { $0.count == 2 && $0[0] == 0 }.map { Int($0[1]) }

            for (index, page) in pages.enumerated() {
                phase = .printing(page: index + 1, of: pages.count, progress: 0)
                try await send(C80Job.bytes(for: page, darkness: darkness, model: model)) { [weak self] p in
                    self?.phase = .printing(page: index + 1, of: pages.count, progress: p)
                }
            }

            phase = .finishing
            try await waitUntilPrinted()
            phase = .done
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        disconnect()
    }

    func disconnect() {
        if let peripheral, let central { central.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        dataChar = nil
    }

    // MARK: Connection

    private func connect() async throws {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) }
        guard let central else { return }
        if central.state != .poweredOn {
            try await withTimeout(5, error: PrinterError.bluetoothUnavailable, slot: \.stateWaiter) {}
        }

        if let known = savedPeripheral(central) {
            do {
                try await open(known, central: central, connectTimeout: 4)
                return
            } catch PrinterError.connectionFailed {
                // Saved printer off or out of range: look for any printer that is on.
                disconnect()
            }
        }
        try await open(try await scan(central), central: central, connectTimeout: 10)
    }

    private func open(_ target: CBPeripheral, central: CBCentralManager, connectTimeout: Double) async throws {
        peripheral = target
        target.delegate = self
        printerName = target.name

        try await withTimeout(connectTimeout, error: PrinterError.connectionFailed, slot: \.connectWaiter) {
            central.connect(target)
        } cancel: {
            central.cancelPeripheralConnection(target)
        }
        UserDefaults.standard.set(target.identifier.uuidString, forKey: Self.savedIDKey)
        UserDefaults.standard.set(model.id, forKey: Self.savedModelKey)

        credits = 0
        packetSize = 244
        try await withTimeout(10, error: PrinterError.connectionFailed, slot: \.subscribeWaiter) {
            target.discoverServices([Self.service])
        }

        // Writes larger than what FF03 announced would be split by the bridge and break the credit count.
        packetSize = min(packetSize, target.maximumWriteValueLength(for: .withoutResponse))
    }

    private func savedPeripheral(_ central: CBCentralManager) -> CBPeripheral? {
        guard let saved = UserDefaults.standard.string(forKey: Self.savedIDKey).flatMap(UUID.init(uuidString:)),
              let known = central.retrievePeripherals(withIdentifiers: [saved]).first
        else { return nil }
        // A retrieved peripheral may have no name yet; installs from before PrinterModel saved no model: C80.
        model = PrinterModel.withID(UserDefaults.standard.string(forKey: Self.savedModelKey))
            ?? known.name.flatMap(PrinterModel.matching(name:)) ?? .c80
        return known
    }

    private func scan(_ central: CBCentralManager) async throws -> CBPeripheral {
        try await withTimeout(12, error: PrinterError.notFound, slot: \.scanWaiter) {
            // No service filter: the C80 advertises 18F0, but what the other models advertise is unknown.
            // didDiscover keeps only names matching a PrinterModel.
            central.scanForPeripherals(withServices: nil)
        } cancel: {
            central.stopScan()
        }
    }

    // MARK: Status

    private func waitUntilReady() async throws {
        for _ in 0..<20 {
            guard let status = await query(C80Job.statusQuery, match: { $0.count == 1 })?.first else { return }
            if status & 0x02 != 0 { throw PrinterError.coverOpen }
            if status & 0x04 != 0 { throw PrinterError.noPaper }
            if status & 0x01 == 0 { return }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw PrinterError.busy
    }

    private func waitUntilPrinted() async throws {
        for _ in 0..<90 {
            if let err = pushedError { throw err }
            let status = await query(C80Job.statusQuery, match: { $0.count == 1 })?.first
            if let status {
                if status & 0x02 != 0 { throw PrinterError.coverOpen }
                if status & 0x04 != 0 { throw PrinterError.noPaper }
                if status & 0x01 == 0 { return }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Sends a short command and waits for the first FF01 notification accepted by `match`.
    private func query(_ command: [UInt8], match: @escaping ([UInt8]) -> Bool) async -> [UInt8]? {
        guard let peripheral, let dataChar, peripheral.state == .connected else { return nil }
        return await withCheckedContinuation { cont in
            replyWaiter = (match, cont)
            peripheral.writeValue(Data(command), for: dataChar, type: .withoutResponse)
            credits -= 1
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if let waiter = self.replyWaiter {
                    self.replyWaiter = nil
                    waiter.cont.resume(returning: nil)
                }
            }
        }
    }

    // MARK: Sending with credits

    private func send(_ data: Data, progress: (Double) -> Void) async throws {
        guard let peripheral, let dataChar else { throw PrinterError.disconnected }
        var offset = 0
        var lastReported = -1
        while offset < data.count {
            if let err = pushedError { throw err }
            guard peripheral.state == .connected else { throw PrinterError.disconnected }

            let chunk = data.subdata(in: offset..<min(offset + packetSize, data.count))
            if await takeCredit() {
                if !peripheral.canSendWriteWithoutResponse {
                    await withCheckedContinuation { cont in readyWaiter = cont }
                }
                peripheral.writeValue(chunk, for: dataChar, type: .withoutResponse)
            } else {
                // No credit for 2 s: fall back to one acknowledged write, as the A80 bridge does.
                try await withTimeout(5, error: PrinterError.disconnected, slot: \.ackWaiter) {
                    peripheral.writeValue(chunk, for: dataChar, type: .withResponse)
                }
            }
            offset += chunk.count

            let percent = offset * 100 / data.count
            if percent != lastReported {
                lastReported = percent
                progress(Double(offset) / Double(data.count))
            }
        }
    }

    private func takeCredit() async -> Bool {
        if credits <= 0 {
            let granted = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                creditWaiter = cont
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if let waiter = self.creditWaiter {
                        self.creditWaiter = nil
                        waiter.resume(returning: false)
                    }
                }
            }
            if !granted { return false }
        }
        credits -= 1
        return true
    }

    // MARK: Helpers

    /// Stores the continuation in `slot`; whoever takes it out of the slot first (delegate or timer) resumes it.
    private func withTimeout<T>(_ seconds: Double, error: Error,
                                slot: ReferenceWritableKeyPath<C80Printer, CheckedContinuation<T, Error>?>,
                                start: () -> Void,
                                cancel: @escaping () -> Void = {}) async throws -> T {
        let timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let cont = self[keyPath: slot] else { return }
            self[keyPath: slot] = nil
            cancel()
            cont.resume(throwing: error)
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            self[keyPath: slot] = cont
            start()
        }
    }

    private func failAll(_ error: Error) {
        stateWaiter.take()?.resume(throwing: error)
        scanWaiter.take()?.resume(throwing: error)
        connectWaiter.take()?.resume(throwing: error)
        subscribeWaiter.take()?.resume(throwing: error)
        ackWaiter.take()?.resume(throwing: error)
        creditWaiter.take()?.resume(returning: false)
        readyWaiter.take()?.resume()
        if let waiter = replyWaiter {
            replyWaiter = nil
            waiter.cont.resume(returning: nil)
        }
    }
}

private extension Optional {
    mutating func take() -> Wrapped? {
        defer { self = nil }
        return self
    }
}

// MARK: - CoreBluetooth delegates (callbacks arrive on the main queue)

extension C80Printer: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn: stateWaiter.take()?.resume()
            case .poweredOff: stateWaiter.take()?.resume(throwing: PrinterError.bluetoothOff)
            case .unauthorized: stateWaiter.take()?.resume(throwing: PrinterError.bluetoothDenied)
            case .unsupported: stateWaiter.take()?.resume(throwing: PrinterError.bluetoothUnavailable)
            default: break
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        MainActor.assumeIsolated {
            guard let found = PrinterModel.matching(name: name), let waiter = scanWaiter.take() else { return }
            model = found
            central.stopScan()
            waiter.resume(returning: peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated { connectWaiter.take()?.resume() }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated { connectWaiter.take()?.resume(throwing: PrinterError.connectionFailed) }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            if self.peripheral === peripheral { failAll(PrinterError.disconnected) }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
                subscribeWaiter.take()?.resume(throwing: PrinterError.connectionFailed)
                return
            }
            peripheral.discoverCharacteristics([Self.replyUUID, Self.dataUUID, Self.creditUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        MainActor.assumeIsolated {
            let chars = service.characteristics ?? []
            guard let data = chars.first(where: { $0.uuid == Self.dataUUID }),
                  let reply = chars.first(where: { $0.uuid == Self.replyUUID }),
                  let credit = chars.first(where: { $0.uuid == Self.creditUUID })
            else {
                subscribeWaiter.take()?.resume(throwing: PrinterError.connectionFailed)
                return
            }
            dataChar = data
            pendingSubscriptions = 2
            peripheral.setNotifyValue(true, for: reply)
            peripheral.setNotifyValue(true, for: credit)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            if error != nil {
                subscribeWaiter.take()?.resume(throwing: PrinterError.connectionFailed)
                return
            }
            pendingSubscriptions -= 1
            if pendingSubscriptions == 0 {
                // Give FF03 a moment to announce its packet size and initial credits.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    self.subscribeWaiter.take()?.resume()
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        let bytes = [UInt8](characteristic.value ?? Data())
        let uuid = characteristic.uuid
        MainActor.assumeIsolated {
            if uuid == Self.creditUUID {
                if bytes.count >= 2, bytes[0] == 0x01 {
                    credits += Int(bytes[1])
                    creditWaiter.take()?.resume(returning: true)
                } else if bytes.count >= 3, bytes[0] == 0x02 {
                    packetSize = Int(bytes[1]) | Int(bytes[2]) << 8
                }
                return
            }
            guard uuid == Self.replyUUID else { return }
            if bytes.count == 2, bytes[0] == 0xFF {
                // Pushed events: 01 = paper out, 02 = cover open.
                if bytes[1] == 0x01 { pushedError = .noPaper }
                if bytes[1] == 0x02 { pushedError = .coverOpen }
                return
            }
            if let waiter = replyWaiter, waiter.match(bytes) {
                replyWaiter = nil
                waiter.cont.resume(returning: bytes)
            }
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        MainActor.assumeIsolated { readyWaiter.take()?.resume() }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        MainActor.assumeIsolated {
            if let error { ackWaiter.take()?.resume(throwing: error) } else { ackWaiter.take()?.resume() }
        }
    }
}
