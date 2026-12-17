import Foundation
import UserNotifications

/// Off until the person turns it on. Only speaks about outages and unknown devices.
enum Alerts {
    static var on: Bool { UserDefaults.standard.bool(forKey: "alerts") }

    static func enable() async -> Bool {
        let ok = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
        UserDefaults.standard.set(ok, forKey: "alerts")
        return ok
    }
    static func disable() { UserDefaults.standard.set(false, forKey: "alerts") }

    static func post(_ title: String, _ body: String, id: String) {
        guard on else { return }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }
    static func outage(_ over: Bool) {
        over ? post("The internet is back", "Halcyon is getting answers again.", id: "outage")
             : post("The internet stopped answering", "Open Halcyon to see whether it is your Wi-Fi or your provider.", id: "outage")
    }
}
