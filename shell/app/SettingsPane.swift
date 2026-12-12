import AppKit

enum SettingsPane: Int, CaseIterable {
    case general, privacy, passwords, developer, agents

    var title: String {
        switch self {
        case .general: "General"
        case .privacy: "Privacy"
        case .passwords: "Passwords"
        case .developer: "Developer"
        case .agents: "Agents"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .privacy: "hand.raised"
        case .passwords: "key"
        case .developer: "hammer"
        case .agents: "sparkles"
        }
    }
}

final class DefaultBrowserControl: NSStackView {
    private let button = NSButton(title: "Make Default Browser", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "MBGA is your default browser")

    override init(frame: NSRect) {
        super.init(frame: frame)
        status.textColor = .secondaryLabelColor
        button.bezelStyle = .push
        button.onAction { [weak self] in self?.makeDefault() }
        addArrangedSubview(button)
        addArrangedSubview(status)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func refresh() {
        let current = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!)
        button.isHidden = current == Bundle.main.bundleURL
        status.isHidden = !button.isHidden
    }

    private func makeDefault() {
        button.isEnabled = false
        Task {
            for scheme in ["https", "http"] {
                try? await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: scheme)
            }
            button.isEnabled = true
            refresh()
        }
    }
}
