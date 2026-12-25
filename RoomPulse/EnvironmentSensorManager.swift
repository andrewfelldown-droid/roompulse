import Foundation
import CoreMotion
import Combine

/// Magnetometer (calibrated field, µT) + barometer (relative altitude m, pressure kPa).
final class EnvironmentSensorManager: ObservableObject {

    @Published private(set) var magneticFieldUT: Float = 0
    @Published private(set) var baselineMicroTesla: Float = 0
    @Published private(set) var magneticDeltaUT: Float = 0
    @Published private(set) var magneticAnomaly = false
    @Published private(set) var magnetometerAvailable = false
    @Published private(set) var magneticAccuracyText = "--"

    @Published private(set) var relativeAltitudeMeters: Float = 0
    @Published private(set) var pressureKPa: Float = 0
    @Published private(set) var pressureDeltaKPa: Float = 0
    @Published private(set) var pressureSpike = false
    @Published private(set) var barometerAvailable = false

    /// Micro-barometer: Pascals relative to a slow rolling baseline.
    @Published private(set) var baselinePa: Double = 0
    @Published private(set) var microDeltaPa: Double = 0
    @Published private(set) var microHistoryPa: [Double] = []
    @Published private(set) var microPulseActive = false
    @Published private(set) var lastPulsePeakPa: Double = 0
    @Published private(set) var microPulseEventCount: Int = 0

    /// Incremented each time a NEW anomaly begins (rising edge), used to auto-drop markers.
    @Published private(set) var anomalyEventCount: Int = 0

    /// Round 4 mod settings.
    var anomalyThresholdUT: Float = 25
    var spikeThresholdKPa: Float = 0.02
    var microSensitivityPa: Double = 4.0
    @Published private(set) var magnetometerEnabled = true
    @Published private(set) var barometerEnabled = true

