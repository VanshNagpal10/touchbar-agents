import Cocoa
import ImageIO

enum PetAnim: Int, CaseIterable {
    case idle = 0
    case runningRight = 1
    case runningLeft = 2
    case waving = 3
    case jumping = 4
    case failed = 5
    case waiting = 6
    case working = 7   // Codex "running" row: pet typing on a laptop
    case celebrate = 8 // Codex "review" row: happy arms-up celebration

    /// Frame count and per-frame durations (seconds) matching Codex's FPUb sprite engine.
    var durations: [Double] {
        switch self {
        case .idle:         return [1.68, 0.66, 0.66, 0.84, 0.84, 1.92]
        case .runningRight: return [0.12, 0.12, 0.12, 0.12, 0.12, 0.12, 0.12, 0.22]
        case .runningLeft:  return [0.12, 0.12, 0.12, 0.12, 0.12, 0.12, 0.12, 0.22]
        case .waving:       return [0.14, 0.14, 0.14, 0.28]
        case .jumping:      return [0.14, 0.14, 0.14, 0.14, 0.28]
        case .failed:       return [0.14, 0.14, 0.14, 0.14, 0.14, 0.14, 0.14, 0.24]
        case .waiting:      return [0.15, 0.15, 0.15, 0.15, 0.15, 0.26]
        case .working:      return [0.12, 0.12, 0.12, 0.12, 0.12, 0.22]
        case .celebrate:    return [0.15, 0.15, 0.15, 0.15, 0.15, 0.28]
        }
    }

    var totalDuration: Double { durations.reduce(0, +) }

    func frameIndex(at t: Double) -> Int {
        let total = totalDuration
        guard total > 0 else { return 0 }
        var rem = t.truncatingRemainder(dividingBy: total)
        if rem < 0 { rem += total }
        for (i, d) in durations.enumerated() {
            if rem < d { return i }
            rem -= d
        }
        return durations.count - 1
    }
}

struct PetInfo: Equatable {
    let id: String
    let name: String
    let accentHex: UInt32
    let spritesheetURL: URL?
    let isCustom: Bool

    var accentColor: CGColor {
        CGColor(
            srgbRed: CGFloat((accentHex >> 16) & 0xFF) / 255,
            green: CGFloat((accentHex >> 8) & 0xFF) / 255,
            blue: CGFloat(accentHex & 0xFF) / 255,
            alpha: 1
        )
    }
}

final class PetSheet {
    let cellWidth: Int
    let cellHeight: Int
    /// Tight non-transparent bounding box across rows 0..<9 in cell coordinates (top-left origin).
    let contentBounds: CGRect
    private let rowBounds: [CGRect]
    private let rows: [[CGImage]]

    init?(url: URL) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let cols = 8
        let rowCount: Int
        if image.width == 1536 && image.height == 2288 {
            rowCount = 11
        } else if image.width == 1536 && image.height == 1872 {
            rowCount = 9
        } else if image.height % 11 == 0 {
            rowCount = 11
        } else if image.height % 9 == 0 {
            rowCount = 9
        } else {
            return nil
        }

        let cw = image.width / cols
        let ch = image.height / rowCount
        self.cellWidth = cw
        self.cellHeight = ch

