import SwiftUI

/// Compact live dBm delta sparkline with a threshold guide so the HUD shows real packet activity.
struct BLEDeltaPulseLine: View {
    let samples: [Float]
    let threshold: Float
    let triggered: Bool

    var body: some View {
        Canvas { ctx, size in
            let midY = size.height / 2
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: midY))
            axis.addLine(to: CGPoint(x: size.width, y: midY))
            ctx.stroke(axis, with: .color(.white.opacity(0.22)), lineWidth: 1)

            let span = max(CGFloat(threshold) * 1.8, 8)
            let threshY = midY - CGFloat(threshold) / span * (size.height * 0.42)
            let dipY = midY + CGFloat(threshold) / span * (size.height * 0.42)
            var hi = Path()
            hi.move(to: CGPoint(x: 0, y: threshY))
            hi.addLine(to: CGPoint(x: size.width, y: threshY))
            var lo = Path()
            lo.move(to: CGPoint(x: 0, y: dipY))
            lo.addLine(to: CGPoint(x: size.width, y: dipY))
            let guide = triggered ? Color(red: 1.0, green: 0.13, blue: 0.20).opacity(0.7) : Color.white.opacity(0.28)
            ctx.stroke(hi, with: .color(guide), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            ctx.stroke(lo, with: .color(guide), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

            let finite = samples.filter { $0.isFinite }
            guard finite.count > 1, size.width > 1, size.height > 1 else { return }
            var path = Path()
            for (i, sample) in finite.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(max(finite.count - 1, 1))
                let clamped = min(max(sample, -Float(span)), Float(span))
                let y = midY - CGFloat(clamped) / span * (size.height * 0.42)
                guard x.isFinite, y.isFinite else { continue }
                if i == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            let color = triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 0.2, green: 1.0, blue: 0.9)
            ctx.stroke(path, with: .color(color), lineWidth: 1.5)
        }
        .background(Color.black.opacity(0.35))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke((triggered ? Color.red : Color.cyan).opacity(0.45), lineWidth: 1))
    }
}

/// Sheet used to lock onto one BLE device without listing every advertiser on the main HUD.
struct BLELockTargetView: View {
    let devices: [BLEScannerManager.Device]
    let nameFor: (BLEScannerManager.Device) -> String
    let lockedID: UUID?
    let onLock: (BLEScannerManager.Device) -> Void
    let onUnlock: () -> Void
    let onClose: () -> Void

    private let cyan = Color(red: 0.2, green: 1.0, blue: 0.9)
    private let phoneRed = Color(red: 1.0, green: 0.133, blue: 0.20)

    var body: some View {
        NavigationView {
            List {
                if lockedID != nil {
                    Button("Unlock · return to smart filtering", action: onUnlock)
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundColor(cyan)
                        .listRowBackground(Color.black.opacity(0.55))
                }
                if devices.isEmpty {
                    Text("Listening for live BLE packets…")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(.secondary)
                        .listRowBackground(Color.black.opacity(0.55))
                } else {
                    ForEach(sortedDevices) { device in
                        Button {
                            onLock(device)
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(nameFor(device))
                                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                                        .foregroundColor(device.isTriggered || device.isPhoneDevice ? phoneRed : .white)
                                        .lineLimit(1)
                                    Text(subtitle(for: device))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.7))
                                }
                                Spacer()
                                if lockedID == device.id {
                                    Text("LOCK")
                                        .font(.system(size: 10, weight: .black, design: .monospaced))
                                        .foregroundColor(.black)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(cyan)
                                        .clipShape(Capsule())
                                } else if device.isTriggered {
                                    Text("TRIG")
                                        .font(.system(size: 10, weight: .black, design: .monospaced))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(phoneRed)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(device.isTriggered ? phoneRed.opacity(0.18) : Color.black.opacity(0.55))
                    }
                }
            }
            .listStyle(.plain)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Lock Target")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done", action: onClose)
                }
            }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
    }

    private var sortedDevices: [BLEScannerManager.Device] {
        devices.sorted { lhs, rhs in
            if lhs.isTriggered != rhs.isTriggered { return lhs.isTriggered }
            if lhs.isPhoneDevice != rhs.isPhoneDevice { return lhs.isPhoneDevice }
            return lhs.smoothedRSSI > rhs.smoothedRSSI
        }
    }

    private func subtitle(for device: BLEScannerManager.Device) -> String {
        String(format: "%@  ·  %.0f dBm  ·  Δ%+.1f  ·  jit %.1f",
               device.category.badge, device.smoothedRSSI, device.rssiDelta, device.rssiJitter)
    }
}
