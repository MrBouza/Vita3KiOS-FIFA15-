// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

enum SwitchFirmware {
    static func install(_ urls: [URL]) -> String {
        let fm = FileManager.default
        let target = EdenPaths.firmwareDirectory
        let stage = target.deletingLastPathComponent().appendingPathComponent(".import-" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            var count = 0
            for url in urls {
                let held = url.startAccessingSecurityScopedResource()
                defer { if held { url.stopAccessingSecurityScopedResource() } }
                if url.pathExtension.lowercased() == "zip" {
                    let n = HKUnpack(url.path, stage.path)
                    guard n > 0 else { return "Could not read the firmware ZIP. Check that it contains valid NCA files and there is enough space." }
                    count += Int(n)
                } else if DocumentImport.isValidNcaName(url.lastPathComponent) {
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard info.isRegularFile == true, (info.fileSize ?? 0) >= 1024 else { return "Invalid firmware file." }
                    try fm.copyItem(at: url, to: stage.appendingPathComponent(url.lastPathComponent.lowercased()))
                    count += 1
                } else { return "Select a ZIP archive or firmware NCA files." }
            }
            guard count > 0 else { return "No firmware selected." }
            // Preserve existing records when installing a partial set. Hard links
            // avoid duplicating existing data while staging the directory swap.
            if fm.fileExists(atPath: target.path) {
                for item in try fm.contentsOfDirectory(at: target, includingPropertiesForKeys: [.isRegularFileKey]) {
                    let copy = stage.appendingPathComponent(item.lastPathComponent)
                    if fm.fileExists(atPath: copy.path) { continue }
                    if try item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                        try fm.linkItem(at: item, to: copy)
                    } else {
                        try fm.copyItem(at: item, to: copy)
                    }
                }
                _ = try fm.replaceItemAt(target, withItemAt: stage)
            } else {
                try fm.moveItem(at: stage, to: target)
            }
            return "Installed \(count) firmware files. Changes apply at the next launch."
        } catch { return "Firmware installation failed. " + error.localizedDescription }
    }
}
