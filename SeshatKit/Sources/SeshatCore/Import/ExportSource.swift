import Foundation
import ZIPFoundation

public enum ImportError: LocalizedError, Equatable {
    case notAnExport
    case damagedZip(String)
    case notEnoughSpace(needed: Int64, available: Int64)
    case unreadable(String)
    case fileMissing(String)

    public var errorDescription: String? {
        let f = ByteCountFormatter()
        switch self {
        case .notAnExport:
            return "This isn't an Apple Health export. Choose the export.zip made by Export All Health Data, or the folder it unpacks to."
        case .damagedZip(let detail):
            return "The zip file seems to be damaged, so it can't be read. Try exporting again from the Health app. (\(detail))"
        case .notEnoughSpace(let needed, let available):
            return "There isn't enough free space on this Mac. The import needs about \(f.string(fromByteCount: needed)) and \(f.string(fromByteCount: available)) is free."
        case .unreadable(let detail):
            return "The file couldn't be read. \(detail)"
        case .fileMissing(let path):
            return "The export used last time is no longer at \(path)."
        }
    }
}

/// An Apple Health export, as the zip the phone makes or the folder it unpacks to.
///
/// Nothing is unpacked to disk: export.xml is decompressed in chunks straight into the parser.
final class ExportSource {
    let url: URL
    let isZip: Bool
    /// Size of export.xml once decompressed.
    let exportXMLSize: Int64
    /// Paths of route and ECG files, relative to the export (zip entry paths, or folder paths).
    let routeFiles: [String]
    let ecgFiles: [String]
    let hasClinicalCopy: Bool
    let otherFiles: [String]

    private let exportXMLPath: String

    init(url: URL) throws {
        self.url = url
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ImportError.fileMissing(url.path)
        }
        if isDir.boolValue {
            isZip = false
            let fm = FileManager.default
            var root = url
            if !fm.fileExists(atPath: root.appendingPathComponent("export.xml").path),
               fm.fileExists(atPath: root.appendingPathComponent("apple_health_export/export.xml").path) {
                root = root.appendingPathComponent("apple_health_export")
            }
            let xml = root.appendingPathComponent("export.xml")
            guard fm.fileExists(atPath: xml.path) else { throw ImportError.notAnExport }
            exportXMLPath = xml.path
            exportXMLSize = Int64((try? fm.attributesOfItem(atPath: xml.path)[.size] as? NSNumber)??.int64Value ?? 0)
            func list(_ sub: String, _ ext: String) -> [String] {
                let dir = root.appendingPathComponent(sub)
                return ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                    .filter { $0.lowercased().hasSuffix(ext) }
                    .sorted()
                    .map { dir.appendingPathComponent($0).path }
            }
            routeFiles = list("workout-routes", ".gpx")
            ecgFiles = list("electrocardiograms", ".csv")
            hasClinicalCopy = fm.fileExists(atPath: root.appendingPathComponent("export_cda.xml").path)
            otherFiles = []
        } else {
            isZip = true
            let archive: Archive
            do {
                archive = try Archive(url: url, accessMode: .read)
            } catch {
                // Not a zip at all, or a zip whose directory can't be read.
                if Self.looksLikeZip(url) { throw ImportError.damagedZip(String(describing: error)) }
                throw ImportError.notAnExport
            }
            var xmlEntry: Entry?
            var routes: [String] = [], ecgs: [String] = [], others: [String] = []
            var cda = false
            for entry in archive where entry.type == .file {
                let path = entry.path
                let name = (path as NSString).lastPathComponent
                if name == "export.xml" {
                    if xmlEntry == nil || path.count < xmlEntry!.path.count { xmlEntry = entry }
                } else if name == "export_cda.xml" {
                    cda = true
                } else if path.contains("workout-routes/") && name.lowercased().hasSuffix(".gpx") {
                    routes.append(path)
                } else if path.contains("electrocardiograms/") && name.lowercased().hasSuffix(".csv") {
                    ecgs.append(path)
                } else if !name.hasPrefix(".") {
                    others.append(path)
                }
            }
            guard let xmlEntry else { throw ImportError.notAnExport }
            exportXMLPath = xmlEntry.path
            exportXMLSize = Int64(xmlEntry.uncompressedSize)
            routeFiles = routes.sorted()
            ecgFiles = ecgs.sorted()
            hasClinicalCopy = cda
            otherFiles = others
        }
    }

    private static func looksLikeZip(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let magic = (try? h.read(upToCount: 4)) ?? Data()
        return magic.starts(with: [0x50, 0x4B])
    }

    /// The name a route is stored under: its file name.
    static func fileName(_ path: String) -> String { (path as NSString).lastPathComponent }

    /// Hands export.xml to `body` in chunks. `body` may throw to stop early.
    func streamExportXML(_ body: (Data) throws -> Void) throws {
        if isZip {
            let archive = try openArchive()
            guard let entry = archive[exportXMLPath] else { throw ImportError.notAnExport }
            do {
                _ = try archive.extract(entry, bufferSize: 1 << 20, skipCRC32: true, consumer: body)
            } catch let error as ImportError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ImportError.damagedZip(String(describing: error))
            }
        } else {
            guard let handle = FileHandle(forReadingAtPath: exportXMLPath) else {
                throw ImportError.unreadable(exportXMLPath)
            }
            defer { try? handle.close() }
            while true {
                let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
                if chunk.isEmpty { break }
                try body(chunk)
            }
        }
    }

    /// Opens a separate reader, so routes can be read on another thread while export.xml streams.
    func makeFileReader() throws -> (String) throws -> Data {
        if isZip {
            let archive = try openArchive()
            return { path in
                guard let entry = archive[path] else { throw ImportError.unreadable(path) }
                var data = Data(capacity: Int(entry.uncompressedSize))
                do {
                    _ = try archive.extract(entry, bufferSize: 1 << 18, skipCRC32: true) { data.append($0) }
                } catch {
                    throw ImportError.damagedZip(String(describing: error))
                }
                return data
            }
        } else {
            return { path in try Data(contentsOf: URL(fileURLWithPath: path)) }
        }
    }

    private func openArchive() throws -> Archive {
        do { return try Archive(url: url, accessMode: .read) } catch {
            throw ImportError.damagedZip(String(describing: error))
        }
    }
}
