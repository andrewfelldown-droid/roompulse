import SwiftUI

/// Round 4: dark tactical translucent Mod Menu, opened from the MODS button in the top HUD.
struct ModMenuView: View {
    @ObservedObject var settings: ModMenuSettings
    let onDone: () -> Void

    private let cyan = Color(red: 0.2, green: 1.0, blue: 0.9)

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    lidarSection
                    bleSection
                    beaconSection
                    uwbSection
                    finderSection
                    sonarSection
                    magSection
                    baroSection
                    rfSection
                    fusionSection
                }
                .padding(12)
            }
            footer
        }
        .background(
            ZStack {
                Color.black.opacity(0.82)
                LinearGradient(colors: [cyan.opacity(0.08), Color.clear], startPoint: .top, endPoint: .bottom)
            }
        )
        .overlay(Rectangle().fill(cyan.opacity(0.5)).frame(width: 1), alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "slider.horizontal.3")
                .foregroundColor(cyan)
            Text("TACTICAL MOD MENU")
                .font(.system(size: 14, weight: .black, design: .monospaced))
                .foregroundColor(cyan)
            Spacer()
            Button(action: onDone) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(.white.opacity(0.8))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.5))
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { settings.resetToDefaults() }
            } label: {
                Label("Reset Defaults", systemImage: "arrow.counterclockwise")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.orange.opacity(0.85))
                    .foregroundColor(.black)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            Spacer()
            Button(action: onDone) {
                Text("DONE")
                    .font(.system(size: 13, weight: .black, design: .monospaced))
                    .padding(.horizontal, 22)
                    .padding(.vertical, 9)
                    .background(cyan.opacity(0.9))
                    .foregroundColor(.black)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(Color.black.opacity(0.55))
    }

    // MARK: - Sections

    private var lidarSection: some View {
        ModSection(icon: "cube.transparent", title: "LIDAR & ORBS") {
            ModToggleRow(title: "LiDAR Neon Mesh", isOn: $settings.lidarMeshEnabled)
            Button {
                settings.meshView = settings.meshView.next()
            } label: {
                HStack {
                    Text("View Mode")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    Spacer()
                    Text(settings.meshView.title.uppercased())
                        .font(.system(size: 11, weight: .black, design: .monospaced))
                        .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
                }
            }
            .buttonStyle(.plain)
            ModSliderRow(title: "Mesh Opacity", valueText: String(format: "%.0f%%", settings.meshOpacity * 100),
                         value: $settings.meshOpacity, range: 0.08...1.0)
            ModToggleRow(title: "Tap to Launch Neon Orbs", isOn: $settings.orbTapEnabled)
            ModSliderRow(title: "Orb Launch Speed", valueText: String(format: "%.1f m/s", settings.orbLaunchSpeed),
                         value: $settings.orbLaunchSpeed, range: 2.0...16.0)
            ModSliderRow(title: "Orb Bounce Strength", valueText: String(format: "%.2f", settings.orbRestitution),
                         value: $settings.orbRestitution, range: 0.1...1.0)
        }
    }

    private var bleSection: some View {
        ModSection(icon: "dot.radiowaves.left.and.right", title: "PASSIVE BLE SCANNER") {
            ModToggleRow(title: "BLE Scan", isOn: $settings.bleScanEnabled)
            ModToggleRow(title: settings.bleSpamAll ? "BLE Spam: ALL live pings" : "BLE Spam: CLEAN filtered", isOn: $settings.bleSpamAll)
            ModToggleRow(title: "App Sound", isOn: $settings.soundEnabled)
            Button {
                settings.bleFilter = settings.bleFilter.next()
            } label: {
                HStack {
                    Text("BLE Filter")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    Spacer()
                    Text(settings.bleFilter.title.uppercased())
                        .font(.system(size: 11, weight: .black, design: .monospaced))
                        .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
                }
            }
            .buttonStyle(.plain)
            ModSliderRowD(title: "RSSI Smoothing (new sample weight)", valueText: String(format: "%.2f", settings.bleSmoothing),
                          value: $settings.bleSmoothing, range: 0.05...0.90)
            ModSliderRowD(title: "Path-Loss Exponent (distance scale)", valueText: String(format: "n = %.1f", settings.blePathLossExponent),
                          value: $settings.blePathLossExponent, range: 1.6...4.0)
            ModSliderRowD(title: "Trigger Sensitivity", valueText: String(format: "%.1f dBm", settings.bleTriggerThresholdDBm),
                          value: $settings.bleTriggerThresholdDBm, range: 2.0...10.0)
            ModToggleRow(title: "Tripwire Mode", isOn: $settings.bleTripwireEnabled)
        }
    }

    private var beaconSection: some View {
        ModSection(icon: "antenna.radiowaves.left.and.right", title: "FRIEND BEACON (TX)") {
            ModToggleRow(title: "Beacon Transmit", isOn: $settings.beaconTxEnabled)
            ModSliderRowD(title: "Ping Burst Count", valueText: "\(settings.pingBurstCount)x",
                          value: Binding(get: { Double(settings.pingBurstCount) },
                                         set: { settings.pingBurstCount = min(max(Int($0.rounded()), 1), 6) }),
                          range: 1...6, step: 1)
        }
    }

    private var uwbSection: some View {
        ModSection(icon: "scope", title: "UWB 3D LOCK") {
            ModToggleRow(title: "UWB Lock", isOn: $settings.uwbEnabled)
        }
    }

    private var finderSection: some View {
        ModSection(icon: "iphone.radiowaves.left.and.right", title: "PHONE FINDER") {
            ModToggleRow(title: "Be Found", isOn: $settings.beFoundEnabled)
            ModSliderRow(title: "Fog Density", valueText: String(format: "%.0f%%", settings.fogDensity * 100),
                         value: $settings.fogDensity, range: 0.12...1.0)
            ModSliderRow(title: "Fog Color", valueText: String(format: "%.0f°", settings.fogHue * 360),
                         value: $settings.fogHue, range: 0.0...1.0)
        }
    }

    private var sonarSection: some View {
        ModSection(icon: "waveform", title: "ACOUSTIC SONAR") {
            ModToggleRow(title: "Sonar", isOn: $settings.sonarEnabled)
            ModSliderRow(title: "Chirp Gain", valueText: String(format: "%.0f%%", settings.sonarChirpGain * 100),
                         value: $settings.sonarChirpGain, range: 0.1...1.0)
            ModSliderRow(title: "Echo Sensitivity", valueText: String(format: "%.2fx", settings.sonarSensitivity),
                         value: $settings.sonarSensitivity, range: 0.2...2.5)
        }
    }

    private var magSection: some View {
        ModSection(icon: "magnet", title: "MAGNETOMETER") {
            ModToggleRow(title: "Magnetometer", isOn: $settings.magnetometerEnabled)
            ModToggleRow(title: "Auto-Pin MAG Markers", isOn: $settings.autoPinMagMarkers)
            ModSliderRowD(title: "Anomaly Threshold", valueText: String(format: "%.0f µT", settings.magAnomalyThresholdUT),
                          value: $settings.magAnomalyThresholdUT, range: 5.0...100.0)
        }
    }

    private var baroSection: some View {
        ModSection(icon: "gauge.with.dots.needle.bottom.50percent", title: "BAROMETER") {
            ModToggleRow(title: "Barometer", isOn: $settings.barometerEnabled)
            ModSliderRowD(title: "Pressure Spike Threshold", valueText: String(format: "%.3f kPa", settings.baroSpikeThresholdKPa),
                          value: $settings.baroSpikeThresholdKPa, range: 0.005...0.10)
            ModSliderRowD(title: "Micro Sens", valueText: String(format: "%.1f Pa", settings.microSensitivityPa),
                          value: $settings.microSensitivityPa, range: 1.5...20.0)
        }
    }

    private var rfSection: some View {
        ModSection(icon: "aqi.medium", title: "3D RF HEATMAP") {
            ModToggleRow(title: "RF Heatmap", isOn: $settings.rfHeatmapEnabled)
            ModSliderRow(title: "Cloud Opacity", valueText: String(format: "%.0f%%", settings.rfCloudOpacity * 100),
                         value: $settings.rfCloudOpacity, range: 0.10...0.80)
            ModSliderRow(title: "Cloud Spacing", valueText: String(format: "%.2f m", settings.rfCloudSpacingMeters),
                         value: $settings.rfCloudSpacingMeters, range: 0.15...1.0)
        }
    }

    private var fusionSection: some View {
        ModSection(icon: "heart.fill", title: "SENSOR FUSION & HEARTBEAT HUD") {
            ModSliderRowD(title: "Fusion Weight (0% Sonar … 100% LiDAR)",
                          valueText: String(format: "%.0f%% LiDAR", settings.fusionLidarWeight * 100),
                          value: $settings.fusionLidarWeight, range: 0.0...1.0)
            ModSliderRowD(title: "Agreement Window", valueText: String(format: "%.2f m", settings.fusionAgreementWindowM),
                          value: $settings.fusionAgreementWindowM, range: 0.10...1.50)
            ModSliderRowD(title: "Radar Max Range", valueText: String(format: "%.0f m", settings.radarMaxRangeM),
                          value: $settings.radarMaxRangeM, range: 3.0...25.0)
            ModSliderRowD(title: "Radar Sweep Speed", valueText: String(format: "%.2fx", settings.radarSweepSpeed),
                          value: $settings.radarSweepSpeed, range: 0.3...2.5)
        }
    }
}

// MARK: - Building blocks

private struct ModSection<Content: View>: View {
    let icon: String
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .black, design: .monospaced))
            }
            .foregroundColor(Color(red: 0.2, green: 1.0, blue: 0.9))
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.12), lineWidth: 1))
    }
}

private struct ModToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                Text(isOn ? "ON" : "OFF")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(isOn ? .green : .white.opacity(0.4))
            }
        }
        .toggleStyle(SwitchToggleStyle(tint: Color(red: 0.1, green: 0.8, blue: 0.7)))
    }
}

private struct ModSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Float
    let range: ClosedRange<Float>

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.8, blue: 0.3))
            }
            Slider(value: $value, in: range)
                .tint(Color(red: 0.2, green: 1.0, blue: 0.9))
        }
    }
}

private struct ModSliderRowD: View {
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.8, blue: 0.3))
            }
            if let step = step {
                Slider(value: $value, in: range, step: step)
                    .tint(Color(red: 0.2, green: 1.0, blue: 0.9))
            } else {
                Slider(value: $value, in: range)
                    .tint(Color(red: 0.2, green: 1.0, blue: 0.9))
            }
        }
    }
}
