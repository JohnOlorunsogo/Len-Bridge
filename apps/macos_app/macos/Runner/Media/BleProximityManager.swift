import CoreBluetooth
import Foundation

/// Hybrid BLE GATT proximity advertiser & scanner (`7B93E100-5C4F-4E9B-8A1A-4C454E534252`)
/// exchanging direct LAN/USB-NCM IPs and Android stationary lid-mount triggers when corporate VPNs
/// (such as Twingate) or guest Wi-Fi networks filter Bonjour/mDNS multicast packets.
final class BleProximityManager: NSObject, CBPeripheralManagerDelegate, CBCentralManagerDelegate,
  CBPeripheralDelegate
{
  static let serviceUuid = CBUUID(string: "7B93E100-5C4F-4E9B-8A1A-4C454E534252")
  static let endpointCharUuid = CBUUID(string: "7B93E101-5C4F-4E9B-8A1A-4C454E534252")

  private let bleQueue = DispatchQueue(label: "com.tekskillz.lensbridge.ble")
  private var peripheralManager: CBPeripheralManager?
  private var centralManager: CBCentralManager?
  private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
  private var endpointPayload = Data()
  private let onPeerPayloadDiscovered: (Data) -> Void

  init(onPeerPayloadDiscovered: @escaping (Data) -> Void) {
    self.onPeerPayloadDiscovered = onPeerPayloadDiscovered
    super.init()
  }

  func start(initialEndpointPayload: Data) {
    self.endpointPayload = initialEndpointPayload
    bleQueue.async { [weak self] in
      guard let self else { return }
      if self.peripheralManager == nil {
        self.peripheralManager = CBPeripheralManager(delegate: self, queue: self.bleQueue)
      }
      if self.centralManager == nil {
        self.centralManager = CBCentralManager(delegate: self, queue: self.bleQueue)
      }
    }
  }

  func updateAdvertisedPayload(_ payload: Data) {
    bleQueue.async { [weak self] in
      self?.endpointPayload = payload
    }
  }

  func stop() {
    bleQueue.async { [weak self] in
      self?.peripheralManager?.stopAdvertising()
      self?.centralManager?.stopScan()
      self?.discoveredPeripherals.removeAll()
    }
  }

  // MARK: - CBPeripheralManagerDelegate

  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    guard peripheral.state == .poweredOn else { return }
    let characteristic = CBMutableCharacteristic(
      type: Self.endpointCharUuid,
      properties: [.read],
      value: nil,
      permissions: [.readable]
    )
    let service = CBMutableService(type: Self.serviceUuid, primary: true)
    service.characteristics = [characteristic]
    peripheral.removeAllServices()
    peripheral.add(service)
    peripheral.startAdvertising([
      CBAdvertisementDataServiceUUIDsKey: [Self.serviceUuid],
      CBAdvertisementDataLocalNameKey: "LensBridge",
    ])
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
    guard request.characteristic.uuid == Self.endpointCharUuid else {
      peripheral.respond(to: request, withResult: .attributeNotFound)
      return
    }
    if request.offset > endpointPayload.count {
      peripheral.respond(to: request, withResult: .invalidOffset)
      return
    }
    request.value = endpointPayload.subdata(in: request.offset..<endpointPayload.count)
    peripheral.respond(to: request, withResult: .success)
  }

  // MARK: - CBCentralManagerDelegate

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    guard central.state == .poweredOn else { return }
    central.scanForPeripherals(
      withServices: [Self.serviceUuid],
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
    )
  }

  func centralManager(
    _ central: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    discoveredPeripherals[peripheral.identifier] = peripheral
    peripheral.delegate = self
    central.connect(peripheral, options: nil)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.discoverServices([Self.serviceUuid])
  }

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let services = peripheral.services else { return }
    for svc in services where svc.uuid == Self.serviceUuid {
      peripheral.discoverCharacteristics([Self.endpointCharUuid], for: svc)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    guard let chars = service.characteristics else { return }
    for ch in chars where ch.uuid == Self.endpointCharUuid {
      peripheral.readValue(for: ch)
    }
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    if characteristic.uuid == Self.endpointCharUuid, let data = characteristic.value, !data.isEmpty {
      onPeerPayloadDiscovered(data)
    }
    centralManager?.cancelPeripheralConnection(peripheral)
    discoveredPeripherals.removeValue(forKey: peripheral.identifier)
  }
}
