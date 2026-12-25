import SwiftUI
import AVFoundation

/// Synthesized COD-style sonar "ping" (no audio assets needed).
final class HeartbeatSound {
    static let shared = HeartbeatSound()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var buffer: AVAudioPCMBuffer?
    private var ready = false

    private func setup() {
        guard !ready else { return }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1) else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        let n = Int(44100 * 0.12)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
              let ch = buf.floatChannelData else { return }
        buf.frameLength = AVAudioFrameCount(n)
        for i in 0..<n {
            let t = Double(i) / 44100
            let env = exp(-t * 28)
            let tone = sin(2 * Double.pi * 1250 * t) * 0.6 + sin(2 * Double.pi * 180 * t) * 0.4
            ch[0][i] = Float(tone * env) * 0.5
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

    func ping() {
        guard !AppAudio.muted else { return }
        setup()
        guard ready, let buffer = buffer else { return }
        if !engine.isRunning { try? engine.start(); player.play() }
        player.scheduleBuffer(buffer, completionHandler: nil)
    }
}

struct RadarBlip: Identifiable {
    let id: String
    let kind: TargetKind
    /// Meters
    let distance: Float
    /// Radians relative to camera heading, 0 = up, positive = clockwise/right
    let bearing: Float
    var isPhoneDevice: Bool = false
    var isLocked: Bool = false
    var isTriggered: Bool = false
    var triggerLevel: Float = 0
}

enum HeartbeatRadarStyle {
    case ble
    case motion
}

/// Call of Duty style handheld heartbeat sensor.
struct HeartbeatSensorView: View {
    let blips: [RadarBlip]
    let soundEnabled: Bool
    @Binding var expanded: Bool
    /// Round 4 mod settings.
    var maxRangeMeters: Double = 12.0
    var sweepSpeed: Double = 1.0
    var title: String = "HB SENSOR"
    var style: HeartbeatRadarStyle = .ble
    var triggered: Bool = false
    var footerText: String? = nil

    /// Seconds per full sweep at speed 1.0.
    private let baseSweepPeriod: Double = 2.0
    private var sweepPeriod: Double { baseSweepPeriod / min(max(sweepSpeed, 0.1), 5.0) }
    private var maxRange: Float { Float(min(max(maxRangeMeters, 1.0), 50.0)) }

    @State private var lastSweepAngle: Double = 0
    @State private var blipGlow: [String: Date] = [:]
    @State private var lastPing: Date = .distantPast

    private var size: CGFloat { expanded ? 250 : 150 }
    private var phosphor: Color {
        switch style {
        case .ble: return Color(red: 0.25, green: 1.0, blue: 0.55)
        case .motion: return Color(red: 0.35, green: 0.92, blue: 1.0)
        }
    }
    private var triggerRed: Color { Color(red: 1.0, green: 0.13, blue: 0.20) }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let sweep = (t.truncatingRemainder(dividingBy: sweepPeriod)) / sweepPeriod * 2 * Double.pi
            let flash = triggered ? (0.45 + 0.55 * abs(sin(t * 8))) : 0
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(LinearGradient(colors: [Color(red: 0.02, green: 0.08, blue: 0.05),
                                                  Color(red: 0.0, green: 0.03, blue: 0.03)],
                                         startPoint: .top, endPoint: .bottom))
                if triggered {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(triggerRed.opacity(0.18 * flash))
                }
                RoundedRectangle(cornerRadius: 14)
                    .stroke((triggered ? triggerRed : phosphor).opacity(triggered ? 0.95 : 0.7), lineWidth: triggered ? 2.0 : 1.5)

                Canvas { ctx, canvasSize in
                    drawRadar(ctx: ctx, canvasSize: canvasSize, sweep: sweep, now: timeline.date)
                }
                .padding(8)

