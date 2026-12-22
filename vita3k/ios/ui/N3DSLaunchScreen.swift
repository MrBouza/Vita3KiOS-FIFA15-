// The screen between picking a 3DS game and the game's first picture. It lies in a window of its own
// above everything, so it stays put while HOME's screen goes away and the game's comes up under it:
// no library in between and no black gap. It is up for a moment at least, and it fades into the game
// when the game draws.

import UIKit

@MainActor
final class N3DSLaunchScreen {
    static let shared = N3DSLaunchScreen()

    /// How long it stays at least, once it is up
    private static let shortest = 1.2
    /// After this long without news it goes, whatever happens (the game may be waiting for a touch)
    private static let longestWait = 9.0

    private var window: UIWindow?
    private weak var content: ContentController?
    private var shownAt = Date.distantPast
    private var leaving = false
    private var generation = 0
    private var deadline: DispatchWorkItem?
    private var waiting: [() -> Void] = []

    var visible: Bool { window != nil && !leaving }

    /// Fades in (at once when it is up already, for another game) and then calls `ready`
    func show(_ app: GameApp, ready: (() -> Void)? = nil) {
        if visible, let content {
            content.set(app, animated: true)
            keepWaiting()
            ready?()
            return
        }
        self.window?.isHidden = true
        generation += 1
        leaving = false
        shownAt = Date()
        let controller = ContentController()
        controller.loadViewIfNeeded()
        controller.set(app, animated: false)
        let window: UIWindow
        if let scene = LibraryHost.window?.windowScene ?? PhoneScene.current {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: UIScreen.main.bounds)
        }
        window.windowLevel = .normal + 1
        window.isUserInteractionEnabled = false
        window.backgroundColor = .clear
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.alpha = 0
        window.isHidden = false
        self.window = window
        content = controller
        keepWaiting()
        UIView.animate(withDuration: 0.22, delay: 0, options: .curveEaseOut) {
            window.alpha = 1
        } completion: { _ in
            ready?()
        }
        controller.start()
    }

    /// What is being done, and how far along (0...100) when that is known
    func update(_ text: String, percent: Int32?) {
        guard visible else { return }
        content?.update(text, percent: percent)
        keepWaiting()
    }

    /// The game has a picture (or there will be none: `now`). Fades out, after the shortest time.
    func finish(now: Bool = false) {
        guard visible else { return }
        let left = now ? 0 : max(0, Self.shortest - Date().timeIntervalSince(shownAt))
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self] in
            guard let self, self.generation == current else { return }
            self.leave()
        }
    }

    /// Runs something once the game can be seen (tips)
    func whenGone(_ action: @escaping () -> Void) {
        if window == nil { action() } else { waiting.append(action) }
    }

    private func keepWaiting() {
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.leave() }
        deadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longestWait, execute: item)
    }

    private func leave() {
        guard visible, let window else { return }
        leaving = true
        deadline?.cancel()
        deadline = nil
        let current = generation
        UIView.animate(withDuration: 0.4, delay: 0, options: .curveEaseInOut) {
            window.alpha = 0
        } completion: { [weak self] _ in
            guard let self, self.generation == current else { return }
            window.isHidden = true
            window.rootViewController = nil
            self.window = nil
            self.leaving = false
            let actions = self.waiting
            self.waiting = []
            actions.forEach { $0() }
        }
    }

    // MARK: - What it shows

    private final class ContentController: UIViewController {
        private let system = UILabel()
        private let icon = UIImageView()
        private let name = UILabel()
        private let status = UILabel()
        private let bar = UIProgressView(progressViewStyle: .bar)
        private let stack = UIStackView()

        override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }
        override var prefersStatusBarHidden: Bool { true }
        override var prefersHomeIndicatorAutoHidden: Bool { true }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            let base = UIFont.systemFont(ofSize: 34, weight: .bold)
            system.font = base.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: 34) } ?? base
            system.text = "Nintendo 3DS"
            system.textColor = .white
            system.textAlignment = .center
            system.adjustsFontSizeToFitWidth = true

            icon.contentMode = .scaleAspectFill
            icon.layer.cornerRadius = 14
            icon.layer.cornerCurve = .continuous
            icon.clipsToBounds = true

            name.font = .systemFont(ofSize: 17, weight: .semibold)
            name.textColor = .white
            name.textAlignment = .center
            name.numberOfLines = 2

            status.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            status.textColor = UIColor.white.withAlphaComponent(0.6)
            status.textAlignment = .center

            bar.progressTintColor = .white
            bar.trackTintColor = UIColor.white.withAlphaComponent(0.18)
            bar.alpha = 0

            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 12
            [system, icon, name, bar, status].forEach(stack.addArrangedSubview)
            stack.setCustomSpacing(28, after: system)
            stack.setCustomSpacing(18, after: name)
            stack.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                stack.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
                icon.widthAnchor.constraint(equalToConstant: 72),
                icon.heightAnchor.constraint(equalToConstant: 72),
                bar.widthAnchor.constraint(equalToConstant: 180),
                // its line is kept, so nothing jumps when the text arrives
                status.heightAnchor.constraint(equalToConstant: 18)
            ])
        }

        func set(_ app: GameApp, animated: Bool) {
            let change = {
                self.name.text = app.title
                self.icon.image = UIImage(contentsOfFile: app.iconPath)
                self.icon.isHidden = self.icon.image == nil
                self.status.text = " "
                self.bar.alpha = 0
                self.bar.progress = 0
            }
            if animated {
                UIView.transition(with: stack, duration: 0.2, options: .transitionCrossDissolve, animations: change)
            } else {
                change()
            }
        }

        /// The writing settles into place while the screen fades in
        func start() {
            guard !UIAccessibility.isReduceMotionEnabled else { return }
            stack.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            UIView.animate(withDuration: 0.6, delay: 0, options: .curveEaseOut) {
                self.stack.transform = .identity
            }
        }

        func update(_ text: String, percent: Int32?) {
            status.text = text
            if let percent {
                bar.setProgress(Float(percent) / 100, animated: true)
            }
            let alpha: CGFloat = percent == nil ? 0 : 1
            if bar.alpha != alpha {
                UIView.animate(withDuration: 0.2) { self.bar.alpha = alpha }
            }
        }
    }
}
