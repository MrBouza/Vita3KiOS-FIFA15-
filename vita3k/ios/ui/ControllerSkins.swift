// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Controller skins: an original handheld shell drawn around the game screen(s), with molded plastic,
// gloss, a recessed glass bezel, concave wells under the controls and domed key caps. The shell is one
// bitmap, drawn again only when the layout or the finish changes, so it costs nothing while a game runs.

import SwiftUI
import UIKit

enum ControllerSkin: String, CaseIterable, Identifiable {
    case off, onyx, pearl, lagoon, ruby, slate, violet, frost

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: L("Off")
        case .onyx: L("Onyx")
        case .pearl: L("Pearl")
        case .lagoon: L("Lagoon")
        case .ruby: L("Ruby")
        case .slate: L("Slate")
        case .violet: L("Violet")
        case .frost: L("Frost")
        }
    }

    /// The plastic of one finish
    struct Finish {
        /// main body plastic, and the same plastic in shadow
        let body: UIColor
        let deep: UIColor
        /// a clamshell's upper lid (glossier), and the screen surround on a one-screen shell
        let lid: UIColor
        /// key caps, lit and in shadow
        let cap: UIColor
        let capDark: UIColor
        /// light caps need dark symbols (nil: the controller theme's own colours)
        let glyph: UIColor?
        /// 0 matte ... 1 high gloss
        let gloss: CGFloat
        /// fine texture of matte plastic
        let grain: CGFloat
        let translucent: Bool
        /// fine trim and the small status light ring
        let accent: UIColor

        // (kept for the picker and older call sites)
        var light: UIColor { body }
        var dark: UIColor { deep }
        var transparent: Bool { translucent }
    }

    var finish: Finish {
        switch self {
        case .off, .onyx:
            Finish(body: hex(0x18191C), deep: hex(0x060708), lid: hex(0x1F2125), cap: hex(0x2D2F34), capDark: hex(0x0C0D0F),
                   glyph: nil, gloss: 0.95, grain: 0.018, translucent: false, accent: hex(0x8D929B))
        case .pearl:
            Finish(body: hex(0xE8E7E2), deep: hex(0xB4B2AB), lid: hex(0xF5F4F0), cap: hex(0xDCDBD6), capDark: hex(0x9E9C96),
                   glyph: hex(0x3A3C41), gloss: 0.8, grain: 0.012, translucent: false, accent: hex(0xA4A7AC))
        case .lagoon:
            Finish(body: hex(0x2689B2), deep: hex(0x0C4462), lid: hex(0x339FCA), cap: hex(0x1B2B35), capDark: hex(0x070C10),
                   glyph: nil, gloss: 0.85, grain: 0.014, translucent: false, accent: hex(0xA2E2F8))
        case .ruby:
            Finish(body: hex(0xB01E2A), deep: hex(0x530A11), lid: hex(0xC72936), cap: hex(0x281A1C), capDark: hex(0x0D0809),
                   glyph: nil, gloss: 0.9, grain: 0.014, translucent: false, accent: hex(0xFF9BA3))
        case .slate:
            Finish(body: hex(0x4A4E54), deep: hex(0x202326), lid: hex(0x565A61), cap: hex(0x2C2F33), capDark: hex(0x101113),
                   glyph: nil, gloss: 0.22, grain: 0.06, translucent: false, accent: hex(0xB6BBC2))
        case .violet:
            Finish(body: hex(0x4B3080), deep: hex(0x1D1136), lid: hex(0x5C3B97), cap: hex(0x231B2F), capDark: hex(0x0B0810),
                   glyph: nil, gloss: 0.85, grain: 0.014, translucent: false, accent: hex(0xCDAEFF))
        case .frost:
            Finish(body: hex(0x8B97A4), deep: hex(0x343C45), lid: hex(0xA1ACB8), cap: hex(0x58626E), capDark: hex(0x20262D),
                   glyph: nil, gloss: 1, grain: 0, translucent: true, accent: hex(0xE8F4FF))
        }
    }

    static func key(is3DS: Bool) -> String { is3DS ? "n3ds.shellSkin" : "v3k.shellSkin" }

    /// Names saved by the first skins, each moved to the nearest finish
    private static let renamed: [String: ControllerSkin] = [
        "graphite": .onyx, "ceramic": .pearl, "cobalt": .lagoon, "ember": .ruby,
        "glacier": .frost, "fern": .slate, "amethyst": .violet,
    ]

    /// A saved name, including those of the first skins
    static func named(_ saved: String) -> Self {
        Self(rawValue: saved) ?? renamed[saved] ?? .off
    }

    static func selected(is3DS: Bool) -> Self {
        named(UserDefaults.standard.string(forKey: key(is3DS: is3DS)) ?? "")
    }
}

