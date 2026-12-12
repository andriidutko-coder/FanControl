// FanControl для Intel Mac (MacBook Pro 2019, T2)
// Збірка:  swiftc -O main.swift -o FanControl
// Запуск:  sudo ./FanControl
import Cocoa
import SwiftUI
import IOKit
import IOKit.ps
import CryptoKit
import UserNotifications

// MARK: - SMC

final class SMC {
    private var conn: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else { return nil }
    }

    private func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
    private func string(_ v: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((v >> $0) & 255) }, encoding: .ascii) ?? ""
    }

    // Структура SMC: 80 байтів
    private func call(_ input: inout [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: 80)
        var size = 80
        let r = IOConnectCallStructMethod(conn, 2, &input, 80, &output, &size)
        return r == kIOReturnSuccess && output[40] == 0 ? output : nil
    }
    private func put(_ v: UInt32, _ buf: inout [UInt8], _ at: Int) {
        for i in 0..<4 { buf[at + i] = UInt8((v >> (8 * i)) & 255) }
    }
    private func get(_ buf: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(buf[at + $1]) << (8 * $1) }
    }

    private func info(_ key: String) -> (size: UInt32, type: String)? {
        var i = [UInt8](repeating: 0, count: 80)
        put(fourCC(key), &i, 0); i[42] = 9
        guard let o = call(&i) else { return nil }
        return (get(o, 28), string(get(o, 32)))
    }

    private func raw(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard let k = info(key), k.size <= 32 else { return nil }
        var i = [UInt8](repeating: 0, count: 80)
        put(fourCC(key), &i, 0); put(k.size, &i, 28); i[42] = 5
        guard let o = call(&i) else { return nil }
        return (k.type, Array(o[48..<48 + Int(k.size)]))
    }

    func read(_ key: String) -> Double? {
        guard let (type, b) = raw(key) else { return nil }
        switch type {
        case "flt " where b.count == 4:
            return Double(Float(bitPattern: get(b, 0)))
        case _ where (type.hasPrefix("sp") || type.hasPrefix("fp")) && b.count == 2:
            guard let frac = Int(String(type.suffix(1)), radix: 16) else { return nil }
            let u = UInt16(b[0]) << 8 | UInt16(b[1])
            let v = type.hasPrefix("sp") ? Double(Int16(bitPattern: u)) : Double(u)
            return v / Double(1 << frac)
        case "ui8 ", "ui16", "ui32":
            return Double(b.reduce(0) { $0 << 8 | Int($1) })
        default: return nil
        }
    }

    @discardableResult
    func write(_ key: String, _ value: Double) -> Bool {
        guard let k = info(key) else { return false }
        var i = [UInt8](repeating: 0, count: 80)
        put(fourCC(key), &i, 0); put(k.size, &i, 28); i[42] = 6
        switch k.type {
        case "flt ": put(Float(value).bitPattern, &i, 48)
        case "fpe2": let v = Int(value * 4); i[48] = UInt8(v >> 8 & 255); i[49] = UInt8(v & 255)
        case "ui8 ": i[48] = UInt8(value)
        case "ui16": let v = Int(value); i[48] = UInt8(v >> 8 & 255); i[49] = UInt8(v & 255)
        default: return false
        }
        return call(&i) != nil
    }

}

// MARK: - Модель

struct Fan: Identifiable {
    let id: Int
    var actual = 0.0, min = 0.0, max = 0.0, target = 0.0
    var actualValid = false
    var limitsValid = false
}

let sensors: [(String, String)] = [
    ("CPU", "CPU, максимум із TC*"), ("TC0P", "CPU, поруч"), ("TC0D", "CPU, кристал"), ("TC0E", "CPU, кристал 2"),
    ("TC0F", "CPU, кристал 3"), ("TCXC", "CPU, PECI"), ("TG0P", "GPU, поруч"), ("TG0D", "GPU, кристал"), ("TGDD", "GPU Radeon"),
    ("TB0T", "Батарея"), ("Ts0P", "Упор для долонь, лівий"), ("Ts1P", "Упор для долонь, правий"),
    ("TaLC", "Повітря зліва"), ("TaRC", "Повітря справа"), ("Tm0P", "Материнська плата"), ("TW0P", "Wi‑Fi")]
func label(_ k: String) -> String { sensors.first { $0.0 == k }?.1 ?? k }
let curveTemps = FanControlCore.curveTemperatures
let supportDir = "/Library/Application Support/FanControl"
let commandPath = supportDir + "/command.json"
struct Sample { let temp: Double; let rpm: Double }

final class Model: ObservableObject {
    let smc: SMC
    @Published var fans: [Fan] = []
    @Published var temps: [String: Double] = [:]
    @Published var settings: [FanSetting] = [] { didSet { save(settings, "current"); apply() } }
    @Published var message = ""
    @Published var keys: [String] = []
    @Published var availableKeys: [String] = []
    @Published var history: [Sample] = []
    @Published var check = ""
    var sleeping = false
    private var last: [Int: Double] = [:]
    private var hotTicks = 0
    private var lastAlert = Date.distantPast
    private var onBattery: Bool?

