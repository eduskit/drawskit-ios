import UIKit

/// Built-in courseware loading pill when `authConfig.progressEnable` is true.
/// Delayed 200ms with transparent backdrop so fast page flips never flash a scrim.
final class CoursewareLoadingOverlay {
    private static let defaultDelayMs: Int = 200
    private static let pillCornerRadius: CGFloat = 18
    private static let pillAlpha: CGFloat = 0.72
    private weak var host: UIView?
    private var containerView: UIView?
    private var label: UILabel?
    private var spinner: UIActivityIndicatorView?
    private var pendingWorkItem: DispatchWorkItem?

    init(host: UIView) {
        self.host = host
    }

    func scheduleShow(message: String = "课件加载中…", delayMs: Int = defaultDelayMs) {
        cancelPendingShow()
        if let container = containerView, !container.isHidden {
            label?.text = message
            return
        }
        if delayMs <= 0 {
            show(message: message)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.pendingWorkItem = nil
            self?.show(message: message)
        }
        pendingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    func cancelPendingShow() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
    }

    func show(message: String = "课件加载中…") {
        cancelPendingShow()
        ensure()
        label?.text = message
        containerView?.isHidden = false
        spinner?.startAnimating()
    }

    func hide() {
        cancelPendingShow()
        containerView?.isHidden = true
        spinner?.stopAnimating()
    }

    func destroy() {
        cancelPendingShow()
        containerView?.removeFromSuperview()
        containerView = nil
        label = nil
        spinner = nil
    }

    private func ensure() {
        guard containerView == nil, let host else { return }
        let container = UIView(frame: host.bounds)
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false
        container.isHidden = true

        let pill = UIView()
        pill.backgroundColor = UIColor.black.withAlphaComponent(Self.pillAlpha)
        pill.layer.cornerRadius = Self.pillCornerRadius
        pill.translatesAutoresizingMaskIntoConstraints = false

        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = .white
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let label = UILabel()
        label.textColor = .white
        label.font = .systemFont(ofSize: EngineDefaults.coursewareLoadingFontSize)
        label.textAlignment = .center
        label.text = "课件加载中…"
        label.translatesAutoresizingMaskIntoConstraints = false

        pill.addSubview(spinner)
        pill.addSubview(label)
        container.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            pill.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            spinner.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 14),
            spinner.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -8),
        ])
        host.addSubview(container)
        self.containerView = container
        self.spinner = spinner
        self.label = label
    }
}
