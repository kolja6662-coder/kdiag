import UIKit
import WebKit
import CoreBluetooth

/// Родной Bluetooth айфона для страницы (через native.js) + «Поделиться» и копирование.
final class NativeBridge: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private weak var webView: WKWebView?
    private weak var host: WebViewController?

    private var central: CBCentralManager?
    private var readyQueue: [(id: Int, run: () -> Void)] = []

    private var known: [String: CBPeripheral] = [:]          // id адаптера -> адаптер
    private var names: [String: String] = [:]
    private var servicesFound: Set<String> = []
    private var live: Set<String> = []                        // подключённые сейчас

    private var connectWaiters: [String: [Int]] = [:]        // "адаптер"
    private var serviceWaiters: [String: [Int]] = [:]        // "адаптер"
    private var charWaiters: [String: [Int]] = [:]           // "адаптер|сервис"
    private var notifyWaiters: [String: [Int]] = [:]         // "адаптер|сервис|канал"
    private var writeWaiters: [String: [Int]] = [:]
    private var readWaiters: [String: [Int]] = [:]

    private var picker: DevicePickerController?
    private var pickerRequest: Int?

    /// Сервисы популярных BLE-адаптеров ELM327 — такие показываем, даже если у них нет имени.
    private static let obdServices: Set<String> = [
        "0000fff0-0000-1000-8000-00805f9b34fb",
        "0000ffe0-0000-1000-8000-00805f9b34fb",
        "000018f0-0000-1000-8000-00805f9b34fb",
        "e7810a71-73ae-499d-8c15-faa9aef0c3f2",
    ]

    init(webView: WKWebView, host: WebViewController) {
        self.webView = webView
        self.host = host
        super.init()
    }

    // MARK: - Сообщения со страницы

    func handle(_ messageBody: Any) {
        guard let body = messageBody as? [String: Any], let cmd = body["cmd"] as? String else { return }
        let id = (body["id"] as? NSNumber)?.intValue ?? 0
        let dev = body["device"] as? String ?? ""
        let svc = body["service"] as? String ?? ""
        let chr = body["char"] as? String ?? ""

        switch cmd {
        case "requestDevice":
            whenReady(id) { self.showPicker(id) }
        case "connect":
            whenReady(id) { self.connect(id, dev) }
        case "disconnect":
            if let p = known[dev] { central?.cancelPeripheralConnection(p) }
            resolve(id, nil)
        case "services":
            discoverServices(id, dev)
        case "chars":
            discoverChars(id, dev, svc)
        case "notify":
            let on = (body["on"] as? NSNumber)?.boolValue ?? true
            setNotify(id, dev, svc, chr, on)
        case "read":
            read(id, dev, svc, chr)
        case "write":
            let mode = body["mode"] as? String ?? "auto"
            let data = Data(base64Encoded: body["data"] as? String ?? "") ?? Data()
            write(id, dev, svc, chr, data, mode)
        case "share":
            share(id, body)
        case "clip":
            UIPasteboard.general.string = body["text"] as? String ?? ""
            resolve(id, nil)
        default:
            reject(id, "NotSupportedError", "Неизвестная команда: \(cmd)")
        }
    }

    // MARK: - Ответы странице

    private func js(_ code: String) {
        webView?.evaluateJavaScript(code, completionHandler: nil)
    }

    private func json(_ value: Any?) -> String {
        guard let value = value,
              let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let s = String(data: data, encoding: .utf8) else { return "null" }
        return String(s.dropFirst().dropLast())
    }

    private func resolve(_ id: Int, _ value: Any?) {
        js("window.__knative&&window.__knative._done(\(id),true,\(json(value)))")
    }

    private func reject(_ id: Int, _ name: String, _ message: String) {
        js("window.__knative&&window.__knative._done(\(id),false,\(json(["name": name, "message": message])))")
    }

    // MARK: - Bluetooth: включён ли

    private func whenReady(_ id: Int, _ run: @escaping () -> Void) {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil,
                                       options: [CBCentralManagerOptionShowPowerAlertKey: true])
        }
        guard let c = central else { return }
        switch c.state {
        case .poweredOn: run()
        case .unknown, .resetting: readyQueue.append((id: id, run: run))
        default: reject(id, "NetworkError", stateMessage(c.state))
        }
    }

    private func stateMessage(_ s: CBManagerState) -> String {
        switch s {
        case .poweredOff: return "Bluetooth выключен. Включи его в Пункте управления и нажми «Подключить» ещё раз."
        case .unauthorized: return "Нет разрешения на Bluetooth. Включи: Настройки → K-Диагност → Bluetooth."
        case .unsupported: return "Этот телефон не поддерживает Bluetooth LE."
        default: return "Bluetooth пока не готов. Попробуй ещё раз."
        }
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        switch c.state {
        case .poweredOn:
            let q = readyQueue; readyQueue = []
            q.forEach { $0.run() }
        case .unknown, .resetting:
            break
        default:
            let q = readyQueue; readyQueue = []
            q.forEach { reject($0.id, "NetworkError", stateMessage(c.state)) }
            for dev in connectWaiters.keys { failDevice(dev, "Bluetooth выключился") }
            for dev in live { lost(dev) }
        }
    }

    // MARK: - Выбор адаптера

    private func showPicker(_ id: Int) {
        guard let c = central, let host = host else { reject(id, "NetworkError", "Bluetooth не готов"); return }
        if pickerRequest != nil { reject(id, "InvalidStateError", "Окно выбора адаптера уже открыто"); return }

        let pk = DevicePickerController(style: .insetGrouped)
        pk.onDone = { [weak self] p in
            guard let self = self else { return }
            self.central?.stopScan()
            self.picker = nil
            self.pickerRequest = nil
            if let p = p {
                let key = p.identifier.uuidString
                self.known[key] = p
                self.resolve(id, ["id": key, "name": self.names[key] ?? p.name ?? "ELM327"])
            } else {
                self.reject(id, "NotFoundError", "User cancelled the requestDevice() chooser.")
            }
        }
        picker = pk
        pickerRequest = id

        let nav = UINavigationController(rootViewController: pk)
        nav.presentationController?.delegate = pk
        host.topPresenter().present(nav, animated: true)
        c.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let pk = picker else { return }
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let looksObd = uuids.contains { NativeBridge.obdServices.contains(NativeBridge.full($0)) }
        let name = (advName?.isEmpty == false ? advName : nil)
            ?? (p.name?.isEmpty == false ? p.name : nil)
            ?? (looksObd ? "Адаптер OBD (без имени)" : nil)
        guard let shown = name else { return }
        names[p.identifier.uuidString] = shown
        pk.add(p, name: shown, rssi: RSSI.intValue, likelyObd: looksObd)
    }

    // MARK: - Подключение

    private func peripheral(_ dev: String) -> CBPeripheral? {
        if let p = known[dev] { return p }
        if let c = central, let u = UUID(uuidString: dev),
           let p = c.retrievePeripherals(withIdentifiers: [u]).first {
            known[dev] = p
            return p
        }
        return nil
    }

    private func connected(_ dev: String, _ id: Int) -> CBPeripheral? {
        guard let p = peripheral(dev), p.state == .connected else {
            reject(id, "NetworkError", "Адаптер не подключён")
            return nil
        }
        return p
    }

    private func connect(_ id: Int, _ dev: String) {
        guard let c = central, let p = peripheral(dev) else {
            reject(id, "NetworkError", "Адаптер не найден. Выбери его ещё раз.")
            return
        }
        if p.state == .connected { resolve(id, nil); return }
        p.delegate = self
        connectWaiters[dev, default: []].append(id)
        c.connect(p, options: nil)
        // Сам iPhone ждёт бесконечно — ограничим 15 секундами.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self = self, let waiting = self.connectWaiters[dev], waiting.contains(id) else { return }
            self.connectWaiters[dev] = nil
            c.cancelPeripheralConnection(p)
            waiting.forEach { self.reject($0, "NetworkError", "Адаптер не отвечает. Проверь, что он в разъёме и зажигание включено.") }
        }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        let dev = p.identifier.uuidString
        p.delegate = self
        servicesFound.remove(dev)
        live.insert(dev)
        UIApplication.shared.isIdleTimerDisabled = true   // экран не гаснет, пока адаптер подключён
        connectWaiters.removeValue(forKey: dev)?.forEach { resolve($0, nil) }
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        let dev = p.identifier.uuidString
        connectWaiters.removeValue(forKey: dev)?.forEach {
            reject($0, "NetworkError", error?.localizedDescription ?? "Не удалось подключиться к адаптеру")
        }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        lost(p.identifier.uuidString)
    }

    private func lost(_ dev: String) {
        servicesFound.remove(dev)
        live.remove(dev)
        failDevice(dev, "Связь с адаптером потеряна")
        if live.isEmpty { UIApplication.shared.isIdleTimerDisabled = false }
        js("window.__knative&&window.__knative._disconnected(\(json(dev)))")
    }

    private func failDevice(_ dev: String, _ message: String) {
        func drain(_ table: inout [String: [Int]]) {
            for key in table.keys where key == dev || key.hasPrefix(dev + "|") {
                table.removeValue(forKey: key)?.forEach { reject($0, "NetworkError", message) }
            }
        }
        drain(&connectWaiters)
        drain(&serviceWaiters)
        drain(&charWaiters)
        drain(&notifyWaiters)
        drain(&writeWaiters)
        drain(&readWaiters)
    }

    // MARK: - Сервисы и каналы

    static func full(_ u: CBUUID) -> String {
        let s = u.uuidString.lowercased()
        if s.count == 4 { return "0000\(s)-0000-1000-8000-00805f9b34fb" }
        if s.count == 8 { return "\(s)-0000-1000-8000-00805f9b34fb" }
        return s
    }

    private func service(_ p: CBPeripheral, _ svc: String) -> CBService? {
        p.services?.first { NativeBridge.full($0.uuid) == svc }
    }

    private func characteristic(_ p: CBPeripheral, _ svc: String, _ chr: String) -> CBCharacteristic? {
        service(p, svc)?.characteristics?.first { NativeBridge.full($0.uuid) == chr }
    }

    private func key(_ p: CBPeripheral, _ c: CBCharacteristic) -> String {
        let svc = c.service.map { NativeBridge.full($0.uuid) } ?? ""
        return "\(p.identifier.uuidString)|\(svc)|\(NativeBridge.full(c.uuid))"
    }

    private func describe(_ c: CBCharacteristic) -> [String: Any] {
        let p = c.properties
        return [
            "uuid": NativeBridge.full(c.uuid),
            "props": [
                "broadcast": p.contains(.broadcast),
                "read": p.contains(.read),
                "writeWithoutResponse": p.contains(.writeWithoutResponse),
                "write": p.contains(.write),
                "notify": p.contains(.notify),
                "indicate": p.contains(.indicate),
                "authenticatedSignedWrites": p.contains(.authenticatedSignedWrites),
                "reliableWrite": false,
                "writableAuxiliaries": false,
            ],
        ]
    }

    private func discoverServices(_ id: Int, _ dev: String) {
        guard let p = connected(dev, id) else { return }
        if servicesFound.contains(dev), let list = p.services {
            resolve(id, list.map { NativeBridge.full($0.uuid) })
            return
        }
        serviceWaiters[dev, default: []].append(id)
        if serviceWaiters[dev]?.count == 1 { p.discoverServices(nil) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let dev = p.identifier.uuidString
        if error == nil { servicesFound.insert(dev) }
        let list = (p.services ?? []).map { NativeBridge.full($0.uuid) }
        serviceWaiters.removeValue(forKey: dev)?.forEach {
            if let e = error { reject($0, "NetworkError", e.localizedDescription) } else { resolve($0, list) }
        }
    }

    private func discoverChars(_ id: Int, _ dev: String, _ svc: String) {
        guard let p = connected(dev, id) else { return }
        guard let s = service(p, svc) else { reject(id, "NotFoundError", "Нет сервиса \(svc)"); return }
        if let list = s.characteristics {
            resolve(id, list.map { describe($0) })
            return
        }
        let k = "\(dev)|\(svc)"
        charWaiters[k, default: []].append(id)
        if charWaiters[k]?.count == 1 { p.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        let k = "\(p.identifier.uuidString)|\(NativeBridge.full(s.uuid))"
        let list = (s.characteristics ?? []).map { describe($0) }
        charWaiters.removeValue(forKey: k)?.forEach {
            if let e = error { reject($0, "NetworkError", e.localizedDescription) } else { resolve($0, list) }
        }
    }

    // MARK: - Уведомления, чтение, запись

    private func setNotify(_ id: Int, _ dev: String, _ svc: String, _ chr: String, _ on: Bool) {
        guard let p = connected(dev, id) else { return }
        guard let c = characteristic(p, svc, chr) else { reject(id, "NotFoundError", "Нет канала \(chr)"); return }
        if c.isNotifying == on { resolve(id, nil); return }
        notifyWaiters[key(p, c), default: []].append(id)
        p.setNotifyValue(on, for: c)
    }

    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        notifyWaiters.removeValue(forKey: key(p, c))?.forEach {
            if let e = error { reject($0, "NetworkError", e.localizedDescription) } else { resolve($0, nil) }
        }
    }

    private func read(_ id: Int, _ dev: String, _ svc: String, _ chr: String) {
        guard let p = connected(dev, id) else { return }
        guard let c = characteristic(p, svc, chr) else { reject(id, "NotFoundError", "Нет канала \(chr)"); return }
        readWaiters[key(p, c), default: []].append(id)
        p.readValue(for: c)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        let k = key(p, c)
        let b64 = c.value?.base64EncodedString() ?? ""
        if var waiting = readWaiters[k], !waiting.isEmpty {
            let id = waiting.removeFirst()
            readWaiters[k] = waiting.isEmpty ? nil : waiting
            if let e = error { reject(id, "NetworkError", e.localizedDescription) } else { resolve(id, b64) }
        }
        guard error == nil, c.value != nil else { return }
        let parts = k.components(separatedBy: "|")
        guard parts.count == 3 else { return }
        js("window.__knative&&window.__knative._value(\(json(parts[0])),\(json(parts[1])),\(json(parts[2])),\(json(b64)))")
    }

    private func write(_ id: Int, _ dev: String, _ svc: String, _ chr: String, _ data: Data, _ mode: String) {
        guard let p = connected(dev, id) else { return }
        guard let c = characteristic(p, svc, chr) else { reject(id, "NotFoundError", "Нет канала \(chr)"); return }
        let canWith = c.properties.contains(.write)
        let canWithout = c.properties.contains(.writeWithoutResponse)
        let withResponse: Bool
        switch mode {
        case "with": withResponse = true
        case "without": withResponse = false
        default: withResponse = canWith || !canWithout
        }
        if withResponse {
            writeWaiters[key(p, c), default: []].append(id)
            p.writeValue(data, for: c, type: .withResponse)
        } else {
            p.writeValue(data, for: c, type: .withoutResponse)
            resolve(id, nil)
        }
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        let k = key(p, c)
        guard var waiting = writeWaiters[k], !waiting.isEmpty else { return }
        let id = waiting.removeFirst()
        writeWaiters[k] = waiting.isEmpty ? nil : waiting
        if let e = error { reject(id, "NetworkError", e.localizedDescription) } else { resolve(id, nil) }
    }

    // MARK: - Поделиться

    private func share(_ id: Int, _ body: [String: Any]) {
        guard let host = host else { reject(id, "AbortError", "Нет окна"); return }
        var items: [Any] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for f in body["files"] as? [[String: Any]] ?? [] {
            let raw = (f["name"] as? String) ?? "file"
            let name = raw.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            guard let data = Data(base64Encoded: f["data"] as? String ?? "") else { continue }
            let url = dir.appendingPathComponent(name.isEmpty ? "file" : name)
            try? FileManager.default.removeItem(at: url)
            if (try? data.write(to: url)) != nil { items.append(url) }
        }
        if items.isEmpty, let text = body["text"] as? String, !text.isEmpty { items.append(text) }
        if items.isEmpty { reject(id, "TypeError", "Нечего отправлять"); return }
        host.presentShare(items) { [weak self] completed in
            if completed { self?.resolve(id, nil) } else { self?.reject(id, "AbortError", "Share canceled") }
        }
    }
}