    init(_ smc: SMC) {
        self.smc = smc
        let countValue = smc.read("FNum") ?? 0
        let count = countValue.isFinite && countValue >= 0 && countValue <= 8 ? Int(countValue) : 0
        fans = (0..<count).map { index in
            let minimum = smc.read("F\(index)Mn")
            let maximum = smc.read("F\(index)Mx")
            let valid = minimum.map { $0.isFinite && $0 >= 0 } == true
                && maximum.map { $0.isFinite && $0 >= 0 } == true
                && (maximum ?? -1) >= (minimum ?? 0)
            return Fan(id: index, min: minimum ?? 0, max: maximum ?? 0, limitsValid: valid)
        }
        let saved = load("current") ?? []
        settings = FanControlCore.normalizedSettings(saved, fanCount: count)
        refresh()
    }

    private func save(_ s: [FanSetting], _ name: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(s), forKey: name)
    }
    private func load(_ name: String) -> [FanSetting]? {
        UserDefaults.standard.data(forKey: name).flatMap { try? JSONDecoder().decode([FanSetting].self, from: $0) }
    }

    func preset(_ mode: Int, full: Bool = false) {
        settings = fans.map { f in
            var s = settings[f.id]; s.mode = mode
            if full { s.rpm = f.max }
            return s
        }
    }
    func saveCustom() { save(settings, "custom"); message = "Профіль збережено" }
    func loadCustom() {
        if let s = load("custom"), s.count == fans.count { settings = s }
        else { message = "Збереженого профілю ще немає" }
    }

    func refresh() {
        // Re-read every known sensor each cycle. Missing/invalid readings are removed,
        // never retained as stale values or replaced with invented temperatures.
        let readings = Dictionary(uniqueKeysWithValues: sensors.compactMap { key, _ -> (String, Double)? in
            guard key != "CPU", let value = smc.read(key),
                  value.isFinite, value > 5, value < 125 else { return nil }
            return (key, value)
        })
        temps = readings
        keys = ["CPU"] + sensors.map { $0.0 }.filter { $0 != "CPU" }
        availableKeys = (cpuMax > 5 ? ["CPU"] : []) + sensors.map { $0.0 }.filter { $0 != "CPU" && readings[$0] != nil }
        temps["CPU"] = cpuMax > 0 ? cpuMax : nil

        for i in fans.indices {
            let minimum = smc.read("F\(i)Mn")
            let maximum = smc.read("F\(i)Mx")
            fans[i].limitsValid = minimum.map { $0.isFinite && $0 >= 0 } == true
                && maximum.map { $0.isFinite && $0 >= 0 } == true
                && (maximum ?? -1) >= (minimum ?? 0)
            fans[i].min = minimum ?? 0
            fans[i].max = maximum ?? 0

            if let value = smc.read("F\(i)Ac"), value.isFinite, value >= 0, value <= 20000 {
                fans[i].actual = value
                fans[i].actualValid = true
            } else {
                fans[i].actual = 0
                fans[i].actualValid = false
            }
        }
        let rpm = fans.filter { $0.actualValid }.map { $0.actual }.max() ?? 0
        history.append(Sample(temp: cpuMax, rpm: rpm))
        if history.count > 1800 { history.removeFirst() }
        automate()
        apply(ramp: true)
    }

    private func automate() {
        hotTicks = cpuMax > 90 ? hotTicks + 1 : 0
        if hotTicks > 30, Date().timeIntervalSince(lastAlert) > 600 {
            lastAlert = Date()
            let c = UNMutableNotificationContent()
            c.title = "Перегрів CPU"; c.body = "Понад 90 °C уже хвилину (зараз \(Int(cpuMax)) °C)"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "hot", content: c, trigger: nil))
        }
        guard UserDefaults.standard.bool(forKey: "autoPower") else { onBattery = nil; return }
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let battery = IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String == "Battery Power"
        if battery != onBattery {
            onBattery = battery
            if battery { quiet() } else { cool() }
        }
    }
    func quiet() { curve([0, 0, 15, 45, 100]) }
    func cool() { curve([10, 30, 60, 85, 100]) }

    // Профілі за найгарячішою точкою CPU
    func curve(_ points: [Double]) {
        settings = fans.map { _ in FanSetting(mode: 2, rpm: 3000, sensor: "CPU", curve: points) }
    }

    // Independent cross-check: Apple's powermetrics versus live AppleSMC reads.
    func verify() {
        var error: NSDictionary?
        let script = "do shell script \"/usr/bin/powermetrics --samplers smc -n 1 -i 1000\" with administrator privileges"
        let output = NSAppleScript(source: script)?.executeAndReturnError(&error).stringValue ?? ""
        if let error {
            check = "Не вдалося запустити powermetrics: \(error[NSAppleScript.errorMessage] ?? error)"
            return
        }
        guard let system = FanControlCore.parsePowermetrics(output) else {
            check = "macOS не повернула розпізнаваних SMC-даних. Вивід: \(output.prefix(1200))"
            return
        }

        let appCPU = cpuMax
        var lines = ["macOS powermetrics:"]
        if let value = system.cpuDieTemperature { lines.append("CPU die: \(String(format: "%.2f", value)) °C") }
        if let value = system.gpuDieTemperature { lines.append("GPU die: \(String(format: "%.2f", value)) °C") }
        if !system.fanRPM.isEmpty {
            lines.append("Fan RPM: " + system.fanRPM.map { String(format: "%.0f", $0) }.joined(separator: " / "))
        }

        lines.append("FanControl, пряме читання AppleSMC:")
        let cpuKeys = ["TC0P", "TC0D", "TC0E", "TC0F", "TCXC"]
        let cpuValues = cpuKeys.compactMap { key in
            temps[key].map { "\(key)=\(String(format: "%.2f", $0))°C" }
        }
        lines.append("CPU max(TC*): \(appCPU > 0 ? String(format: "%.2f °C", appCPU) : "немає даних")")
        lines.append(cpuValues.isEmpty ? "CPU SMC keys: немає даних" : cpuValues.joined(separator: ", "))
        let gpuKeys = ["TG0P", "TG0D", "TGDD"]
        let gpuValues = gpuKeys.compactMap { key in
            temps[key].map { "\(key)=\(String(format: "%.2f", $0))°C" }
        }
        lines.append(gpuValues.isEmpty ? "GPU SMC keys: немає даних" : "GPU SMC: " + gpuValues.joined(separator: ", "))
        lines.append("Fans F#Ac: " + (fans.isEmpty ? "немає даних" : fans.map {
            $0.actualValid ? String(format: "F%d=%.0f", $0.id, $0.actual) : "F\($0.id)=немає даних"
        }.joined(separator: " / ")) + " RPM")

        if let systemCPU = system.cpuDieTemperature, appCPU > 0 {
            lines.append("Різниця CPU (app max TC* мінус system die): \(String(format: "%+.2f °C", appCPU - systemCPU))")
            lines.append("Примітка: TC* та CPU die можуть бути різними фізичними точками вимірювання.")
        }
        if system.fanRPM.count == fans.count, !system.fanRPM.isEmpty, fans.allSatisfy({ $0.actualValid }) {
            let deltas = zip(fans.map { $0.actual }, system.fanRPM).map { String(format: "%+.0f", $0 - $1) }
            lines.append("Різниця RPM за порядком: " + deltas.joined(separator: " / ") + " (відповідність вентиляторів ще треба підтвердити)")
        } else {
            lines.append("Кількість/доступність RPM не дозволяє надійно зіставити значення: powermetrics=\(system.fanRPM.count), FanControl=\(fans.filter { $0.actualValid }.count) доступних із \(fans.count).")
        }
        check = lines.joined(separator: "\n")
    }

    var cpuMax: Double { temps.filter { $0.key.hasPrefix("TC") && $0.value < 120 }.values.max() ?? 0 }

    func apply(ramp: Bool = false) {
        guard settings.count == fans.count, !sleeping else { return }

        // Without a trustworthy CPU temperature, never keep a forced fan speed.
        guard cpuMax > 5, cpuMax < 120 else {
            let safe = fans.map { _ in 0.0 }
            for i in fans.indices { fans[i].target = 0 }
            send(safe)
            return
        }

        var out: [Double] = []
        for fan in fans {
            let setting = settings[fan.id]
            guard fan.limitsValid, fan.actualValid else {
                out.append(0)
                continue
            }
            guard var target = FanControlCore.targetRPM(
                setting: setting,
                minimum: fan.min,
                maximum: fan.max,
                sensorTemperature: temps[setting.sensor]
            ) else {
                out.append(0)
                continue
            }

            if setting.mode == 2 {
                if ramp {
                    let old = last[fan.id] ?? fan.actual
                    target = Swift.min(Swift.max(target, old - 200), old + 600)
                    last[fan.id] = target
                } else {
                    target = last[fan.id] ?? fan.actual
                }
            }
            out.append(cpuMax >= 95 ? 0 : Swift.min(Swift.max(target, fan.min), fan.max))
        }
        for i in fans.indices { fans[i].target = out[i] }
        send(out)
    }
    private func send(_ rpm: [Double]) {
        let data = try? JSONEncoder().encode(Command(time: Date().timeIntervalSince1970, rpm: rpm))
        do { try data?.write(to: URL(fileURLWithPath: commandPath), options: .atomic) }
        catch { message = "Сервіс не встановлено. Запустіть bash build.sh" }
    }
    func restoreAuto() { send(fans.map { _ in 0 }) }
}

