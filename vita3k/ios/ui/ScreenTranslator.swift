// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Translate screen: the game's current picture is read on the device (Vision text recognition) and
// translated into the player's language (Apple's Translation framework, iOS 18, on device once the
// language is downloaded). The translations are laid over the picture where the text was. The game
// is paused while it shows.

import ObjectiveC
import SwiftUI
import UIKit
import Vision
#if canImport(Translation)
import Translation
#endif

@MainActor
enum ScreenTranslator {
    private static var pending: (() -> Void)?
    private static var onClose: (() -> Void)?

    /// Captures the next frame, then shows the translation. `pause`/`resume` hold the game while it shows.
    static func start(pause: @escaping () -> Void, resume: @escaping () -> Void, message: @escaping (String) -> Void) {
        guard pending == nil else { return }
        pending = {
            pause()
            onClose = resume
        }
        failure = message
        v3k_request_translate_capture()
        giveUpLater()
    }

    /// A capture is on its way for Translate screen (live translation waits meanwhile)
    static var busy: Bool { pending != nil }

    /// The game didn't hand over a frame (paused, closed): forget the request so the next tap works
    private static func giveUpLater() {
        let started = Date()
        requestStarted = started
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard pending != nil, requestStarted == started else { return }
            pending = nil
            failure?(L("Couldn't read the screen"))
        }
    }

    private static var requestStarted: Date?

    /// The same for a 3DS game: the core writes both screens of the next frame to a file
    static func start3DS(pause: @escaping () -> Void, resume: @escaping () -> Void, message: @escaping (String) -> Void) {
        guard pending == nil else { return }
        pending = {
            pause()
            onClose = resume
        }
        failure = message
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hinoki_translate_3ds.bmp")
        try? FileManager.default.removeItem(at: url)
        v3k_n3ds_set_setting("translate_capture", url.path)
        requestStarted = nil
        wait(for: url, tries: 30)
    }

    private static func wait(for url: URL, tries: Int) {
        if FileManager.default.fileExists(atPath: url.path) {
            frameReady(url.path)
        } else if tries <= 0 {
            frameReady(nil)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { wait(for: url, tries: tries - 1) }
        }
    }

    private static var failure: ((String) -> Void)?

    fileprivate static func frameReady(_ path: String?) {
        guard let begin = pending else { return }
        pending = nil
        guard let path, let image = UIImage(contentsOfFile: path), let cgImage = image.cgImage else {
            failure?(L("Couldn't read the screen"))
            return
        }
        begin()
        recognize(cgImage) { lines in
            present(image: image, lines: lines)
        }
    }

    struct Line: Identifiable {
        let id: Int
        let text: String
        /// Normalised, origin at the top left
        let box: CGRect
        var translated: String?
    }

    static func recognize(_ image: CGImage, done: @escaping ([Line]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if #available(iOS 16.0, *) { request.automaticallyDetectsLanguage = true }
            // Games are mostly Japanese, Chinese, Korean and European languages
            let wanted = ["ja-JP", "zh-Hans", "zh-Hant", "ko-KR", "en-US", "fr-FR", "de-DE", "es-ES", "it-IT", "pt-BR"]
            if let supported = try? request.supportedRecognitionLanguages() {
                request.recognitionLanguages = wanted.filter { supported.contains($0) }
            }
            let handler = VNImageRequestHandler(cgImage: image)
            try? handler.perform([request])
            let observations = request.results ?? []
            var lines: [Line] = []
            for (index, observation) in observations.enumerated() {
                guard let candidate = observation.topCandidates(1).first, candidate.confidence > 0.3 else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let b = observation.boundingBox
                lines.append(Line(id: index, text: text, box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)))
            }
            DispatchQueue.main.async { done(lines) }
        }
    }

    private static func present(image: UIImage, lines: [Line]) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              var top = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController else {
            close()
            return
        }
        while let presented = top.presentedViewController { top = presented }
        let controller = UIHostingController(rootView: TranslatedScreenView(image: image, lines: lines) { close() })
        controller.modalPresentationStyle = .overFullScreen
        controller.view.backgroundColor = .black
        top.present(controller, animated: true)
    }

    fileprivate static func close() {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
           var top = scene.windows.first(where: \.isKeyWindow)?.rootViewController {
            while let presented = top.presentedViewController { top = presented }
            if top is UIHostingController<TranslatedScreenView> { top.dismiss(animated: true) }
        }
        let resume = onClose
        onClose = nil
        resume?()
    }
}

