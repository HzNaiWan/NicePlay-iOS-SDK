import UIKit

/// The transparent overlay blocks repeat taps immediately, even for fast responses.
@MainActor
enum NPLoading {
    enum Action: String {
        case loading, login, link, unlink, switching, logout, processing, restoring
        var title: String { NPStrings.get("loading_" + rawValue) }
    }

    @TaskLocal static var silent = false
    @TaskLocal static var switching = false

    static func perform<T>(_ action: Action, from presenter: UIViewController? = nil,
                           _ work: () async throws -> T) async rethrows -> T {
        let handle = begin(action, from: presenter)
        do {
            let result = try await work()
            handle?.finish()
            return result
        } catch {
            // Leave room for an error alert or another authorization prompt.
            handle?.finish(immediate: true)
            throw error
        }
    }

    static func begin(_ action: Action, from presenter: UIViewController? = nil) -> Handle? {
        guard !silent, !Task.isCancelled else { return nil }
        let host = NPDialogs.top(from: presenter)
        guard let window = host?.viewIfLoaded?.window ?? NPDialogs.topViewController()?.viewIfLoaded?.window else { return nil }
        let overlay = window.subviews.compactMap { $0 as? LoadingOverlay }.first ?? LoadingOverlay(frame: window.bounds)
        if overlay.superview == nil { window.addSubview(overlay) }
        let id = UUID()
        overlay.start(id, title: (switching && action == .login ? Action.switching : action).title)
        return Handle(overlay, id)
    }

    @MainActor
    final class Handle {
        private weak var overlay: LoadingOverlay?
        private let id: UUID
        private var timeout: Task<Void, Never>?

        fileprivate init(_ overlay: LoadingOverlay, _ id: UUID) {
            self.overlay = overlay
            self.id = id
            // Release the UI if a third-party operation never returns. Do not retry the request.
            timeout = Task { [weak overlay] in
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
                overlay?.stop(id, immediate: true)
            }
        }

        func finish(immediate: Bool = false) {
            timeout?.cancel()
            overlay?.stop(id, immediate: immediate)
            overlay = nil
        }
    }
}

@MainActor
private final class LoadingOverlay: UIView {
    private let shade = UIView()
    private let caption = UILabel()
    private var active: [(id: UUID, title: String)] = []
    private var shownAt: CFTimeInterval?
    private var transition: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        accessibilityViewIsModal = true
        shade.frame = bounds
        shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shade.backgroundColor = UIColor.black.withAlphaComponent(0.30)
        shade.alpha = 0
        addSubview(shade)

        let card = UIView()
        card.backgroundColor = .white
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        shade.addSubview(card)
        let ring = UIView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        ring.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(ring)
        let gradient = CAGradientLayer()
        gradient.type = .conic
        gradient.frame = ring.bounds
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.5, y: 0)
        gradient.colors = [NPTheme.blue.withAlphaComponent(0.08).cgColor, NPTheme.blue.cgColor, NPTheme.deepBlue.cgColor]
        let mask = CAShapeLayer()
        mask.path = UIBezierPath(ovalIn: ring.bounds.insetBy(dx: 1.5, dy: 1.5)).cgPath
        mask.fillColor = UIColor.clear.cgColor
        mask.strokeColor = UIColor.black.cgColor
        mask.lineWidth = 3
        mask.strokeEnd = 0.97
        mask.lineCap = .round
        gradient.mask = mask
        ring.layer.addSublayer(gradient)
        let reduced = UIAccessibility.isReduceMotionEnabled
        let animation = CABasicAnimation(keyPath: reduced ? "opacity" : "transform.rotation.z")
        animation.fromValue = reduced ? 0.45 : 0
        animation.toValue = reduced ? 1 : 2 * Double.pi
        animation.duration = 0.9
        animation.autoreverses = reduced
        animation.repeatCount = .infinity
        gradient.add(animation, forKey: "loading")
        let mark = NPShapeView(NPTheme.mark)
        ring.addSubview(mark)
        caption.font = .systemFont(ofSize: 14, weight: .medium)
        caption.textAlignment = .center
        caption.numberOfLines = 0
        caption.textColor = NPTheme.ink
        caption.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(caption)
        let compact = card.widthAnchor.constraint(equalToConstant: 156)
        compact.priority = .defaultLow
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: shade.safeAreaLayoutGuide.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: shade.safeAreaLayoutGuide.centerYAnchor),
            compact, card.widthAnchor.constraint(greaterThanOrEqualToConstant: 156),
            card.widthAnchor.constraint(lessThanOrEqualTo: shade.safeAreaLayoutGuide.widthAnchor, constant: -24),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            ring.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            ring.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            ring.widthAnchor.constraint(equalToConstant: 56), ring.heightAnchor.constraint(equalToConstant: 56),
            mark.widthAnchor.constraint(equalToConstant: 32), mark.heightAnchor.constraint(equalToConstant: 16),
            mark.centerXAnchor.constraint(equalTo: ring.centerXAnchor), mark.centerYAnchor.constraint(equalTo: ring.centerYAnchor),
            caption.topAnchor.constraint(equalTo: ring.bottomAnchor, constant: 12),
            caption.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            caption.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            caption.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func start(_ id: UUID, title: String) {
        let wasEmpty = active.isEmpty
        active.append((id, title))
        caption.text = title
        guard wasEmpty else { return }
        transition?.cancel()
        if shownAt != nil {
            shade.layer.removeAllAnimations()
            shade.alpha = 1
            return
        }
        transition = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            guard let self, !self.active.isEmpty else { return }
            self.shownAt = CACurrentMediaTime()
            UIView.animate(withDuration: 0.15) { self.shade.alpha = 1 }
            UIAccessibility.post(notification: .screenChanged, argument: self.caption)
        }
    }

    func stop(_ id: UUID, immediate: Bool) {
        active.removeAll { $0.id == id }
        if let last = active.last {
            caption.text = last.title
            return
        }
        transition?.cancel()
        guard !immediate, let shownAt else { removeFromSuperview(); return }
        let remaining = max(0, 0.3 - (CACurrentMediaTime() - shownAt))
        transition = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(remaining * 1e9)) } catch { return }
            guard let self, self.active.isEmpty else { return }
            UIView.animate(withDuration: 0.15, animations: { self.shade.alpha = 0 }) { finished in
                if finished && self.active.isEmpty { self.removeFromSuperview() }
            }
        }
    }
}