        // Compute tight bounding boxes per animation row (and overall) across the 9 primary rows.
        var minX = cw, minY = ch, maxX = 0, maxY = 0
        var perRow = Array(repeating: CGRect(x: 0, y: 0, width: cw, height: ch), count: 9)
        if let ctx = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let ptr = ctx.data?.assumingMemoryBound(to: UInt8.self) {
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            for anim in PetAnim.allCases {
                let r = anim.rawValue
                let count = anim.durations.count
                var rMinX = cw, rMinY = ch, rMaxX = 0, rMaxY = 0
                for col in 0..<count {
                    for y in 0..<ch {
                        let gy = r * ch + y
                        let rowOffset = gy * image.width
                        for x in 0..<cw {
                            let gx = col * cw + x
                            if ptr[(rowOffset + gx) * 4 + 3] > 10 {
                                if x < rMinX { rMinX = x }
                                if y < rMinY { rMinY = y }
                                if x + 1 > rMaxX { rMaxX = x + 1 }
                                if y + 1 > rMaxY { rMaxY = y + 1 }
                            }
                        }
                    }
                }
                if rMaxX > rMinX && rMaxY > rMinY {
                    perRow[r] = CGRect(x: rMinX, y: rMinY, width: rMaxX - rMinX, height: rMaxY - rMinY)
                    minX = min(minX, rMinX); minY = min(minY, rMinY)
                    maxX = max(maxX, rMaxX); maxY = max(maxY, rMaxY)
                }
            }
        }
        self.rowBounds = perRow
        if maxX <= minX || maxY <= minY {
            self.contentBounds = CGRect(x: 0, y: 0, width: cw, height: ch)
        } else {
            self.contentBounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        var sliced: [[CGImage]] = []
        sliced.reserveCapacity(9)
        for anim in PetAnim.allCases {
            var frames: [CGImage] = []
            let r = anim.rawValue
            for col in 0..<anim.durations.count {
                let rect = CGRect(x: col * cw, y: r * ch, width: cw, height: ch)
                if let crop = image.cropping(to: rect) {
                    frames.append(crop)
                }
            }
            sliced.append(frames)
        }
        self.rows = sliced
    }

    func bounds(for anim: PetAnim) -> CGRect {
        rowBounds[anim.rawValue]
    }

    func frame(for anim: PetAnim, at t: Double) -> CGImage? {
        let frames = rows[anim.rawValue]
        guard !frames.isEmpty else { return nil }
        let idx = min(frames.count - 1, anim.frameIndex(at: t))
        return frames[idx]
    }
}

final class PetStore {
    static let shared = PetStore()

    private struct BuiltInSpec {
        let id: String
        let name: String
        let accent: UInt32
    }

    private static let builtIns: [BuiltInSpec] = [
        BuiltInSpec(id: "codex",       name: "Codex",       accent: 0x7AA2F7),
        BuiltInSpec(id: "dewey",       name: "Dewey",       accent: 0x5EC2B7),
        BuiltInSpec(id: "fireball",    name: "Fireball",    accent: 0xF97316),
        BuiltInSpec(id: "hoots",       name: "Hoots",       accent: 0xF2C14E),
        BuiltInSpec(id: "rocky",       name: "Rocky",       accent: 0x94A3B8),
        BuiltInSpec(id: "seedy",       name: "Seedy",       accent: 0x6BCB77),
        BuiltInSpec(id: "stacky",      name: "Stacky",      accent: 0xB59CFF),
        BuiltInSpec(id: "bsod",        name: "BSOD",        accent: 0x4EA3F0),
        BuiltInSpec(id: "null-signal", name: "Null Signal", accent: 0xE879F9),
    ]