@_cdecl("v3k_translate_frame_ready")
func v3k_translate_frame_ready(_ path: UnsafePointer<CChar>?) {
    let file = path.map { String(cString: $0) }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            if LiveTranslator.shared.takeCapture(file) { return }
            ScreenTranslator.frameReady(file)
        }
    }
}

struct TranslatedScreenView: View {
    let image: UIImage
    @State var lines: [ScreenTranslator.Line]
    let close: () -> Void
    @State private var showOriginal = false
    @State private var status = ""

    init(image: UIImage, lines: [ScreenTranslator.Line], close: @escaping () -> Void) {
        self.image = image
        _lines = State(initialValue: lines)
        self.close = close
    }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geo in
                let size = fitted(image.size, in: geo.size)
                ZStack(alignment: .topLeading) {
                    Image(uiImage: image).resizable().frame(width: size.width, height: size.height)
                    if !showOriginal {
                        ForEach(lines) { line in
                            let rect = CGRect(x: line.box.minX * size.width, y: line.box.minY * size.height,
                                              width: line.box.width * size.width, height: line.box.height * size.height)
                            Text(line.translated ?? line.text)
                                .font(.system(size: max(9, min(rect.height * 0.8, 22)), weight: .semibold))
                                .minimumScaleFactor(0.5)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 3)
                                .frame(minWidth: rect.width, minHeight: rect.height, alignment: .leading)
                                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 3))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: max(rect.width * 1.6, 80), alignment: .leading)
                                .offset(x: rect.minX, y: rect.minY)
                        }
                    }
                }
                .frame(width: size.width, height: size.height)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                .onTapGesture { showOriginal.toggle() }
            }
            Text(lines.isEmpty ? L("No text found on the screen") : status.isEmpty ? L("Tap the picture to see the original") : status)
                .font(.footnote).foregroundStyle(.secondary)
            Button(L("Back to the game")) { close() }
                .buttonStyle(.borderedProminent)
                .padding(.bottom, 8)
        }
        .padding(.horizontal)
        .background(Color.black.ignoresSafeArea())
        .modifier(TranslateLines(lines: $lines, status: $status))
    }

    private func fitted(_ image: CGSize, in box: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0 else { return box }
        let scale = min(box.width / image.width, box.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}

/// Runs the translation where the Translation framework is there (iOS 18)
private struct TranslateLines: ViewModifier {
    @Binding var lines: [ScreenTranslator.Line]
    @Binding var status: String

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.modifier(TranslationRunner(lines: $lines, status: $status))
        } else {
            content.onAppear { status = L("Translation needs iOS 18: showing the text found") }
        }
        #else
        content.onAppear { status = L("Translation needs iOS 18: showing the text found") }
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct TranslationRunner: ViewModifier {
    @Binding var lines: [ScreenTranslator.Line]
    @Binding var status: String
    @State private var configuration: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard !lines.isEmpty else { return }
                status = L("Translating...")
                configuration = TranslationSession.Configuration(source: nil, target: Locale.current.language)
            }
            .translationTask(configuration) { session in
                let requests = lines.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id)) }
                do {
                    let responses = try await session.translations(from: requests)
                    var updated = lines
                    for response in responses {
                        if let id = response.clientIdentifier.flatMap(Int.init), let index = updated.firstIndex(where: { $0.id == id }) {
                            updated[index].translated = response.targetText
                        }
                    }
                    lines = updated
                    status = ""
                } catch {
                    status = L("Couldn't translate this text")
                }
            }
    }
}
#endif


// MARK: - Live translation

/// Live translation: while it's on, the game's picture is read every couple of seconds and the
/// translated text shows as captions over the game (the game keeps running). The captions change
/// only when the text on screen does, so a dialogue box reads like subtitles. Touches go through them
/// to the game. Translation needs iOS 18 (Apple's Translation framework, on device).
@MainActor
final class LiveTranslator: ObservableObject {
    static let shared = LiveTranslator()

    @Published private(set) var source: [String] = []
    @Published var translated: [String] = []
    @Published private(set) var running = false

    private var is3DS = false
    private var timer: Timer?
    private var waiting = false
    private var host: UIView?
    private var lastText = ""

