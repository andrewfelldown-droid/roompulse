import Foundation
import Combine

/// Round 4: Tactical Mod Menu settings.
/// Single source of truth for every ON/OFF toggle and strength/sensitivity slider.
/// Every value is persisted in UserDefaults and applied live by AppModel.
final class ModMenuSettings: ObservableObject {

    enum D {
        static let lidarMeshEnabled = true
        static let meshViewMode = MeshViewMode.wireframe.rawValue
        static let meshOpacity: Float = 0.55
        static let orbLaunchSpeed: Float = 7.5
        static let orbRestitution: Float = 0.72
        static let orbTapEnabled = false
        static let bleScanEnabled = true
        static let bleAppleOnly = false
        static let bleFilterMode = BLEFilterMode.all.rawValue
        static let bleSmoothing: Double = 0.25
        static let blePathLossExponent: Double = 2.4
        static let beaconTxEnabled = true
        static let pingBurstCount = 3
        static let uwbEnabled = true
        static let sonarEnabled = false
        static let sonarChirpGain: Float = 0.55
        static let sonarSensitivity: Float = 1.0
        static let magnetometerEnabled = true
        static let autoPinMagMarkers = true
        static let magAnomalyThresholdUT: Double = 25.0
        static let barometerEnabled = true
        static let baroSpikeThresholdKPa: Double = 0.02
        static let microSensitivityPa: Double = 4.0
        static let rfHeatmapEnabled = false
        static let rfCloudOpacity: Float = 0.35
        static let rfCloudSpacingMeters: Float = 0.35
        static let fusionLidarWeight: Double = 0.80
        static let fusionAgreementWindowM: Double = 0.35
        static let radarMaxRangeM: Double = 12.0
        static let radarSweepSpeed: Double = 1.0
        static let showPhones = true
        static let showLaptops = true
        static let showTVsSpeakers = true
        static let showRoutersOther = true
        static let soundEnabled = false
        static let bleTriggerThresholdDBm: Double = 4.8
        static let bleTripwireEnabled = false
        static let bleSpamAll = false
        static let beFoundEnabled = false
        static let fogDensity: Float = 0.55
        static let fogHue: Float = 0.52
    }

    private enum K {
        static let prefix = "roompulse.mods."
        static func key(_ n: String) -> String { prefix + n }
    }

    private let ud = UserDefaults.standard
    private var loading = true

    // MARK: LiDAR & Orbs
    @Published var lidarMeshEnabled: Bool = D.lidarMeshEnabled { didSet { saveBool(lidarMeshEnabled, "lidarMeshEnabled") } }
    @Published var meshViewMode: Int = D.meshViewMode { didSet { saveInt(meshViewMode, "meshViewMode") } }
    @Published var meshOpacity: Float = D.meshOpacity { didSet { saveFloat(meshOpacity, "meshOpacity") } }
    @Published var orbLaunchSpeed: Float = D.orbLaunchSpeed { didSet { saveFloat(orbLaunchSpeed, "orbLaunchSpeed") } }
    @Published var orbRestitution: Float = D.orbRestitution { didSet { saveFloat(orbRestitution, "orbRestitution") } }
    @Published var orbTapEnabled: Bool = D.orbTapEnabled { didSet { saveBool(orbTapEnabled, "orbTapEnabled") } }

    // MARK: Passive BLE
    @Published var bleScanEnabled: Bool = D.bleScanEnabled { didSet { saveBool(bleScanEnabled, "bleScanEnabled") } }
    @Published var bleAppleOnly: Bool = D.bleAppleOnly { didSet { saveBool(bleAppleOnly, "bleAppleOnly") } }
    @Published var bleFilterMode: Int = D.bleFilterMode { didSet { saveInt(bleFilterMode, "bleFilterMode") } }

    var meshView: MeshViewMode {
        get { MeshViewMode.fromPersisted(meshViewMode) }
        set { meshViewMode = newValue.rawValue }
    }

    var bleFilter: BLEFilterMode {
        get { BLEFilterMode(rawValue: bleFilterMode) ?? .all }
        set { bleFilterMode = newValue.rawValue }
    }
    @Published var bleSmoothing: Double = D.bleSmoothing { didSet { saveDouble(bleSmoothing, "bleSmoothing") } }
    @Published var blePathLossExponent: Double = D.blePathLossExponent { didSet { saveDouble(blePathLossExponent, "blePathLossExponent") } }

    // MARK: Friend Beacon
    @Published var beaconTxEnabled: Bool = D.beaconTxEnabled { didSet { saveBool(beaconTxEnabled, "beaconTxEnabled") } }
    @Published var pingBurstCount: Int = D.pingBurstCount { didSet { saveInt(pingBurstCount, "pingBurstCount") } }

