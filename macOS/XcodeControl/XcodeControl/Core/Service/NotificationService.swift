//
//  NotificationService.swift
//  XcodeControl
//

import AppKit
import UserNotifications
import Observation

/// 构建结果通知。
///
/// 权限**不在启动时申请**——没开通知的用户不该一上来就被弹权限框。
/// 只有用户在设置页第一次打开任一通知开关时才 requestAuthorization。
@MainActor
@Observable
final class NotificationService {

    private(set) var isAuthorized = false
    private let status: () async -> UNAuthorizationStatus
    private let request: () async throws -> Bool

    init(
        status: @escaping () async -> UNAuthorizationStatus = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        },
        request: @escaping () async throws -> Bool = {
            try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        }
    ) {
        self.status = status
        self.request = request
    }

    /// 从系统设置返回后重新读取权限。只有主动打开开关时才触发系统询问。
    @discardableResult
    func refreshAuthorization(requestIfNeeded: Bool = false) async -> Bool {
        let current = await status()
        if current == .notDetermined && requestIfNeeded {
            isAuthorized = (try? await request()) == true
        } else {
            isAuthorized = current == .authorized || current == .provisional
        }
        return isAuthorized
    }

    // MARK: - 发送

    func notifyBuildSucceeded(scheme: String, duration: Int, playSound: Bool) {
        deliver(
            title: L10n.t("构建成功"),
            body: "\(scheme) · \(duration)s",
            playSound: playSound,
            identifier: "xcc.build.success"
        )
    }

    /// summary 已经过 ErrorTranslator 翻译，直接用——不要在这里二次加工。
    func notifyBuildFailed(summary: String, playSound: Bool) {
        deliver(
            title: L10n.t("构建失败"),
            body: summary,
            playSound: playSound,
            identifier: "xcc.build.failure"
        )
    }

    /// 只播声音不弹通知的场景（用户开了声音、关了通知）。
    func playSoundOnly() {
        NSSound.beep()
    }

    private func deliver(title: String, body: String, playSound: Bool, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if playSound { content.sound = .default }

        // trigger 为 nil = 立即投递
        let request = UNNotificationRequest(
            identifier: "\(identifier).\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        Task {
            guard await refreshAuthorization() else {
                if playSound { playSoundOnly() }
                return
            }
            try? await UNUserNotificationCenter.current().add(request)
        }
    }
}
