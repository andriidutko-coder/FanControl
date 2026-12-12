import Foundation

@main
struct FanControlCoreTests {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        let curve = FanSetting().curve
        expect(FanControlCore.interpolate(40, curve: curve) == 0, "lower curve endpoint")
        expect(FanControlCore.interpolate(90, curve: curve) == 100, "upper curve endpoint")
        expect(FanControlCore.interpolate(60, curve: curve) != nil, "curve interpolation")
        expect(FanControlCore.interpolate(.nan, curve: curve) == nil, "reject NaN temperature")
        expect(FanControlCore.interpolate(60, curve: [0, 1]) == nil, "reject malformed curve")

        let normalized = FanControlCore.normalizedSettings([
            FanSetting(mode: 99, rpm: .infinity, sensor: "", curve: [1, 2])
        ], fanCount: 1)
        expect(normalized[0].mode == 0, "invalid mode falls back to auto")
        expect(normalized[0].rpm == 3000, "non-finite RPM is repaired")
        expect(normalized[0].sensor == "CPU", "empty sensor is repaired")
        expect(normalized[0].curve.count == 5, "malformed curve is repaired")
        expect(FanControlCore.normalizedSettings(nil, fanCount: 2).count == 2, "missing profiles get defaults")

        let manual = FanSetting(mode: 1, rpm: 9000)
        expect(FanControlCore.targetRPM(setting: manual, minimum: 1200, maximum: 5500,
                                        sensorTemperature: nil) == 5500, "manual RPM is clamped")
        let automatic = FanSetting(mode: 0)
        expect(FanControlCore.targetRPM(setting: automatic, minimum: 1200, maximum: 5500,
                                        sensorTemperature: 70) == nil, "auto mode yields control to macOS")
        var curveSetting = FanSetting(mode: 2)
        expect(FanControlCore.targetRPM(setting: curveSetting, minimum: 1000, maximum: 5000,
                                        sensorTemperature: nil) == nil, "missing sensor fails safe")
        curveSetting.curve = [0, 20]
        expect(FanControlCore.targetRPM(setting: curveSetting, minimum: 1000, maximum: 5000,
                                        sensorTemperature: 70) == nil, "invalid curve fails safe")
        expect(FanControlCore.targetRPM(setting: manual, minimum: 5000, maximum: 1000,
                                        sensorTemperature: nil) == nil, "invalid fan range fails safe")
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
        expect(FanControlCore.parsePowermetrics("no SMC data") == nil, "reject missing system telemetry")

        print("FanControlCore: all tests passed")
    }
}