// MARK: - Інтерфейс

// Палітра «алюміній і повітря»: графіт, холодний блакитний, тепло лише для нагріву
let bg = Color(red: 0.11, green: 0.13, blue: 0.16)
let panel = Color(red: 0.16, green: 0.19, blue: 0.23)
let air = Color(red: 0.45, green: 0.76, blue: 0.95)
func heat(_ t: Double) -> Color { t < 60 ? air : t < 80 ? .yellow : Color(red: 1, green: 0.42, blue: 0.35) }

final class Spin: ObservableObject { @Published var angle = 0.0 }

func fanImage(_ angle: Double, _ size: CGFloat) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
        let c = NSPoint(x: r.midX, y: r.midY), R = size / 2 - 1
        NSColor.black.setFill()
        for i in 0..<3 {
            let a = CGFloat(-angle) + CGFloat(i) * 120
            let p = NSBezierPath()
            p.move(to: c)
            p.appendArc(withCenter: c, radius: R, startAngle: a, endAngle: a + 70)
            p.close(); p.fill()
        }
        NSBezierPath(ovalIn: NSRect(x: c.x - R / 4, y: c.y - R / 4, width: R / 2, height: R / 2)).fill()
        return true
    }
    img.isTemplate = true
    return img
}

struct SpinningFan: View {
    @ObservedObject var spin: Spin
    var body: some View {
        Image(nsImage: fanImage(spin.angle, 56)).renderingMode(.template).foregroundColor(air)
    }
}