    // MARK: UWB
    @Published var uwbEnabled: Bool = D.uwbEnabled { didSet { saveBool(uwbEnabled, "uwbEnabled") } }

    // MARK: Sonar
    @Published var sonarEnabled: Bool = D.sonarEnabled { didSet { saveBool(sonarEnabled, "sonarEnabled") } }
    @Published var sonarChirpGain: Float = D.sonarChirpGain { didSet { saveFloat(sonarChirpGain, "sonarChirpGain") } }
    @Published var sonarSensitivity: Float = D.sonarSensitivity { didSet { saveFloat(sonarSensitivity, "sonarSensitivity") } }

    // MARK: Magnetometer
    @Published var magnetometerEnabled: Bool = D.magnetometerEnabled { didSet { saveBool(magnetometerEnabled, "magnetometerEnabled") } }
    @Published var autoPinMagMarkers: Bool = D.autoPinMagMarkers { didSet { saveBool(autoPinMagMarkers, "autoPinMagMarkers") } }
    @Published var magAnomalyThresholdUT: Double = D.magAnomalyThresholdUT { didSet { saveDouble(magAnomalyThresholdUT, "magAnomalyThresholdUT") } }

    // MARK: Barometer
    @Published var barometerEnabled: Bool = D.barometerEnabled { didSet { saveBool(barometerEnabled, "barometerEnabled") } }
    @Published var baroSpikeThresholdKPa: Double = D.baroSpikeThresholdKPa { didSet { saveDouble(baroSpikeThresholdKPa, "baroSpikeThresholdKPa") } }
    @Published var microSensitivityPa: Double = D.microSensitivityPa { didSet { saveDouble(microSensitivityPa, "microSensitivityPa") } }

    // MARK: RF Heatmap
    @Published var rfHeatmapEnabled: Bool = D.rfHeatmapEnabled { didSet { saveBool(rfHeatmapEnabled, "rfHeatmapEnabled") } }
    @Published var rfCloudOpacity: Float = D.rfCloudOpacity { didSet { saveFloat(rfCloudOpacity, "rfCloudOpacity") } }
    @Published var rfCloudSpacingMeters: Float = D.rfCloudSpacingMeters { didSet { saveFloat(rfCloudSpacingMeters, "rfCloudSpacingMeters") } }

    // MARK: Fusion & Heartbeat
    @Published var fusionLidarWeight: Double = D.fusionLidarWeight { didSet { saveDouble(fusionLidarWeight, "fusionLidarWeight") } }
    @Published var fusionAgreementWindowM: Double = D.fusionAgreementWindowM { didSet { saveDouble(fusionAgreementWindowM, "fusionAgreementWindowM") } }
    @Published var radarMaxRangeM: Double = D.radarMaxRangeM { didSet { saveDouble(radarMaxRangeM, "radarMaxRangeM") } }
    @Published var radarSweepSpeed: Double = D.radarSweepSpeed { didSet { saveDouble(radarSweepSpeed, "radarSweepSpeed") } }

    // MARK: BLE category visibility
    @Published var showPhones: Bool = D.showPhones { didSet { saveBool(showPhones, "showPhones") } }
    @Published var showLaptops: Bool = D.showLaptops { didSet { saveBool(showLaptops, "showLaptops") } }
    @Published var showTVsSpeakers: Bool = D.showTVsSpeakers { didSet { saveBool(showTVsSpeakers, "showTVsSpeakers") } }
    @Published var showRoutersOther: Bool = D.showRoutersOther { didSet { saveBool(showRoutersOther, "showRoutersOther") } }
    @Published var soundEnabled: Bool = D.soundEnabled { didSet { saveBool(soundEnabled, "soundEnabled") } }
    @Published var bleTriggerThresholdDBm: Double = D.bleTriggerThresholdDBm { didSet { saveDouble(bleTriggerThresholdDBm, "bleTriggerThresholdDBm") } }
    @Published var bleTripwireEnabled: Bool = D.bleTripwireEnabled { didSet { saveBool(bleTripwireEnabled, "bleTripwireEnabled") } }
    /// false = CLEAN high-confidence static markers. true = ALL live BLE pings.
    @Published var bleSpamAll: Bool = D.bleSpamAll { didSet { saveBool(bleSpamAll, "bleSpamAll") } }
    /// Lost-phone mode: advertise on the local network so a finder can pair and ping.
    @Published var beFoundEnabled: Bool = D.beFoundEnabled { didSet { saveBool(beFoundEnabled, "beFoundEnabled") } }
    @Published var fogDensity: Float = D.fogDensity { didSet { saveFloat(fogDensity, "fogDensity") } }
    @Published var fogHue: Float = D.fogHue { didSet { saveFloat(fogHue, "fogHue") } }

