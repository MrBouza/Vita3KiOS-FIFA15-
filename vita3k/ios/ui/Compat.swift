// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// iOS 16 stand-ins for the few SwiftUI pieces that only came with iOS 17. On iOS 17 and later each one
// uses the system's own version.

import SwiftUI

extension View {
    /// onChange with the old and the new value (iOS 17's form), on iOS 16 too
    func onValueChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping (_ old: V, _ new: V) -> Void) -> some View {
        modifier(ValueChange(value: value, initial: initial, action: action))
    }
}

private struct ValueChange<V: Equatable>: ViewModifier {
    let value: V
    let initial: Bool
    let action: (V, V) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.onChange(of: value, initial: initial, action)
        } else {
            // the closure captures the value as it was when this body ran: the old one
            content
                .onAppear { if initial { action(value, value) } }
                .onChange(of: value) { [value] new in action(value, new) }
        }
    }
}

/// A rectangle with its own radius for each corner (UnevenRoundedRectangle before iOS 17)
struct CornerRoundedRectangle: Shape {
    var topLeadingRadius: CGFloat = 0
    var bottomLeadingRadius: CGFloat = 0
    var bottomTrailingRadius: CGFloat = 0
    var topTrailingRadius: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let limit = min(rect.width, rect.height) / 2
        let tl = min(topLeadingRadius, limit), bl = min(bottomLeadingRadius, limit)
        let br = min(bottomTrailingRadius, limit), tr = min(topTrailingRadius, limit)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - tr, y: rect.minY + tr), radius: tr, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        path.addArc(center: CGPoint(x: rect.maxX - br, y: rect.maxY - br), radius: br, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + bl, y: rect.maxY - bl), radius: bl, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        path.addArc(center: CGPoint(x: rect.minX + tl, y: rect.minY + tl), radius: tl, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// An empty list's message (ContentUnavailableView before iOS 17)
struct EmptyStateView: View {
    let title: LocalizedStringKey
    let systemImage: String
    let description: Text?

    init(_ title: LocalizedStringKey, systemImage: String, description: Text? = nil) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
    }

    var body: some View {
        if #available(iOS 17.0, *) {
            ContentUnavailableView(title, systemImage: systemImage, description: description)
        } else {
            VStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text(title).font(.title3.bold())
                if let description {
                    description
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        }
    }
}

// MARK: - iOS 15 stand-ins for what came with iOS 16

/// NavigationStack on iOS 16 and later, a stack-style NavigationView on iOS 15
struct CompatNavigationStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack(root: content)
        } else {
            NavigationView(content: content).navigationViewStyle(.stack)
        }
    }
}

/// A label with its value at the trailing edge (LabeledContent on iOS 16 and later)
struct LabeledRow<Label: View, Content: View>: View {
    private let label: Label
    private let content: Content

    init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            LabeledContent { content } label: { label }
        } else {
            HStack(alignment: .firstTextBaseline) {
                label
                Spacer(minLength: 12)
                content
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }
}

extension LabeledRow where Label == Text, Content == Text {
    init<V: StringProtocol>(_ titleKey: LocalizedStringKey, value: V) {
        self.init(content: { Text(value) }, label: { Text(titleKey) })
    }

    @_disfavoredOverload
    init<S: StringProtocol, V: StringProtocol>(_ title: S, value: V) {
        self.init(content: { Text(value) }, label: { Text(title) })
    }
}

extension LabeledRow where Label == Text {
    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.init(content: content, label: { Text(titleKey) })
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {
        self.init(content: content, label: { Text(title) })
    }
}

/// ShareLink on iOS 16 and later; on iOS 15 a button that opens the share sheet
struct CompatShareLink<Label: View>: View {
    private let items: [Any]
    private let label: Label

    init(items: [URL], @ViewBuilder label: () -> Label) {
        self.items = items
        self.label = label()
    }

    init(item: URL, @ViewBuilder label: () -> Label) {
        self.init(items: [item], label: label)
    }