struct Graph: View {
    let values: [Double]; let top: Double; let color: Color
    var body: some View {
        GeometryReader { g in
            Path { p in
                for (i, v) in values.enumerated() {
                    let pt = CGPoint(x: g.size.width * CGFloat(i) / CGFloat(Swift.max(values.count - 1, 1)),
                                     y: g.size.height * CGFloat(1 - Swift.min(v / top, 1)))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
            }.stroke(color, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        }
    }
}

extension View {
    func card() -> some View {
        padding(18).background(panel.opacity(0.85)).cornerRadius(20)
            .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.white.opacity(0.07)))
    }
}

struct CurveEditor: View {
    @Binding var values: [Double]
    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { g in
                let pt = { (i: Int) in CGPoint(x: g.size.width * (CGFloat(i) + 0.5) / 5, y: g.size.height * CGFloat(1 - values[i] / 100)) }
                ZStack {
                    Path { p in p.move(to: pt(0)); for i in 1..<5 { p.addLine(to: pt(i)) } }.stroke(air, lineWidth: 2)
                    ForEach(0..<5, id: \.self) { i in
                        Circle().fill(air).frame(width: 14, height: 14).position(pt(i))
                            .gesture(DragGesture(coordinateSpace: .named("curve")).onChanged { d in
                                values[i] = Swift.min(Swift.max(Double(1 - d.location.y / g.size.height) * 100, 0), 100)
                            })
                    }
                }.coordinateSpace(name: "curve")
            }.frame(height: 100).padding(.vertical, 8)
            HStack { ForEach(0..<5, id: \.self) { i in
                Text("\(Int(curveTemps[i]))° · \(Int(values[i]))%").font(.caption).frame(maxWidth: .infinity)
            } }
        }
    }
}

struct Options: View {
    let m: Model
    @AppStorage("menu") var menu = 0
    @AppStorage("autoPower") var autoPower = false
    @State private var login = FileManager.default.fileExists(atPath: agentURL.path)
    var body: some View {
        VStack(alignment: .leading) {
            Picker("У меню", selection: $menu) {
                Text("Температура").tag(0); Text("Оберти").tag(1); Text("Обидва").tag(2)
            }
            Toggle("Батарея: тихо, зарядка: прохолода", isOn: $autoPower)
            Toggle("Запускати при вході", isOn: $login).onChange(of: login) { on in setLogin(on) }
        }.frame(maxWidth: .infinity, alignment: .leading).card()
    }
}
let agentURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/local.fancontrol.plist")
func setLogin(_ on: Bool) {
    guard on else { try? FileManager.default.removeItem(at: agentURL); return }
    try? FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let plist: NSDictionary = ["Label": "local.fancontrol", "RunAtLoad": true, "AbandonProcessGroup": true, "ProgramArguments": [Bundle.main.executablePath!]]
    plist.write(to: agentURL, atomically: true)
}

let sourceVersion = "1.4"
let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? sourceVersion

private struct GitHubRelease: Decodable {
    let tag_name: String
    let assets: [GitHubReleaseAsset]
}
private struct GitHubReleaseAsset: Decodable {
    let name: String
    let browser_download_url: String
    let digest: String?
    let size: Int?
}

final class Updater: ObservableObject {
    private let repository = "andriidutko-coder/FanControl"
    private let assetName = "FanControl-macOS-Intel.zip"
    @Published var status = ""
    @Published var available: String?
    @Published var busy = false
    private var latestAsset: GitHubReleaseAsset?
    private var latestVersion: String?

