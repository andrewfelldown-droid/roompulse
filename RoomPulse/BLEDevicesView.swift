import SwiftUI
import UIKit

struct BLEDevicesView: View {
    let devices: [BLEScannerManager.Device]
    let nameFor: (BLEScannerManager.Device) -> String
    let lockedID: String?
    let ignoredCount: Int
    let logText: () -> String
    @ObservedObject var settings: ModMenuSettings
    let onSelect: (BLEScannerManager.Device) -> Void
    let onIgnore: (BLEScannerManager.Device) -> Void
    let onRetag: (BLEScannerManager.Device, DeviceCategory?) -> Void
    let onResetIgnored: () -> Void
    let onUnlock: () -> Void
    let onClose: () -> Void

    @State private var copied = false

    private let cyan = Color(red: 0.2, green: 1.0, blue: 0.9)
    private let phoneRed = Color(red: 1.0, green: 0.133, blue: 0.20)

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                CategoryFilterBar(settings: settings)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85))
                HStack {
                    Button(copied ? "Copied!" : "Copy BLE Log") {
                        UIPasteboard.general.string = logText()
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            copied = false
                        }
                    }
                    .font(.system(size: 12, weight: .black, design: .monospaced))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(cyan.opacity(0.9))
                    .foregroundColor(.black)
                    .clipShape(Capsule())
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .background(Color.black.opacity(0.85))
                List {
                    if devices.isEmpty {
                        Text("No BLE devices in the current filter.")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(DeviceCategory.allCases) { category in
                            let group = devices.filter { $0.category == category }.sorted { $0.smoothedRSSI > $1.smoothedRSSI }
                            if !group.isEmpty {
                                Section {
                                    ForEach(group) { device in
                                        deviceRow(device)
                                    }
                                } header: {
                                    Text("\(sectionTitle(category))  \(group.count)")
                                        .font(.system(size: 11, weight: .black, design: .monospaced))
                                        .foregroundColor(badgeColor(category))
                                }
                            }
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
                    HStack(spacing: 12) {
                        Button(copied ? "Copied!" : "Copy BLE Log") {
                            UIPasteboard.general.string = logText()
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                copied = false
                            }
                        }
                        Button("Done", action: onClose)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
    }

    private func deviceRow(_ device: BLEScannerManager.Device) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    onSelect(device)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(nameFor(device))
                                .font(.system(size: 14, weight: .bold, design: .monospaced))
                                .foregroundColor(device.isTriggered || device.isPhoneDevice ? phoneRed : .white)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                categoryMenu(for: device)
                                Text(subtitle(for: device))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.7))
                                    .lineLimit(1)
                                Text("score \(device.phoneScore) · \(device.packetCount) pkt")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.65))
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
            if !device.phoneTriggers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(device.phoneTriggers, id: \.self) { trigger in
                            Text(trigger)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.12))
                                .foregroundColor(.white)
                                .clipShape(Capsule())
                        }
                    }
                }
            } else {
                Text(reasonText(for: device))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.55))
            }
            if !device.mfgHex.isEmpty {
                Text(device.mfgHex)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
            } else if !device.serviceUUIDs.isEmpty {
                Text(device.serviceUUIDs.joined(separator: " · "))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(Color.black.opacity(0.55))
    }

    private func sectionTitle(_ category: DeviceCategory) -> String {
        switch category {
        case .phone: return "PHONES"
        case .laptop: return "LAPTOPS"
        case .tvAudio: return "TV / AUDIO"
        case .routerOther: return "ROUTERS / OTHER"
        }
    }

    private func reasonText(for device: BLEScannerManager.Device) -> String {
        if device.categoryOverride != nil { return "Manual tag" }
        switch device.category {
        case .phone: return "Phone score \(device.phoneScore)"
        case .laptop: return "Laptop name or Microsoft Swift Pair"
        case .tvAudio: return "TV/audio fingerprint or stationary Samsung"
        case .routerOther: return "No phone trigger reached score 2"
        }
    }

    private func categoryMenu(for device: BLEScannerManager.Device) -> some View {
        Menu {
            Button("Auto") { onRetag(device, nil) }
            Button("Phone") { onRetag(device, .phone) }
            Button("Laptop") { onRetag(device, .laptop) }
            Button("TV/Audio") { onRetag(device, .tvAudio) }
            Button("Router") { onRetag(device, .routerOther) }
        } label: {
            Text(device.category.badge + (device.categoryOverride == nil ? "" : " *"))
                .font(.system(size: 9, weight: .black, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(badgeColor(device.category).opacity(0.9))
                .foregroundColor(.black)
                .clipShape(Capsule())
        }
    }

    private func subtitle(for device: BLEScannerManager.Device) -> String {
        let dist = BLEScannerManager.estimateDistance(rssi: device.smoothedRSSI, txPower: device.txPower)
        return String(format: "%.2fm  ·  %.0f dBm  ·  Δ%+.1f", dist, device.smoothedRSSI, device.rssiDelta)
    }

    private func badgeColor(_ category: DeviceCategory) -> Color {
        switch category {
        case .phone: return phoneRed
        case .laptop: return Color(red: 0.25, green: 0.55, blue: 1.0)
        case .tvAudio: return Color(red: 1.0, green: 0.72, blue: 0.18)
        case .routerOther: return Color(red: 0.2, green: 0.85, blue: 0.78)
        }
    }
}