    private let motion = CMMotionManager()
    private let altimeter = CMAltimeter()
    private var baselineSamples: [Float] = []
    private var baselineLocked = false
    private var wasAnomaly = false
    private var pressureBaseline: Float? = nil
    private var lastSpikeTime = Date.distantPast
    private var microBaselinePa: Double? = nil
    private var lastMicroPulseTime = Date.distantPast
    private let microHistoryLimit = 45
    private let microBaselineAlpha = 0.04
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        startMagnetometer()
        startBarometer()
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
        altimeter.stopRelativeAltitudeUpdates()
        started = false
    }

    /// Re-learn the room's background magnetic field from the next few seconds of samples.
    func recalibrateBaseline() {
        baselineSamples.removeAll()
        baselineLocked = false
    }

    /// Round 4: turn magnetometer updates on/off live.
    func setMagnetometerEnabled(_ on: Bool) {
        guard on != magnetometerEnabled else { return }
        magnetometerEnabled = on
        if on {
            startMagnetometer()
        } else {
            motion.stopDeviceMotionUpdates()
            magneticAnomaly = false
            wasAnomaly = false
            magneticDeltaUT = 0
        }
    }

    /// Round 4: turn barometer updates on/off live.
    func setBarometerEnabled(_ on: Bool) {
        guard on != barometerEnabled else { return }
        barometerEnabled = on
        if on {
            startBarometer()
        } else {
            altimeter.stopRelativeAltitudeUpdates()
            pressureSpike = false
            microPulseActive = false
        }
    }

    /// Instantly snap the micro-barometer baseline to the current pressure.
    func rezeroMicroBaro() {
        let current = baselinePa + microDeltaPa
        guard current.isFinite, current > 0 else { return }
        microBaselinePa = current
        baselinePa = current
        microDeltaPa = 0
        microPulseActive = false
    }

    private func startMagnetometer() {
        guard magnetometerEnabled else { return }
        guard motion.isDeviceMotionAvailable else {
            magnetometerAvailable = false
            return
        }
        magnetometerAvailable = true
        motion.deviceMotionUpdateInterval = 1.0 / 20.0
        motion.startDeviceMotionUpdates(using: .xMagneticNorthZVertical, to: .main) { [weak self] dm, _ in
            guard let self = self, let dm = dm else { return }
            let f = dm.magneticField.field
            let mag = Float((f.x * f.x + f.y * f.y + f.z * f.z).squareRoot())
            guard mag.isFinite, mag > 1, mag < 2000 else { return }
            self.magneticFieldUT = mag
            switch dm.magneticField.accuracy {
            case .uncalibrated: self.magneticAccuracyText = "uncal"
            case .low: self.magneticAccuracyText = "low"
            case .medium: self.magneticAccuracyText = "med"
            case .high: self.magneticAccuracyText = "high"
            @unknown default: self.magneticAccuracyText = "--"
            }
            self.updateBaseline(mag)
        }
    }

    private func updateBaseline(_ mag: Float) {
        if !baselineLocked {
            baselineSamples.append(mag)
            // ~3 seconds at 20 Hz
            if baselineSamples.count >= 60 {
                let sorted = baselineSamples.sorted()
                baselineMicroTesla = sorted[sorted.count / 2]
                baselineLocked = true
            } else {
                baselineMicroTesla = baselineSamples.reduce(0, +) / Float(baselineSamples.count)
            }
        }
        let delta = magneticFieldUT - baselineMicroTesla
        magneticDeltaUT = delta
        let anomaly = baselineLocked && abs(delta) > anomalyThresholdUT
        magneticAnomaly = anomaly
        if anomaly && !wasAnomaly {
            anomalyEventCount += 1
        }
        wasAnomaly = anomaly

        // Slowly adapt baseline while NOT anomalous so room changes settle in.
        if baselineLocked && !anomaly {
            baselineMicroTesla = baselineMicroTesla * 0.995 + mag * 0.005
        }
    }

    private func startBarometer() {
        guard barometerEnabled else { return }
        guard CMAltimeter.isRelativeAltitudeAvailable() else {
            barometerAvailable = false
            return
        }
        barometerAvailable = true
        altimeter.startRelativeAltitudeUpdates(to: .main) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            self.relativeAltitudeMeters = data.relativeAltitude.floatValue
            let kPa = data.pressure.floatValue
            guard kPa.isFinite, kPa > 30, kPa < 120 else { return }
            self.pressureKPa = kPa
            self.updateMicroBaro(kPa: Double(kPa))
            if let base = self.pressureBaseline {
                let d = kPa - base
                self.pressureDeltaKPa = d
                // ~0.02 kPa ~ 1.7 m of air; doors produce small fast spikes.
                if abs(d) > self.spikeThresholdKPa && Date().timeIntervalSince(self.lastSpikeTime) > 1.5 {
                    self.pressureSpike = true
                    self.lastSpikeTime = Date()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                        self?.pressureSpike = false
                    }
                }
                // Slow baseline follow
                self.pressureBaseline = base * 0.98 + kPa * 0.02
            } else {
                self.pressureBaseline = kPa
            }
        }
    }

    private func updateMicroBaro(kPa: Double) {
        let currentPa = kPa * 1000.0
        guard currentPa.isFinite else { return }
        if microBaselinePa == nil {
            microBaselinePa = currentPa
            baselinePa = currentPa
            microDeltaPa = 0
            appendMicroHistory(0)
            return
        }
        guard var baseline = microBaselinePa, baseline.isFinite else {
            microBaselinePa = currentPa
            baselinePa = currentPa
            return
        }
        let delta = currentPa - baseline
        guard delta.isFinite else { return }
        microDeltaPa = delta
        baselinePa = baseline
        appendMicroHistory(delta)

        let threshold = min(max(microSensitivityPa, 1.5), 20.0)
        if abs(delta) >= threshold && Date().timeIntervalSince(lastMicroPulseTime) > 1.8 {
            microPulseActive = true
            lastPulsePeakPa = delta
            lastMicroPulseTime = Date()
            microPulseEventCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.microPulseActive = false
            }
        }

        // Slow EMA so weather drift zeros out while fast air waves remain visible.
        baseline = baseline * (1.0 - microBaselineAlpha) + currentPa * microBaselineAlpha
        if baseline.isFinite {
            microBaselinePa = baseline
            baselinePa = baseline
        }
    }

    private func appendMicroHistory(_ sample: Double) {
        guard sample.isFinite else { return }
        microHistoryPa.append(sample)
        let extra = microHistoryPa.count - microHistoryLimit
        if extra > 0 {
            microHistoryPa.removeFirst(extra)
        }
    }
}