    func check() {
        guard !busy else { return }
        status = "Перевіряю GitHub Releases…"
        available = nil
        latestAsset = nil
        latestVersion = nil
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            status = "Некоректна адреса сервера оновлень"; return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FanControl-Updater", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, error in
            DispatchQueue.main.async {
                guard error == nil, let data = data,
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) else {
                    self.status = "Не вдалося перевірити GitHub Releases. Перевір інтернет або доступність GitHub."
                    return
                }
                let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
                guard version.range(of: #"^\d+(\.\d+){1,3}$"#, options: .regularExpression) != nil else {
                    self.status = "GitHub повернув реліз із некоректним номером версії"; return
                }
                guard let asset = release.assets.first(where: { $0.name == self.assetName }),
                      let digest = asset.digest, digest.hasPrefix("sha256:"),
                      digest.dropFirst(7).range(of: #"^[0-9a-fA-F]{64}$"#, options: .regularExpression) != nil else {
                    self.status = "У релізі немає ZIP-файлу з SHA-256 digest. Оновлення недоступне."
                    return
                }
                if version.compare(appVersion, options: .numeric) == .orderedDescending {
                    self.latestAsset = asset
                    self.latestVersion = version
                    self.available = version
                    self.status = "Доступна версія \(version)"
                } else {
                    self.status = "У вас остання версія \(appVersion)"
                }
            }
        }.resume()
    }

    func install() {
        guard !busy, let asset = latestAsset, let version = latestVersion,
              let url = URL(string: asset.browser_download_url), url.host == "github.com",
              let expectedDigest = asset.digest?.replacingOccurrences(of: "sha256:", with: ""),
              let expectedSize = asset.size, expectedSize > 0, expectedSize <= 250_000_000 else {
            status = "Немає перевіреного пакета оновлення. Спочатку перевір оновлення ще раз."
            return
        }
        busy = true
        status = "Завантажую версію \(version)…"
        let cache = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/FanControlUpdate", isDirectory: true)
        do { try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true) }
        catch {
            busy = false; status = "Не вдалося створити теку для оновлення: \(error.localizedDescription)"; return
        }
        let zipURL = cache.appendingPathComponent("FanControl-macOS-Intel.zip")
        try? FileManager.default.removeItem(at: zipURL)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.setValue("FanControl-Updater", forHTTPHeaderField: "User-Agent")
        URLSession.shared.downloadTask(with: request) { temporaryURL, response, error in
            guard error == nil, let temporaryURL = temporaryURL,
                  let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                DispatchQueue.main.async {
                    self.busy = false
                    self.status = "Не вдалося завантажити оновлення."
                }
                return
            }
            do {
                try FileManager.default.moveItem(at: temporaryURL, to: zipURL)
                let values = try zipURL.resourceValues(forKeys: [.fileSizeKey])
                guard values.fileSize == expectedSize else { throw UpdateError.invalidSize }
                let data = try Data(contentsOf: zipURL, options: .mappedIfSafe)
                let actualDigest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard actualDigest.caseInsensitiveCompare(expectedDigest) == .orderedSame else {
                    throw UpdateError.invalidDigest
                }
                DispatchQueue.main.async {
                    self.prepareAndInstall(zipURL: zipURL, version: version, digest: expectedDigest)
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.status = "Перевірка оновлення не пройдена: \(error.localizedDescription)"
                    try? FileManager.default.removeItem(at: zipURL)
                }
            }
        }.resume()
    }

    private func prepareAndInstall(zipURL: URL, version: String, digest: String) {
        status = "Перевіряю пакет і сумісність…"
        let cache = zipURL.deletingLastPathComponent()
        let extraction = cache.appendingPathComponent("extracted-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: extraction, withIntermediateDirectories: true)
            try run("/usr/bin/ditto", ["-x", "-k", zipURL.path, extraction.path])
            let appURL = extraction.appendingPathComponent("FanControl.app", isDirectory: true)
            guard FileManager.default.fileExists(atPath: appURL.appendingPathComponent("Contents/MacOS/FanControl").path),
                  let bundle = Bundle(url: appURL),
                  bundle.bundleIdentifier == "local.fancontrol",
                  bundle.infoDictionary?["CFBundleShortVersionString"] as? String == version else {
                throw UpdateError.invalidBundle
            }
            let executable = appURL.appendingPathComponent("Contents/MacOS/FanControl").path
            let archs = try run("/usr/bin/lipo", ["-archs", executable])
            guard archs.split(whereSeparator: { $0 == " " || $0 == "\n" }).contains("x86_64") else {
                throw UpdateError.wrongArchitecture
            }
            _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
            guard let installer = Bundle.main.url(forResource: "privileged-install", withExtension: "sh") else {
                throw UpdateError.missingInstaller
            }
            status = "Підготовлено. Потрібне підтвердження адміністратора macOS…"
            runPrivilegedInstaller(installer: installer, zipURL: zipURL, digest: digest, version: version)
        } catch {
            busy = false
            status = "Оновлення зупинено: \(error.localizedDescription)"
            try? FileManager.default.removeItem(at: extraction)
        }
    }

    private func runPrivilegedInstaller(installer: URL, zipURL: URL, digest: String, version: String) {
        let script = """
        on run argv
            set installerPath to item 1 of argv
            set archivePath to item 2 of argv
            set archiveDigest to item 3 of argv
            set releaseVersion to item 4 of argv
            do shell script "/bin/bash " & quoted form of installerPath & " " & quoted form of archivePath & " " & quoted form of archiveDigest & " " & quoted form of releaseVersion with administrator privileges
        end run
        """
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, installer.path, zipURL.path, digest, version]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
                process.waitUntilExit()
                let result = output.fileHandleForReading.readDataToEndOfFile()
                let detail = String(data: result, encoding: .utf8) ?? ""
                DispatchQueue.main.async {
                    self.busy = false
                    if process.terminationStatus == 0 {
                        self.status = "Версію \(version) встановлено. Перезапускаю FanControl…"
                        // Launch a detached relauncher that waits until this process has fully exited.
                        // This avoids the single-instance guard rejecting the new app while the old one is alive.
                        let oldPID = ProcessInfo.processInfo.processIdentifier
                        let relaunch = Process()
                        relaunch.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
                        relaunch.arguments = [
                            "/bin/sh", "-c",
                            "old_pid=\"$1\"; app_path=\"$2\"; while /bin/kill -0 \"$old_pid\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$app_path\"",
                            "FanControl-relauncher", String(oldPID), "/Applications/FanControl.app"
                        ]
                        relaunch.standardOutput = FileHandle.nullDevice
                        relaunch.standardError = FileHandle.nullDevice
                        do {
                            try relaunch.run()
                            NSApp.terminate(nil)
                        } catch {
                            self.status = "Оновлення встановлено, але автоматичний перезапуск не запустився. Відкрий FanControl з теки Програми."
                        }
                    } else {
                        self.status = detail.isEmpty
                            ? "Встановлення скасовано або завершилося помилкою. Попередня версія збережена."
                            : "Встановлення не завершено: \(detail)"
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.status = "Не вдалося запустити встановлення: \(error.localizedDescription)"
                }
            }
        }
    }

    private func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw UpdateError.commandFailed(output.isEmpty ? executable : output)
        }
        return output
    }
}