    var bleSpamTitle: String { bleSpamAll ? "BLE: ALL" : "BLE: CLEAN" }

    func isCategoryVisible(_ category: DeviceCategory) -> Bool {
        switch category {
        case .phone: return showPhones
        case .laptop: return showLaptops
        case .tvAudio: return showTVsSpeakers
        case .routerOther: return showRoutersOther
        }
    }

    func toggleCategory(_ category: DeviceCategory) {
        switch category {
        case .phone: showPhones.toggle()
        case .laptop: showLaptops.toggle()
        case .tvAudio: showTVsSpeakers.toggle()
        case .routerOther: showRoutersOther.toggle()
        }
    }

    init() {
        load()
        loading = false
    }

    // MARK: - Persistence

    private func load() {
        lidarMeshEnabled = loadBool("lidarMeshEnabled", D.lidarMeshEnabled)
        meshViewMode = MeshViewMode.fromPersisted(loadInt("meshViewMode", D.meshViewMode)).rawValue
        meshOpacity = clampF(loadFloat("meshOpacity", D.meshOpacity), 0.08, 1.0)
        orbLaunchSpeed = clampF(loadFloat("orbLaunchSpeed", D.orbLaunchSpeed), 2.0, 16.0)
        orbRestitution = clampF(loadFloat("orbRestitution", D.orbRestitution), 0.1, 1.0)
        orbTapEnabled = loadBool("orbTapEnabled", D.orbTapEnabled)
        bleScanEnabled = loadBool("bleScanEnabled", D.bleScanEnabled)
        bleAppleOnly = loadBool("bleAppleOnly", D.bleAppleOnly)
        // New installs and upgrades default to All so nearby BLE devices show immediately.
        bleFilterMode = min(max(loadInt("bleFilterMode", D.bleFilterMode), 0), 2)
        bleSmoothing = clampD(loadDouble("bleSmoothing", D.bleSmoothing), 0.05, 0.90)
        blePathLossExponent = clampD(loadDouble("blePathLossExponent", D.blePathLossExponent), 1.6, 4.0)
        beaconTxEnabled = loadBool("beaconTxEnabled", D.beaconTxEnabled)
        pingBurstCount = min(max(loadInt("pingBurstCount", D.pingBurstCount), 1), 6)
        uwbEnabled = loadBool("uwbEnabled", D.uwbEnabled)
        sonarEnabled = loadBool("sonarEnabled", D.sonarEnabled)
        sonarChirpGain = clampF(loadFloat("sonarChirpGain", D.sonarChirpGain), 0.1, 1.0)
        sonarSensitivity = clampF(loadFloat("sonarSensitivity", D.sonarSensitivity), 0.2, 2.5)
        magnetometerEnabled = loadBool("magnetometerEnabled", D.magnetometerEnabled)
        autoPinMagMarkers = loadBool("autoPinMagMarkers", D.autoPinMagMarkers)
        magAnomalyThresholdUT = clampD(loadDouble("magAnomalyThresholdUT", D.magAnomalyThresholdUT), 5.0, 100.0)
        barometerEnabled = loadBool("barometerEnabled", D.barometerEnabled)
        baroSpikeThresholdKPa = clampD(loadDouble("baroSpikeThresholdKPa", D.baroSpikeThresholdKPa), 0.005, 0.10)
        microSensitivityPa = clampD(loadDouble("microSensitivityPa", D.microSensitivityPa), 1.5, 20.0)
        rfHeatmapEnabled = loadBool("rfHeatmapEnabled", D.rfHeatmapEnabled)
        rfCloudOpacity = clampF(loadFloat("rfCloudOpacity", D.rfCloudOpacity), 0.10, 0.80)
        rfCloudSpacingMeters = clampF(loadFloat("rfCloudSpacingMeters", D.rfCloudSpacingMeters), 0.15, 1.0)
        fusionLidarWeight = clampD(loadDouble("fusionLidarWeight", D.fusionLidarWeight), 0.0, 1.0)
        fusionAgreementWindowM = clampD(loadDouble("fusionAgreementWindowM", D.fusionAgreementWindowM), 0.10, 1.50)
        radarMaxRangeM = clampD(loadDouble("radarMaxRangeM", D.radarMaxRangeM), 3.0, 25.0)
        radarSweepSpeed = clampD(loadDouble("radarSweepSpeed", D.radarSweepSpeed), 0.3, 2.5)
        showPhones = loadBool("showPhones", D.showPhones)
        showLaptops = loadBool("showLaptops", D.showLaptops)
        showTVsSpeakers = loadBool("showTVsSpeakers", D.showTVsSpeakers)
        showRoutersOther = loadBool("showRoutersOther", D.showRoutersOther)
        // Always start muted on launch so BLE/radar audio cannot spam on open.
        soundEnabled = false
        bleTriggerThresholdDBm = clampD(loadDouble("bleTriggerThresholdDBm", D.bleTriggerThresholdDBm), 2.0, 10.0)
        bleTripwireEnabled = loadBool("bleTripwireEnabled", D.bleTripwireEnabled)
        bleSpamAll = loadBool("bleSpamAll", D.bleSpamAll)
        beFoundEnabled = loadBool("beFoundEnabled", D.beFoundEnabled)
        fogDensity = clampF(loadFloat("fogDensity", D.fogDensity), 0.12, 1.0)
        fogHue = clampF(loadFloat("fogHue", D.fogHue), 0.0, 1.0)
    }

