import SwiftUI

/// Full-screen flash on the lost phone when the finder taps Ping.
struct PhoneFinderFlashView: View {
    @State private var animate = false

    var body: some View {
        let gold = Color(red: 1.0, green: 0.82, blue: 0.18)
        ZStack {
            Color.white.opacity(animate ? 0.08 : 0.72)
            RoundedRectangle(cornerRadius: 40)
                .stroke(gold, lineWidth: 12)
                .shadow(color: gold, radius: 28)
                .padding(6)
                .opacity(animate ? 0.2 : 1)
            VStack(spacing: 8) {
                Text("PHONE FINDER")
                    .font(.system(size: 14, weight: .black, design: .monospaced))
                Text("PING · I'M HERE")
                    .font(.system(size: 26, weight: .heavy, design: .monospaced))
            }
            .foregroundColor(.black)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(gold.opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .offset(y: -80)
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeOut(duration: 1.5)) { animate = true }
        }
    }
}

/// Distance pill + off-screen edge arrow for the pixel-fog estimate.
struct PhoneFinderHUDOverlay: View {
    let estimate: PhoneFinderManager.Estimate?
    let projected: CGPoint?
    let behind: Bool
    let viewSize: CGSize

    var body: some View {
        GeometryReader { geo in
            let size = geo.size.width > 1 ? geo.size : viewSize
            ZStack {
                if let estimate {
                    distancePill(estimate)
                        .position(pillPoint(estimate: estimate, size: size))
                    if needsEdgeArrow(size: size) {
                        edgeArrow(size: size)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func distancePill(_ estimate: PhoneFinderManager.Estimate) -> some View {
        VStack(spacing: 2) {
            Text(estimate.uwbLocked ? "UWB FOG" : "PIXEL FOG")
                .font(.system(size: 9, weight: .black, design: .monospaced))
            Text(String(format: "%.2fm", estimate.distanceMeters))
                .font(.system(size: 16, weight: .heavy, design: .monospaced))
            Text(String(format: "±%.2fm · %@", estimate.uncertaintyMeters, estimate.label))
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .lineLimit(1)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.62))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(estimate.uwbLocked ? Color(red: 1.0, green: 0.82, blue: 0.18) : Color(red: 0.35, green: 0.95, blue: 1.0), lineWidth: 1.2)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func pillPoint(estimate: PhoneFinderManager.Estimate, size: CGSize) -> CGPoint {
        if let projected, projected.x.isFinite, projected.y.isFinite, !behind,
           projected.x > 24, projected.y > 80,
           projected.x < size.width - 24, projected.y < size.height - 80 {
            return CGPoint(x: projected.x, y: max(projected.y - 36, 88))
        }
        return CGPoint(x: size.width * 0.5, y: 118)
    }

    private func needsEdgeArrow(size: CGSize) -> Bool {
        guard let projected, projected.x.isFinite, projected.y.isFinite else { return estimate != nil }
        if behind { return true }
        let inset: CGFloat = 28
        return projected.x < inset || projected.y < inset + 70
            || projected.x > size.width - inset || projected.y > size.height - inset
    }

    private func edgeArrow(size: CGSize) -> some View {
        let target = projected ?? CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        var dx = target.x - cx
        var dy = target.y - cy
        if behind {
            dx = -dx
            dy = -dy
        }
        if abs(dx) < 0.5 && abs(dy) < 0.5 { dy = -1 }
        let angle = atan2(dy, dx)
        let margin: CGFloat = 34
        let edge = edgePoint(cx: cx, cy: cy, dx: dx, dy: dy, size: size, margin: margin)
        return Image(systemName: "arrowtriangle.right.fill")
            .font(.system(size: 18, weight: .black))
            .foregroundColor(Color(red: 1.0, green: 0.82, blue: 0.18))
            .shadow(color: Color.orange.opacity(0.9), radius: 6)
            .rotationEffect(.radians(angle))
            .position(edge)
    }

    private func edgePoint(cx: CGFloat, cy: CGFloat, dx: CGFloat, dy: CGFloat, size: CGSize, margin: CGFloat) -> CGPoint {
        let minX = margin
        let maxX = max(size.width - margin, margin)
        let minY = margin + 64
        let maxY = max(size.height - margin - 24, minY)
        var t = CGFloat.greatestFiniteMagnitude
        if dx > 0.001 { t = min(t, (maxX - cx) / dx) }
        if dx < -0.001 { t = min(t, (minX - cx) / dx) }
        if dy > 0.001 { t = min(t, (maxY - cy) / dy) }
        if dy < -0.001 { t = min(t, (minY - cy) / dy) }
        if !t.isFinite || t <= 0 { t = 1 }
        let x = min(max(cx + dx * t, minX), maxX)
        let y = min(max(cy + dy * t, minY), maxY)
        return CGPoint(x: x, y: y)
    }
}