    private let codexHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    private let cachedPetsDir: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("TouchBar Agents/pets", isDirectory: true)
    }()
    private var lastConfigCheck = 0.0
    private var configMTime: Date?
    private var globalStateMTime: Date?
    private var didSyncAsarPets = false
    private var cachedCodexPetId: String = "codex"
    private var cachedCatalog: [PetInfo] = []
    private var sheetCache: [String: PetSheet] = [:]

    var overridePetId: String? {
        get { UserDefaults.standard.string(forKey: "selectedPetId") }
        set { UserDefaults.standard.set(newValue, forKey: "selectedPetId") }
    }

    private init() {
        refreshIfNeeded(force: true)
    }

    func refreshIfNeeded(force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - lastConfigCheck >= 1.0 else { return }
        lastConfigCheck = now

        if !didSyncAsarPets {
            didSyncAsarPets = true
            extractLocalCodexAsarPetsIfNeeded()
        }

        let cfgURL = codexHome.appendingPathComponent("config.toml")
        let gsURL = codexHome.appendingPathComponent(".codex-global-state.json")
        let cfgDate = (try? FileManager.default.attributesOfItem(atPath: cfgURL.path))?[.modificationDate] as? Date
        let gsDate = (try? FileManager.default.attributesOfItem(atPath: gsURL.path))?[.modificationDate] as? Date

        if force || cfgDate != configMTime || gsDate != globalStateMTime {
            configMTime = cfgDate
            globalStateMTime = gsDate
            cachedCatalog = buildCatalog()
            let newPetId = readCodexSelectedPet(configURL: cfgURL, globalStateURL: gsURL) ?? "codex"
            if !force && newPetId != cachedCodexPetId {
                overridePetId = nil
            }
            cachedCodexPetId = newPetId
        }
    }

    var catalog: [PetInfo] {
        refreshIfNeeded()
        return cachedCatalog
    }

    var codexSelectedPet: PetInfo {
        refreshIfNeeded()
        return pet(for: cachedCodexPetId) ?? cachedCatalog.first!
    }

    var activePet: PetInfo {
        refreshIfNeeded()
        if let override = overridePetId, !override.isEmpty, let found = pet(for: override) {
            return found
        }
        return codexSelectedPet
    }

    func pet(for id: String) -> PetInfo? {
        if let exact = cachedCatalog.first(where: { $0.id == id }) { return exact }
        if id.hasPrefix("custom:") {
            let slug = String(id.dropFirst(7))
            return cachedCatalog.first(where: { $0.id == "custom:\(slug)" || $0.id == slug })
        }
        return nil
    }

    func sheet(for pet: PetInfo) -> PetSheet? {
        if let cached = sheetCache[pet.id] { return cached }
        guard let url = pet.spritesheetURL, let loaded = PetSheet(url: url) else { return nil }
        sheetCache[pet.id] = loaded
        return loaded
    }

    private func buildCatalog() -> [PetInfo] {
        var out: [PetInfo] = []
        // Load custom pets from ~/.codex/pets/*/pet.json and ~/.codex/avatars/*/avatar.json
        out.append(contentsOf: loadCustomPets(folder: "pets", manifest: "pet.json", prefix: "custom:"))
        out.append(contentsOf: loadCustomPets(folder: "avatars", manifest: "avatar.json", prefix: "custom:"))

        let bundledPetsDir = Bundle.main.resourceURL?.appendingPathComponent("pets")
        for spec in Self.builtIns {
            let bundled = bundledPetsDir?.appendingPathComponent("\(spec.id).webp")
            let cached = cachedPetsDir.appendingPathComponent("\(spec.id).webp")
            let url: URL?
            if let bundled, FileManager.default.fileExists(atPath: bundled.path) {
                url = bundled
            } else if FileManager.default.fileExists(atPath: cached.path) {
                url = cached
            } else {
                url = nil
            }
            out.append(PetInfo(id: spec.id, name: spec.name, accentHex: spec.accent, spritesheetURL: url, isCustom: false))
        }
        return out
    }

    /// Reads pet spritesheets locally from ChatGPT.app / Codex.app into Application Support cache
    /// so standalone DMG installs still show all 9 Codex pets without bundling third-party assets.
    private func extractLocalCodexAsarPetsIfNeeded() {
        let fm = FileManager.default
        let asarCandidates = [
            "/Applications/ChatGPT.app/Contents/Resources/webview.asar",
            "/Applications/ChatGPT.app/Contents/Resources/app.asar",
            "/Applications/Codex.app/Contents/Resources/webview.asar",
            "/Applications/Codex.app/Contents/Resources/app.asar",
        ]
        guard let srcPath = asarCandidates.first(where: { fm.fileExists(atPath: $0) }) else { return }
        let stampFile = cachedPetsDir.appendingPathComponent(".asar-stamp")
        let srcMTime = ((try? fm.attributesOfItem(atPath: srcPath))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let stampSig = "\(srcPath)|\(Int(srcMTime))"
        let allCached = Self.builtIns.allSatisfy { fm.fileExists(atPath: cachedPetsDir.appendingPathComponent("\($0.id).webp").path) }
        if allCached, let existingStamp = try? String(contentsOf: stampFile, encoding: .utf8), existingStamp == stampSig {
            return
        }

        guard let fh = FileHandle(forReadingAtPath: srcPath) else { return }
        defer { try? fh.close() }
        let hdrData = fh.readData(ofLength: 16)
        guard hdrData.count == 16 else { return }

        func readUInt32LE(_ d: Data, _ off: Int) -> UInt32 {
            d.subdata(in: off..<(off + 4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        }
        let headerSize = UInt64(readUInt32LE(hdrData, 4))
        let jsonLen = Int(readUInt32LE(hdrData, 12))
        guard jsonLen > 0, jsonLen < 64 * 1024 * 1024 else { return }
        let jsonData = fh.readData(ofLength: jsonLen)
        guard jsonData.count == jsonLen,
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return }

        var assetsNode: [String: Any]?
        if let webview = ((root["files"] as? [String: Any])?["webview"] as? [String: Any]),
           let assets = ((webview["files"] as? [String: Any])?["assets"] as? [String: Any]),
           let files = assets["files"] as? [String: Any] {
            assetsNode = files
        }
        guard let assets = assetsNode else { return }

        // ChatGPT bundles both low-res/static and full spritesheets per pet; keep the largest per pet ID.
        var bestByPet: [String: (offset: UInt64, size: Int)] = [:]
        for (name, rawNode) in assets {
            guard name.hasSuffix(".webp"),
                  let split = name.range(of: "-spritesheet-"),
                  let node = rawNode as? [String: Any],
                  let sizeNum = node["size"] as? NSNumber else { continue }
            let petId = String(name[..<split.lowerBound])
            let size = sizeNum.intValue
            let offVal: UInt64? = (node["offset"] as? String).flatMap { UInt64($0) }
                ?? (node["offset"] as? NSNumber)?.uint64Value
            guard let offset = offVal, size > 0 else { continue }
            if let cur = bestByPet[petId], cur.size >= size { continue }
            bestByPet[petId] = (offset, size)
        }
        guard !bestByPet.isEmpty else { return }

        try? fm.createDirectory(at: cachedPetsDir, withIntermediateDirectories: true)
        let dataBase = 8 + headerSize
        for (petId, entry) in bestByPet {
            try? fh.seek(toOffset: dataBase + entry.offset)
            let bytes = fh.readData(ofLength: entry.size)
            guard bytes.count == entry.size else { continue }
            try? bytes.write(to: cachedPetsDir.appendingPathComponent("\(petId).webp"), options: .atomic)
        }
        try? stampSig.write(to: stampFile, atomically: true, encoding: .utf8)
    }

    private func loadCustomPets(folder: String, manifest: String, prefix: String) -> [PetInfo] {
        let fm = FileManager.default
        let dir = codexHome.appendingPathComponent(folder)
        guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [PetInfo] = []
        for entry in entries.sorted() where !entry.hasPrefix(".") {
            let petDir = dir.appendingPathComponent(entry)
            let manifestURL = petDir.appendingPathComponent(manifest)
            guard let data = try? Data(contentsOf: manifestURL),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let name = (obj["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let relPath = (obj["spritesheetPath"] as? String) ?? "spritesheet.webp"
            let spriteURL = petDir.appendingPathComponent(relPath)
            guard fm.fileExists(atPath: spriteURL.path) else { continue }
            let id = prefix + entry
            out.append(PetInfo(
                id: id,
                name: (name?.isEmpty == false ? name! : entry),
                accentHex: 0x7AA2F7,
                spritesheetURL: spriteURL,
                isCustom: true
            ))
        }
        return out
    }

    private func readCodexSelectedPet(configURL: URL, globalStateURL: URL) -> String? {
        if let raw = try? String(contentsOf: configURL, encoding: .utf8),
           let id = parseSelectedAvatarId(fromTOML: raw) {
            return id
        }
        if let data = try? Data(contentsOf: globalStateURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let accounts = root["profile-pets-by-account"] as? [String: Any] {
            for (_, val) in accounts {
                if let entry = val as? [String: Any],
                   (entry["enabled"] as? Bool) == true,
                   let petId = entry["petId"] as? String, !petId.isEmpty {
                    return petId
                }
            }
        }
        return nil
    }

    /// Reads `selected-avatar-id = "..."` inside `[desktop]` (or top level) of `~/.codex/config.toml`.
    private func parseSelectedAvatarId(fromTOML text: String) -> String? {
        var currentSection = ""
        var topLevelFallback: String?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard currentSection == "desktop" || currentSection.isEmpty else { continue }
            if let eq = line.firstIndex(of: "=") {
                let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                guard key == "selected-avatar-id" else { continue }
                var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                if let commentIdx = val.firstIndex(of: "#") {
                    val = String(val[..<commentIdx]).trimmingCharacters(in: .whitespaces)
                }
                if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                    val = String(val.dropFirst().dropLast())
                }
                guard !val.isEmpty, val != "null" else { continue }
                if currentSection == "desktop" { return val }
                topLevelFallback = val
            }
        }
        return topLevelFallback
    }
}
