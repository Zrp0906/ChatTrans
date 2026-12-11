import Cocoa

/// Brief non-activating pill toast confirming Translation Mode ON/OFF state changes.
@MainActor
public final class ModeToastController {
    private let panel: NSPanel
    private let effectView = NSVisualEffectView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var hideWorkItem: DispatchWorkItem?
    private var showGeneration: UInt64 = 0

    public init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 250, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .inactive
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 19
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        panel.contentView = effectView

        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        effectView.addSubview(iconView)
        effectView.addSubview(titleLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 14),
            iconView.centerYAnchor.constraint(equalTo: effectView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -16),
            titleLabel.centerYAnchor.constraint(equalTo: effectView.centerYAnchor)
        ])
    }

    public func show(enabled: Bool) {
        hideWorkItem?.cancel()
        showGeneration &+= 1
        let gen = showGeneration

        if enabled {
            iconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
            iconView.contentTintColor = .systemGreen
            titleLabel.stringValue = "翻译模式已开启 · 打字时弹出"
        } else {
            iconView.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: nil)
            iconView.contentTintColor = .secondaryLabelColor
            titleLabel.stringValue = "翻译模式已关闭 · 正常输入法"
        }

        titleLabel.sizeToFit()
        let width = max(210, titleLabel.frame.width + 54)
        let height: CGFloat = 38

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let x = visible.midX - width / 2
            let y = visible.maxY - height - 24
            panel.setFrame(NSRect(x: round(x), y: round(y), width: width, height: height), display: true)
        }

        effectView.state = .active
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            panel.animator().alphaValue = 1.0
        }
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.showGeneration == gen else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                self.panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.showGeneration == gen else { return }
                    self.effectView.state = .inactive
                    self.panel.orderOut(nil)
                }
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.15, execute: work)
    }
}
