import Foundation
import PDFKit
import WSCore

enum PDFTools {
    private static func open(_ u: URL) throws -> PDFDocument {
        guard let d = PDFDocument(url: u) else { throw Problem("\(u.lastPathComponent) is not a PDF macOS can read") }
        guard !d.isLocked else { throw Problem("\(u.lastPathComponent) is locked. Unlock a copy in Preview first") }
        return d
    }
    static func merge(_ files: [URL], folder: URL? = nil) async throws -> URL {
        guard files.count > 1 else { throw Problem("Choose at least two PDFs") }
        let out = PDFDocument(); var keep: [PDFDocument] = []
        for u in files { let d = try open(u); keep.append(d); for i in 0..<d.pageCount { if let p = d.page(at: i)?.copy() as? PDFPage { out.insert(p, at: out.pageCount) } } }
        return try await save(out, Naming.output(for: files[0], suffix: " merged", ext: "pdf", folder: folder))
    }
    /// One file per range. "each" makes one file per page.
    static func split(_ u: URL, ranges: String, folder: URL? = nil) async throws -> [URL] {
        let d = try open(u), sets = try ranges.trimmingCharacters(in: .whitespaces).lowercased() == "each" ? (1...max(d.pageCount, 1)).map { $0...$0 } : parse(ranges, pages: d.pageCount); var made: [URL] = []
        for r in sets {
            try Task.checkCancellation(); let part = PDFDocument(); for i in r { if let p = d.page(at: i - 1)?.copy() as? PDFPage { part.insert(p, at: part.pageCount) } }
            made.append(try await save(part, Naming.output(for: u, suffix: r.count == 1 ? " page \(r.lowerBound)" : " pages \(r.lowerBound)-\(r.upperBound)", ext: "pdf", folder: folder)))
        }
        return made
    }
    /// "1-3, 5, 8-" with 1-based page numbers.
    static func parse(_ s: String, pages: Int) throws -> [ClosedRange<Int>] {
        let out = try s.split(separator: ",").map { part -> ClosedRange<Int> in
            let p = part.trimmingCharacters(in: .whitespaces), e = p.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let a = Int(e[0]), e.count <= 2, let b = e.count == 1 ? a : e[1].isEmpty ? pages : Int(e[1]), a >= 1, b >= a, b <= pages else { throw Problem("“\(p)” is not a page range in a \(pages)-page document") }
            return a...b
        }
        guard !out.isEmpty else { throw Problem("Enter pages such as 1-3, 5") }; return out
    }
    /// Re-encodes pictures as JPEG at screen resolution. Text stays text.
    static func compress(_ u: URL, folder: URL? = nil) async throws -> URL {
        let d = try open(u), out = try await save(d, Naming.output(for: u, suffix: " compressed", ext: "pdf", folder: folder), [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true])
        if Output.size(out) >= Output.size(u) { try? FileManager.default.removeItem(at: out); throw Problem("\(u.lastPathComponent) has no pictures worth shrinking") }
        return out
    }
    static func removeMetadata(_ u: URL, folder: URL? = nil) async throws -> URL {
        // Copy pages into a new document: the old one carries its XMP stream along.
        let d = try open(u), out = PDFDocument(); for i in 0..<d.pageCount { if let p = d.page(at: i)?.copy() as? PDFPage { out.insert(p, at: i) } }
        out.documentAttributes = [:]; return try await save(out, Naming.output(for: u, suffix: " clean", ext: "pdf", folder: folder))
    }
    private static func save(_ d: PDFDocument, _ target: URL, _ options: [PDFDocumentWriteOption: Any] = [:]) async throws -> URL {
        try await Output.write(target) { guard d.write(to: $0, withOptions: options) else { throw Problem("The PDF could not be written") } }
    }
}
