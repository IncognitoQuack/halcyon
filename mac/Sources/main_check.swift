import Foundation

/// `Halcyon --check 20` prints live readings and exits. `Halcyon --test speed,dns,stutter,devices,safety`
/// runs the same tests the buttons run. Used to compare against Apple's own tools.
@MainActor enum Check {
    /// Called from main.swift, which always runs on the main thread.
    nonisolated static func runIfAsked() { MainActor.assumeIsolated { go() } }
    private static func go() {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--test"), i + 1 < a.count { tests(a[i + 1].split(separator: ",").map(String.init)) }
        guard let i = a.firstIndex(of: "--check") else { return }
        let seconds = i + 1 < a.count ? Double(a[i + 1]) ?? 20 : 20
        let m = Monitor()
        m.start(database: FileManager.default.temporaryDirectory.appendingPathComponent("halcyon-check-\(getpid()).db"))
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        print(m.facts)
        let u = System.usage(), n: NetUsage? = try? Core.sync("usage")
        print(String(format: "cost      %.2f s CPU in %.0f s, %.0f MB, %d packets, %d bytes", u.cpuSeconds, seconds, Double(u.memory) / 1e6, n?.packets ?? 0, n?.bytes ?? 0))
        exit(0)
    }

    private static func tests(_ names: [String]) -> Never {
        let m = Monitor()
        m.start(database: FileManager.default.temporaryDirectory.appendingPathComponent("halcyon-check-\(getpid()).db"))
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            @MainActor func wait(_ busy: @MainActor () -> Bool) async { while busy() { try? await Task.sleep(for: .milliseconds(200)) } }
            for n in names {
                let t = Date()
                print("== \(n)")
                switch n {
                case "speed":
                    let x = SpeedTest(); x.start(router: m.route.router); await wait { x.running }
                    if let r = x.result { print(String(format: "down %.0f  up %.0f  rest %.1f  busy %.1f  router rest %.1f busy %.1f  grade %@  %.0f MB", r.down, r.up, r.idle, r.loaded, r.routerIdle ?? -1, r.routerLoaded ?? -1, r.grade, r.megabytes)); print(r.blame) } else { print(x.problem ?? "no result") }
                case "dns":
                    let x = DNSLab(); x.start(current: m.route.dns); await wait { x.phase != .idle && x.report == nil && Date().timeIntervalSince(t) < 120 }
                    print(x.challenger?.name ?? "no challenger", x.report.map { "\($0)" } ?? "no report")
                case "stutter":
                    let x = StutterTest(); if let r = m.route.router { x.start(router: r); await wait { x.running } }
                    print(x.result?.headline ?? "no result"); print(x.result?.detail ?? "")
                case "devices":
                    let x = DeviceModel(); await x.look(m); print("\(x.here.count) here, \(x.devices.filter { $0.maker != nil }.count) with a known maker")
                case "safety":
                    let x = SafetyCheck(); await x.run(m); x.items.forEach { print("\($0.health.rawValue)  \($0.title): \($0.found)") }
                default: print("unknown test")
                }
                print(String(format: "took %.0f s", Date().timeIntervalSince(t)))
            }
            exit(0)
        }
        RunLoop.main.run(); exit(0)
    }
}
