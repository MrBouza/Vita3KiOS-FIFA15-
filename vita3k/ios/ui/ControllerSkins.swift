// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UIKit

enum ControllerSkin: String, CaseIterable, Identifiable {
    case off, graphite, ceramic, cobalt, ember, glacier, fern, amethyst

    var id: String { rawValue }
    var title: String { self == .off ? L("Off") : L(rawValue.capitalized) }

    struct Finish {
        let light: UIColor
        let dark: UIColor
        let accent: UIColor
        var transparent = false
    }

    var finish: Finish {
        switch self {
        case .off, .graphite: Finish(light: UIColor(white: 0.23, alpha: 1), dark: UIColor(white: 0.07, alpha: 1), accent: UIColor(white: 0.72, alpha: 1))
        case .ceramic: Finish(light: UIColor(red: 0.87, green: 0.86, blue: 0.81, alpha: 1), dark: UIColor(red: 0.53, green: 0.54, blue: 0.56, alpha: 1), accent: UIColor(white: 0.95, alpha: 1))
        case .cobalt: Finish(light: UIColor(red: 0.19, green: 0.36, blue: 0.68, alpha: 1), dark: UIColor(red: 0.06, green: 0.13, blue: 0.32, alpha: 1), accent: UIColor(red: 0.53, green: 0.75, blue: 1, alpha: 1))
        case .ember: Finish(light: UIColor(red: 0.68, green: 0.25, blue: 0.17, alpha: 1), dark: UIColor(red: 0.24, green: 0.07, blue: 0.08, alpha: 1), accent: UIColor(red: 1, green: 0.67, blue: 0.43, alpha: 1))
        case .glacier: Finish(light: UIColor(red: 0.31, green: 0.61, blue: 0.66, alpha: 1), dark: UIColor(red: 0.05, green: 0.24, blue: 0.29, alpha: 1), accent: UIColor(red: 0.57, green: 0.94, blue: 0.95, alpha: 1), transparent: true)
        case .fern: Finish(light: UIColor(red: 0.37, green: 0.47, blue: 0.31, alpha: 1), dark: UIColor(red: 0.13, green: 0.21, blue: 0.17, alpha: 1), accent: UIColor(red: 0.71, green: 0.84, blue: 0.51, alpha: 1))
        case .amethyst: Finish(light: UIColor(red: 0.46, green: 0.31, blue: 0.59, alpha: 1), dark: UIColor(red: 0.19, green: 0.10, blue: 0.30, alpha: 1), accent: UIColor(red: 0.82, green: 0.60, blue: 1, alpha: 1), transparent: true)
        }
    }

    static func key(is3DS: Bool) -> String { is3DS ? "n3ds.shellSkin" : "v3k.shellSkin" }

    static func selected(is3DS: Bool) -> Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key(is3DS: is3DS)) ?? "") ?? .off
    }
}

/// All screen and button geometry is in UIKit points. Rendering and touch use the same screen holes.
struct HandheldShellLayout {
    let safe: CGRect
    let portrait: Bool

    func fit(aspect: CGFloat, into area: CGRect) -> CGRect {
        let width = max(1, min(area.width, area.height * aspect))
        let height = width / aspect
        return CGRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
    }

    var vitaScreen: CGRect {
        if portrait {
            let width = max(1, safe.width - 16)
            // On a tablet leave a usable touch deck; on tall phones use nearly the full width.
            let height = min(width * 544 / 960, max(1, safe.height * 0.62))
            let fittedWidth = height * 960 / 544
            return CGRect(x: safe.midX - fittedWidth / 2, y: safe.minY + 10, width: fittedWidth, height: height)
        }
        let rail = max(60, min(safe.width * 0.15, 116))
        return fit(aspect: 960 / 544, into: safe.insetBy(dx: rail, dy: 9))
    }

