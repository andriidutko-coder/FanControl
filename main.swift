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

struct FanSetting: Codable {
    var mode = 0          // 0 авто, 1 фіксовані оберти, 2 за датчиком
    var rpm = 3000.0
    var sensor = "CPU"
    var curve = [0.0, 15, 40, 75, 100]   // % обертів при curveTemps
}

struct Fan: Identifiable {
    let id: Int
    var actual = 0.0, min = 0.0, max = 1.0, target = 0.0
}

let sensors: [(String, String)] = [
    ("CPU", "CPU, найгарячіша точка"), ("TC0P", "CPU, поруч"), ("TC0D", "CPU, кристал"), ("TC0E", "CPU, кристал 2"),
    ("TC0F", "CPU, кристал 3"), ("TCXC", "CPU, PECI"), ("TG0P", "GPU, поруч"), ("TG0D", "GPU, кристал"), ("TGDD", "GPU Radeon"),
    ("TB0T", "Батарея"), ("Ts0P", "Упор для долонь, лівий"), ("Ts1P", "Упор для долонь, правий"),
    ("TaLC", "Повітря зліва"), ("TaRC", "Повітря справа"), ("Tm0P", "Материнська плата"), ("TW0P", "Wi‑Fi")]
func label(_ k: String) -> String { sensors.first { $0.0 == k }?.1 ?? k }
let curveTemps = [40.0, 55, 65, 75, 90]
let supportDir = "/Library/Application Support/FanControl"
let commandPath = supportDir + "/command.json"
struct Command: Codable { let time: Double; let rpm: [Double] }   // 0 = авто
func interpolate(_ t: Double, _ v: [Double]) -> Double {
    if t <= curveTemps[0] { return v[0] }
    for i in 1..<curveTemps.count where t <= curveTemps[i] {
        return v[i-1] + (v[i] - v[i-1]) * (t - curveTemps[i-1]) / (curveTemps[i] - curveTemps[i-1])
    }
    return v[v.count - 1]
}
struct Sample { let temp: Double; let rpm: Double }

final class Model: ObservableObject {
    let smc: SMC
    @Published var fans: [Fan] = []
    @Published var temps: [String: Double] = [:]
    @Published var settings: [FanSetting] = [] { didSet { save(settings, "current"); apply() } }
    @Published var message = ""
    let keys: [String]
    @Published var history: [Sample] = []
    @Published var check = ""
    var sleeping = false
    private var last: [Int: Double] = [:]
    private var hotTicks = 0
    private var lastAlert = Date.distantPast
    private var onBattery: Bool?