private enum UpdateError: LocalizedError {
    case invalidSize, invalidDigest, invalidBundle, wrongArchitecture, missingInstaller
    case commandFailed(String)
    var errorDescription: String? {
        switch self {
        case .invalidSize: return "Розмір завантаженого файлу не збігається з GitHub."
        case .invalidDigest: return "SHA-256 не збігається з digest релізу."
        case .invalidBundle: return "У пакеті немає коректного FanControl.app або версія не збігається."
        case .wrongArchitecture: return "Ця збірка не призначена для Intel Mac."
        case .missingInstaller: return "У встановленій програмі немає системного інсталятора."
        case .commandFailed(let text): return "Команда перевірки не пройшла: \(text)"
        }
    }
}

struct UpdateCard: View {
    @StateObject private var updater = Updater()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Оновлення").font(.headline)
                Spacer()
                Text("v\(appVersion)").font(.caption).foregroundColor(.secondary)
            }
            HStack {
                Button("Перевірити оновлення") { updater.check() }
                if let version = updater.available {
                    Button("Оновити до \(version)") { updater.install() }
                }
            }
            .disabled(updater.busy)
            if updater.busy { ProgressView().controlSize(.small) }
            Text(updater.status.isEmpty ? "Оновлення надходять із GitHub Releases." : updater.status)
                .font(.callout).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