private func hex(_ value: UInt32, alpha: CGFloat = 1) -> UIColor {
    UIColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: alpha)
}

/// The colour moved towards white (amount > 0) or black (amount < 0)
private func shade(_ color: UIColor, _ amount: CGFloat) -> UIColor {
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    color.getRed(&r, green: &g, blue: &b, alpha: &a)
    if amount >= 0 {
        return UIColor(red: r + (1 - r) * amount, green: g + (1 - g) * amount, blue: b + (1 - b) * amount, alpha: a)
    }
    let keep = 1 + amount
    return UIColor(red: r * keep, green: g * keep, blue: b * keep, alpha: a)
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
            let width = max(1, safe.width - 28)
            // On a tablet leave a usable touch deck; on tall phones use nearly the full width.
            let height = min(width * 544 / 960, max(1, safe.height * 0.6))
            let fittedWidth = height * 960 / 544
            return CGRect(x: safe.midX - fittedWidth / 2, y: safe.minY + 18, width: fittedWidth, height: height)
        }
        let rail = max(60, min(safe.width * 0.15, 116))
        return fit(aspect: 960 / 544, into: safe.insetBy(dx: rail, dy: 14))
    }

    /// Top and touch screens keep their native proportions and stay above the buttons.
    func dualScreens(swapped: Bool, topScale: CGFloat, touchScale: CGFloat) -> (top: CGRect, touch: CGRect, deck: CGRect) {
        let width = max(1, safe.width - 24)
        let reserve = min(portrait ? 270 : 143, safe.height * (portrait ? 0.38 : 0.41))
        // portrait: room for the hinge between the two halves
        let gap: CGFloat = portrait ? 42 : 24
        let available = max(1, safe.height - reserve - gap - 26)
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
        let y = safe.minY + 14
        let top: CGRect, touch: CGRect
        if portrait {
            top = make(topWidth, topHeight, safe.midX - topWidth * scale / 2, y + (swapped ? touchHeight * scale + gap : 0))
            // the touch screen below the top one (above it when swapped)
            touch = make(touchWidth, touchHeight, safe.midX - touchWidth * scale / 2, y + (swapped ? 0 : topHeight * scale + gap))
        } else {
            let x = safe.midX - ((topWidth + touchWidth) * scale + gap) / 2
            top = make(topWidth, topHeight, x + (swapped ? touchWidth * scale + gap : 0), y)
            touch = make(touchWidth, touchHeight, x + (swapped ? 0 : topWidth * scale + gap), y)
        }
        let start = max(top.maxY, touch.maxY) + 12
        return (top, touch, CGRect(x: safe.minX + 8, y: start, width: max(1, safe.width - 16), height: max(1, safe.maxY - start - 5)))
    }
}

/// A screen hole in the shell. Glass: the glossy black panel of a main screen; otherwise the matte
/// surround of a touch screen.
struct ShellScreen {
    var rect: CGRect
    var glass = true
}

/// A molded recess under a control
struct ShellWell {
    enum Shape { case round, cross, nub, pill }
    var rect: CGRect
    var shape: Shape
}

enum ShellStyle: Equatable {
    /// one screen, one body
    case single
    /// two screens: in portrait the hinge band between the lid and the base
    case clamshell(hinge: CGRect?)
}

