import CoreBluetooth
import Foundation

/// The GATT service. The Mac is the peripheral, the phone the central.
enum BLE {
    static let service = CBUUID(string: "6E2A0001-7C1B-4F7E-9B0E-52A6D3C1A9F4")
    static let name = CBUUID(string: "6E2A0002-7C1B-4F7E-9B0E-52A6D3C1A9F4")
    static let toMac = CBUUID(string: "6E2A0003-7C1B-4F7E-9B0E-52A6D3C1A9F4")
    static let toPhone = CBUUID(string: "6E2A0004-7C1B-4F7E-9B0E-52A6D3C1A9F4")
    /// A GATT value is never longer than this, whatever the connection allows.
    static let maxValue = 512
}

/// Mac side. Hands the server one link per subscribed phone.
final class BLEPeripheral: NSObject, CBPeripheralManagerDelegate {
    private let macName: String
    private var manager: CBPeripheralManager!
    private var toPhone: CBMutableCharacteristic?
    private var links: [UUID: ChunkedLink] = [:]
    private let accept: (ChunkedLink) -> Void

    init(macName: String, queue: DispatchQueue, accept: @escaping (ChunkedLink) -> Void) {
        self.macName = macName
        self.accept = accept
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: queue)
    }

    func stop() {
        links.values.forEach { $0.finish(nil) }
        links = [:]
        if manager.state == .poweredOn { manager.stopAdvertising(); manager.removeAllServices() }
        manager.delegate = nil
    }

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        guard p.state == .poweredOn else {
            links.values.forEach { $0.finish(nil) }
            links = [:]
            return
        }
        let out = CBMutableCharacteristic(type: BLE.toPhone, properties: .notify, value: nil, permissions: .readable)
        let service = CBMutableService(type: BLE.service, primary: true)
        service.characteristics = [
            CBMutableCharacteristic(type: BLE.name, properties: .read, value: Data(macName.utf8), permissions: .readable),
            CBMutableCharacteristic(type: BLE.toMac, properties: .write, value: nil, permissions: .writeable),
            out,
        ]
        toPhone = out
        p.removeAllServices()
        p.add(service)
    }

    func peripheralManager(_ p: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil else { return }
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [BLE.service], CBAdvertisementDataLocalNameKey: macName])
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didSubscribeTo c: CBCharacteristic) {
        let id = central.identifier
        links[id]?.finish(nil)
        let link = ChunkedLink()
        link.maxChunk = { min(BLE.maxValue, central.maximumUpdateValueLength) }
        link.write = { [weak self] data in
            guard let self, let out = self.toPhone else { return false }
            return self.manager.updateValue(data, for: out, onSubscribedCentrals: [central])
        }
        link.disconnect = { [weak self, weak link] in
            if self?.links[id] === link { self?.links[id] = nil }
        }
        links[id] = link
        accept(link)
        link.ready()
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom c: CBCharacteristic) {
        links[central.identifier]?.finish(nil)
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        p.respond(to: first, withResult: .success)
        for r in requests where r.characteristic.uuid == BLE.toMac {
            if let v = r.value { links[r.central.identifier]?.received(v) }
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers p: CBPeripheralManager) {
        links.values.forEach { $0.pump() }
    }
}