struct ContentView: View {
    @ObservedObject var m: Model
    let spin: Spin

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ScrollView { VStack(spacing: 16) {
                presets
                if m.fans.isEmpty {
                    Text("AppleSMC не повідомила кількість вентиляторів (FNum). Показники RPM та керування недоступні.")
                        .font(.callout).foregroundColor(.orange).card()
                } else if m.settings.count == m.fans.count {
                    ForEach(m.fans) { f in fanCard(f, $m.settings[f.id]) }
                }
                Options(m: m)
                UpdateCard()
                if !m.message.isEmpty { Text(m.message).foregroundColor(.orange) }
            } }.frame(width: 390)
            VStack(spacing: 16) { overview; list; checker }
        }
        .padding(20).frame(minWidth: 860, minHeight: 640)
        .background(LinearGradient(colors: [bg, Color.black], startPoint: .top, endPoint: .bottom))
        .tint(air)
    }

    var presets: some View {
        VStack(spacing: 8) {
            HStack {
                Button("Авто") { m.preset(0) }
                Button("Тихо") { m.quiet() }
                Button("Прохолода") { m.cool() }
                Button("Максимум") { m.preset(1, full: true) }
            }
            HStack {
                Button("Зберегти мій профіль") { m.saveCustom() }
                Button("Мій профіль") { m.loadCustom() }
            }
        }.controlSize(.large)
    }

    var overview: some View {
        VStack(alignment: .leading, spacing: 10) {
            if m.cpuMax > 5 {
                Text("\(Int(m.cpuMax))°")
                    .font(.system(size: 64, weight: .thin, design: .rounded))
                    .foregroundColor(heat(m.cpuMax))
            } else {
                Text("CPU: немає даних")
                    .font(.system(size: 28, weight: .medium, design: .rounded))
                    .foregroundColor(.orange)
            }

            Text("Температура CPU · останні \(max(m.history.count / 30, 1)) хв")
                .font(.callout).foregroundColor(.secondary)
            Text("Джерело температур та RPM: AppleSMC · пряме читання ключів")
                .font(.caption).foregroundColor(.secondary)
            Graph(values: m.history.map { $0.temp }.filter { $0 > 0 }, top: 105, color: heat(m.cpuMax))
                .frame(height: 64)

            HStack {
                Text("Оберти вентиляторів")
                Spacer()
                Text("RPM").foregroundColor(.secondary)
            }.font(.callout)
            Graph(values: m.history.map { $0.rpm }.filter { $0 > 0 }, top: m.fans.map { $0.max }.filter { $0 > 0 }.max() ?? 6000, color: air)
                .frame(height: 64)
            Text("На кожному графіку власна шкала. Зліва раніше, справа зараз.")
                .font(.caption).foregroundColor(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).card()
    }

    var list: some View {
        ScrollView {
            ForEach(m.keys.filter { $0 != "CPU" }, id: \.self) { k in row(k) }
        }.card()
    }

    func row(_ k: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label(k))
                Text("AppleSMC key: \(k)").font(.caption2).foregroundColor(.secondary)
            }
            Spacer()
            Text(m.temps[k].map { String(format: "%.1f °C", $0) } ?? "немає даних")
                .monospacedDigit().foregroundColor(heat(m.temps[k] ?? 0))
        }.padding(.vertical, 3)
    }

    var checker: some View {
        VStack(spacing: 6) {
            Button("Перевірити точність") { m.verify() }
            if !m.check.isEmpty { Text(m.check).font(.callout).textSelection(.enabled) }
        }
    }

    func fanCard(_ f: Fan, _ s: Binding<FanSetting>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.08), lineWidth: 7)
                    Circle().trim(from: 0, to: CGFloat(Swift.min(f.actual / Swift.max(f.max, 1), 1)))
                        .stroke(AngularGradient(colors: [air.opacity(0.3), air], center: .center),
                                style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeInOut(duration: 0.8), value: f.actual)
                    SpinningFan(spin: spin)
                }.frame(width: 92, height: 92)
                VStack(alignment: .leading) {
                    Text("Вентилятор \(f.id + 1)").foregroundColor(.secondary)
                    Text(f.actualValid ? "\(Int(f.actual)) об/хв" : "Немає даних F\(f.id)Ac")
                        .font(.system(size: f.actualValid ? 30 : 16, weight: .medium, design: .rounded)).monospacedDigit()
                }
                Spacer()
            }
            Text(!f.actualValid ? "Немає підтверджених обертів із AppleSMC" :
                 f.target > 0 ? "Ціль \(Int(f.target)), фактично \(Int(f.actual)) об/хв" : "Обертами керує macOS")
                .font(.callout).foregroundColor(.secondary)
            if f.limitsValid && f.actualValid {
                Picker("", selection: s.mode) {
                    Text("Авто").tag(0); Text("Фіксовані").tag(1); Text("За датчиком").tag(2)
                }.pickerStyle(.segmented).labelsHidden()
                if s.wrappedValue.mode == 1 {
                    Slider(value: s.rpm, in: f.min...Swift.max(f.max, f.min + 1))
                    Text("Ціль: \(Int(s.wrappedValue.rpm)) об/хв")
                }
                if s.wrappedValue.mode == 2 {
                    Picker("Датчик", selection: s.sensor) {
                        ForEach(m.availableKeys, id: \.self) { key in
                            Text(key == "CPU" ? label(key) : label(key) + " · " + key).tag(key)
                        }
                    }
                    CurveEditor(values: s.curve)
                }
            } else {
                Text("Керування недоступне: потрібні достовірні F\(f.id)Ac, F\(f.id)Mn та F\(f.id)Mx.")
                    .font(.caption).foregroundColor(.orange)
            }
        }.card()
    }
}

// MARK: - Запуск

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: Model!
    var window: NSWindow!
    var item: NSStatusItem!
    let spin = Spin()
    var angle = 0.0
    var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        guard let smc = SMC() else { print("SMC недоступний"); exit(1) }
        model = Model(smc)

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "FanControl"
        window.contentView = NSHostingView(rootView: ContentView(m: model, spin: spin))
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.center()

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.addItem(withTitle: "Показати вікно", action: #selector(show), keyEquivalent: "")
        menu.addItem(withTitle: "Вийти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for (i, title) in ["Авто", "Тихо", "Прохолода", "Максимум"].enumerated() {
            let entry = NSMenuItem(title: title, action: #selector(pick(_:)), keyEquivalent: "")
            entry.tag = i
            menu.insertItem(entry, at: i)
        }
        menu.insertItem(.separator(), at: 4)
        item.menu = menu
        item.button?.imagePosition = .imageLeading
        let anim = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.animate() }
        RunLoop.main.add(anim, forMode: .common)

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.model.sleeping = true; self?.model.restoreAuto()
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.model.sleeping = false
        }
        // Ctrl+C, kill, закриття термінала: повернути авторежим
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signals.append(src)
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        tick()
        show()
    }

    func tick() {
        model.refresh()
        let mode = UserDefaults.standard.integer(forKey: "menu")
        let t = model.cpuMax > 5 ? "\(Int(model.cpuMax))°" : "—°"
        let validRPM = model.fans.filter { $0.actualValid }.map { $0.actual }
        let r = validRPM.max().map { "\(Int($0))" } ?? "—"
        item.button?.title = " " + (mode == 0 ? t : mode == 1 ? r : t + " " + r)
        item.button?.toolTip = model.fans.map {
            $0.actualValid ? "\(Int($0.actual)) об/хв" : "F\($0.id)Ac: немає даних"
        }.joined(separator: ", ")
    }

    // Швидкість анімації залежить від обертів; 0 об/хв означає, що значок стоїть
    func animate() {
        let rpm = model.fans.map { $0.actual }.max() ?? 0
        angle = (angle + Swift.min(rpm / 200, 40)).truncatingRemainder(dividingBy: 360)
        item.button?.image = fanImage(angle, 18)
        if window.isVisible { spin.angle = angle }
    }

    @objc func pick(_ entry: NSMenuItem) {
        switch entry.tag {
        case 0: model.preset(0)
        case 1: model.quiet()
        case 2: model.cool()
        default: model.preset(1, full: true)
        }
    }

    @objc func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ n: Notification) { model.restoreAuto() }
}

