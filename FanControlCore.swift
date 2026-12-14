import Foundation

struct FanSetting: Codable {
    var mode = 0
    var rpm = 3000.0
    var sensor = "CPU"
    var curve = [0.0, 15, 40, 75, 100]
}

enum FanControlCore {
    static let curveTemperatures = [40.0, 55.0, 65.0, 75.0, 90.0]

    static func normalizedSettings(_ saved: [FanSetting]?, fanCount: Int) -> [FanSetting] {
        guard fanCount > 0 else { return [] }
        guard let saved, saved.count == fanCount else {
            return Array(repeating: FanSetting(), count: fanCount)
        }
        return saved.map { item in
            var value = item
            if !(0...2).contains(value.mode) { value.mode = 0 }
            if !value.rpm.isFinite { value.rpm = 3000 }
            value.rpm = min(max(value.rpm, 0), 20000)
            if value.sensor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                value.sensor = "CPU"
            }
            if value.curve.count != curveTemperatures.count || !value.curve.allSatisfy(\.isFinite) {
                value.curve = FanSetting().curve
            } else {
                value.curve = value.curve.map { min(max($0, 0), 100) }
            }
            return value
        }
    }

    // Engage before the CPU reaches its critical thermal range; release with hysteresis.
    static func thermalSafetyOverrideActive(temperature: Double, currentlyActive: Bool) -> Bool {
        guard temperature.isFinite, temperature > 5, temperature < 125 else { return false }
        return currentlyActive ? temperature > 78 : temperature >= 85
    }

    // GPU uses the same conservative 85°C engage / 78°C release hysteresis.
    static func gpuThermalSafetyOverrideActive(temperature: Double, currentlyActive: Bool) -> Bool {
        thermalSafetyOverrideActive(temperature: temperature, currentlyActive: currentlyActive)
    }

    static func interpolate(_ temperature: Double, curve: [Double]) -> Double? {
        guard temperature.isFinite,
              curve.count == curveTemperatures.count,
              curve.allSatisfy(\.isFinite) else { return nil }
        let values = curve.map { min(max($0, 0), 100) }
        if temperature <= curveTemperatures[0] { return values[0] }
        for index in 1..<curveTemperatures.count where temperature <= curveTemperatures[index] {
            let fraction = (temperature - curveTemperatures[index - 1]) /
                (curveTemperatures[index] - curveTemperatures[index - 1])
            return values[index - 1] + (values[index] - values[index - 1]) * fraction
        }
        return values[values.count - 1]
    }

    // nil means return control to macOS automatic fan management.
    static func targetRPM(setting: FanSetting, minimum: Double, maximum: Double,
                          sensorTemperature: Double?) -> Double? {
        guard minimum.isFinite, maximum.isFinite, minimum >= 0, maximum >= minimum else { return nil }
        switch setting.mode {
        case 0:
            return nil
        case 1:
            guard setting.rpm.isFinite else { return nil }
            return min(max(setting.rpm, minimum), maximum)
        case 2:
            guard let temperature = sensorTemperature,
                  temperature.isFinite, temperature > 0, temperature < 125,
                  let percentage = interpolate(temperature, curve: setting.curve) else { return nil }
            return minimum + percentage / 100 * (maximum - minimum)
        default:
            return nil
        }
    }
}

struct PowermetricsSnapshot: Equatable {
    let cpuDieTemperature: Double?
    let gpuDieTemperature: Double?
    let fanRPM: [Double]
}

extension FanControlCore {
    static func parsePowermetrics(_ text: String) -> PowermetricsSnapshot? {
        var cpu: Double?
        var gpu: Double?
        var fans: [Double] = []

        func number(after prefix: String, in line: String) -> Double? {
            guard let range = line.range(of: prefix) else { return nil }
            let tail = line[range.upperBound...]
            guard let token = tail.split(whereSeparator: {
                !$0.isNumber && $0 != "." && $0 != "-"
            }).first else { return nil }
            guard let value = Double(token), value.isFinite else { return nil }
            return value
        }

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("CPU die temperature:") {
                cpu = number(after: "CPU die temperature:", in: line)
            } else if line.hasPrefix("GPU die temperature:") {
                gpu = number(after: "GPU die temperature:", in: line)
            } else if line.hasPrefix("Fan:") {
                if let rpm = number(after: "Fan:", in: line), rpm >= 0, rpm <= 20000 {
                    fans.append(rpm)
                }
            }
        }
        guard cpu != nil || gpu != nil || !fans.isEmpty else { return nil }
        return PowermetricsSnapshot(cpuDieTemperature: cpu, gpuDieTemperature: gpu, fanRPM: fans)
    }
}

struct Command: Codable {
    let time: Double
    let rpm: [Double]
}


extension FanControlCore {
    // Accept only a fresh command from the present or past, with trustworthy CPU
    // telemetry and a complete, bounded RPM vector. nil always means Auto.
    static func acceptedCommandRPM(_ command: Command, now: Double, fanCount: Int,
                                   cpuReadings: [Double]) -> [Double]? {
        guard now.isFinite, command.time.isFinite,
              fanCount > 0,
              command.time <= now,
              now - command.time < 10,
              !cpuReadings.isEmpty,
              cpuReadings.allSatisfy({ $0.isFinite && $0 > 5 && $0 < 125 }),
              command.rpm.count == fanCount,
              command.rpm.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 20000 }) else {
            return nil
        }
        return command.rpm
    }
}

extension FanControlCore {
    // Use the reported count only when it is an integral, positive, bounded value.
    // Otherwise fall back to a contiguous inventory discovered from actual SMC fan keys.
    static func resolvedFanCount(reportedCount: Double?, detectedContiguousCount: Int,
                                 maximumFans: Int) -> Int {
        guard maximumFans > 0, maximumFans <= 8 else { return 0 }
        if let reportedCount, reportedCount.isFinite,
           reportedCount.rounded() == reportedCount,
           reportedCount >= 1, reportedCount <= Double(maximumFans) {
            return Int(reportedCount)
        }
        guard (0...maximumFans).contains(detectedContiguousCount) else { return 0 }
        return detectedContiguousCount
    }
}