    init(_ smc: SMC) {
        self.smc = smc
        keys = sensors.map { $0.0 }.filter { $0 == "CPU" || (smc.read($0).map { $0 > 5 && $0 < 125 } ?? false) }
        let count = Int(smc.read("FNum") ?? 0)
        fans = (0..<count).map {
            Fan(id: $0, min: smc.read("F\($0)Mn") ?? 1200, max: smc.read("F\($0)Mx") ?? 5500)
        }
        let saved = load("current") ?? []
        settings = saved.count == count ? saved : Array(repeating: FanSetting(), count: count)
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
        for k in keys where k != "CPU" { temps[k] = smc.read(k).flatMap { $0 > 5 && $0 < 125 ? $0 : nil } }
        temps["CPU"] = cpuMax > 0 ? cpuMax : nil
        for i in fans.indices { fans[i].actual = smc.read("F\(i)Ac") ?? 0 }
        let rpm = fans.map { $0.actual }.max() ?? 0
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

    // Незалежна перевірка системною утилітою Apple
    func verify() {
        var error: NSDictionary?
        let script = "do shell script \"/usr/bin/powermetrics --samplers smc -n 1 -i 200\" with administrator privileges"
        let text = NSAppleScript(source: script)?.executeAndReturnError(&error).stringValue ?? ""
        let lines = text.split(whereSeparator: \.isNewline).filter { $0.contains("Fan") || $0.contains("die temperature") }
        let mine = fans.map { "\(Int($0.actual))" }.joined(separator: " / ")
        check = lines.isEmpty ? "powermetrics не повернув даних" :
            "macOS: " + lines.joined(separator: "; ") + "\nАпка: CPU \(Int(cpuMax)) °C, вентилятори \(mine) об/хв"
    }

    var cpuMax: Double { temps.filter { $0.key.hasPrefix("TC") && $0.value < 120 }.values.max() ?? 0 }

    func apply(ramp: Bool = false) {
        guard settings.count == fans.count, !sleeping else { return }
        var out: [Double] = []
        for f in fans {
            let s = settings[f.id]
            var target = s.rpm
            if s.mode == 2 {
                guard let t = temps[s.sensor] else { out.append(0); continue }
                target = f.min + interpolate(t, s.curve) / 100 * (f.max - f.min)
                // плавно: швидше вгору, повільніше вниз
                if ramp {
                    let old = last[f.id] ?? f.actual
                    target = Swift.min(Swift.max(target, old - 200), old + 600)
                    last[f.id] = target
                } else { target = last[f.id] ?? f.actual }
            }
            out.append(s.mode == 0 || cpuMax >= 95 ? 0 : Swift.min(Swift.max(target, f.min), f.max))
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

// Темна палітра з холодними блакитними, бірюзовими та фіолетовими акцентами
let bg = Color(red: 0.045, green: 0.060, blue: 0.105)
let panel = Color(red: 0.090, green: 0.115, blue: 0.175)
let panelRaised = Color(red: 0.125, green: 0.155, blue: 0.225)
let air = Color(red: 0.28, green: 0.78, blue: 1.0)
let violet = Color(red: 0.62, green: 0.48, blue: 1.0)
let mint = Color(red: 0.25, green: 0.88, blue: 0.68)
let amber = Color(red: 1.0, green: 0.68, blue: 0.30)
let rose = Color(red: 1.0, green: 0.39, blue: 0.52)
func heat(_ t: Double) -> Color { t < 60 ? mint : t < 80 ? amber : rose }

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
        padding(18)
            .background(LinearGradient(colors: [panelRaised.opacity(0.96), panel.opacity(0.98), violet.opacity(0.045)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.075), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.20), radius: 12, x: 0, y: 6)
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
    @AppStorage("autoPower") private var autoPower = false
    @State private var login = FileManager.default.fileExists(atPath: agentURL.path)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle(isOn: $autoPower) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Профіль живлення")
                    Text("Тихіше від батареї, активніше під час заряджання")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider().overlay(Color.white.opacity(0.08))
            Toggle(isOn: $login) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Запускати разом із macOS")
                    Text("Автоматичний запуск після входу в систему")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .onChange(of: login) { enabled in setLogin(enabled) }
        }
        .padding(18)
        .background(LinearGradient(colors: [panel, air.opacity(0.075)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .stroke(air.opacity(0.16), lineWidth: 1))
    }
}
let agentURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/local.fancontrol.plist")
func setLogin(_ on: Bool) {
    guard on else { try? FileManager.default.removeItem(at: agentURL); return }
    try? FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let plist: NSDictionary = ["Label": "local.fancontrol", "RunAtLoad": true, "AbandonProcessGroup": true, "ProgramArguments": [Bundle.main.executablePath!]]
    plist.write(to: agentURL, atomically: true)
}

let sourceVersion = "1.3"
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

private enum FanControlPage: String, CaseIterable, Identifiable {
    case overview = "Огляд"
    case cooling = "Вентилятори"
    case sensors = "Датчики"
    case diagnostics = "Діагностика"
    case settings = "Налаштування"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .cooling: return "fan"
        case .sensors: return "thermometer.medium"
        case .diagnostics: return "waveform.path.ecg"
        case .settings: return "slider.horizontal.3"
        }
    }
    var subtitle: String {
        switch self {
        case .overview: return "Стан системи в реальному часі"
        case .cooling: return "Швидкість і профілі охолодження"
        case .sensors: return "Температури, які читає AppleSMC"
        case .diagnostics: return "Перевірка датчиків і системи"
        case .settings: return "Поведінка FanControl і macOS"
        }
    }
}

struct ContentView: View {
    @ObservedObject var m: Model
    let spin: Spin
    @State private var selection: FanControlPage? = .overview

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Group {
                if currentPage == .overview {
                    VStack(alignment: .leading, spacing: 18) {
                        pageHeader
                        pageContent
                        if !m.message.isEmpty {
                            Label(m.message, systemImage: "exclamationmark.triangle")
                                .font(.callout).foregroundStyle(.orange)
                                .padding(12)
                                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 1040, maxHeight: .infinity, alignment: .topLeading)
                    .frame(maxWidth: .infinity, alignment: .top)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            pageHeader
                            pageContent
                            if !m.message.isEmpty {
                                Label(m.message, systemImage: "exclamationmark.triangle")
                                    .font(.callout).foregroundStyle(.orange)
                                    .padding(12)
                                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        .padding(24)
                        .frame(maxWidth: 1040, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LinearGradient(colors: [bg, Color(red: 0.10, green: 0.08, blue: 0.19)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .frame(minWidth: 860, minHeight: 640)
        .tint(air)
        .preferredColorScheme(.dark)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(colors: [air.opacity(0.28), violet.opacity(0.30), mint.opacity(0.16)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(air.opacity(0.34), lineWidth: 1))
                    Image(systemName: "fan").font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(LinearGradient(colors: [air, mint], startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text("FanControl").font(.headline)
                    Text("Intel Mac · v\(appVersion)").font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 7) {
                ForEach(FanControlPage.allCases) { page in
                    let selected = currentPage == page
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) { selection = page }
                    } label: {
                        HStack(spacing: 11) {
                            Image(systemName: page.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(selected ? air : Color.white.opacity(0.62))
                                .frame(width: 22)
                            Text(page.rawValue)
                                .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white : Color.white.opacity(0.76))
                            Spacer(minLength: 4)
                            if selected {
                                RoundedRectangle(cornerRadius: 2).fill(air).frame(width: 3, height: 19)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(LinearGradient(colors: [air.opacity(0.22), violet.opacity(0.15)],
                                                         startPoint: .leading, endPoint: .trailing))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(air.opacity(0.26), lineWidth: 1))
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 8)
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                Circle().fill(m.cpuMax <= 5 ? Color.white.opacity(0.30) : m.cpuMax >= 90 ? rose : mint)
                    .frame(width: 8, height: 8)
                Text(m.cpuMax > 5 ? "Датчики активні" : "Очікування датчиків")
                    .font(.caption).foregroundStyle(Color.white.opacity(0.58))
            }
            .padding(.horizontal, 10)
        }
        .padding(.horizontal, 14)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .frame(width: 225)
        .background(LinearGradient(colors: [Color(red: 0.045, green: 0.065, blue: 0.12), Color(red: 0.10, green: 0.075, blue: 0.18), Color(red: 0.055, green: 0.12, blue: 0.17)], startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var currentPage: FanControlPage { selection ?? .overview }

    private var pageHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 5) {
                Text(currentPage.rawValue)
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.96))
                Text(currentPage.subtitle).font(.callout).foregroundStyle(Color.white.opacity(0.58))
            }
            Spacer()
            Button {
                m.refresh()
            } label: {
                Label("Оновити", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .help("Оновити показники AppleSMC")
        }
        .padding(.bottom, 5)
        .overlay(alignment: .bottomLeading) {
            Capsule().fill(LinearGradient(colors: [air, violet], startPoint: .leading, endPoint: .trailing))
                .frame(width: 54, height: 3)
                .offset(y: 8)
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch currentPage {
        case .overview:
            overviewPage
        case .cooling:
            coolingPage
        case .sensors:
            sensorsPage
        case .diagnostics:
            diagnosticsPage
        case .settings:
            settingsPage
        }
    }

    private var overviewPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                metricCard(title: "Температура процесора",
                           value: m.cpuMax > 5 ? "\(Int(m.cpuMax))°" : "—",
                           detail: "Поточний максимум датчиків CPU",
                           color: heat(m.cpuMax))
                systemHealthCard
            }
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Охолодження зараз", subtitle: "Фактична швидкість і режим керування")
                if m.fans.isEmpty {
                    emptyState("Вентилятори не знайдені", detail: "AppleSMC не повернула дані про вентилятори.")
                } else {
                    ForEach(m.fans) { fan in fanSummary(fan) }
                }
            }
            .card()
        }
    }

    private func fanRPMValid(_ fan: Fan) -> Bool {
        fan.actual > 0 && fan.actual <= 20000
    }

    private func fanLimitsValid(_ fan: Fan) -> Bool {
        fan.min >= 0 && fan.max > fan.min && fan.max <= 30000
    }

    private var healthChecks: [(String, String, Bool)] {
        let cpuOK = m.cpuMax > 5 && m.cpuMax < 90
        let smcOK = !m.fans.isEmpty || !m.temps.isEmpty
        let rpmOK = !m.fans.isEmpty && m.fans.allSatisfy { fanRPMValid($0) }
        let limitsOK = !m.fans.isEmpty && m.fans.allSatisfy { fanLimitsValid($0) }
        return [
            ("Зв'язок з AppleSMC", smcOK ? "Активний" : "Немає зв'язку", smcOK),
            ("Температура CPU", cpuOK ? "Нижче 90 °C" : (m.cpuMax > 5 ? "Висока температура" : "Немає даних"), cpuOK),
            ("Зчитування обертів", rpmOK ? "Дані доступні" : "Немає повних даних", rpmOK),
            ("Межі вентиляторів", limitsOK ? "Зчитані коректно" : "Потрібна перевірка", limitsOK)
        ]
    }

    private var systemHealthCard: some View {
        let allOK = healthChecks.allSatisfy { $0.2 }
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: allOK ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.title2).foregroundStyle(allOK ? mint : amber)
                VStack(alignment: .leading, spacing: 2) {
                    Text(allOK ? "Моніторинг справний" : "Потрібна увага")
                        .font(.headline).foregroundStyle(allOK ? mint : amber)
                    Text("Перевірка доступності датчиків і телеметрії")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(Array(healthChecks.enumerated()), id: \.offset) { item in
                HStack(spacing: 7) {
                    Image(systemName: item.element.2 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(item.element.2 ? mint : amber)
                    Text(item.element.0).font(.caption)
                    Spacer(minLength: 4)
                    Text(item.element.1).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 136, alignment: .leading)
        .padding(16)
        .background(LinearGradient(colors: [panelRaised, violet.opacity(0.15), air.opacity(0.045)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(violet.opacity(0.28), lineWidth: 1))
    }

    private var coolingPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                sectionTitle("Швидкі профілі", subtitle: "Застосовуються до всіх доступних вентиляторів")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 125), spacing: 10)], spacing: 10) {
                    presetButton("Авто", symbol: "leaf", description: "Керування macOS", accent: mint) { m.preset(0) }
                    presetButton("Тихо", symbol: "moon", description: "Низький шум", accent: violet) { m.quiet() }
                    presetButton("Прохолода", symbol: "snowflake", description: "Активніше охолодження", accent: air) { m.cool() }
                    presetButton("Максимум", symbol: "wind", description: "Максимальні оберти", accent: rose) { m.preset(1, full: true) }
                }
                Divider().overlay(Color.white.opacity(0.08))
                HStack {
                    Button { m.saveCustom() } label: { Label("Зберегти профіль", systemImage: "square.and.arrow.down") }
                        .buttonStyle(.bordered)
                    Button { m.loadCustom() } label: { Label("Завантажити мій", systemImage: "folder") }
                        .buttonStyle(.bordered)
                }
            }
            .card()

            if m.fans.isEmpty {
                emptyState("Керування недоступне", detail: "Не знайдено вентиляторів AppleSMC.")
            } else if m.settings.count == m.fans.count {
                ForEach(m.fans) { fan in
                    fanCard(fan, $m.settings[fan.id])
                }
            }
        }
    }

    private var sensorsPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("Датчики AppleSMC", subtitle: "Значення оновлюються автоматично кожні дві секунди")
            LazyVStack(spacing: 8) {
                ForEach(m.keys.filter { $0 != "CPU" }, id: \.self) { key in
                    row(key)
                }
            }
            .padding(14)
            .background(panel, in: RoundedRectangle(cornerRadius: 18))
            if m.temps.isEmpty {
                emptyState("Дані датчиків відсутні", detail: "Перевірте доступність AppleSMC та повторіть оновлення.")
            }
        }
    }

