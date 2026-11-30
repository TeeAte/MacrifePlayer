// NetworkStreamPanelController.swift
// Macrife Player

import AppKit
import CoreImage.CIFilterBuiltins

@MainActor
enum NetworkStreamPanelController {
    static func show(parentWindow: NSWindow, initialAddress: String? = nil, onOpen: @escaping (URL) -> Void) {
        let alert = NSAlert()
        alert.messageText = L10n.t("network_panel_title")
        alert.informativeText = MPText.t("输入媒体直链或 B 站视频链接。", "Enter a direct media URL or a Bilibili video URL.")
        alert.addButton(withTitle: MPText.t("打开", "Open"))
        alert.addButton(withTitle: MPText.t("取消", "Cancel"))

        let signedIn = BilibiliLogin.session() != nil
        let accountButton = alert.addButton(withTitle: signedIn
            ? MPText.t("退出 B 站登录", "Sign Out of Bilibili")
            : MPText.t("登录 B 站", "Sign In to Bilibili"))
        accountButton.keyEquivalent = ""

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 50))
        let address = NSTextField(frame: NSRect(x: 0, y: 26, width: 420, height: 24))
        address.placeholderString = "https://"
        address.setAccessibilityLabel(MPText.t("网络地址", "Network URL"))
        if let initialAddress {
            address.stringValue = initialAddress
        } else if let clipboard = NSPasteboard.general.string(forType: .string),
                  let url = NetworkMediaSession.webURL(clipboard) {
            address.stringValue = url.absoluteString
        }
        let status = NSTextField(labelWithString: signedIn
            ? MPText.t("B 站已登录 · 自动选择可用清晰度", "Bilibili signed in · selects from available qualities")
            : MPText.t("登录 B 站后可播放账号可用的更高清晰度", "Sign in for higher qualities available to your account"))
        status.textColor = .secondaryLabelColor
        status.frame = NSRect(x: 0, y: 0, width: 420, height: 17)
        content.addSubview(address)
        content.addSubview(status)
        alert.accessoryView = content
        alert.window.initialFirstResponder = address

        alert.beginSheetModal(for: parentWindow) { result in
            let input = address.stringValue
            DispatchQueue.main.async {
                if result == .alertFirstButtonReturn {
                    if let url = NetworkMediaSession.webURL(input) { onOpen(url) }
                    else { NSAlert(error: NetworkMediaSession.NetworkError.invalidURL)
                        .beginSheetModal(for: parentWindow, completionHandler: nil) }
                } else if result == .alertThirdButtonReturn {
                    let reopen = { show(parentWindow: parentWindow, initialAddress: input, onOpen: onOpen) }
                    if signedIn {
                        do { try BilibiliLogin.signOut(); reopen() }
                        catch { NSAlert(error: error).beginSheetModal(for: parentWindow) { _ in reopen() } }
                    } else {
                        showLogin(parentWindow: parentWindow) { _ in reopen() }
                    }
                }
            }
        }
    }

    static func showLogin(parentWindow: NSWindow, expired: Bool = false, onClose: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = expired
            ? MPText.t("B 站登录已过期", "Bilibili Sign-In Expired")
            : MPText.t("登录 B 站", "Sign In to Bilibili")
        alert.informativeText = MPText.t("用哔哩哔哩 App 扫码并在手机上确认。", "Scan with the Bilibili app and confirm on your phone.")
        alert.addButton(withTitle: MPText.t("关闭", "Close"))

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 330, height: 238))
        let qr = NSImageView(frame: NSRect(x: 65, y: 29, width: 200, height: 200))
        qr.imageScaling = .scaleNone
        qr.wantsLayer = true
        qr.layer?.backgroundColor = NSColor.white.cgColor
        qr.setAccessibilityLabel(MPText.t("B 站登录二维码", "Bilibili sign-in QR code"))
        let status = NSTextField(wrappingLabelWithString: MPText.t("正在获取二维码…", "Getting QR code…"))
        status.frame = NSRect(x: 0, y: 0, width: 330, height: 29)
        status.alignment = .center
        content.addSubview(qr)
        content.addSubview(status)
        alert.accessoryView = content

        let login = Task { @MainActor in
            do {
                let code = try await BilibiliLogin.generate()
                try Task.checkCancellation()
                let filter = CIFilter.qrCodeGenerator()
                filter.message = Data(code.url.absoluteString.utf8)
                guard let raw = filter.outputImage else { throw NetworkMediaSession.NetworkError.loginFailed }
                let scale = max(1, floor(174 / raw.extent.width))
                let image = raw.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                guard let rendered = CIContext().createCGImage(image, from: image.extent) else {
                    throw NetworkMediaSession.NetworkError.loginFailed
                }
                qr.image = NSImage(cgImage: rendered, size: image.extent.size)
                status.stringValue = MPText.t("等待扫码…", "Waiting for you to scan…")
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(2))
                    let result = try await BilibiliLogin.poll(code)
                    try Task.checkCancellation()
                    switch result {
                    case .waiting:
                        continue
                    case .confirm:
                        status.stringValue = MPText.t("已扫码，请在手机上确认。", "Scanned. Confirm on your phone.")
                    case .expired:
                        qr.image = nil
                        status.stringValue = MPText.t("二维码已过期，请关闭后重新登录。", "Code expired. Close this sheet and sign in again.")
                        return
                    case .signedIn(let credential):
                        try BilibiliLogin.save(credential)
                        parentWindow.endSheet(alert.window, returnCode: .OK)
                        return
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                qr.image = nil
                status.stringValue = error.localizedDescription
            }
        }

        alert.beginSheetModal(for: parentWindow) { response in
            login.cancel()
            DispatchQueue.main.async { onClose(response == .OK) }
        }
    }
}