                VStack {
                    HStack {
                        Text(title)
                            .font(.system(size: expanded ? 11 : 8, weight: .bold, design: .monospaced))
                            .foregroundColor((triggered ? triggerRed : phosphor).opacity(0.95))
                        Spacer()
                        Text(triggered ? "TRIG" : "\(blips.count)")
                            .font(.system(size: expanded ? 11 : 8, weight: .bold, design: .monospaced))
                            .foregroundColor((triggered ? triggerRed : phosphor).opacity(0.95))
                    }
                    Spacer()
                    HStack {
                        Text(footerText ?? nearestText)
                            .font(.system(size: expanded ? 16 : 11, weight: .heavy, design: .monospaced))
                            .foregroundColor(triggered ? triggerRed : phosphor.opacity(0.95))
                        Spacer()
                    }
                }
                .padding(8)
            }
            .frame(width: size, height: size)
            .onChange(of: sweep) { _, newValue in
                detectSweepCrossings(from: lastSweepAngle, to: newValue, now: timeline.date)
                lastSweepAngle = newValue
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { expanded.toggle() }
        }
    }

    private var nearestText: String {
        let finite = blips.map(\.distance).filter { $0.isFinite }
        guard let n = finite.min() else { return "--.-m" }
        return String(format: "%.1fm", n)
    }

    private func detectSweepCrossings(from old: Double, to new: Double, now: Date) {
        let wrapped = new < old // sweep restarted
        var hit = false
        for b in blips {
            guard b.bearing.isFinite, b.distance.isFinite else { continue }
            var a = Double(b.bearing)
            if a < 0 { a += 2 * Double.pi }
            let crossed = wrapped ? (a >= old || a < new) : (a >= old && a < new)
            if crossed {
                blipGlow[b.id] = now
                hit = true
            }
        }
        if hit && soundEnabled && !AppAudio.muted && now.timeIntervalSince(lastPing) > 0.15 {
            lastPing = now
            HeartbeatSound.shared.ping()
        }
        // prune old glows
        blipGlow = blipGlow.filter { now.timeIntervalSince($0.value) < 2.5 }
    }

    private func drawRadar(ctx: GraphicsContext, canvasSize: CGSize, sweep: Double, now: Date) {
        let c = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
        let radius = min(canvasSize.width, canvasSize.height) / 2 - 4
        let phosphor = self.phosphor

        // Range rings: 1/5, 1/2 and full max range (mod menu radar range).
        let mr = maxRange
        for ring in [mr * 0.2, mr * 0.5, mr] {
            let r = radius * CGFloat(ring / maxRange)
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            ctx.stroke(Path(ellipseIn: rect), with: .color(phosphor.opacity(0.35)), lineWidth: 1)
            if expanded {
                ctx.draw(Text(ring < 10 ? String(format: "%.1fm", ring) : String(format: "%.0fm", ring)).font(.system(size: 8, design: .monospaced)).foregroundColor(phosphor.opacity(0.6)),
                         at: CGPoint(x: c.x + 3, y: c.y - r + 6), anchor: .leading)
            }
        }
        // Cross hairs
        var cross = Path()
        cross.move(to: CGPoint(x: c.x - radius, y: c.y))
        cross.addLine(to: CGPoint(x: c.x + radius, y: c.y))
        cross.move(to: CGPoint(x: c.x, y: c.y - radius))
        cross.addLine(to: CGPoint(x: c.x, y: c.y + radius))
        ctx.stroke(cross, with: .color(phosphor.opacity(0.2)), lineWidth: 1)

        // Sweep arc with fading trail
        let trailSteps = 24
        for i in 0..<trailSteps {
            let a0 = sweep - Double(i + 1) * 0.035
            let a1 = sweep - Double(i) * 0.035
            var p = Path()
            p.move(to: c)
            p.addArc(center: c, radius: radius,
                     startAngle: .radians(a0 - .pi / 2), endAngle: .radians(a1 - .pi / 2), clockwise: false)
            p.closeSubpath()
            ctx.fill(p, with: .color(phosphor.opacity(0.28 * (1 - Double(i) / Double(trailSteps)))))
        }
        var line = Path()
        line.move(to: c)
        line.addLine(to: CGPoint(x: c.x + radius * CGFloat(sin(sweep)), y: c.y - radius * CGFloat(cos(sweep))))
        ctx.stroke(line, with: .color(phosphor.opacity(0.95)), lineWidth: 1.5)

        // Player marker
        let me = CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6)
        ctx.fill(Path(ellipseIn: me), with: .color(.white.opacity(0.9)))

        // Blips
        for b in blips {
            guard b.bearing.isFinite, b.distance.isFinite else { continue }
            let d = min(b.distance, maxRange) / maxRange
            let r = radius * CGFloat(d)
            let p = CGPoint(x: c.x + r * CGFloat(sin(b.bearing)), y: c.y - r * CGFloat(cos(b.bearing)))
            let age = blipGlow[b.id].map { now.timeIntervalSince($0) } ?? 99
            let glow = max(0, 1 - age / 2.0)
            let pulse = 0.5 + 0.5 * sin(now.timeIntervalSinceReferenceDate * 6)

            switch b.kind {
            case .uwb:
                let s: CGFloat = expanded ? 9 : 6
                var diamond = Path()
                diamond.move(to: CGPoint(x: p.x, y: p.y - s))
                diamond.addLine(to: CGPoint(x: p.x + s, y: p.y))
                diamond.addLine(to: CGPoint(x: p.x, y: p.y + s))
                diamond.addLine(to: CGPoint(x: p.x - s, y: p.y))
                diamond.closeSubpath()
                let halo = CGRect(x: p.x - s * 2, y: p.y - s * 2, width: s * 4, height: s * 4)
                ctx.fill(Path(ellipseIn: halo), with: .color(Color.orange.opacity(0.15 + 0.35 * glow + 0.1 * pulse)))
                ctx.fill(diamond, with: .color(Color(red: 1.0, green: 0.75, blue: 0.15)))
                ctx.stroke(diamond, with: .color(.red.opacity(0.9)), lineWidth: 1)
            case .friend:
                let s: CGFloat = expanded ? 9 : 6.5
                let color = Color(red: 1.0, green: 0.133, blue: 0.20)
                let haloR = s * (2 + CGFloat(pulse))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - haloR, y: p.y - haloR, width: haloR * 2, height: haloR * 2)),
                         with: .color(color.opacity(0.15 + 0.4 * glow)))
                var dia = Path()
                dia.move(to: CGPoint(x: p.x, y: p.y - s))
                dia.addLine(to: CGPoint(x: p.x + s, y: p.y))
                dia.addLine(to: CGPoint(x: p.x, y: p.y + s))
                dia.addLine(to: CGPoint(x: p.x - s, y: p.y))
                dia.closeSubpath()
                ctx.fill(dia, with: .color(color))
            case .appleBLE, .ble:
                let hot = b.isTriggered || (style == .ble && b.isPhoneDevice)
                let s: CGFloat = hot ? (expanded ? 8 : 6) : (expanded ? 5 : 3.5)
                let triggerBoost = CGFloat(min(max(b.triggerLevel, 0), 1))
                let color: Color
                if b.isTriggered {
                    color = Color(red: 1.0, green: 0.133, blue: 0.20)
                } else if style == .motion {
                    color = phosphor
                } else if hot {
                    color = Color(red: 1.0, green: 0.133, blue: 0.20)
                } else {
                    color = Color(red: 0.25, green: 0.75, blue: 0.7).opacity(0.7)
                }
                let haloR = s * (2 + CGFloat(pulse) + triggerBoost)
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - haloR, y: p.y - haloR, width: haloR * 2, height: haloR * 2)),
                         with: .color(color.opacity(hot ? 0.28 + 0.5 * glow : 0.08 + 0.2 * glow)))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - s, y: p.y - s, width: s * 2, height: s * 2)),
                         with: .color(color.opacity(hot ? 1.0 : 0.55 + 0.25 * glow)))
            }
        }
    }
}
