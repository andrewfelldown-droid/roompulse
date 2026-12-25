import SwiftUI
import AVFoundation

/// Distinct double-chime for incoming friend pings.
final class FriendPingSound {
    static let shared = FriendPingSound()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var buffer: AVAudioPCMBuffer?
    private var ready = false

    private func setup() {
        guard !ready else { return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1) else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        let sr = 44100.0
        let n = Int(sr * 0.55)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let ch = buf.floatChannelData else { return }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            let t = Double(i) / sr
            var v = 0.0
            if t < 0.22 {
                v = sin(2 * Double.pi * 1568 * t) * exp(-t * 14)
            } else if t >= 0.27 {
                let t2 = t - 0.27
                v = sin(2 * Double.pi * 2093 * t2) * exp(-t2 * 12)
            }
            ch[0][i] = Float(v) * 0.55
        }
        buffer = buf
        do {
            try engine.start()
            player.play()
            ready = true
        } catch {
            ready = false
        }
    }

    func stop() {
        player.stop()
        if engine.isRunning { engine.pause() }
    }

    func chime() {
        guard !AppAudio.muted else { return }
        setup()
        guard ready, let buffer = buffer else { return }
        if !engine.isRunning { try? engine.start(); player.play() }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }
}

/// Full-screen glowing tactical alert ring shown when a friend ping arrives.
struct FriendPingFlashView: View {
    let name: String
    @State private var animate = false

    var body: some View {
        let magenta = Color(red: 1.0, green: 0.3, blue: 0.85)
        ZStack {
            RoundedRectangle(cornerRadius: 40)
                .stroke(magenta, lineWidth: 10)
                .shadow(color: magenta, radius: 24)
                .padding(6)
                .opacity(animate ? 0.15 : 1.0)
            Circle()
                .stroke(magenta.opacity(0.9), lineWidth: 4)
                .frame(width: 220, height: 220)
                .scaleEffect(animate ? 1.8 : 0.6)
                .opacity(animate ? 0 : 0.9)
            VStack {
                Text("⚡ INCOMING FRIEND PING")
                    .font(.system(size: 16, weight: .black, design: .monospaced))
                Text(name.uppercased())
                    .font(.system(size: 26, weight: .heavy, design: .monospaced))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.65))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(magenta, lineWidth: 2))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .shadow(color: magenta, radius: 16)
            .offset(y: -120)
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeOut(duration: 1.4)) { animate = true }
        }
    }
}

/// Round 2 fusion status bar: fused range, sensor chips, magnetic + baro readouts,
/// beacon TX toggle, callsign and PING button.
struct FusionBarView: View {
    @ObservedObject var model: AppModel
    @Binding var showCallsignEditor: Bool

