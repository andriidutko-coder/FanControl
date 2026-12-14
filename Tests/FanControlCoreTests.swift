import Foundation

@main
struct FanControlCoreTests {
    static var checks = 0

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func close(_ lhs: Double?, _ rhs: Double, tolerance: Double = 0.0001) -> Bool {
        guard let lhs, lhs.isFinite else { return false }
        return abs(lhs - rhs) <= tolerance
    }

    static func testSettingsNormalization() {
        let defaults = FanSetting()
        expect(FanControlCore.normalizedSettings(nil, fanCount: 0).isEmpty,
               "zero fans produce no profiles")
        expect(FanControlCore.normalizedSettings(nil, fanCount: 2).count == 2,
               "missing profiles get defaults")
        expect(FanControlCore.normalizedSettings([], fanCount: 1).count == 1,
               "wrong profile count gets defaults")

        let invalid = FanSetting(mode: 99, rpm: .infinity, sensor: "  ", curve: [1, 2])
        let repaired = FanControlCore.normalizedSettings([invalid], fanCount: 1)[0]
        expect(repaired.mode == 0, "invalid mode falls back to Auto")
        expect(repaired.rpm == 3000, "non-finite RPM is repaired")
        expect(repaired.sensor == "CPU", "empty sensor is repaired")
        expect(repaired.curve == defaults.curve, "malformed curve is repaired")

        let nanCurve = FanSetting(mode: 2, curve: [0, 10, .nan, 70, 100])
        expect(FanControlCore.normalizedSettings([nanCurve], fanCount: 1)[0].curve == defaults.curve,
               "non-finite curve is repaired")

        let clamped = FanSetting(mode: 2, rpm: -500, curve: [-10, 10, 50, 110, 150])
        let safe = FanControlCore.normalizedSettings([clamped], fanCount: 1)[0]
        expect(safe.rpm == 0, "negative RPM setting is clamped")
        expect(safe.curve == [0, 10, 50, 100, 100], "curve percentages are clamped")
    }

    static func testCurveInterpolation() {
        let curve = FanSetting().curve
        expect(close(FanControlCore.interpolate(40, curve: curve), 0), "lower curve endpoint")
        expect(close(FanControlCore.interpolate(55, curve: curve), 15), "second curve point")
        expect(close(FanControlCore.interpolate(90, curve: curve), 100), "upper curve endpoint")
        expect(close(FanControlCore.interpolate(47.5, curve: curve), 7.5), "linear interpolation")
        expect(close(FanControlCore.interpolate(20, curve: curve), 0), "below curve uses lower endpoint")
        expect(close(FanControlCore.interpolate(100, curve: curve), 100), "above curve uses upper endpoint")
        expect(FanControlCore.interpolate(.nan, curve: curve) == nil, "reject NaN temperature")
        expect(FanControlCore.interpolate(.infinity, curve: curve) == nil, "reject infinite temperature")
        expect(FanControlCore.interpolate(60, curve: [0, 1]) == nil, "reject malformed curve")
        expect(FanControlCore.interpolate(60, curve: [0, 1, .nan, 3, 4]) == nil,
               "reject non-finite curve")
    }

    static func testTargetRPM() {
        let manual = FanSetting(mode: 1, rpm: 9000)
        expect(close(FanControlCore.targetRPM(setting: manual, minimum: 1200, maximum: 5500,
                                               sensorTemperature: nil), 5500),
               "manual RPM is clamped to maximum")
        let lowManual = FanSetting(mode: 1, rpm: 100)
        expect(close(FanControlCore.targetRPM(setting: lowManual, minimum: 1200, maximum: 5500,
                                               sensorTemperature: nil), 1200),
               "manual RPM is clamped to minimum")
        let invalidManual = FanSetting(mode: 1, rpm: .nan)
        expect(FanControlCore.targetRPM(setting: invalidManual, minimum: 1200, maximum: 5500,
                                         sensorTemperature: nil) == nil,
               "non-finite manual RPM fails safe")

        let automatic = FanSetting(mode: 0)
        expect(FanControlCore.targetRPM(setting: automatic, minimum: 1200, maximum: 5500,
                                         sensorTemperature: 70) == nil,
               "Auto mode yields control to macOS")

        let curveSetting = FanSetting(mode: 2)
        expect(FanControlCore.targetRPM(setting: curveSetting, minimum: 1000, maximum: 5000,
                                         sensorTemperature: 55) == 1600,
               "curve target is calculated from percentage")
        expect(FanControlCore.targetRPM(setting: curveSetting, minimum: 1000, maximum: 5000,
                                         sensorTemperature: nil) == nil,
               "missing sensor fails safe")
        expect(FanControlCore.targetRPM(setting: curveSetting, minimum: 1000, maximum: 5000,
                                         sensorTemperature: .nan) == nil,
               "NaN sensor fails safe")
        expect(FanControlCore.targetRPM(setting: curveSetting, minimum: 1000, maximum: 5000,
                                         sensorTemperature: 125) == nil,
               "out-of-range sensor fails safe")
        let malformedCurve = FanSetting(mode: 2, curve: [0, 20])
        expect(FanControlCore.targetRPM(setting: malformedCurve, minimum: 1000, maximum: 5000,
                                         sensorTemperature: 70) == nil,
               "invalid curve fails safe")
        expect(FanControlCore.targetRPM(setting: manual, minimum: 5000, maximum: 1000,
                                         sensorTemperature: nil) == nil,
               "reversed fan range fails safe")
        expect(FanControlCore.targetRPM(setting: manual, minimum: -.infinity, maximum: 5000,
                                         sensorTemperature: nil) == nil,
               "non-finite fan range fails safe")
        let unknownMode = FanSetting(mode: 42)
        expect(FanControlCore.targetRPM(setting: unknownMode, minimum: 1000, maximum: 5000,
                                         sensorTemperature: 70) == nil,
               "unknown mode fails safe")
    }

