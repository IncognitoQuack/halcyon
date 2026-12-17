import Foundation

@_silgen_name("halcyon_call") private func halcyon_call(_ method: UnsafePointer<CChar>, _ args: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
@_silgen_name("halcyon_free") private func halcyon_free(_ p: UnsafeMutablePointer<CChar>?)

struct CoreError: LocalizedError { let message: String; var errorDescription: String? { message } }

/// The Rust core. Calls may block on the network, so they run on a background queue.
enum Core {
    private static let queue = DispatchQueue(label: "halcyon.core", qos: .utility, attributes: .concurrent)
    private struct Reply<T: Decodable>: Decodable { let ok: T?; let error: String? }
    private struct Failure: Decodable { let error: String? }

    private static func raw(_ method: String, _ args: [String: Any]) throws -> Data {
        // A non-finite number would make the JSON writer raise, so check first.
        guard JSONSerialization.isValidJSONObject(args) else { throw CoreError(message: "Bad input for \(method)") }
        let body = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        guard let p = halcyon_call(method, body) else { throw CoreError(message: "No reply") }
        defer { halcyon_free(p) }
        return Data(bytes: p, count: strlen(p))
    }

    static func sync<T: Decodable>(_ method: String, _ args: [String: Any] = [:], as: T.Type = T.self) throws -> T {
        let r = try JSONDecoder().decode(Reply<T>.self, from: raw(method, args))
        if let v = r.ok { return v }
        throw CoreError(message: r.error ?? "Empty reply from \(method)")
    }

    static func call<T: Decodable>(_ method: String, _ args: [String: Any] = [:], as: T.Type = T.self) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            queue.async { c.resume(with: Result { try sync(method, args, as: T.self) }) }
        }
    }

    /// For calls with nothing to return.
    static func runSync(_ method: String, _ args: [String: Any] = [:]) throws {
        if let e = try JSONDecoder().decode(Failure.self, from: raw(method, args)).error { throw CoreError(message: e) }
    }
    static func run(_ method: String, _ args: [String: Any] = [:]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { c.resume(with: Result { try runSync(method, args) }) }
        }
    }
}

/// `nil` becomes JSON null.
func j(_ v: Any?) -> Any { v ?? NSNull() }
func j(_ v: [Double?]) -> [Any] { v.map { $0.map { $0 as Any } ?? NSNull() } }

struct ProbeReply: Decodable { let ms: Double?; let from: String?; let error: String? }
struct Answer: Decodable { let ms: Double?; let rcode: Int?; let addresses: [String]; let error: String? }

struct Latency: Codable, Equatable {
    let sent: Int, received: Int
    let loss: Double, loss_low: Double, loss_high: Double
    let median: Double?, p95: Double?, min: Double?, max: Double?, jitter: Double?
    var json: [String: Any] {
        ["sent": sent, "received": received, "loss": loss, "loss_low": loss_low, "loss_high": loss_high,
         "median": j(median), "p95": j(p95), "min": j(min), "max": j(max), "jitter": j(jitter)]
    }
}

enum Health: String, Decodable { case good, fair, bad, unknown }
struct Finding: Decodable, Identifiable { let id: String, title: String, advice: String, evidence: [String], confidence: String }
struct Deduction: Decodable, Hashable { let reason: String; let points: Double }
struct Diagnosis: Decodable {
    let headline: String, detail: String
    let score: Int?
    let deductions: [Deduction], findings: [Finding]
    let wifi: Health, provider: Health, internet: Health, names: Health
}

struct ChannelOption: Decodable, Identifiable { let channel: Int, width: Int, crowding: Double, dfs: Bool, heard: Int, current: Bool; var id: Int { channel } }
struct ChannelPlan: Decodable { let band: String, options: [ChannelOption], current: Double?, suggestion: Int?, reason: String, country_known: Bool, radios: Int }

struct Effect: Codable { let pairs: Int, effect: Double, low: Double, high: Double, coverage: Double }
struct Report: Codable { let verdict: String, change: Effect?, old: Double?, new: Double?, threshold: Double }

struct StutterResult: Codable {
    let latency: Latency, threshold: Double, spikes: Int, spikes_per_minute: Double
    let period_s: Double?, period_p: Double?, airdrop_p: Double?, airdrop_ratio: Double?
    let headline: String, detail: String
}
struct SignalMap: Decodable { let nx: Int, ny: Int, values: [Double], trust: [Double], typical_error: Double?, covered: Double, weak: Double }
struct Honesty: Decodable { let intercepted: Bool, rewrites_missing: Bool, conclusive: Bool }
struct Sample: Decodable { let t: Int, value: Double, n: Int }
struct Event: Decodable, Identifiable { let t: Int, kind: String, text: String; var id: String { "\(t)\(kind)\(text)" } }
struct ChangeRecord: Decodable, Identifiable { let t: Int, note: String, id: Int, target: String, before: [String: String], after: [String: String], state: String }
struct NetUsage: Decodable { let bytes: UInt64, packets: UInt64 }
