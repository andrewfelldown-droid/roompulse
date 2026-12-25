import SwiftUI

/// Dual live scanner: BLE heartbeat ECG on the left, barometer movement on the right.
/// Drawn as a translucent overlay so the scanned LiDAR room stays visible behind it.
struct PulseScannerView: View {
    let bleSamples: [Float]
    let bleTriggered: Bool
    let blePeakDelta: Float
    let packetRate: Int
    let baroSamples: [Double]
    let baroDeltaPa: Double
    let baroPulse: Bool
    let baroSpike: Bool
    let baroEventCount: Int
    let afterImageActive: Bool

    private let cyan = Color(red: 0.2, green: 1.0, blue: 0.9)
    private let triggerRed = Color(red: 1.0, green: 0.13, blue: 0.20)
    private let phosphor = Color(red: 0.25, green: 1.0, blue: 0.55)

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            bleHeartbeatPane
            baroMovementPane
        }
        .padding(8)
        .background(Color.black.opacity(0.42))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke((bleTriggered || baroPulse || baroSpike ? triggerRed : cyan).opacity(0.7), lineWidth: 1.2)
        )
    }

    private var bleHeartbeatPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("BLE HEART")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(bleTriggered ? triggerRed : phosphor)
                Spacer(minLength: 4)
                Text(bleTriggered ? "TRIGGER" : "LIVE")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(bleTriggered ? triggerRed : cyan)
            }
            BLEHeartbeatECGView(samples: bleSamples, triggered: bleTriggered, peakDelta: blePeakDelta)
                .frame(height: 92)
            HStack {
                Text(String(format: "Δ%+.1f dBm", blePeakDelta))
                    .foregroundColor(bleTriggered ? triggerRed : .white)
                Spacer()
                Text("\(packetRate) pkt/s")
                    .foregroundColor(.white.opacity(0.7))
            }
            .font(.system(size: 9, weight: .heavy, design: .monospaced))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var baroMovementPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("BARO MOVE")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(baroPulse || baroSpike ? triggerRed : cyan)
                Spacer(minLength: 4)
                Text(baroPulse || baroSpike ? "MOVE" : "LIVE")
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundColor(baroPulse || baroSpike ? triggerRed : cyan)
            }
            BaroMovementMonitorView(samples: baroSamples, pulse: baroPulse || baroSpike)
                .frame(height: 92)
            HStack {
                Text(String(format: "%+.1f Pa", baroDeltaPa))
                    .foregroundColor(baroPulse || baroSpike ? Color(red: 1.0, green: 0.35, blue: 0.85) : .white)
                Spacer()
                Text(afterImageActive ? "TRAIL \(baroEventCount)" : "EVT \(baroEventCount)")
                    .foregroundColor(.white.opacity(0.7))
            }
            .font(.system(size: 9, weight: .heavy, design: .monospaced))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Heartbeat-style ECG trace driven by live BLE RSSI deltas. Turns red on trigger.