/// The shell around the game: one pre-drawn bitmap with the screen holes left clear, so the game
/// shows through them and stays interactive (the view takes no touches).
final class HandheldShellView: UIView {
    private var signature = ""
    private var grainTile: UIImage?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        isOpaque = false
        backgroundColor = .clear
        layer.contentsGravity = .resize
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ skin: ControllerSkin, screens: [ShellScreen], wells: [ShellWell] = [], style: ShellStyle = .single) {
        isHidden = skin == .off
        guard skin != .off, bounds.width > 1, bounds.height > 1 else {
            if skin == .off, layer.contents != nil {
                layer.contents = nil
                signature = ""
            }
            return
        }
        let key = "\(skin.rawValue)|\(bounds.size)|\(screens.map { "\($0.rect)\($0.glass)" })|\(wells.map { "\($0.rect)\($0.shape)" })|\(style)"
        guard key != signature else { return }
        signature = key
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, scale)
        format.opaque = false
        format.preferredRange = .standard
        let finish = skin.finish
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { context in
            draw(in: context.cgContext, size: bounds.size, finish: finish, screens: screens, wells: wells, style: style)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsScale = format.scale
        layer.contents = image.cgImage
        CATransaction.commit()
    }

    // MARK: Drawing

    private func draw(in ctx: CGContext, size: CGSize, finish: ControllerSkin.Finish, screens: [ShellScreen], wells: [ShellWell], style: ShellStyle) {
        let all = CGRect(origin: .zero, size: size)
        switch style {
        case .single:
            plastic(ctx, all, base: finish.body, deep: finish.deep, gloss: finish.gloss, finish: finish)
        case let .clamshell(hinge):
            if let hinge, hinge.height > 1 {
                // glossy lid above the hinge, the base below a little more satin
                let lid = CGRect(x: 0, y: 0, width: size.width, height: hinge.midY)
                let base = CGRect(x: 0, y: hinge.midY, width: size.width, height: size.height - hinge.midY)
                plastic(ctx, base, base: finish.body, deep: finish.deep, gloss: finish.gloss * 0.6, finish: finish)
                plastic(ctx, lid, base: finish.lid, deep: shade(finish.deep, 0.08), gloss: min(1, finish.gloss * 1.1), finish: finish)
                drawHinge(ctx, band: CGRect(x: 0, y: hinge.minY, width: size.width, height: hinge.height), finish: finish)
            } else {
                plastic(ctx, all, base: finish.body, deep: finish.deep, gloss: finish.gloss * 0.8, finish: finish)
            }
        }
        edgeLight(ctx, all, finish: finish)
        for well in wells where well.rect.width > 1 && well.rect.height > 1 {
            drawWell(ctx, well, finish: finish)
        }
        for screen in screens where screen.rect.width > 1 && screen.rect.height > 1 {
            drawBezel(ctx, screen, finish: finish)
        }
        // the holes: the game shows through
        for screen in screens where screen.rect.width > 1 && screen.rect.height > 1 {
            ctx.clear(screen.rect.integral)
        }
    }

    /// Molded plastic: lit from above, rolling off towards the edges, with the finish's gloss and grain
    private func plastic(_ ctx: CGContext, _ rect: CGRect, base: UIColor, deep: UIColor, gloss: CGFloat, finish: ControllerSkin.Finish) {
        let space = CGColorSpaceCreateDeviceRGB()
        ctx.saveGState()
        ctx.clip(to: rect)
        let body = [shade(base, 0.07).cgColor, base.cgColor, shade(base, -0.12).cgColor, deep.cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: body, locations: [0, 0.38, 0.72, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
        }
        // a convex body: the middle faces the light, the edges turn away from it
        let rolloff = [UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.withAlphaComponent(finish.translucent ? 0.2 : 0.34).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: rolloff, locations: [0.45, 1]) {
            ctx.saveGState()
            let center = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.4)
            ctx.translateBy(x: center.x, y: center.y)
            ctx.scaleBy(x: 1, y: max(0.2, rect.height / max(rect.width, 1)) * 1.6)
            ctx.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: rect.width * 0.62, options: [.drawsAfterEndLocation])
            ctx.restoreGState()
        }
        if finish.grain > 0 {
            let tile = grain()
            ctx.saveGState()
            ctx.setAlpha(min(1, finish.grain * 9))
            ctx.draw(tile.cgImage!, in: CGRect(origin: rect.origin, size: tile.size), byTiling: true)
            ctx.restoreGState()
        }
        if finish.translucent {
            // clear plastic: depth inside the shell, a few faint internal ribs and a frosted haze
            ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.05).cgColor)
            ctx.setLineWidth(1)
            var x = rect.minX + rect.width * 0.06
            while x < rect.maxX {
                ctx.move(to: CGPoint(x: x, y: rect.minY + rect.height * 0.12))
                ctx.addLine(to: CGPoint(x: x - rect.height * 0.08, y: rect.maxY - rect.height * 0.1))
                x += max(22, rect.width * 0.045)
            }
            ctx.strokePath()
            ctx.setFillColor(UIColor.white.withAlphaComponent(0.06).cgColor)
            ctx.fill(rect)
        }
        if gloss > 0.05 {
            // the broad sheen of a lacquered surface from the upper left, and a soft specular band near the top
            let sheen = [UIColor.white.withAlphaComponent(0.17 * gloss).cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: sheen, locations: [0, 1]) {
                ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.minY),
                                       end: CGPoint(x: rect.minX + rect.width * 0.32, y: rect.minY + rect.height * 0.6), options: [])
            }
            let band = [UIColor.white.withAlphaComponent(0.11 * gloss).cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: band, locations: [0, 1]) {
                ctx.saveGState()
                let center = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.06)
                ctx.translateBy(x: center.x, y: center.y)
                ctx.scaleBy(x: 1, y: 0.16)
                ctx.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: rect.width * 0.46, options: [])
                ctx.restoreGState()
            }
        }
        ctx.restoreGState()
    }

    /// The light catching the rounded top edge, and the bottom edge in shadow
    private func edgeLight(_ ctx: CGContext, _ rect: CGRect, finish: ControllerSkin.Finish) {
        ctx.saveGState()
        ctx.setFillColor(UIColor.white.withAlphaComponent(0.08 + 0.1 * finish.gloss).cgColor)
        ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: 1))
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.4).cgColor)
        ctx.fill(CGRect(x: rect.minX, y: rect.maxY - 1.5, width: rect.width, height: 1.5))
        ctx.restoreGState()
    }

    /// A clamshell's hinge: a lit cylinder across the shell, with end caps and the lid's shadow above it
    private func drawHinge(_ ctx: CGContext, band: CGRect, finish: ControllerSkin.Finish) {
        let space = CGColorSpaceCreateDeviceRGB()
        ctx.saveGState()
        // the lid casts a soft shadow on the base just below its edge
        if let shadow = CGGradient(colorsSpace: space, colors: [UIColor.black.withAlphaComponent(0.38).cgColor, UIColor.black.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(shadow, start: CGPoint(x: band.midX, y: band.maxY), end: CGPoint(x: band.midX, y: band.maxY + band.height * 0.9), options: [])
        }
        let colors = [shade(finish.deep, -0.2).cgColor, shade(finish.body, 0.18).cgColor, finish.body.cgColor, shade(finish.deep, -0.35).cgColor] as CFArray
        if let cylinder = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.3, 0.6, 1]) {
            ctx.saveGState()
            ctx.clip(to: band)
            ctx.drawLinearGradient(cylinder, start: CGPoint(x: band.midX, y: band.minY), end: CGPoint(x: band.midX, y: band.maxY), options: [])
            ctx.restoreGState()
        }
        // where the lid's barrel ends and the base's begins
        let capWidth = min(band.width * 0.18, 86)
        for x in [band.minX + capWidth, band.maxX - capWidth] {
            ctx.setFillColor(UIColor.black.withAlphaComponent(0.42).cgColor)
            ctx.fill(CGRect(x: x - 1, y: band.minY + 1, width: 2, height: band.height - 2))
            ctx.setFillColor(UIColor.white.withAlphaComponent(0.12).cgColor)
            ctx.fill(CGRect(x: x + 1, y: band.minY + 1, width: 1, height: band.height - 2))
        }
        ctx.setFillColor(UIColor.white.withAlphaComponent(0.1 + 0.12 * finish.gloss).cgColor)
        ctx.fill(CGRect(x: band.minX, y: band.minY + band.height * 0.26, width: band.width, height: 1))
        ctx.restoreGState()
    }

    /// A screen in its bezel: a raised lip, the dark panel (glass or matte), a reflection on the glass
    private func drawBezel(_ ctx: CGContext, _ screen: ShellScreen, finish: ControllerSkin.Finish) {
        let space = CGColorSpaceCreateDeviceRGB()
        let rect = screen.rect
        let pad = min(max(min(rect.width, rect.height) * 0.055, 6), 15)
        let panel = rect.insetBy(dx: -pad, dy: -pad)
        let radius = pad * 1.25
        let path = UIBezierPath(roundedRect: panel, cornerRadius: radius).cgPath
        ctx.saveGState()
        // seated in the body: a soft shadow around the panel, darkest below
        ctx.setShadow(offset: CGSize(width: 0, height: 2), blur: 7, color: UIColor.black.withAlphaComponent(0.55).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let panelColors: CFArray = screen.glass
            ? [hex(0x15171B).cgColor, hex(0x08090B).cgColor, hex(0x0B0C0F).cgColor] as CFArray
            : [shade(finish.body, -0.48).cgColor, shade(finish.body, -0.6).cgColor, shade(finish.body, -0.55).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: panelColors, locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: panel.midX, y: panel.minY), end: CGPoint(x: panel.midX, y: panel.maxY), options: [])
        }
        if screen.glass {
            // a reflection across the glass, outside the picture
            if let gradient = CGGradient(colorsSpace: space, colors: [UIColor.white.withAlphaComponent(0.085).cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1]) {
                ctx.drawLinearGradient(gradient, start: CGPoint(x: panel.minX, y: panel.minY),
                                       end: CGPoint(x: panel.minX + panel.width * 0.42, y: panel.minY + panel.height * 0.9), options: [])
            }
        }
        // the display's own black edge, just around the picture
        ctx.setStrokeColor(UIColor.black.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(3)
        ctx.stroke(rect.insetBy(dx: -1.5, dy: -1.5))
        ctx.restoreGState()

        // the lip: dark along the top (it faces away), lit along the bottom
        ctx.saveGState()
        ctx.clip(to: CGRect(x: panel.minX - 2, y: panel.minY - 2, width: panel.width + 4, height: panel.height / 2 + 2))
        ctx.setLineWidth(1.2)
        ctx.setStrokeColor(UIColor.black.withAlphaComponent(0.6).cgColor)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.clip(to: CGRect(x: panel.minX - 2, y: panel.midY, width: panel.width + 4, height: panel.height / 2 + 2))
        ctx.setLineWidth(1.2)
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.1 + 0.16 * finish.gloss).cgColor)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        // a small status light in the lower right of a main screen's bezel
        if screen.glass && pad >= 8 {
            let dot = CGRect(x: panel.maxX - pad * 1.55, y: panel.maxY - pad * 0.72, width: 3.4, height: 3.4)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 4, color: hex(0x5BE38A, alpha: 0.75).cgColor)
            ctx.setFillColor(hex(0x6CF09B, alpha: 0.85).cgColor)
            ctx.fillEllipse(in: dot)
            ctx.restoreGState()
        }
    }

    /// A concave recess: the inner wall in shadow at the top and lit at the bottom, a lit lip below
    private func drawWell(_ ctx: CGContext, _ well: ShellWell, finish: ControllerSkin.Finish) {
        let space = CGColorSpaceCreateDeviceRGB()
        let rect: CGRect
        let path: CGPath
        switch well.shape {
        case .round:
            rect = well.rect.insetBy(dx: -4, dy: -4)
            path = UIBezierPath(ovalIn: rect).cgPath
        case .nub:
            rect = well.rect.insetBy(dx: -3, dy: -3)
            path = UIBezierPath(ovalIn: rect).cgPath
        case .pill:
            rect = well.rect.insetBy(dx: -3, dy: -2.5)
            path = UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2).cgPath
        case .cross:
            rect = well.rect.insetBy(dx: -4, dy: -4)
            let s = min(rect.width, rect.height)
            let arm = s * 0.4
            let square = CGRect(x: rect.midX - s / 2, y: rect.midY - s / 2, width: s, height: s)
            let upright = UIBezierPath(roundedRect: CGRect(x: square.midX - arm / 2, y: square.minY, width: arm, height: s), cornerRadius: arm * 0.3).cgPath
            let across = UIBezierPath(roundedRect: CGRect(x: square.minX, y: square.midY - arm / 2, width: s, height: arm), cornerRadius: arm * 0.3).cgPath
            // one outline: the inner shadow below fills "outside" by the even-odd rule
            path = upright.union(across, using: .winding)
        }
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip(using: .winding)
        let depth: CGFloat = well.shape == .nub ? -0.62 : -0.5
        let colors = [shade(finish.deep, depth).cgColor, shade(finish.body, -0.36).cgColor, shade(finish.body, -0.2).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
        }
        // the inner wall's shadow along the top edge
        ctx.setShadow(offset: CGSize(width: 0, height: 2.5), blur: 5, color: UIColor.black.withAlphaComponent(0.65).cgColor)
        ctx.addRect(rect.insetBy(dx: -20, dy: -20))
        ctx.addPath(path)
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // the lip, lit where it faces up out of the recess (its lower edge)
        ctx.saveGState()
        ctx.clip(to: CGRect(x: rect.minX - 3, y: rect.midY, width: rect.width + 6, height: rect.height / 2 + 3))
        ctx.addPath(path)
        ctx.setLineWidth(1.1)
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.08 + 0.12 * finish.gloss).cgColor)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Fine speckle for matte plastic (made once)
    private func grain() -> UIImage {
        if let grainTile { return grainTile }
        let size = CGSize(width: 96, height: 96)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        var seed: UInt32 = 0x9E37_79B9
        func next() -> CGFloat {
            seed ^= seed << 13
            seed ^= seed >> 17
            seed ^= seed << 5
            return CGFloat(seed % 10_000) / 10_000
        }
        let tile = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let ctx = context.cgContext
            for _ in 0..<900 {
                let light = next() > 0.5
                ctx.setFillColor((light ? UIColor.white : UIColor.black).withAlphaComponent(0.05 + next() * 0.1).cgColor)
                ctx.fill(CGRect(x: floor(next() * size.width), y: floor(next() * size.height), width: 1, height: 1))
            }
        }
        grainTile = tile
        return tile
    }
}