/// Окно «Выбери адаптер» — список найденных Bluetooth-устройств.
final class DevicePickerController: UITableViewController, UIAdaptivePresentationControllerDelegate {
    private struct Item {
        let peripheral: CBPeripheral
        let name: String
        let rssi: Int
        let likelyObd: Bool
    }
    private var items: [Item] = []
    private var finished = false
    var onDone: ((CBPeripheral?) -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Выбери адаптер"
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self,
                                                           action: #selector(cancelTapped))
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
    }

    func add(_ p: CBPeripheral, name: String, rssi: Int, likelyObd: Bool) {
        guard !items.contains(where: { $0.peripheral.identifier == p.identifier }) else { return }
        items.append(Item(peripheral: p, name: name, rssi: rssi, likelyObd: likelyObd))
        // Похожие на OBD-адаптеры — наверх, дальше по силе сигнала.
        items.sort { a, b in a.likelyObd != b.likelyObd ? a.likelyObd : a.rssi > b.rssi }
        if isViewLoaded { tableView.reloadData() }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        items.count
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        items.isEmpty
            ? "Ищу адаптеры… Вставь адаптер в разъём OBD и включи зажигание."
            : "Обычно адаптер называется OBDII, V-LINK, IOS-Vlink, Vgate или ELM327."
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "dev")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "dev")
        let it = items[indexPath.row]
        cell.textLabel?.text = it.name
        let level = it.rssi >= -60 ? "сильный" : (it.rssi >= -80 ? "средний" : "слабый")
        cell.detailTextLabel?.text = it.likelyObd ? "Похоже на OBD-адаптер · сигнал \(level)" : "Сигнал \(level)"
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        finish(items[indexPath.row].peripheral, dismiss: true)
    }

    @objc private func cancelTapped() {
        finish(nil, dismiss: true)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(nil, dismiss: false)
    }

    private func finish(_ p: CBPeripheral?, dismiss: Bool) {
        if finished { return }
        finished = true
        if dismiss { navigationController?.dismiss(animated: true) }
        onDone?(p)
    }
}