    /// Top and touch screens keep their native proportions and stay above the buttons.
    func dualScreens(swapped: Bool, topScale: CGFloat, touchScale: CGFloat) -> (top: CGRect, touch: CGRect, deck: CGRect) {
        let width = max(1, safe.width - 16)
        let reserve = min(portrait ? 270 : 143, safe.height * (portrait ? 0.38 : 0.41))
        let gap: CGFloat = portrait ? 13 : 10
        let available = max(1, safe.height - reserve - gap - 20)
        let topWidth = 400 * topScale, touchWidth = 320 * touchScale
        let topHeight = 240 * topScale, touchHeight = 240 * touchScale
        let scale: CGFloat
        if portrait {
            scale = min(width / max(topWidth, touchWidth), available / (topHeight + touchHeight))
        } else {
            scale = min(max(1, width - gap) / (topWidth + touchWidth), available / max(topHeight, touchHeight))
        }
        func make(_ w: CGFloat, _ h: CGFloat, _ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(x: x, y: y, width: w * scale, height: h * scale)
        }
        let y = safe.minY + 10
        let top: CGRect, touch: CGRect
        if portrait {
            top = make(topWidth, topHeight, safe.midX - topWidth * scale / 2, y + (swapped ? touchHeight * scale + gap : 0))
            touch = make(touchWidth, touchHeight, safe.midX - touchWidth * scale / 2, y + (swapped ? topHeight * scale + gap : 0))
        } else {
            let x = safe.midX - ((topWidth + touchWidth) * scale + gap) / 2
            top = make(topWidth, topHeight, x + (swapped ? touchWidth * scale + gap : 0), y)
            touch = make(touchWidth, touchHeight, x + (swapped ? 0 : topWidth * scale + gap), y)
        }
        let start = max(top.maxY, touch.maxY) + 8
        return (top, touch, CGRect(x: safe.minX + 8, y: start, width: width, height: max(1, safe.maxY - start - 5)))
    }
}

/// A static shell layer with open screen apertures. The emulator's drawable remains visible and interactive.
final class HandheldShellView: UIView {
    private let metal = CAGradientLayer()
    private let openings = CAShapeLayer()
    private let rim = CAShapeLayer()
    private let lips = CAShapeLayer()
    private let accents = CAShapeLayer()
    private var signature = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        layer.addSublayer(metal)
        metal.mask = openings
        openings.fillRule = .evenOdd
        metal.startPoint = CGPoint(x: 0.18, y: 0)
        metal.endPoint = CGPoint(x: 0.82, y: 1)
        metal.locations = [0, 0.3, 0.52, 0.82, 1]
        for detail in [rim, lips, accents] {
            detail.fillColor = UIColor.clear.cgColor
            layer.addSublayer(detail)
        }
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ skin: ControllerSkin, screens: [CGRect], wells: [CGRect] = [], hinge: CGRect? = nil) {
        isHidden = skin == .off
        guard skin != .off, !bounds.isEmpty else { return }
        let key = "\(skin.rawValue)\(bounds)\(screens)\(wells)\(String(describing: hinge))"
        guard key != signature else { return }
        signature = key
        let finish = skin.finish
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.frame = bounds
        openings.frame = bounds
        metal.colors = [finish.light, finish.dark, finish.light, finish.dark, finish.dark].map(\.cgColor)
        let cut = UIBezierPath(rect: bounds)
        let screenRims = UIBezierPath()
        let screenLips = UIBezierPath()
        for screen in screens where screen.width > 1 && screen.height > 1 {
            cut.append(UIBezierPath(rect: screen))
            screenRims.append(UIBezierPath(roundedRect: screen.insetBy(dx: -3, dy: -3), cornerRadius: 5))
            screenLips.append(UIBezierPath(roundedRect: screen.insetBy(dx: -6, dy: -6), cornerRadius: 8))
        }
        openings.path = cut.cgPath
        lips.path = screenLips.cgPath
        lips.lineWidth = 1.3
        lips.strokeColor = finish.accent.withAlphaComponent(0.47).cgColor
        rim.path = screenRims.cgPath
        rim.lineWidth = 4
        rim.strokeColor = UIColor(white: 0.035, alpha: 1).cgColor

        let details = UIBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), cornerRadius: min(34, bounds.height / 12))
        for well in wells where well.width > 1 && well.height > 1 {
            details.append(UIBezierPath(ovalIn: well))
            if finish.transparent { details.append(UIBezierPath(ovalIn: well.insetBy(dx: -3, dy: -3))) }
        }
        if let hinge {
            details.append(UIBezierPath(roundedRect: hinge, cornerRadius: 3))
        }
        accents.path = details.cgPath
        accents.lineWidth = 1
        accents.strokeColor = finish.accent.withAlphaComponent(finish.transparent ? 0.55 : 0.3).cgColor
        CATransaction.commit()
    }
}

