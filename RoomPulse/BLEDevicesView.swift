import SwiftUI

struct BLEDevicesView: View {
    let devices: [BLEScannerManager.Device]
    let nameFor: (BLEScannerManager.Device) -> String
    let lockedID: String?
    let onSelect: (BLEScannerManager.Device) -> Void
    let onUnlock: () -> Void
    let onClose: () -> Void

    private let cyan = Color(red: 0.2, green: 1.0, blue: 0.9)

    var body: some View {
        NavigationView {
            List {
                if devices.isEmpty {
                    Text("No BLE devices in the current filter.")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(.secondary)
                } else {
                    ForEach(devices) { device in
                        Button {
                            onSelect(device)
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(nameFor(device))
                                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                                        .foregroundColor(device.isPhoneDevice ? Color(red: 1.0, green: 0.133, blue: 0.20) : .white)
                                        .lineLimit(1)
                                    Text(subtitle(for: device))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.7))
                                }
                                Spacer()
                                if lockedID == "ble-" + device.id.uuidString {
                                    Text("LOCK")
                                        .font(.system(size: 10, weight: .black, design: .monospaced))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(cyan)
                                        .clipShape(Capsule())
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(Color.black.opacity(0.55))
                    }
                }
            }
            .listStyle(.plain)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("BLE Devices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if lockedID != nil {
                        Button("Unlock", action: onUnlock)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done", action: onClose)
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
    }

    private func subtitle(for device: BLEScannerManager.Device) -> String {
        let dist = BLEScannerManager.estimateDistance(rssi: device.smoothedRSSI, txPower: device.txPower)
        return String(format: "%.2fm  ·  %.0f dBm", dist, device.smoothedRSSI)
    }
}
