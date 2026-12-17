import AppKit
import ServiceManagement
import SwiftUI

enum Places {
    static var support: URL {
        if let i = CommandLine.arguments.firstIndex(of: "--library"), i + 1 < CommandLine.arguments.count { return URL(fileURLWithPath: CommandLine.arguments[i + 1]) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Halcyon")
    }
}
enum Permissions {
    @MainActor static func names(_ m: Monitor) { if m.names.denied { open("Privacy_LocationServices") } else { m.names.ask() } }
    static func localNetwork() { open("Privacy_LocalNetwork") }
    private static func open(_ p: String) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(p)")!) }
}

enum Look: String, CaseIterable {
    case system = "Match macOS", light = "Light", dark = "Dark"
    static var current: Look { UserDefaults.standard.string(forKey: "look").flatMap(Look.init) ?? .system }
    func apply() { UserDefaults.standard.set(rawValue, forKey: "look"); NSApp.appearance = self == .system ? nil : NSAppearance(named: self == .dark ? .darkAqua : .aqua) }
}

enum PageID: String, CaseIterable, Identifiable {
    case overview = "Overview", channels = "Channels", networks = "Networks", map = "Room Map", speed = "Speed", stutter = "Stutter Test", dns = "DNS Lab", devices = "Devices", safety = "Safety", history = "History", proof = "Proof", settings = "Settings"
    var id: String { rawValue }
    var symbol: String { switch self { case .overview: "water.waves"; case .channels: "chart.bar"; case .networks: "wifi"; case .map: "map"; case .speed: "gauge.with.needle"; case .stutter: "waveform.path.ecg"; case .dns: "text.magnifyingglass"; case .devices: "laptopcomputer.and.iphone"; case .safety: "lock.shield"; case .history: "clock"; case .proof: "checkmark.seal"; case .settings: "gearshape" } }
    static let groups: [(String, [PageID])] = [("", [.overview]), ("Wi-Fi", [.channels, .networks, .map]), ("Tests", [.speed, .stutter, .dns]), ("Home", [.devices, .safety]), ("Record", [.history, .proof]), ("", [.settings])]
}

@MainActor @Observable final class Cost {
    private(set) var cpu = 0.0
    private(set) var memory = 0.0
    private(set) var bytes: UInt64 = 0
    private(set) var packets: UInt64 = 0
    @ObservationIgnored private var last: (Date, Double)?
    func refresh() {
        let u = System.usage(), now = Date()
        if let l = last, now.timeIntervalSince(l.0) > 1 { cpu = (u.cpuSeconds - l.1) / now.timeIntervalSince(l.0) * 100 }
        last = (now, u.cpuSeconds); memory = Double(u.memory) / 1e6
        if let n: NetUsage = try? Core.sync("usage") { bytes = n.bytes; packets = n.packets }
    }
}

struct SettingsPage: View {
    @Environment(Monitor.self) private var m
    @State private var cost = Cost()
    @State private var alerts = Alerts.on
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var problem: String?
    @State private var sure = false
    @State private var look = Look.current
    var body: some View {
        @Bindable var m = m
        Page(title: "Settings", lead: "Halcyon should never be the reason your Mac or network feels slow. Here is what it is using.") {
            Card {
                HStack(spacing: 34) {
                    Figure(label: "Processor", value: String(format: "%.1f", cost.cpu), unit: "% of one core"); Figure(label: "Memory", value: String(format: "%.0f", cost.memory), unit: "MB")
                    Figure(label: "Sent since launch", value: Double(cost.bytes) < 1e6 ? String(format: "%.0f", Double(cost.bytes) / 1e3) : String(format: "%.1f", Double(cost.bytes) / 1e6), unit: Double(cost.bytes) < 1e6 ? "KB" : "MB"); Figure(label: "Pace", value: m.pace.rawValue); Spacer()
                }
                Note(m.pace.why + " Speed tests are not counted here, because they show their own use.")
                Toggle("Lowest impact: one reading a minute, always", isOn: $m.lowestImpact).font(.body13)
            }
            if let p = problem { Banner(symbol: "exclamationmark.triangle", color: Ink.fair, text: p) }
            Card {
                Heading("Permissions")
                row("Network names", m.names.granted ? "Allowed" : "Hidden until you allow Location", m.names.granted ? nil : (m.names.denied ? "Open Settings" : "Allow", { Permissions.names(m) }))
                row("Your local network", m.localBlocked ? "Blocked. Devices will be missing; delay is still measured." : "Working", m.localBlocked ? ("Open Settings", { Permissions.localNetwork() }) : nil)
            }
            Card {
                Heading("General")
                HStack { Text("Appearance").font(.body13); Spacer(); Picker("Appearance", selection: $look) { ForEach(Look.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize().onChange(of: look) { _, l in l.apply() } }
                Toggle("Open at login", isOn: Binding(get: { login }, set: { on in do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister(); login = on; problem = nil } catch { problem = "macOS did not accept that: \(error.localizedDescription)" } })).font(.body13)
                Toggle("Tell me about outages and new devices", isOn: Binding(get: { alerts }, set: { on in if on { Task { alerts = await Alerts.enable(); if !alerts { problem = "Notifications for Halcyon are off in System Settings." } } } else { Alerts.disable(); alerts = false } })).font(.body13)
            }
            Card {
                Heading("Your data")
                Text("Everything stays on this Mac. There is no account and no tracking. Halcyon contacts Cloudflare and Google to time the connection, Apple’s sign-in check when the internet stops answering, Cloudflare for speed tests, and the services listed in DNS Lab when you run it.").font(.body13).fixedSize(horizontal: false, vertical: true)
                Button("Erase all history…", role: .destructive) { sure = true }.buttonStyle(Quiet())
            }
            Note("Channel rules come from the Linux wireless-regdb project. Device makers come from the IEEE registry.")
        }
        .task { while !Task.isCancelled { if m.visible { cost.refresh() }; try? await Task.sleep(for: .seconds(cost.cpu == 0 ? 2 : 6)) } }
        .confirmationDialog("Erase all history?", isPresented: $sure) { Button("Erase", role: .destructive) { Task { await m.forgetEverything() } } } message: { Text("Removes readings, maps, devices and test results. This cannot be undone.") }
    }
    private func row(_ a: String, _ b: String, _ act: (String, () -> Void)?) -> some View { HStack { VStack(alignment: .leading, spacing: 1) { Text(a).font(.body13); Note(b) }; Spacer(); if let x = act { Button(x.0, action: x.1).buttonStyle(Quiet()) } } }
}

struct Root: View {
    @State var page: PageID
    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { page }, set: { if let p = $0 { page = p } })) {
                ForEach(Array(PageID.groups.enumerated()), id: \.offset) { _, g in Section(g.0) { ForEach(g.1) { p in Label(p.rawValue, systemImage: p.symbol).tag(p) } } }
            }.navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            Group {
                switch page {
                case .overview: OverviewPage(page: $page); case .channels: ChannelsPage(); case .networks: NetworksPage(); case .map: MapPage(); case .speed: SpeedPage(); case .stutter: StutterPage()
                case .dns: DNSPage(); case .devices: DevicesPage(); case .safety: SafetyPage(); case .history: HistoryPage(); case .proof: ProofPage(); case .settings: SettingsPage()
                }
            }.id(page).transition(.opacity).animation(.easeOut(duration: 0.18), value: page).navigationTitle("")
        }
        .tint(Ink.accent).frame(minWidth: 900, minHeight: 620)
        .background(WindowWatch())
        .onReceive(NotificationCenter.default.publisher(for: .go)) { if let p = $0.object as? PageID { page = p } }
    }
}
extension Notification.Name { static let go = Notification.Name("halcyon.go") }