/// A domed key cap under the glyph: lit from above, a specular spot, a dark rim. Pressed: pushed in,
/// darker, the spot gone. The cap can change state without laying out controls again.
final class HardwareKeyFinish: CAGradientLayer {
    private var previousSkin: ControllerSkin = .off
    private var previousPressed = false
    private let specular = CAGradientLayer()
    private let rim = CAShapeLayer()

    override init() {
        super.init()
        specular.type = .radial
        specular.startPoint = CGPoint(x: 0.5, y: 0.5)
        specular.endPoint = CGPoint(x: 1, y: 1)
        addSublayer(specular)
        rim.fillColor = UIColor.clear.cgColor
        addSublayer(rim)
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ skin: ControllerSkin, pressed: Bool = false) {
        isHidden = skin == .off
        guard skin != .off, skin != previousSkin || pressed != previousPressed else { return }
        previousSkin = skin
        previousPressed = pressed
        let finish = skin.finish
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let top = pressed ? shade(finish.cap, -0.18) : shade(finish.cap, 0.16)
        let mid = pressed ? shade(finish.cap, -0.3) : finish.cap
        let bottom = pressed ? shade(finish.capDark, -0.1) : finish.capDark
        colors = [top, mid, bottom].map(\.cgColor)
        locations = [0, 0.48, 1]
        startPoint = CGPoint(x: 0.5, y: 0)
        endPoint = CGPoint(x: 0.5, y: 1)
        specular.colors = [UIColor.white.withAlphaComponent(pressed ? 0.06 : 0.16 + 0.22 * finish.gloss).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
        rim.strokeColor = UIColor.black.withAlphaComponent(pressed ? 0.75 : 0.55).cgColor
        rim.lineWidth = pressed ? 1.4 : 0.9
        CATransaction.commit()
    }

    func fit(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = bounds.insetBy(dx: 0.5, dy: 0.5)
        cornerRadius = max(0, min(frame.width, frame.height) / 2)
        masksToBounds = true
        let inner = CGRect(origin: .zero, size: frame.size)
        // the spot sits high on the dome
        specular.frame = CGRect(x: inner.width * 0.12, y: inner.height * 0.02, width: inner.width * 0.76, height: inner.height * 0.6)
        rim.frame = inner
        rim.path = UIBezierPath(roundedRect: inner.insetBy(dx: 0.5, dy: 0.5), cornerRadius: cornerRadius).cgPath
        CATransaction.commit()
    }
}

/// What a skinned control looks like around its cap: no flat fill or outline of the touch theme, a
/// small shadow under the raised cap (none while pressed)
enum SkinnedControl {
    static func apply(_ layer: CALayer, skin: ControllerSkin, pressed: Bool) {
        // an explicit path: Core Animation then never works the shadow out from the layers each frame
        layer.shadowPath = UIBezierPath(roundedRect: layer.bounds, cornerRadius: layer.cornerRadius).cgPath
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = pressed ? 0.2 : 0.55
        layer.shadowRadius = pressed ? 1 : 2.2
        layer.shadowOffset = CGSize(width: 0, height: pressed ? 0.5 : 1.6)
    }
}

/// Tiny shell previews for the picker: a body with its screen and the finish's gloss
private struct SkinSwatch: View {
    let skin: ControllerSkin
    let is3DS: Bool

