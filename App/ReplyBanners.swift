import AgentLoop
import SwiftUI
import UserNotifications
import UIKit

@MainActor
final class ReplyBanners: ObservableObject {
    static let shared = ReplyBanners()
    private let center = UNUserNotificationCenter.current()
    private let identifier = "stardive.latest-reply"
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "replyBanners")
    @Published private(set) var warning = ""
    @Published private(set) var requesting = false

    func configure(_ on: Bool) async {
        guard !requesting else { return }
        requesting = true
        defer { requesting = false }
        warning = ""
        if on {
            do {
                enabled = try await center.requestAuthorization(options: [.alert])
                if !enabled { warning = "Allow notifications for Stardive in iPhone Settings to see banners." }
            } catch {
                enabled = false
                warning = "Couldn’t request notifications. Replies are still available here."
            }
        } else {
            enabled = false
            clear()
        }
        UserDefaults.standard.set(enabled, forKey: "replyBanners")
    }

    func clear() {
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    func send(_ item: SessionReplies.Item) {
        guard enabled, UIApplication.shared.applicationState == .background else { return }
        let content = UNMutableNotificationContent()
        content.title = item.title
        content.body = String(item.text.prefix(280))
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        center.add(request) { error in
            if error != nil {
                Task { @MainActor in
                    ReplyBanners.shared.warning = "Couldn’t show a banner. Open Stardive to read replies."
                }
            }
        }
    }
}

struct ReplyBannerToggle: View {
    @ObservedObject private var banners = ReplyBanners.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Reply banners", isOn: Binding(get: { banners.enabled }, set: { value in
                Task { await banners.configure(value) }
            }))
            .disabled(banners.requesting)
            Text(banners.warning.isEmpty
                 ? "Show answers and results over other apps. Previews may appear on the Lock Screen."
                 : banners.warning)
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct ReplyCard: View {
    let item: SessionReplies.Item
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(item.title, systemImage: item.failed ? "exclamationmark.circle" : "text.bubble")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(item.failed ? Color.orange : Color.cyan)
            Text(item.text)
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
