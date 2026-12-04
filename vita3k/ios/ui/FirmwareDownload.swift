import SwiftUI

/// One-tap PS Vita firmware: downloads PSVUPDAT.PUP (system software 3.74) and PSP2UPDAT.PUP (the font
/// package) straight from PlayStation's update servers, installs them, and deletes the downloads.
/// Sony only serves these over plain HTTP, so Info.plist allows that for update.playstation.net alone.
@MainActor
final class FirmwareDownload: ObservableObject {
    static let shared = FirmwareDownload()

    struct Package {
        let name: String
        let file: String
        let url: URL
        /// LibraryModel.firmwareState bit
        let bit: Int32
        /// roughly, for "x of y MB" before the server says
        let approxMB: Int
    }

    static let firmware = Package(
        name: "PS Vita firmware 3.74", file: "PSVUPDAT.PUP",
        url: URL(string: "http://dus01.psv.update.playstation.net/update/psv/image/2022_0209/rel_f2c7b12fe85496ec88a0391b514d6e3b/PSVUPDAT.PUP")!,
        bit: 2, approxMB: 133)
    static let fonts = Package(
        name: "Font package", file: "PSP2UPDAT.PUP",
        url: URL(string: "http://dus01.psp2.update.playstation.net/update/psp2/image/2019_0924/sd_8b5f60b56c3da8365b973dba570c53a5/PSP2UPDAT.PUP?dest=us")!,
        bit: 4, approxMB: 17)

    enum Phase: Equatable {
        case idle
        case downloading(String, Double)
        case installing(String)
        case done(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    private var task: Task<Void, Never>?

    var busy: Bool {
        switch phase {
        case .downloading, .installing: return true
        default: return false
        }
    }

    /// The packages still missing
    static func missing(_ state: Int32) -> [Package] {
        [firmware, fonts].filter { state & $0.bit == 0 }
    }

    func start(_ model: LibraryModel) {
        guard !busy else { return }
        let packages = Self.missing(model.firmwareState)
        guard !packages.isEmpty else { phase = .done(L("Firmware and fonts are installed.")); return }
        task = Task { [weak self] in
            guard let self else { return }
            for package in packages {
                if Task.isCancelled { break }
                self.phase = .downloading(package.name, 0)
                let file: URL
                do {
                    var shown = -1
                    file = try await FileDownloader.download(package.url) { value in
                        // whole percents only: the delegate reports every few kilobytes
                        let percent = Int(value * 100)
                        guard percent != shown else { return }
                        shown = percent
                        Task { @MainActor in
                            if case .downloading = self.phase { self.phase = .downloading(package.name, value) }
                        }
                    }
                } catch {
                    if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                        self.phase = .idle
                    } else {
                        self.phase = .failed(String(format: L("%@ couldn't be downloaded (%@). Check your connection and try again, or import the file yourself."),
                                                    package.file, error.localizedDescription))
                    }
                    return
                }
                self.phase = .installing(package.name)
                // installed from a file named like the original (the installer goes by the name too)
                let named = FileManager.default.temporaryDirectory.appendingPathComponent(package.file)
                try? FileManager.default.removeItem(at: named)
                do { try FileManager.default.moveItem(at: file, to: named) } catch {
                    try? FileManager.default.removeItem(at: file)
                    self.phase = .failed(error.localizedDescription)
                    return
                }
                let (ok, text) = await Task.detached(priority: .userInitiated) { () -> (Bool, String) in
                    var message: UnsafeMutablePointer<CChar>?
                    let ok = v3k_install(named.path, "", nil, nil, &message)
                    try? FileManager.default.removeItem(at: named)
                    return (ok, takeString(message) ?? "")
                }.value
                model.reload()
                if !ok {
                    self.phase = .failed(String(format: L("%@ couldn't be installed: %@"), package.file, text.isEmpty ? L("unknown error") : text))
                    return
                }
            }
            if !Task.isCancelled {
                self.phase = model.hasFirmware && model.hasFonts ? .done(L("Firmware and fonts are installed."))
                                                                 : .failed(L("The download finished but the firmware still isn't seen. Try importing the files yourself."))
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        phase = .idle
    }
}

/// The "Download from PlayStation" button with its progress, for the setup guide, the library's
/// firmware notes and the setup check
struct FirmwareDownloadButton: View {
    @EnvironmentObject var model: LibraryModel
    @ObservedObject private var download = FirmwareDownload.shared
    var prominent = false

    private var missingText: String {
        let missing = FirmwareDownload.missing(model.firmwareState)
        let mb = missing.reduce(0) { $0 + $1.approxMB }
        if missing.count == 2 { return String(format: L("Firmware and fonts, about %lld MB"), mb) }
        return String(format: L("%@, about %lld MB"), missing.first.map { L($0.name) } ?? "", mb)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch download.phase {
            case .downloading(let name, let value):
                HStack {
                    ProgressView(value: value).frame(maxWidth: 200)
                    Text("\(Int(value * 100))%").font(.caption.monospacedDigit())
                    Button("Cancel") { download.cancel() }.font(.caption)
                }
                Text(String(format: L("Downloading %@ from PlayStation…"), L(name))).font(.caption).foregroundStyle(.secondary)
            case .installing(let name):
                HStack(spacing: 8) {
                    ProgressView()
                    Text(String(format: L("Installing %@…"), L(name))).font(.caption)
                }
            default:
                if !FirmwareDownload.missing(model.firmwareState).isEmpty {
                    button
                    Text(missingText).font(.caption2).foregroundStyle(.secondary)
                }
                if case .failed(let text) = download.phase {
                    Text(text).font(.caption).foregroundStyle(.orange)
                } else if case .done(let text) = download.phase {
                    Label(text, systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                }
            }
        }
    }

    @ViewBuilder private var button: some View {
        let label = Label("Download from PlayStation", systemImage: "arrow.down.circle.fill")
        if prominent {
            Button { download.start(model) } label: { label }.buttonStyle(.borderedProminent)
        } else {
            Button { download.start(model) } label: { label }.buttonStyle(.bordered)
        }
    }
}