    static func testThermalSafetyOverride() {
        expect(!FanControlCore.thermalSafetyOverrideActive(temperature: 84.9, currentlyActive: false),
               "thermal override stays off below engagement threshold")
        expect(FanControlCore.thermalSafetyOverrideActive(temperature: 85, currentlyActive: false),
               "thermal override engages at 85C")
        expect(FanControlCore.thermalSafetyOverrideActive(temperature: 82, currentlyActive: true),
               "thermal override remains active inside hysteresis band")
        expect(!FanControlCore.thermalSafetyOverrideActive(temperature: 78, currentlyActive: true),
               "thermal override releases at 78C")
        expect(FanControlCore.thermalSafetyOverrideActive(temperature: 100, currentlyActive: false),
               "thermal override engages at 100C")
        expect(!FanControlCore.thermalSafetyOverrideActive(temperature: .nan, currentlyActive: true),
               "invalid temperature disables forced override")
        expect(!FanControlCore.thermalSafetyOverrideActive(temperature: 125, currentlyActive: true),
               "out-of-range temperature disables forced override")

        expect(!FanControlCore.gpuThermalSafetyOverrideActive(temperature: 84.9, currentlyActive: false),
               "GPU override stays off below 85C")
        expect(FanControlCore.gpuThermalSafetyOverrideActive(temperature: 85, currentlyActive: false),
               "GPU override engages at 85C")
        expect(FanControlCore.gpuThermalSafetyOverrideActive(temperature: 82, currentlyActive: true),
               "GPU override remains active inside hysteresis band")
        expect(!FanControlCore.gpuThermalSafetyOverrideActive(temperature: 78, currentlyActive: true),
               "GPU override releases at 78C")
        expect(!FanControlCore.gpuThermalSafetyOverrideActive(temperature: .nan, currentlyActive: true),
               "invalid GPU temperature disables forced override")
    }

    static func testPowermetricsParser() {
        let systemSample = """
        **** SMC sensors ****
        CPU Thermal level: 40
        GPU Thermal level: 2
        Fan: 1986.85 rpm
        CPU die temperature: 59.93 C
        GPU die temperature: 53.00 C
        """
        let parsed = FanControlCore.parsePowermetrics(systemSample)
        expect(parsed?.cpuDieTemperature == 59.93, "parse independent macOS CPU temperature")
        expect(parsed?.gpuDieTemperature == 53.0, "parse independent macOS GPU temperature")
        expect(parsed?.fanRPM == [1986.85], "parse independent macOS fan RPM")
        expect(FanControlCore.parsePowermetrics("no SMC data") == nil,
               "reject missing system telemetry")

        let cpuOnly = FanControlCore.parsePowermetrics("CPU die temperature: 61.25 C")
        expect(cpuOnly?.cpuDieTemperature == 61.25 && cpuOnly?.fanRPM.isEmpty == true,
               "parse CPU-only output")
        let fanOnly = FanControlCore.parsePowermetrics("Fan: 0 rpm\nFan: 20001 rpm")
        expect(fanOnly?.fanRPM == [0], "keep valid zero RPM and reject excessive RPM")
    }


