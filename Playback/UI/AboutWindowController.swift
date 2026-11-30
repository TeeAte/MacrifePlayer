import AppKit
import SwiftUI

final class AboutWindowController: NSWindowController {
    init() {
        let window = NSWindow(contentRect: .zero,
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = L10n.t("about_metalplayer")
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed

        let content = NSHostingView(rootView: AboutView())
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }
}

private struct AboutView: View {
    private let info = Bundle.main.infoDictionary ?? [:]
    private let repository = URL(string: "https://github.com/TeeAte/MacrifePlayer")!
    private let email = URL(string: "mailto:Theate1423@gmail.com")!

    private var versionText: String {
        let build = info["CFBundleVersion"] as? String
        guard let version = info["CFBundleShortVersionString"] as? String else {
            return build.map(L10n.Placeholders.version) ?? ""
        }
        let label = L10n.Placeholders.version(version)
        guard let build, build != version else { return label }
        return "\(label) (\(build))"
    }

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 5) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)
                    .padding(.bottom, 5)
                Text(info["CFBundleDisplayName"] as? String ?? "Macrife Player")
                    .font(.system(size: 25, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if !versionText.isEmpty {
                    Text(versionText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Text(MPText.t(
                "面向 Apple 芯片 Mac 的原生播放器，支持本地视频、网络流和采集卡输入，并提供实时 AI 补帧与 MetalFX 画质增强。",
                "A native player for Apple silicon Macs with real-time AI frame interpolation and MetalFX upscaling for video files, network streams, and capture devices."
            ))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Text(MPText.t("开发者  TeeAte", "Developer  TeeAte"))
                    Text("QQ  2690233941")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

                HStack(spacing: 10) {
                    Link(destination: repository) {
                        Label(MPText.t("GitHub 项目", "GitHub Project"), systemImage: "arrow.up.right")
                    }
                    Link(destination: email) {
                        Label(MPText.t("联系开发者", "Email Developer"), systemImage: "envelope")
                    }
                }
                .buttonStyle(.bordered)
            }

            Text(L10n.Placeholders.copyright(Calendar.current.component(.year, from: Date())))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 36)
        .padding(.top, 22)
        .padding(.bottom, 25)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}
