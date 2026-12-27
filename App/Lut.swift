import Foundation

/// 3D colour table, red fastest, 16 bit RGBA.
struct Lut {
    let name: String
    let size: Int
    let table: [UInt16]

    private static func pack(_ v: Float) -> UInt16 { UInt16(max(0, min(1, v)) * 65535) }

    static func generate(_ name: String, _ f: (Float, Float, Float) -> (Float, Float, Float)) -> Lut {
        let n = 17
        var t = [UInt16]()
        t.reserveCapacity(n * n * n * 4)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let c = f(Float(r) / 16, Float(g) / 16, Float(b) / 16)
            t += [pack(c.0), pack(c.1), pack(c.2), 65535]
        } } }
        return Lut(name: name, size: n, table: t)
    }

    private static func curve(_ x: Float, _ amount: Float) -> Float {
        let s = x * x * (3 - 2 * x)
        return x + (s - x) * amount
    }

    static let builtIn: [Lut] = [
        generate("Contrast") { r, g, b in (curve(r, 0.8), curve(g, 0.8), curve(b, 0.8)) },
        generate("Cald") { r, g, b in (curve(r, 0.4) * 1.05, curve(g, 0.4), curve(b, 0.4) * 0.88) },
        generate("Alb-negru") { r, g, b in
            let y = curve(0.2126 * r + 0.7152 * g + 0.0722 * b, 0.5)
            return (y, y, y)
        }
    ]

    enum CubeError: LocalizedError {
        case invalid(String)
        var errorDescription: String? { if case .invalid(let s) = self { return s }; return nil }
    }

    static func parseCube(_ text: String, name: String) throws -> Lut {
        var size = 0
        var lo: [Float] = [0, 0, 0], hi: [Float] = [1, 1, 1]
        var t = [UInt16]()
        for raw in text.split(whereSeparator: \.isNewline) {
            let p = raw.split(whereSeparator: \.isWhitespace)
            guard let first = p.first, !first.hasPrefix("#") else { continue }
            switch first {
            case "TITLE": continue
            case "LUT_1D_SIZE": throw CubeError.invalid("LUT 1D, am nevoie de unul 3D")
            case "LUT_3D_SIZE": size = p.count > 1 ? Int(p[1]) ?? 0 : 0
            case "DOMAIN_MIN": lo = p.dropFirst().compactMap { Float($0) }
            case "DOMAIN_MAX": hi = p.dropFirst().compactMap { Float($0) }
            default:
                let v = p.compactMap { Float($0) }
                if v.count == 3 { t += [pack(v[0]), pack(v[1]), pack(v[2]), 65535] }
            }
        }
        guard (2...64).contains(size), t.count == size * size * size * 4 else {
            throw CubeError.invalid("Fișierul .cube nu e valid sau e mai mare de 64")
        }
        guard lo == [0, 0, 0], hi == [1, 1, 1] else { throw CubeError.invalid("LUT cu domeniu neobișnuit") }
        return Lut(name: name, size: size, table: t)
    }
}

/// Built-in looks plus imported .cube files (kept in Documents/LUT).
final class LutStore: ObservableObject {
    @Published private(set) var all: [Lut] = Lut.builtIn
    @Published var error: String?
    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LUT", isDirectory: true)

    init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension.lowercased() == "cube" {
            if let s = Self.text(f), let l = try? Lut.parseCube(s, name: f.deletingPathExtension().lastPathComponent) { all.append(l) }
        }
    }

    private static func text(_ url: URL) -> String? {
        (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1))
    }

    func named(_ name: String) -> Lut? { all.first { $0.name == name } }

    func add(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            guard let s = Self.text(url) else { throw Lut.CubeError.invalid("Nu pot citi fișierul") }
            let lut = try Lut.parseCube(s, name: url.deletingPathExtension().lastPathComponent)
            try s.write(to: folder.appendingPathComponent(lut.name + ".cube"), atomically: true, encoding: .utf8)
            all.removeAll { $0.name == lut.name }
            all.append(lut)
        } catch { self.error = error.localizedDescription }
    }
}