    static func testDaemonCommandValidation() {
        let command = Command(time: 100, rpm: [1800, 2200])
        expect(FanControlCore.acceptedCommandRPM(command, now: 105, fanCount: 2,
                                                  cpuReadings: [55, 61]) == [1800, 2200],
               "accept fresh command with valid CPU telemetry")
        expect(FanControlCore.acceptedCommandRPM(command, now: 100, fanCount: 2,
                                                  cpuReadings: [55]) == [1800, 2200],
               "accept command timestamped at current time")
        expect(FanControlCore.acceptedCommandRPM(command, now: 100.1, fanCount: 2,
                                                  cpuReadings: [55]) == [1800, 2200],
               "accept command from the immediate past")
        expect(FanControlCore.acceptedCommandRPM(command, now: 99, fanCount: 2,
                                                  cpuReadings: [55]) == nil,
               "reject future-dated command")
        expect(FanControlCore.acceptedCommandRPM(command, now: 110, fanCount: 2,
                                                  cpuReadings: [55]) == nil,
               "reject command at the ten-second age boundary")
        expect(FanControlCore.acceptedCommandRPM(command, now: .nan, fanCount: 2,
                                                  cpuReadings: [55]) == nil,
               "reject invalid current time")
        expect(FanControlCore.acceptedCommandRPM(command, now: 105, fanCount: 1,
                                                  cpuReadings: [55]) == nil,
               "reject mismatched fan count")
        expect(FanControlCore.acceptedCommandRPM(command, now: 105, fanCount: 2,
                                                  cpuReadings: []) == nil,
               "reject missing CPU telemetry")
        expect(FanControlCore.acceptedCommandRPM(command, now: 105, fanCount: 2,
                                                  cpuReadings: [55, 95]) == [1800, 2200],
               "accept valid high CPU telemetry at thermal threshold")
        expect(FanControlCore.acceptedCommandRPM(command, now: 105, fanCount: 2,
                                                  cpuReadings: [55, 100.5]) == [1800, 2200],
               "accept valid CPU telemetry above 100C for emergency fan command")
        expect(FanControlCore.acceptedCommandRPM(command, now: 105, fanCount: 2,
                                                  cpuReadings: [55, 130]) == nil,
               "reject extreme CPU telemetry instead of filtering it out")
        expect(FanControlCore.acceptedCommandRPM(command, now: 105, fanCount: 2,
                                                  cpuReadings: [55, .nan]) == nil,
               "reject invalid CPU telemetry")
        let badRPM = Command(time: 100, rpm: [1800, .infinity])
        expect(FanControlCore.acceptedCommandRPM(badRPM, now: 105, fanCount: 2,
                                                  cpuReadings: [55]) == nil,
               "reject non-finite RPM")
        let negativeRPM = Command(time: 100, rpm: [1800, -1])
        expect(FanControlCore.acceptedCommandRPM(negativeRPM, now: 105, fanCount: 2,
                                                  cpuReadings: [55]) == nil,
               "reject negative RPM")
        let excessiveRPM = Command(time: 100, rpm: [1800, 20001])
        expect(FanControlCore.acceptedCommandRPM(excessiveRPM, now: 105, fanCount: 2,
                                                  cpuReadings: [55]) == nil,
               "reject excessive RPM")
    }

    static func testFanCountResolution() {
        expect(FanControlCore.resolvedFanCount(reportedCount: 2, detectedContiguousCount: 2,
                                                maximumFans: 8) == 2,
               "trust a valid reported fan count")
        expect(FanControlCore.resolvedFanCount(reportedCount: nil, detectedContiguousCount: 2,
                                                maximumFans: 8) == 2,
               "fall back when FNum is unavailable")
        expect(FanControlCore.resolvedFanCount(reportedCount: .nan, detectedContiguousCount: 2,
                                                maximumFans: 8) == 2,
               "fall back when FNum is NaN")
        expect(FanControlCore.resolvedFanCount(reportedCount: 0, detectedContiguousCount: 2,
                                                maximumFans: 8) == 2,
               "fall back when FNum is zero")
        expect(FanControlCore.resolvedFanCount(reportedCount: 9, detectedContiguousCount: 2,
                                                maximumFans: 8) == 2,
               "fall back when FNum exceeds supported maximum")
        expect(FanControlCore.resolvedFanCount(reportedCount: 1.5, detectedContiguousCount: 2,
                                                maximumFans: 8) == 2,
               "fall back when FNum is fractional")
        expect(FanControlCore.resolvedFanCount(reportedCount: nil, detectedContiguousCount: 0,
                                                maximumFans: 8) == 0,
               "do not invent fans when no contiguous inventory is found")
        expect(FanControlCore.resolvedFanCount(reportedCount: nil, detectedContiguousCount: 9,
                                                maximumFans: 8) == 0,
               "reject invalid detected inventory")
    }

    static func main() {
        testSettingsNormalization()
        testCurveInterpolation()
        testTargetRPM()
        testThermalSafetyOverride()
        testPowermetricsParser()
        testDaemonCommandValidation()
        testFanCountResolution()
        print("FanControlCore: \(checks) checks passed")
    }
}