    /// Restore every toggle and slider to its default and persist.
    func resetToDefaults() {
        lidarMeshEnabled = D.lidarMeshEnabled
        meshViewMode = D.meshViewMode
        meshOpacity = D.meshOpacity
        orbLaunchSpeed = D.orbLaunchSpeed
        orbRestitution = D.orbRestitution
        orbTapEnabled = D.orbTapEnabled
        bleScanEnabled = D.bleScanEnabled
        bleAppleOnly = D.bleAppleOnly
        bleFilterMode = D.bleFilterMode
        bleSmoothing = D.bleSmoothing
        blePathLossExponent = D.blePathLossExponent
        beaconTxEnabled = D.beaconTxEnabled
        pingBurstCount = D.pingBurstCount
        uwbEnabled = D.uwbEnabled
        sonarEnabled = D.sonarEnabled
        sonarChirpGain = D.sonarChirpGain
        sonarSensitivity = D.sonarSensitivity
        magnetometerEnabled = D.magnetometerEnabled
        autoPinMagMarkers = D.autoPinMagMarkers
        magAnomalyThresholdUT = D.magAnomalyThresholdUT
        barometerEnabled = D.barometerEnabled
        baroSpikeThresholdKPa = D.baroSpikeThresholdKPa
        microSensitivityPa = D.microSensitivityPa
        rfHeatmapEnabled = D.rfHeatmapEnabled
        rfCloudOpacity = D.rfCloudOpacity
        rfCloudSpacingMeters = D.rfCloudSpacingMeters
        fusionLidarWeight = D.fusionLidarWeight
        fusionAgreementWindowM = D.fusionAgreementWindowM
        radarMaxRangeM = D.radarMaxRangeM
        radarSweepSpeed = D.radarSweepSpeed
        showPhones = D.showPhones
        showLaptops = D.showLaptops
        showTVsSpeakers = D.showTVsSpeakers
        showRoutersOther = D.showRoutersOther
        soundEnabled = D.soundEnabled
        bleTriggerThresholdDBm = D.bleTriggerThresholdDBm
        bleTripwireEnabled = D.bleTripwireEnabled
        bleSpamAll = D.bleSpamAll
        beFoundEnabled = D.beFoundEnabled
        fogDensity = D.fogDensity
        fogHue = D.fogHue
    }

    private func saveBool(_ v: Bool, _ n: String) { if !loading { ud.set(v, forKey: K.key(n)) } }
    private func saveFloat(_ v: Float, _ n: String) { if !loading { ud.set(Double(v), forKey: K.key(n)) } }
    private func saveDouble(_ v: Double, _ n: String) { if !loading { ud.set(v, forKey: K.key(n)) } }
    private func saveInt(_ v: Int, _ n: String) { if !loading { ud.set(v, forKey: K.key(n)) } }

    private func loadBool(_ n: String, _ d: Bool) -> Bool {
        (ud.object(forKey: K.key(n)) as? Bool) ?? d
    }
    private func loadFloat(_ n: String, _ d: Float) -> Float {
        if let x = ud.object(forKey: K.key(n)) as? Double, x.isFinite { return Float(x) }
        return d
    }
    private func loadDouble(_ n: String, _ d: Double) -> Double {
        if let x = ud.object(forKey: K.key(n)) as? Double, x.isFinite { return x }
        return d
    }
    private func loadInt(_ n: String, _ d: Int) -> Int {
        (ud.object(forKey: K.key(n)) as? Int) ?? d
    }
    private func clampF(_ v: Float, _ lo: Float, _ hi: Float) -> Float { min(max(v, lo), hi) }
    private func clampD(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v, lo), hi) }
}