    private let cyan = Color(red: 0.2, green: 1.0, blue: 0.9)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("FUSION")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .foregroundColor(cyan)
                Text("WALL " + (model.fusion.fusedRangeMeters.map { String(format: "%.2fm", $0) } ?? "--"))
                    .font(.system(size: 12, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white)
                Text("\(model.fusion.rangeConfidencePercent)%")
                    .font(.system(size: 12, weight: .heavy, design: .monospaced))
                    .foregroundColor(model.fusion.rangeDiverged ? .orange : .green)
                Text(model.fusion.rangeNote)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.white.opacity(0.7))
                    .lineLimit(1)
                Spacer()
                if model.rf.enabled {
                    Text("RF \(model.fusion.rfIntensityPercent)% · \(model.fusion.rfCloudCount) clouds")
                        .font(.system(size: 10, weight: .heavy, design: .monospaced))
                        .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.75))
                        .lineLimit(1)
                }
            }
            if model.rf.enabled {
                HStack(spacing: 6) {
                    rfMeter
                    Text("RF HEATMAP  \(model.rf.bandText)  ·  \(model.rf.sourceCount) src  ·  \(model.fusion.rfNote)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.white.opacity(0.85))
                        .lineLimit(1)
                    Spacer()
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(["LiDAR", "UWB", "BLE", "BLE-TX", "MAG", "BARO", "SONAR", "RF-MAP"], id: \.self) { chip in
                        let on = model.fusion.activeSensors.contains(chip)
                        Text(chip)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(on ? cyan.opacity(0.85) : Color.white.opacity(0.1))
                            .foregroundColor(on ? .black : .white.opacity(0.5))
                            .clipShape(Capsule())
                    }
                }
            }
            HStack(spacing: 10) {
                magneticMeter
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(format: "MAG %.1fµT  Δ%+.1f", model.env.magneticFieldUT, model.env.magneticDeltaUT))
                        .foregroundColor(model.env.magneticAnomaly ? .orange : .white)
                    Text(String(format: "BARO %+.1f Pa · Δ%+.2fm · %.2fkPa%@",
                                model.env.microDeltaPa,
                                model.env.relativeAltitudeMeters,
                                model.env.pressureKPa,
                                model.env.pressureSpike ? "  SPIKE" : ""))
                        .foregroundColor(model.env.microPulseActive || model.env.pressureSpike ? .yellow : .white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .font(.system(size: 9, design: .monospaced))
                Spacer()
            }
            HStack(spacing: 8) {
                MicroBaroSparkline(samples: model.env.microHistoryPa, pulse: model.env.microPulseActive)
                    .frame(width: 92, height: 28)
                if model.env.microPulseActive {
                    Text("PRESSURE PULSE")
                        .font(.system(size: 9, weight: .black, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(red: 1.0, green: 0.25, blue: 0.75).opacity(0.9))
                        .clipShape(Capsule())
                }
                Spacer(minLength: 4)
                Button {
                    model.env.rezeroMicroBaro()
                    model.objectWillChange.send()
                } label: {
                    Text("Zero")
                        .font(.system(size: 10, weight: .black, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.14))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                Text("Micro Sens")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.8))
                Slider(value: Binding(
                    get: { model.settings.microSensitivityPa },
                    set: { model.settings.microSensitivityPa = min(max($0, 1.5), 20.0) }
                ), in: 1.5...20.0)
                    .tint(Color(red: 0.2, green: 1.0, blue: 0.9))
                Text(String(format: "%.1f Pa", model.settings.microSensitivityPa))
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.8, blue: 0.3))
                    .frame(width: 48, alignment: .trailing)
            }
            ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ToggleChip(title: model.beacon.broadcasting ? "Beacon TX: ON" : "Beacon TX: OFF", isOn: model.settings.beaconTxEnabled) {
                    model.settings.beaconTxEnabled.toggle()
                }
                Button {
                    showCallsignEditor = true
                } label: {
                    Text("CALL: \(model.beacon.callsign)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.12))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                ToggleChip(title: model.autoMagMarkers ? "Auto MAG Mark" : "Manual MAG Mark", isOn: model.settings.autoPinMagMarkers) {
                    model.settings.autoPinMagMarkers.toggle()
                }
                Button {
                    model.ar.dropMagneticMarker(automatic: false)
                } label: {
                    Text("PIN MAG (\(model.ar.markerCount))")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.8))
                        .foregroundColor(.black)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    model.ar.dropGravityMarker(automatic: false)
                } label: {
                    Text("PIN G (\(model.ar.gMarkerCount))")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(red: 0.35, green: 0.85, blue: 1.0).opacity(0.9))
                        .foregroundColor(.black)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    _ = model.ar.undoLastPin()
                    model.objectWillChange.send()
                } label: {
                    Text("Undo")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(model.ar.pinCount == 0 ? 0.08 : 0.18))
                        .foregroundColor(.white.opacity(model.ar.pinCount == 0 ? 0.35 : 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.ar.pinCount == 0)
                Button {
                    model.ar.clearMarkers()
                    model.objectWillChange.send()
                } label: {
                    Text("Clear")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(model.ar.pinCount == 0 ? 0.08 : 0.18))
                        .foregroundColor(.white.opacity(model.ar.pinCount == 0 ? 0.35 : 1))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.ar.pinCount == 0)
                Button {
                    model.sendPing()
                } label: {
                    Text("PING \(model.beacon.pingSequence)")
                        .font(.system(size: 14, weight: .black, design: .monospaced))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(Color(red: 1.0, green: 0.3, blue: 0.85))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                        .shadow(color: Color(red: 1.0, green: 0.3, blue: 0.85), radius: 8)
                }
                .buttonStyle(.plain)
            }
            }
            if model.env.magneticAnomaly {
                Text("⚠ MAGNETIC ANOMALY  Δ" + String(format: "%+.1f µT", model.env.magneticDeltaUT))
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(.orange)
            }
        }
        .padding(8)
        .background(Color.black.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(cyan.opacity(0.35), lineWidth: 1))
    }

    /// RF intensity bar color-coded like the 3D clouds.
    private var rfMeter: some View {
        let v = CGFloat(min(max(model.rf.intensity, 0), 1))
        let c: Color = v < 0.33 ? Color(red: 0.15, green: 0.3, blue: 1.0)
            : (v <= 0.66 ? Color(red: 0.1, green: 0.95, blue: 0.7) : Color(red: 1.0, green: 0.3, blue: 0.6))
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.15)).frame(width: 60, height: 8)
            Capsule().fill(c).frame(width: max(2, 60 * v), height: 8)
        }
        .frame(width: 60, height: 8)
    }

    private var magneticMeter: some View {
        let delta = min(abs(model.env.magneticDeltaUT), 100) / 100
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.15)).frame(width: 60, height: 8)
            Capsule()
                .fill(model.env.magneticAnomaly ? Color.orange : Color.green)
                .frame(width: max(2, 60 * CGFloat(delta)), height: 8)
            Rectangle().fill(Color.white.opacity(0.8)).frame(width: 1, height: 12).offset(x: 60 * 0.25)
        }
        .frame(width: 60, height: 12)
    }
}

/// Live micro-barometer sparkline centered on 0 Pa.
struct MicroBaroSparkline: View {
    let samples: [Double]
    let pulse: Bool

    var body: some View {
        Canvas { ctx, size in
            let midY = size.height / 2
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: midY))
            axis.addLine(to: CGPoint(x: size.width, y: midY))
            ctx.stroke(axis, with: .color(.white.opacity(0.25)), lineWidth: 1)

            let finite = samples.filter { $0.isFinite }
            guard finite.count > 1 else { return }
            let peak = max(finite.map { abs($0) }.max() ?? 4, 4)
            guard peak.isFinite, peak > 0, size.width > 1, size.height > 1 else { return }

            var path = Path()
            for (i, sample) in finite.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(max(finite.count - 1, 1))
                let y = midY - CGFloat(sample / peak) * (size.height * 0.42)
                guard x.isFinite, y.isFinite else { continue }
                if i == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            let color = pulse ? Color(red: 1.0, green: 0.35, blue: 0.85) : Color(red: 0.2, green: 1.0, blue: 0.9)
            ctx.stroke(path, with: .color(color), lineWidth: 1.4)
        }
        .background(Color.black.opacity(0.35))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke((pulse ? Color.orange : Color.cyan).opacity(0.55), lineWidth: 1))
    }
}