/// Inset molding below the glyph. The cap can change state without laying out controls again.
final class HardwareKeyFinish: CAGradientLayer {
    private var previousSkin: ControllerSkin = .off
    private var previousPressed = false

    func show(_ skin: ControllerSkin, pressed: Bool = false) {
        isHidden = skin == .off
        guard skin != .off, skin != previousSkin || pressed != previousPressed else { return }
        previousSkin = skin
        previousPressed = pressed
        let finish = skin.finish
        let bright = UIColor.white
        let center = darkened(finish.dark, by: pressed ? 0.25 : 0.72)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        colors = [finish.accent.withAlphaComponent(pressed ? 0.85 : 0.72), center, finish.dark, UIColor(white: 0.035, alpha: 1)].map(\.cgColor)
        locations = [0, 0.17, 0.77, 1]
        startPoint = CGPoint(x: 0.4, y: 0)
        endPoint = CGPoint(x: 0.58, y: 1)
        borderWidth = 0.8
        borderColor = bright.withAlphaComponent(pressed ? 0.62 : 0.33).cgColor
        CATransaction.commit()
    }

    func fit(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = bounds.insetBy(dx: 1.5, dy: 1.5)
        cornerRadius = max(0, min(frame.width, frame.height) / 2)
        CATransaction.commit()
    }
}

struct ControllerSkinPicker: View {
    let is3DS: Bool
    @Binding var selection: String

    var body: some View {
        List {
            ForEach(ControllerSkin.allCases) { skin in
                Button {
                    selection = skin.rawValue
                } label: {
                    HStack(spacing: 14) {
                        RoundedRectangle(cornerRadius: 11)
                            .fill(LinearGradient(colors: [Color(uiColor: skin.finish.light), Color(uiColor: skin.finish.dark)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay {
                                Image(systemName: skin == .off ? "rectangle.dashed" : is3DS ? "rectangle.split.2x1" : "gamecontroller")
                                    .foregroundStyle(Color(uiColor: skin.finish.accent))
                            }
                            .frame(width: 57, height: 36)
                            .accessibilityHidden(true)
                        Text(skin.title)
                        Spacer()
                        if selection == skin.rawValue { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                    .foregroundStyle(.primary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == skin.rawValue ? .isSelected : [])
            }
        }
        .navigationTitle("Controller skins")
    }
}

private struct InGameSkinPicker: View {
    let is3DS: Bool
    let close: () -> Void
    @State private var selection: String

    init(is3DS: Bool, close: @escaping () -> Void) {
        self.is3DS = is3DS
        self.close = close
        _selection = State(initialValue: ControllerSkin.selected(is3DS: is3DS).rawValue)
    }

    var body: some View {
        NavigationStack {
            ControllerSkinPicker(is3DS: is3DS, selection: $selection)
                .onValueChange(of: selection) { _, value in
                    UserDefaults.standard.set(value, forKey: ControllerSkin.key(is3DS: is3DS))
                }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
        }
        .interactiveDismissDisabled()
    }

    @MainActor static func make(is3DS: Bool, closed: @escaping () -> Void) -> UIViewController {
        let host = UIHostingController(rootView: Self(is3DS: is3DS, close: {}))
        host.rootView = Self(is3DS: is3DS) { [weak host] in host?.dismiss(animated: true, completion: closed) }
        host.modalPresentationStyle = .formSheet
        host.isModalInPresentation = true
        return host
    }
}

extension ControllerSkinPicker {
    @MainActor static func controller(is3DS: Bool, closed: @escaping () -> Void) -> UIViewController {
        InGameSkinPicker.make(is3DS: is3DS, closed: closed)
    }
}
