import UIKit

struct CraftAppInfo {
    let id: String
    let name: String
    let subtitle: String
    let category: Category
    let accentHex: String
    let extensions: [String]

    enum Category: String {
        case creative = "Creative"
        case office = "Office & CAD"
    }

    var iconURL: URL? {
        URL(string: "https://milanista86.github.io/craft-ipad-apps/\(id)/icon.png")
    }

    var accentColor: UIColor {
        UIColor(craftHex: accentHex)
    }
}

enum CraftAppCatalog {
    static let all: [CraftAppInfo] = [
        CraftAppInfo(id: "photocraft",  name: "PhotoCraft",  subtitle: "Photoshop Alternative",     category: .creative, accentHex: "#2F7BF5", extensions: ["psd", "psb", "png", "jpg", "jpeg", "webp", "tif", "tiff", "bmp", "gif"]),
        CraftAppInfo(id: "wordcraft",   name: "WordCraft",   subtitle: "Word Alternative",          category: .office,   accentHex: "#4C6EF5", extensions: ["docx", "doc", "odt", "rtf", "txt", "md"]),
        CraftAppInfo(id: "pdfcraft",    name: "PdfCraft",    subtitle: "Acrobat Pro Alternative",   category: .office,   accentHex: "#E8204F", extensions: ["pdf"]),
        CraftAppInfo(id: "vectorcraft", name: "VectorCraft", subtitle: "Illustrator Alternative",   category: .creative, accentHex: "#E8573F", extensions: ["svg", "ai", "eps"]),
        CraftAppInfo(id: "designcraft", name: "DesignCraft", subtitle: "InDesign Alternative",      category: .creative, accentHex: "#7BB51C", extensions: ["idml"]),
        CraftAppInfo(id: "lightcraft",  name: "LightCraft",  subtitle: "Lightroom Alternative",     category: .creative, accentHex: "#F2A516", extensions: ["dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2"]),
        CraftAppInfo(id: "filmcraft",   name: "FilmCraft",   subtitle: "Premiere Pro Alternative",  category: .creative, accentHex: "#8B5CF6", extensions: ["mp4", "mov", "mkv", "webm", "m4v"]),
        CraftAppInfo(id: "effectcraft", name: "EffectCraft", subtitle: "After Effects Alternative", category: .creative, accentHex: "#E0368F", extensions: ["aep"]),
        CraftAppInfo(id: "figcraft",      name: "FigCraft",      subtitle: "Figma Alternative",             category: .creative, accentHex: "#02DA96", extensions: ["fig"]),
        CraftAppInfo(id: "materialcraft", name: "MaterialCraft", subtitle: "Substance Designer Alt",        category: .creative, accentHex: "#178A9C", extensions: ["sbs", "sbsar", "exr", "hdr", "tga"]),
        CraftAppInfo(id: "texturecraft",  name: "TextureCraft",  subtitle: "Substance Painter Alt",         category: .creative, accentHex: "#C2672B", extensions: ["obj", "glb", "gltf", "fbx", "usdz"]),
        CraftAppInfo(id: "gridcraft",     name: "GridCraft",     subtitle: "Excel Alternative",             category: .office,   accentHex: "#1F9D55", extensions: ["xlsx", "xls", "ods", "csv", "tsv"]),
        CraftAppInfo(id: "deckcraft",   name: "DeckCraft",   subtitle: "PowerPoint Alternative",    category: .office,   accentHex: "#F26B1D", extensions: ["pptx", "ppt", "odp"]),
        CraftAppInfo(id: "soundcraft",  name: "SoundCraft",  subtitle: "Pro Tools Alternative",     category: .office,   accentHex: "#14A9C4", extensions: ["wav", "mp3", "flac", "ogg", "m4a", "aiff", "mid", "midi"]),
        CraftAppInfo(id: "cadcraft",    name: "CADCraft",    subtitle: "AutoCAD Alternative",       category: .office,   accentHex: "#14A3C7", extensions: ["dxf", "dwg", "step", "stp", "iges", "igs", "stl"]),
    ]

    static func app(for id: String) -> CraftAppInfo? {
        all.first { $0.id == id }
    }

    static func app(forFileExtension ext: String) -> CraftAppInfo? {
        let lower = ext.lowercased()
        guard !lower.isEmpty else { return nil }
        return all.first { $0.extensions.contains(lower) }
    }
}

extension UIColor {
    convenience init(craftHex hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var intVal: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&intVal)
        let r = CGFloat((intVal >> 16) & 0xFF) / 255.0
        let g = CGFloat((intVal >> 8) & 0xFF) / 255.0
        let b = CGFloat(intVal & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b, alpha: 1.0)
    }
}