// Системний сервіс (root): виконує команди апки, без них повертає авторежим
func runDaemon() -> Never {
    guard let smc = SMC() else { exit(1) }
    let fanCountValue = smc.read("FNum") ?? 0
    let count = fanCountValue.isFinite && fanCountValue >= 0 && fanCountValue <= 8 ? Int(fanCountValue) : 0
    func set(_ rpm: [Double]) {
        for i in 0..<count {
            let value = i < rpm.count ? rpm[i] : 0
            if value.isFinite, value > 0,
               let minimum = smc.read("F\(i)Mn"),
               let maximum = smc.read("F\(i)Mx"),
               let currentRPM = smc.read("F\(i)Ac"),
               minimum.isFinite, maximum.isFinite, maximum >= minimum,
               currentRPM.isFinite, currentRPM >= 0, currentRPM <= 20000 {
                if smc.read("F\(i)Md") != nil {
                    smc.write("F\(i)Md", 1)
                } else if let state = smc.read("FS! ") {
                    smc.write("FS! ", Double(Int(state) | (1 << i)))
                }
                smc.write("F\(i)Tg", min(max(value, minimum), maximum))
            } else {
                // Always clear forced mode, even after a daemon restart when local state is unknown.
                if smc.read("F\(i)Md") != nil {
                    smc.write("F\(i)Md", 0)
                } else if let state = smc.read("FS! ") {
                    smc.write("FS! ", Double(Int(state) & ~(1 << i)))
                }
            }
        }
    }
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    term.setEventHandler { set([]); exit(0) }
    term.resume()
    // A restarted helper cannot trust its previous in-memory forced-mode state.
    set([])
    let timer = Timer(timeInterval: 1, repeats: true) { _ in
        let cpuReadings = ["TC0P", "TC0D", "TC0E", "TC0F", "TCXC"]
            .compactMap { smc.read($0) }
            .filter { $0.isFinite && $0 > 5 && $0 < 120 }
        guard !cpuReadings.isEmpty, !cpuReadings.contains(where: { $0 >= 95 }),
              let data = FileManager.default.contents(atPath: commandPath),
              let command = try? JSONDecoder().decode(Command.self, from: data),
              command.time.isFinite,
              abs(Date().timeIntervalSince1970 - command.time) < 10,
              command.rpm.count == count,
              command.rpm.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 20000 }) else {
            set([])
            return
        }
        set(command.rpm)
    }
    RunLoop.main.add(timer, forMode: .common)
    withExtendedLifetime(term) { RunLoop.main.run() }
    exit(0)
}

func makeIcons(_ dir: String) {
    for base in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let px = base * scale, side = CGFloat(px)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            let tile = NSBezierPath(roundedRect: NSRect(x: side * 0.08, y: side * 0.08, width: side * 0.84, height: side * 0.84), xRadius: side * 0.19, yRadius: side * 0.19)
            NSGradient(starting: NSColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1), ending: NSColor(red: 0.2, green: 0.27, blue: 0.36, alpha: 1))!.draw(in: tile, angle: 90)
            let c = NSPoint(x: side / 2, y: side / 2)
            NSColor(red: 0.45, green: 0.76, blue: 0.95, alpha: 1).setFill()
            for i in 0..<5 {
                let a = CGFloat(i) * 72
                let p = NSBezierPath()
                p.move(to: c)
                p.curve(to: NSPoint(x: c.x + side * 0.3 * cos(a * .pi / 180), y: c.y + side * 0.3 * sin(a * .pi / 180)),
                        controlPoint1: NSPoint(x: c.x + side * 0.1 * cos((a + 60) * .pi / 180), y: c.y + side * 0.1 * sin((a + 60) * .pi / 180)),
                        controlPoint2: NSPoint(x: c.x + side * 0.32 * cos((a + 45) * .pi / 180), y: c.y + side * 0.32 * sin((a + 45) * .pi / 180)))
                p.appendArc(withCenter: c, radius: side * 0.3, startAngle: a, endAngle: a - 40, clockwise: true)
                p.close(); p.fill()
            }
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: side * 0.43, y: side * 0.43, width: side * 0.14, height: side * 0.14)).fill()
            NSGraphicsContext.restoreGraphicsState()
            let name = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + name))
        }
    }
}

let args = CommandLine.arguments
if args.contains("--daemon") { runDaemon() }
if args.count > 2, args[1] == "--icon" { makeIcons(args[2]); exit(0) }
if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 { exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
