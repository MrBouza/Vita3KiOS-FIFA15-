// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// 3DS on a TV: while a TV is connected (AirPlay / Screen Mirroring or a cable) and TV mode is on
// (Settings, the same setting as for PS Vita), the top screen goes full screen on the TV and the phone
// shows the bottom screen with the controls, like a Wii U GamePad: touch the bottom screen on the
// phone, watch the top one on the TV. Swapping the screens puts the bottom one on the TV instead.
//
// The core draws the TV's screen into a CAMetalLayer here (its second window, hinoki_azahar.cpp
// azh_set_tv); the TV's scene comes from ios_platform.mm (V3KExternalDisplaySceneDelegate).

import UIKit

/// The TV's picture: a layer the 3DS core draws the top screen into
private final class N3DSTVView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

@MainActor
final class N3DSTV {
    private(set) var active = false
    private var window: UIWindow?
    private var tvView: N3DSTVView?
    private var observers: [NSObjectProtocol] = []
    private var lastSize: CGSize = .zero
    private let changed: (Bool) -> Void

    /// changed: the TV took the top screen (true) or gave it back (false)
    init(changed: @escaping (Bool) -> Void) {
        self.changed = changed
    }

    /// A game runs: follow TVs from now on
    func start() {
        stop()
        guard TVMode.enabled else { return }
        let center = NotificationCenter.default
        let check: (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
        observers = [
            center.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main, using: check),
            center.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main, using: check),
            center.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main, using: check),
            center.addObserver(forName: UIScreen.didConnectNotification, object: nil, queue: .main, using: check),
            center.addObserver(forName: UIScreen.didDisconnectNotification, object: nil, queue: .main, using: check),
            center.addObserver(forName: UIScreen.modeDidChangeNotification, object: nil, queue: .main, using: check),
        ]
        update()
        // a TV's scene can finish connecting a moment after the notifications
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.update() }
    }

    /// The game ended (or is ending): the core lets go of the TV's layer and the TV shows its still picture again
    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        if active { leave(notify: false) } // (the game is closing: nothing to tell)
    }

    private func update() {
        if let scene = PhoneScene.external, scene.activationState != .unattached {
            if !active || window?.windowScene !== scene {
                enter(scene)
            } else {
                resizeIfNeeded()
            }
        } else if active {
            leave()
        }
    }

    private func enter(_ scene: UIWindowScene) {
        if active { leave(notify: false) }
        let screen = scene.screen
        // The stream to the TV is encoded at the display's mode: a mode no larger than 1080p keeps the
        // encode (and the delay) small, as for PS Vita
        if let mode = screen.availableModes.filter({ $0.size.width <= 1920 && $0.size.height <= 1080 })
            .max(by: { $0.size.width * $0.size.height < $1.size.width * $1.size.height }),
            mode != screen.currentMode {
            screen.currentMode = mode
        }
        screen.overscanCompensation = .none
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.backgroundColor = .black
        let controller = UIViewController()
        let view = N3DSTVView(frame: window.bounds)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view = view
        window.rootViewController = controller
        // shown, not made key: the TV's scene takes no input
        window.isHidden = false
        v3k_tv_placeholder(false)
        self.window = window
        tvView = view
        active = true
        lastSize = .zero
        resizeIfNeeded()
        changed(true)
    }

    private func resizeIfNeeded() {
        guard let window, let view = tvView, let scene = window.windowScene else { return }
        window.frame = scene.coordinateSpace.bounds
        window.layoutIfNeeded()
        let scale = scene.screen.scale
        let size = CGSize(width: (view.bounds.width * scale).rounded(), height: (view.bounds.height * scale).rounded())
        guard size.width > 0, size.height > 0, size != lastSize else { return }
        lastSize = size
        view.metalLayer.contentsScale = scale
        view.metalLayer.drawableSize = size
        v3k_n3ds_set_tv(Unmanaged.passUnretained(view.metalLayer).toOpaque(), Int32(size.width), Int32(size.height), Float(scale))
        v3k_log_ui("TV (3DS): the top screen on a \(Int(size.width))x\(Int(size.height)) display, the bottom one on the phone")
    }

    private func leave(notify: Bool = true) {
        v3k_n3ds_set_tv(nil, 0, 0, 0)
        // The core lets go of the layer at its next frame: keep it alive a moment longer
        let oldWindow = window
        let oldView = tvView
        window = nil
        tvView = nil
        active = false
        lastSize = .zero
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            oldWindow?.isHidden = true
            _ = oldView
            // the TV (if still there, and not taken again meanwhile) shows its still picture again
            if self?.active != true && !TVMode.active { v3k_tv_placeholder(true) }
        }
        if notify { changed(false) }
    }
}
