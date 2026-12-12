// FanControl для Intel Mac (MacBook Pro 2019, T2)
// Збірка:  swiftc -O main.swift -o FanControl
// Запуск:  sudo ./FanControl
import Cocoa
import SwiftUI
import IOKit
import IOKit.ps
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

let appVersion = "1.1"

final class Updater: ObservableObject {
    @Published var status = ""
    @Published var available: String?
    @Published var busy = false
    var repo: String { (UserDefaults.standard.string(forKey: "repo") ?? "").trimmingCharacters(in: .whitespaces) }

    private func fetch(_ file: String, _ done: @escaping (Data?) -> Void) {
        guard repo.split(separator: "/").count == 2,
              let url = URL(string: "https://raw.githubusercontent.com/\(repo)/main/\(file)") else { done(nil); return }
        let req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        URLSession.shared.dataTask(with: req) { d, r, _ in
            DispatchQueue.main.async { done((r as? HTTPURLResponse)?.statusCode == 200 ? d : nil) }
        }.resume()
    }

    func check() {
        status = "Шукаю оновлення…"; available = nil
        fetch("version.txt") { d in
            guard let d = d, let v = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                self.status = "Не знайшов version.txt. Перевірте назву репозиторію та інтернет."; return
            }
            if v.compare(appVersion, options: .numeric) == .orderedDescending {
                self.available = v; self.status = "Доступна версія \(v)"
            } else { self.status = "У вас остання версія \(appVersion)" }
        }
    }

    func install() {
        busy = true; status = "Завантажую…"
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/FanControlUpdate")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = ["main.swift", "build.sh"]
        var got: [String: Data] = [:], left = files.count
        for name in files {
            fetch(name) { d in
                got[name] = d; left -= 1
                if left > 0 { return }
                guard got.count == files.count,
                      files.allSatisfy({ (try? got[$0]!.write(to: dir.appendingPathComponent($0))) != nil }) else {
                    self.busy = false; self.status = "Не вдалося завантажити файли"; return
                }
                self.build(dir)
            }
        }
    }

    private func build(_ dir: URL) {
        status = "Збираю нову версію, потім macOS запитає пароль…"
        let log = dir.appendingPathComponent("update.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [dir.appendingPathComponent("build.sh").path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = try? FileHandle(forWritingTo: log)
        p.standardError = p.standardOutput
        p.terminationHandler = { p in
            DispatchQueue.main.async {
                self.busy = false
                if p.terminationStatus != 0 { self.status = "Оновлення не вдалося. Журнал: \(log.path)" }
            }
        }
        do { try p.run() } catch { busy = false; status = "Не вдалося запустити збірку" }
    }
}

struct UpdateCard: View {
    @StateObject var u = Updater()
    @AppStorage("repo") var repo = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Версія \(appVersion)").font(.headline)
            TextField("GitHub: користувач/репозиторій", text: $repo).textFieldStyle(.roundedBorder)
            HStack {
                Button("Перевірити оновлення") { u.check() }
                if let v = u.available { Button("Оновити до \(v)") { u.install() } }
            }.disabled(u.busy)
            Text(u.status).font(.callout).textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading).card()
    }
}

struct ContentView: View {
    @ObservedObject var m: Model
    let spin: Spin

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ScrollView { VStack(spacing: 16) {
                presets
                if m.settings.count == m.fans.count {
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
        VStack(alignment: .leading, spacing: 8) {
            Text("\(Int(m.cpuMax))°")
                .font(.system(size: 64, weight: .thin, design: .rounded)).foregroundColor(heat(m.cpuMax))
            Text("Температура CPU і оберти за останні \(max(m.history.count / 30, 1)) хв (зліва раніше, справа зараз)").foregroundColor(.secondary)
            ZStack {
                Graph(values: m.history.map { $0.temp }, top: 105, color: heat(m.cpuMax))
                Graph(values: m.history.map { $0.rpm }, top: m.fans.map { $0.max }.max() ?? 6000, color: air)
            }.frame(height: 90)
        }.frame(maxWidth: .infinity, alignment: .leading).card()
    }

    var list: some View {
        ScrollView {
            ForEach(m.keys.filter { $0 != "CPU" }, id: \.self) { k in row(k) }
        }.card()
    }

    func row(_ k: String) -> some View {
        HStack {
            Text(label(k))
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
                    Text("\(Int(f.actual)) об/хв").font(.system(size: 30, weight: .medium, design: .rounded)).monospacedDigit()
                }
                Spacer()
            }
            Text(f.target > 0 ? "Ціль \(Int(f.target)), фактично \(Int(f.actual)) об/хв" : "Обертами керує macOS")
                .font(.callout).foregroundColor(.secondary)
            Picker("", selection: s.mode) {
                Text("Авто").tag(0); Text("Фіксовані").tag(1); Text("За датчиком").tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            if s.wrappedValue.mode == 1 {
                Slider(value: s.rpm, in: f.min...Swift.max(f.max, f.min + 1))
                Text("Ціль: \(Int(s.wrappedValue.rpm)) об/хв")
            }
            if s.wrappedValue.mode == 2 {
                Picker("Датчик", selection: s.sensor) {
                    ForEach(m.keys, id: \.self) { Text(label($0)).tag($0) }
                }
                CurveEditor(values: s.curve)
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
        let t = "\(Int(model.cpuMax))°", r = "\(Int(model.fans.map { $0.actual }.max() ?? 0))"
        item.button?.title = " " + (mode == 0 ? t : mode == 1 ? r : t + " " + r)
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