    var available: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    /// Starts or stops; `in view` is the game's view (the captions go over its bottom edge)
    func toggle(in view: UIView, is3DS: Bool, message: (String) -> Void) {
        if running {
            stop()
            message(L("Live translation off"))
            return
        }
        guard available else {
            message(L("Live translation needs iOS 18"))
            return
        }
        self.is3DS = is3DS
        running = true
        source = []
        translated = []
        lastText = ""
        let controller = UIHostingController(rootView: LiveCaptionsView(model: self))
        controller.view.backgroundColor = .clear
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        // touches go through to the game and its controls
        controller.view.isUserInteractionEnabled = false
        view.addSubview(controller.view)
        NSLayoutConstraint.activate([
            controller.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
            controller.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            controller.view.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            controller.view.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.4),
        ])
        host = controller.view
        objc_setAssociatedObject(controller.view, &LiveTranslator.controllerKey, controller, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        message(L("Live translation on"))
        capture()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            MainActor.assumeIsolated { LiveTranslator.shared.capture() }
        }
    }

    private static var controllerKey = 0

    /// The game ended
    func stop() {
        timer?.invalidate()
        timer = nil
        running = false
        waiting = false
        if let host { objc_setAssociatedObject(host, &LiveTranslator.controllerKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
        host?.removeFromSuperview()
        host = nil
    }

    private var captureURL: URL { FileManager.default.temporaryDirectory.appendingPathComponent("hinoki_live_translate.bmp") }

    private var waitingSince = Date.distantPast

    private func capture() {
        // A capture asked for while the game was paused (its menu open) never comes: ask again
        if waiting && Date().timeIntervalSince(waitingSince) > 5 { waiting = false }
        guard running, !waiting, !ScreenTranslator.busy else { return }
        waiting = true
        waitingSince = Date()
        if is3DS {
            try? FileManager.default.removeItem(at: captureURL)
            v3k_n3ds_set_setting("translate_capture", captureURL.path)
            poll(tries: 20)
        } else {
            v3k_request_translate_capture()
        }
    }

    private func poll(tries: Int) {
        guard running else { return }
        if FileManager.default.fileExists(atPath: captureURL.path) {
            read(captureURL.path)
        } else if tries <= 0 {
            waiting = false
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.poll(tries: tries - 1) }
        }
    }

    /// A Vita capture while live translation waits for one
    func takeCapture(_ path: String?) -> Bool {
        guard running, waiting, !is3DS else { return false }
        // Translate screen asked meanwhile: the picture is its (live translation reads the next one)
        if ScreenTranslator.busy {
            waiting = false
            return false
        }
        if let path { read(path) } else { waiting = false }
        return true
    }

    private func read(_ path: String) {
        guard let image = UIImage(contentsOfFile: path)?.cgImage else {
            waiting = false
            return
        }
        ScreenTranslator.recognize(image) { [weak self] lines in
            guard let self else { return }
            self.waiting = false
            guard self.running else { return }
            // Top to bottom, left to right: the order the text is read in
            let ordered = lines.sorted { abs($0.box.minY - $1.box.minY) > 0.02 ? $0.box.minY < $1.box.minY : $0.box.minX < $1.box.minX }
            let texts = ordered.map(\.text)
            let joined = texts.joined(separator: "\n")
            guard joined != self.lastText else { return }
            self.lastText = joined
            self.source = texts
            if texts.isEmpty { self.translated = [] }
        }
    }
}

struct LiveCaptionsView: View {
    @ObservedObject var model: LiveTranslator

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if !model.translated.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(model.translated.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black, radius: 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14))
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.translated)
        .modifier(LiveTranslation(model: model))
    }
}

/// Translates the model's source lines whenever they change (iOS 18)
private struct LiveTranslation: ViewModifier {
    @ObservedObject var model: LiveTranslator

    func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            content.modifier(LiveTranslationRunner(model: model))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct LiveTranslationRunner: ViewModifier {
    @ObservedObject var model: LiveTranslator
    @State private var configuration: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .onChange(of: model.source) { _, lines in
                guard !lines.isEmpty else { return }
                if configuration == nil {
                    configuration = TranslationSession.Configuration(source: nil, target: Locale.current.language)
                } else {
                    configuration?.invalidate()
                }
            }
            .translationTask(configuration) { session in
                let lines = model.source
                guard !lines.isEmpty else { return }
                let requests = lines.enumerated().map { TranslationSession.Request(sourceText: $1, clientIdentifier: String($0)) }
                guard let responses = try? await session.translations(from: requests) else { return }
                var out = lines
                for response in responses {
                    if let index = response.clientIdentifier.flatMap(Int.init), out.indices.contains(index) {
                        out[index] = response.targetText
                    }
                }
                // only if the screen hasn't moved on meanwhile
                if model.source == lines { model.translated = out }
            }
    }
}
#endif