struct BLEHeartbeatECGView: View {
    let samples: [Float]
    let triggered: Bool
    let peakDelta: Float

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            Canvas { ctx, size in
                drawGrid(ctx: ctx, size: size)
                let finite = samples.filter { $0.isFinite }
                guard size.width > 1, size.height > 1 else { return }
                let midY = size.height * 0.58
                let t = timeline.date.timeIntervalSinceReferenceDate
                var path = Path()
                let count = max(finite.count, 24)
                for i in 0..<count {
                    let x = size.width * CGFloat(i) / CGFloat(max(count - 1, 1))
                    let sample: Float
                    if finite.isEmpty {
                        sample = 0
                    } else {
                        sample = finite[i % finite.count]
                    }
                    let phase = (t * 1.6 + Double(i) * 0.18).truncatingRemainder(dividingBy: 1.0)
                    let peakMag = abs(peakDelta)
                    let boost = CGFloat(min(max(peakMag / Float(8), Float(0.12)), Float(1)))
                    let sampleMag = abs(sample)
                    let amp = CGFloat(min(max(sampleMag / Float(8), Float(0.12)), Float(1))) * boost
                    let beat = Self.ecgBeat(phase: phase, amplitude: amp)
                    let live = CGFloat(sample) / CGFloat(10) * (size.height * CGFloat(0.28))
                    let y = midY - beat * (size.height * CGFloat(0.42)) - live
                    guard x.isFinite, y.isFinite else { continue }
                    if i == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                let color = triggered ? Color(red: 1.0, green: 0.13, blue: 0.20) : Color(red: 0.25, green: 1.0, blue: 0.55)
                ctx.stroke(path, with: .color(color), lineWidth: triggered ? 2.1 : 1.6)
            }
        }
        .background(Color.black.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke((triggered ? Color.red : Color.green).opacity(0.5), lineWidth: 1)
        )
    }

    private func drawGrid(ctx: GraphicsContext, size: CGSize) {
        let step: CGFloat = 12
        var grid = Path()
        var x: CGFloat = 0
        while x <= size.width {
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: size.height))
            x += step
        }
        var y: CGFloat = 0
        while y <= size.height {
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: size.width, y: y))
            y += step
        }
        ctx.stroke(grid, with: .color(Color.green.opacity(0.12)), lineWidth: 0.6)
    }

    /// Classic P-QRS-T bump so BLE spikes read as a heartbeat monitor.
    private static func ecgBeat(phase: Double, amplitude: CGFloat) -> CGFloat {
        let p = CGFloat(phase)
        if p > 0.18 && p < 0.26 {
            return amplitude * 0.18 * sin((p - 0.18) / 0.08 * .pi)
        }
        if p > 0.32 && p < 0.36 {
            return -amplitude * 0.22
        }
        if p >= 0.36 && p < 0.42 {
            return amplitude
        }
        if p >= 0.42 && p < 0.48 {
            return -amplitude * 0.35
        }
        if p > 0.58 && p < 0.72 {
            return amplitude * 0.28 * sin((p - 0.58) / 0.14 * .pi)
        }
        return 0
    }
}

/// Live barometer movement monitor. Pulses when pressure / movement events fire.
struct BaroMovementMonitorView: View {
    let samples: [Double]
    let pulse: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            Canvas { ctx, size in
                let midY = size.height / 2
                var axis = Path()
                axis.move(to: CGPoint(x: 0, y: midY))
                axis.addLine(to: CGPoint(x: size.width, y: midY))
                ctx.stroke(axis, with: .color(.white.opacity(0.22)), lineWidth: 1)

                let finite = samples.filter { $0.isFinite }
                guard finite.count > 1, size.width > 1, size.height > 1 else { return }
                let peak = max(finite.map { abs($0) }.max() ?? 4.0, 4.0)
                guard peak.isFinite, peak > 0 else { return }

                var path = Path()
                for (i, sample) in finite.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(max(finite.count - 1, 1))
                    let y = midY - CGFloat(sample / peak) * (size.height * 0.40)
                    guard x.isFinite, y.isFinite else { continue }
                    if i == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                let glow = pulse ? 0.55 + 0.45 * sin(timeline.date.timeIntervalSinceReferenceDate * 8) : 1.0
                let color = pulse ? Color(red: 1.0, green: 0.35, blue: 0.85) : Color(red: 0.2, green: 1.0, blue: 0.9)
                ctx.stroke(path, with: .color(color.opacity(glow)), lineWidth: pulse ? 2.2 : 1.5)

                if pulse {
                    let ripple = CGFloat((timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1)) / 1.1)
                    let r = CGFloat(8) + ripple * min(size.width, size.height) * 0.35
                    let rect = CGRect(x: size.width * 0.5 - r, y: midY - r, width: r * 2, height: r * 2)
                    ctx.stroke(Path(ellipseIn: rect), with: .color(color.opacity(Double(0.55 * (1 - ripple)))), lineWidth: 1.4)
                }
            }
        }
        .background(Color.black.opacity(0.45))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke((pulse ? Color.orange : Color.cyan).opacity(0.55), lineWidth: 1)
        )
    }
}
