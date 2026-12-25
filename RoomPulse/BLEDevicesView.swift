import SwiftUI

struct BLEDevicesView: View {
    let devices: [BLEScannerManager.Device]
    let nameFor: (BLEScannerManager.Device) -> String
    let lockedID: String?
    let ignoredCount: Int
    @ObservedObject var settings: ModMenuSettings
    let onSelect: (BLEScannerManager.Device) -> Void
    let onIgnore: (BLEScannerManager.Device) -> Void
    let onResetIgnored: () -> Void
    let onUnlock: () -> Void
    let onClose: () -> Void

    private let cyan = Color(red: 0.2, green: 1.0, blue: 0.9)
    private let phoneRed = Color(red: 1.0, green: 0.133, blue: 0.20)

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                CategoryFilterBar(settings: settings)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85))
                List {
                    if devices.isEmpty {
                        Text("No BLE devices in the current filter.")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(devices) { device in
                            HStack(spacing: 10) {
                                Button {
                                    onSelect(device)
                                } label: {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(nameFor(device))
                                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                                .foregroundColor(device.isPhoneDevice || lockedID == "ble-" + device.id.uuidString ? phoneRed : .white)
                                                .lineLimit(1)
                                            HStack(spacing: 6) {
                                                Text(device.category.badge)
                                                    .font(.system(size: 9, weight: .black, design: .monospaced))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(badgeColor(device.category).opacity(0.9))
                                                    .foregroundColor(.black)
                                                    .clipShape(Capsule())
                                                Text(subtitle(for: device))
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundColor(.white.opacity(0.7))
                                                    .lineLimit(1)
                                            }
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
                                }
                                .buttonStyle(.plain)
                                Button {
                                    onIgnore(device)
                                } label: {
                                    Image(systemName: "eye.slash")
                                        .font(.system(size: 14, weight: .bold))
                                        .foregroundColor(.white.opacity(0.85))
                                        .padding(8)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Ignore \(nameFor(device))")
                            }
                            .padding(.vertical, 4)
                            .listRowBackground(Color.black.opacity(0.55))
                        }
                    }
                }
                .listStyle(.plain)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("BLE Devices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 12) {
                        if lockedID != nil {
                            Button("Unlock", action: onUnlock)
                        }
                        if ignoredCount > 0 {
                            Button("Reset Ignored", action: onResetIgnored)
                        }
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

    private func badgeColor(_ category: DeviceCategory) -> Color {
        switch category {
        case .phone: return phoneRed
        case .laptop: return Color(red: 0.25, green: 0.55, blue: 1.0)
        case .tvSpeaker: return Color(red: 1.0, green: 0.72, blue: 0.18)
        case .routerOther: return Color(red: 0.2, green: 0.85, blue: 0.78)
        }
    }
}