/// Tells the governor whether anyone can actually see the window.
struct WindowWatch: NSViewRepresentable {
    @Environment(Monitor.self) private var m
    final class V: NSView {
        var tell: (Bool) -> Void = { _ in }
        private var tokens: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            tokens.forEach(NotificationCenter.default.removeObserver); tokens = []
            guard let w = window else { tell(false); return }
            let say = { [weak self, weak w] in self?.tell(w?.occlusionState.contains(.visible) == true && w?.isVisible == true) }
            tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { _ in say() })
            tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in self?.tell(false) })
            say()
        }
    }
    func makeNSView(context: Context) -> V { let v = V(); let mon = m; v.tell = { mon.setVisible($0) }; return v }
    func updateNSView(_ v: V, context: Context) {}
}

struct MenuView: View {
    @Environment(Monitor.self) private var m
    @Environment(\.openWindow) private var open
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) { Text(m.diagnosis?.headline ?? "Getting a first reading.").font(.display(18)).fixedSize(horizontal: false, vertical: true); Spacer(); if let s = m.diagnosis?.score { Text("\(s)").font(.number(26)) } }
            Water(samples: m.internet, beats: m.beats, height: 72, range: 0.8, detail: false).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack { Figure(label: "Router", value: ms(m.routerStats?.median), unit: "ms", size: 17); Spacer(); Figure(label: "Internet", value: ms(m.internetStats?.median), unit: "ms", size: 17); Spacer(); Figure(label: "Signal", value: m.link.rssi.map { "\(Int($0))" } ?? "–", unit: "dBm", size: 17) }
            Divider()
            HStack { Button("Open Halcyon") { open(id: "main"); NSApp.activate(ignoringOtherApps: true) }.buttonStyle(Quiet()); Spacer(); Button("Quit") { NSApp.terminate(nil) }.buttonStyle(Quiet()) }
        }.padding(16).frame(width: 300).background(Ink.paper)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func applicationDidFinishLaunching(_ n: Notification) { Look.current.apply() }
}

struct HalcyonApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @State private var monitor = Monitor()
    @State private var lab = DNSLab()
    @State private var sw = DNSSwitch()
    @State private var speed = SpeedTest()
    @State private var stutter = StutterTest()
    @State private var map = RoomMapModel()
    @State private var devices = DeviceModel()
    @State private var safety = SafetyCheck()

    init() { monitor.start(database: Places.support.appendingPathComponent("history.db")); let s = sw; Task { await s.checkInterrupted() } }

    private func fill<V: View>(_ v: V) -> some View { v.environment(monitor).environment(lab).environment(sw).environment(speed).environment(stutter).environment(map).environment(devices).environment(safety) }
    var body: some Scene {
        Window("Halcyon", id: "main") { fill(Root(page: CommandLine.arguments.firstIndex(of: "--page").flatMap { CommandLine.arguments.dropFirst($0 + 1).first }.flatMap(PageID.init) ?? .overview)) }.defaultSize(width: 1120, height: 820).windowToolbarStyle(.unifiedCompact)
        MenuBarExtra { fill(MenuView()) } label: { Label(monitor.diagnosis?.score.map(String.init) ?? "–", systemImage: monitor.online || monitor.diagnosis?.score == nil ? "water.waves" : "wifi.slash").labelStyle(.titleAndIcon) }.menuBarExtraStyle(.window)
    }
}