    init(item: String, @ViewBuilder label: () -> Label) {
        self.items = [item]
        self.label = label()
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            if let urls = items as? [URL] {
                ShareLink(items: urls) { label }
            } else if let text = items.first as? String {
                ShareLink(item: text) { label }
            }
        } else {
            Button {
                CompatShareSheet.present(items)
            } label: {
                label
            }
        }
    }
}

extension CompatShareLink where Label == SwiftUI.Label<Text, Image> {
    init(item: URL) {
        self.init(item: item) { SwiftUI.Label("Share", systemImage: "square.and.arrow.up") }
    }

    init(item: String) {
        self.init(item: item) { SwiftUI.Label("Share", systemImage: "square.and.arrow.up") }
    }
}

@MainActor
enum CompatShareSheet {
    static func present(_ items: [Any]) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = top.view
        controller.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        top.present(controller, animated: true)
    }
}

extension View {
    /// navigationDestination(isPresented:) on iOS 16 and later, a hidden link on iOS 15
    @ViewBuilder
    func compatNavigationDestination<Destination: View>(isPresented: Binding<Bool>, @ViewBuilder destination: @escaping () -> Destination) -> some View {
        if #available(iOS 16.0, *) {
            navigationDestination(isPresented: isPresented, destination: destination)
        } else {
            background(NavigationLink(isActive: isPresented, destination: destination) { EmptyView() }.hidden())
        }
    }

    /// The list's own background hidden (iOS 16 and later; iOS 15 keeps it)
    @ViewBuilder
    func compatHiddenListBackground() -> some View {
        if #available(iOS 16.0, *) {
            scrollContentBackground(.hidden)
        } else {
            self
        }
    }

    /// The navigation bar hidden (iOS 16's toolbar(.hidden, for:), navigationBarHidden on iOS 15)
    @ViewBuilder
    func compatHiddenNavigationBar() -> some View {
        if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .navigationBar)
        } else {
            navigationBarHidden(true)
        }
    }
}

extension UIWindowScene {
    /// Turns the scene to one of these orientations (requestGeometryUpdate on iOS 16 and later; on iOS 15
    /// the device orientation is set and the controllers asked to rotate)
    func compatRequestOrientations(_ mask: UIInterfaceOrientationMask, failed: ((Error) -> Void)? = nil) {
        if #available(iOS 16.0, *) {
            requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in failed?(error) }
        } else {
            let orientation: UIInterfaceOrientation
            if mask.contains(.landscapeRight) || mask == .landscape {
                orientation = .landscapeRight
            } else if mask.contains(.landscapeLeft) {
                orientation = .landscapeLeft
            } else {
                orientation = .portrait
            }
            let current = interfaceOrientation
            let allowed: Bool = {
                switch current {
                case .portrait: return mask.contains(.portrait)
                case .portraitUpsideDown: return mask.contains(.portraitUpsideDown)
                case .landscapeLeft: return mask.contains(.landscapeLeft)
                case .landscapeRight: return mask.contains(.landscapeRight)
                default: return false
                }
            }()
            if !allowed {
                UIDevice.current.setValue(orientation.rawValue, forKey: "orientation")
            }
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

extension UIViewController {
    /// setNeedsUpdateOfSupportedInterfaceOrientations on iOS 16 and later
    func compatUpdateSupportedOrientations() {
        if #available(iOS 16.0, *) {
            setNeedsUpdateOfSupportedInterfaceOrientations()
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

extension View {
    /// The home indicator and other system overlays hidden (iOS 16 and later)
    @ViewBuilder
    func compatHiddenSystemOverlays() -> some View {
        if #available(iOS 16.0, *) {
            persistentSystemOverlays(.hidden)
        } else {
            self
        }
    }
}

extension View {
    /// The navigation bar hidden or not (toolbar(_:for:) on iOS 16 and later)
    @ViewBuilder
    func compatNavigationBarHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16.0, *) {
            toolbar(hidden ? .hidden : .automatic, for: .navigationBar)
        } else {
            navigationBarHidden(hidden)
        }
    }
}