    private var diagnosticsPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                sectionTitle("Незалежна перевірка", subtitle: "Зіставлення даних macOS та FanControl")
                Button {
                    m.verify()
                } label: {
                    Label("Перевірити точність", systemImage: "checkmark.shield")
                }
                .buttonStyle(.borderedProminent)
                .disabled(m.fans.isEmpty)
                if !m.check.isEmpty {
                    Text(m.check)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .card()
            UpdateCard()
        }
    }

    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            Options(m: m)
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Про програму", subtitle: "FanControl для Intel Mac")
                infoRow("Версія", value: appVersion)
                infoRow("Архітектура", value: "Intel x86_64")
                infoRow("Джерело телеметрії", value: "AppleSMC")
            }
            .card()
        }
    }

    private func metricCard(title: String, value: String, detail: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 34, weight: .semibold, design: .rounded))
                .foregroundStyle(color).monospacedDigit()
            Text(detail).font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 136, alignment: .leading)
        .padding(18)
        .background(LinearGradient(colors: [panelRaised, air.opacity(0.10), violet.opacity(0.045)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(air.opacity(0.22), lineWidth: 1))
        .shadow(color: air.opacity(0.06), radius: 12, x: 0, y: 5)
    }

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
            Text(subtitle).font(.caption).foregroundStyle(Color.white.opacity(0.52))
        }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).fontWeight(.medium)
        }
        .padding(.vertical, 5)
    }

    private func emptyState(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "info.circle")
                .font(.headline).foregroundStyle(.orange)
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(LinearGradient(colors: [panelRaised, amber.opacity(0.055)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(amber.opacity(0.16), lineWidth: 1))
    }

    private func presetButton(_ title: String, symbol: String, description: String, accent: Color,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                Label(title, systemImage: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(accent)
                Text(description).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .padding(14)
            .background(LinearGradient(colors: [accent.opacity(0.15), panelRaised, accent.opacity(0.055)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(accent.opacity(0.28), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func fanSummary(_ fan: Fan) -> some View {
        let mode = m.settings.indices.contains(fan.id) ? m.settings[fan.id].mode : 0
        let modeTitle = mode == 0 ? "Авто" : mode == 1 ? "Ручний режим" : "За датчиком"
        let modeColor = mode == 0 ? mint : mode == 1 ? air : violet
        return HStack(spacing: 14) {
            Image(systemName: "fan").font(.title2).foregroundStyle(air)
                .frame(width: 40, height: 40)
                .background(air.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text("Вентилятор \(fan.id + 1)").font(.subheadline.weight(.semibold))
                Text(fanRPMValid(fan) ? "\(Int(fan.actual)) RPM" : "Немає показників RPM")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            Text(modeTitle)
                .font(.caption.weight(.medium))
                .foregroundStyle(modeColor)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(modeColor.opacity(0.12), in: Capsule())
                .overlay(Capsule().stroke(modeColor.opacity(0.22), lineWidth: 1))
        }
        .padding(.vertical, 4)
    }

    private func row(_ key: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label(key)).font(.subheadline.weight(.medium))
                Text("AppleSMC · \(key)").font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 12)
            Text(m.temps[key].map { String(format: "%.1f °C", $0) } ?? "—")
                .font(.system(.body, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(heat(m.temps[key] ?? 0))
        }
        .padding(.horizontal, 10).padding(.vertical, 11)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .bottom) { Divider().overlay(Color.white.opacity(0.035)) }
    }

    private func fanCard(_ fan: Fan, _ setting: Binding<FanSetting>) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.07), lineWidth: 8)
                    Circle()
                        .trim(from: 0, to: CGFloat(fanRPMValid(fan) ? Swift.min(fan.actual / Swift.max(fan.max, 1), 1) : 0))
                        .stroke(AngularGradient(colors: [air.opacity(0.3), air], center: .center),
                                style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeInOut(duration: 0.7), value: fan.actual)
                    SpinningFan(spin: spin)
                }
                .frame(width: 82, height: 82)
                VStack(alignment: .leading, spacing: 5) {
                    Text("ВЕНТИЛЯТОР \(fan.id + 1)")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(fanRPMValid(fan) ? "\(Int(fan.actual))" : "—")
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text("об/хв").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(setting.wrappedValue.mode == 0 ? "АВТО" : setting.wrappedValue.mode == 1 ? "РУЧНИЙ" : "КРИВА")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(setting.wrappedValue.mode == 0 ? .secondary : air)
                    Text("Мін. \(Int(fan.min))").font(.caption2).foregroundStyle(.tertiary)
                    Text("Макс. \(Int(fan.max))").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Divider().overlay(Color.white.opacity(0.08))
            if fanLimitsValid(fan) && fanRPMValid(fan) {
                Picker("Режим", selection: setting.mode) {
                    Text("Авто").tag(0)
                    Text("Фіксовані").tag(1)
                    Text("За датчиком").tag(2)
                }
                .pickerStyle(.segmented)
                if setting.wrappedValue.mode == 1 {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Цільова швидкість").font(.subheadline)
                            Spacer()
                            Text("\(Int(setting.wrappedValue.rpm)) RPM")
                                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                .foregroundStyle(air).monospacedDigit()
                        }
                        Slider(value: setting.rpm, in: fan.min...Swift.max(fan.max, fan.min + 1))
                        HStack {
                            Text("\(Int(fan.min)) RPM")
                            Spacer()
                            Text("\(Int(fan.max)) RPM")
                        }.font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                if setting.wrappedValue.mode == 2 {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Датчик", selection: setting.sensor) {
                            ForEach(m.keys, id: \.self) { key in
                                Text(key == "CPU" ? label(key) : "\(label(key)) · \(key)").tag(key)
                            }
                        }
                        CurveEditor(values: setting.curve)
                    }
                }
            } else {
                Label("Керування заблоковане: немає достовірних RPM або меж вентилятора.",
                      systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(20)
        .background(LinearGradient(colors: [panelRaised, panel, violet.opacity(0.045)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(air.opacity(0.17), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 12, x: 0, y: 5)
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
        let t = "\(Int(model.cpuMax))°"
        item.button?.title = " " + t
        item.button?.toolTip = model.fans.map { "\(Int($0.actual)) об/хв" }.joined(separator: ", ")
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
    let count = Int(smc.read("FNum") ?? 0)
    var forced = false
    func set(_ rpm: [Double]) {
        for i in 0..<count {
            let v = i < rpm.count ? rpm[i] : 0
            if v > 0, let lo = smc.read("F\(i)Mn"), let hi = smc.read("F\(i)Mx") {
                if smc.read("F\(i)Md") != nil { smc.write("F\(i)Md", 1) }
                else { smc.write("FS! ", Double(Int(smc.read("FS! ") ?? 0) | 1 << i)) }
                smc.write("F\(i)Tg", min(max(v, lo), hi)); forced = true
            } else if forced {
                if smc.read("F\(i)Md") != nil { smc.write("F\(i)Md", 0) }
                else { smc.write("FS! ", Double(Int(smc.read("FS! ") ?? 0) & ~(1 << i))) }
            }
        }
        if !rpm.contains(where: { $0 > 0 }) { forced = false }
    }
    signal(SIGTERM, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    term.setEventHandler { set([]); exit(0) }
    term.resume()
    let timer = Timer(timeInterval: 1, repeats: true) { _ in
        let hot = ["TC0P", "TC0D", "TC0E", "TC0F", "TCXC"].compactMap { smc.read($0) }.contains { $0 >= 95 && $0 < 120 }
        guard !hot, let data = FileManager.default.contents(atPath: commandPath),
              let c = try? JSONDecoder().decode(Command.self, from: data),
              abs(Date().timeIntervalSince1970 - c.time) < 10 else { set([]); return }
        set(c.rpm)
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
            NSGradient(starting: NSColor(red: 0.045, green: 0.065, blue: 0.12, alpha: 1), ending: NSColor(red: 0.10, green: 0.075, blue: 0.18, alpha: 1))!.draw(in: tile, angle: 90)
            let c = NSPoint(x: side / 2, y: side / 2)
            NSColor(red: 0.28, green: 0.78, blue: 1.0, alpha: 1).setFill()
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