    var body: some View {
        let finish = skin.finish
        ZStack {
            RoundedRectangle(cornerRadius: is3DS ? 7 : 16)
                .fill(LinearGradient(colors: [Color(uiColor: shade(finish.body, 0.08)), Color(uiColor: finish.body), Color(uiColor: finish.deep)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: is3DS ? 7 : 16)
                        .fill(LinearGradient(colors: [.white.opacity(0.28 * finish.gloss), .clear], startPoint: .topLeading, endPoint: .center))
                )
                .overlay(RoundedRectangle(cornerRadius: is3DS ? 7 : 16).stroke(.black.opacity(0.35), lineWidth: 0.5))
            if skin == .off {
                Image(systemName: "rectangle.dashed").foregroundStyle(.secondary)
            } else if is3DS {
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1.5).fill(Color(white: 0.06)).frame(width: 18, height: 12)
                    RoundedRectangle(cornerRadius: 1.5).fill(Color(uiColor: shade(finish.body, -0.55))).frame(width: 14, height: 11)
                }
            } else {
                HStack(spacing: 4) {
                    Circle().fill(Color(uiColor: shade(finish.body, -0.4))).frame(width: 7, height: 7)
                    RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.06)).frame(width: 26, height: 15)
                    Circle().fill(Color(uiColor: shade(finish.body, -0.4))).frame(width: 7, height: 7)
                }
            }
        }
        .frame(width: 60, height: 36)
        .accessibilityHidden(true)
    }
}

struct ControllerSkinPicker: View {
    let is3DS: Bool
    @Binding var selection: String

    var body: some View {
        List {
            Section {
                ForEach(ControllerSkin.allCases) { skin in
                    Button {
                        selection = skin.rawValue
                    } label: {
                        HStack(spacing: 14) {
                            SkinSwatch(skin: skin, is3DS: is3DS)
                            Text(skin.title)
                            Spacer()
                            if ControllerSkin.named(selection) == skin { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .foregroundStyle(.primary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(ControllerSkin.named(selection) == skin ? .isSelected : [])
                }
            } footer: {
                Text(is3DS
                    ? L("A handheld shell around both screens. The C-stick appears only in New 3DS mode.")
                    : L("A handheld shell around the screen, in landscape and portrait."))
            }
        }
        .navigationTitle(L("Controller skins"))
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
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Done"), action: close) } }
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