/// Phone side: finds Macs and opens a link to one.
final class BLECentral: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var manager: CBCentralManager!
    private var found: [UUID: (peripheral: CBPeripheral, name: String, seen: Date)] = [:]
    private var link: ChunkedLink?
    private var active: CBPeripheral?
    private var toMac: CBCharacteristic?
    private var toPhone: CBCharacteristic?
    private var writing = false
    /// `active` is still closing its last connection, so its callbacks belong to that one.
    private var closingLast = false
    private var sweep: DispatchSourceTimer?
    /// Called on the queue with the Macs in range: identifier and advertised name.
    var onFound: (([UUID: String]) -> Void)?

    init(queue: DispatchQueue) {
        super.init()
        manager = CBCentralManager(delegate: self, queue: queue)
        // Macs that stop advertising are forgotten.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let before = self.found.count
            self.found = self.found.filter { Date().timeIntervalSince($0.value.seen) < 15 || $0.value.peripheral === self.active }
            if self.found.count != before { self.report() }
        }
        t.resume()
        sweep = t
    }

    private func report() { onFound?(found.mapValues(\.name)) }

    private func scan() {
        guard manager.state == .poweredOn else { return }
        // Duplicates on, so a Mac that is still there keeps being seen.
        manager.scanForPeripherals(withServices: [BLE.service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func restart() {
        if manager.state == .poweredOn { manager.stopScan(); scan() }
    }

    func open(_ id: UUID) -> ChunkedLink? {
        guard manager.state == .poweredOn, let p = found[id]?.peripheral else { return nil }
        link?.finish(nil)
        let l = ChunkedLink()
        // The limit for writes with a response is 512 even when a packet holds less. A longer write is then cut up
        // and reaches the Mac as several requests, which would look like missing chunks. The other limit is one packet.
        l.maxChunk = { [weak p] in min(BLE.maxValue, p?.maximumWriteValueLength(for: .withoutResponse) ?? 20) }
        l.write = { [weak self, weak l] data in
            guard let self, self.link === l, let p = self.active, let c = self.toMac, !self.writing else { return false }
            self.writing = true
            p.writeValue(data, for: c, type: .withResponse)
            return true
        }
        l.disconnect = { [weak self, weak l] in
            guard let self, self.link === l else { return }
            self.link = nil
            self.toMac = nil; self.toPhone = nil; self.writing = false
            if let p = self.active, self.manager.state == .poweredOn { self.manager.cancelPeripheralConnection(p) }
            self.active = nil
        }
        link = l
        active = p
        p.delegate = self
        closingLast = p.state != .disconnected
        if !closingLast { manager.connect(p) }
        return l
    }

    func stop() {
        link?.finish(nil)
        if manager.state == .poweredOn { manager.stopScan() }
        manager.delegate = nil
    }

    private func isCurrent(_ p: CBPeripheral) -> Bool { p === active && !closingLast }

    // MARK: central

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { scan() } else {
            link?.finish(MirrorError.protocolViolation)
            found = [:]
            report()
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        // The name comes in a separate packet, so some reports lack it.
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? found[p.identifier]?.name ?? p.name ?? "Mac"
        let isNew = found[p.identifier]?.name != name
        found[p.identifier] = (p, name, Date())
        if isNew { report() }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        if isCurrent(p) { p.discoverServices([BLE.service]) }
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        if isCurrent(p) { link?.finish(error ?? MirrorError.protocolViolation) }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard p === active else { return }
        if closingLast { closingLast = false; c.connect(p) } else { link?.finish(error) }
    }

    // MARK: peripheral

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(p) else { return }
        guard let s = p.services?.first(where: { $0.uuid == BLE.service }) else { link?.finish(MirrorError.protocolViolation); return }
        p.discoverCharacteristics([BLE.name, BLE.toMac, BLE.toPhone], for: s)
    }

    /// The Mac app quit or restarted its service while the radio connection stayed up.
    func peripheral(_ p: CBPeripheral, didModifyServices invalidated: [CBService]) {
        guard isCurrent(p), invalidated.contains(where: { $0.uuid == BLE.service }) else { return }
        if toMac == nil { p.discoverServices([BLE.service]) } else { link?.finish(MirrorError.protocolViolation) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard isCurrent(p) else { return }
        let all = s.characteristics ?? []
        toMac = all.first { $0.uuid == BLE.toMac }
        toPhone = all.first { $0.uuid == BLE.toPhone }
        guard toMac != nil, toPhone != nil, let name = all.first(where: { $0.uuid == BLE.name }) else {
            link?.finish(MirrorError.protocolViolation); return
        }
        p.readValue(for: name)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        guard isCurrent(p), let v = c.value else { return }
        if c.uuid == BLE.name {
            link?.peerName = String(data: v, encoding: .utf8)
            if let out = toPhone { p.setNotifyValue(true, for: out) }
        } else if c.uuid == BLE.toPhone {
            link?.received(v)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard isCurrent(p) else { return }
        if let error { link?.finish(error) } else if c.isNotifying { link?.ready() }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard isCurrent(p) else { return }
        writing = false
        if let error { link?.finish(error) } else { link?.pump() }
    }
}
