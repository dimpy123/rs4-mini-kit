import Foundation
import CoreBluetooth
final class S: NSObject, CBCentralManagerDelegate {
  var cm: CBCentralManager!; var seen = Set<UUID>()
  override init(){ super.init(); cm = CBCentralManager(delegate:self, queue:.main) }
  func centralManagerDidUpdateState(_ c: CBCentralManager){ if c.state == .poweredOn { c.scanForPeripherals(withServices:nil) } }
  func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String:Any], rssi: NSNumber){
    if seen.insert(p.identifier).inserted {
      let n = (ad[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? "-"
      let su = (ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map{$0.uuidString}.joined(separator:",") ?? ""
      let md = (ad["kCBAdvDataManufacturerData"] as? Data)?.prefix(6).map{String(format:"%02x",$0)}.joined() ?? ""
      print(rssi, n, su, md); fflush(stdout)
    }
  }
}
let s = S(); DispatchQueue.main.asyncAfter(deadline:.now()+15){ exit(0) }; RunLoop.main.run()
