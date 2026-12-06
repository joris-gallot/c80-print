import Foundation

/// A 1-bit page ready for the printer: MSB = leftmost pixel, 1 = black.
struct RasterPage {
    let bytesPerRow: Int
    let rows: Int
    let bits: Data
}

enum Darkness: Int, CaseIterable, Identifiable {
    case light = 0, medium = 1, dark = 2
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .light: return "Clair"
        case .medium: return "Moyen"
        case .dark: return "Foncé"
        }
    }
}

/// A printer the app can find. Only the Bluetooth name and the end-of-job command differ between models:
/// the page layout below (`C80Job.headDots`, `maxPageRows`, `feedDots`) is the C80's for every model.
struct PrinterModel: Equatable {
    let id: String
    /// Matched against the start of the Bluetooth LE name.
    let namePrefixes: [String]
    let endJob: [UInt8]

    /// ByteCintia C80 (Xiamen Print Future), advertises `C80_XXXX_LE`.
    static let c80 = PrinterModel(id: "C80", namePrefixes: ["C80_"], endJob: [0x10, 0xFF, 0xFE, 0x45])
    /// A80 (same maker and protocol as the C80), advertises `A80_XXXX_LE` (BrentIO/a80-airprint-bridge).
    /// The prefix leaves out the 300 dpi A80H.
    static let a80 = PrinterModel(id: "A80", namePrefixes: ["A80_"], endJob: [0x10, 0xFF, 0xFE, 0x45])
    /// D80 sold as ByteCintia, GENAI or Luck Jingle (Xiamen Lujiang, FCC 2A74A-D80). Classic Bluetooth name
    /// `DP_D80_XXXX` (turmadorock/genai-d80-linux), prefixes from Dejniel/TiMini-Print; the prefixes leave out
    /// the 300 dpi DP_D80H. Over BLE it advertises `DP_D80_XXXX_LE` and exposes the same FF00 service as the
    /// C80 (FF02 write, FF01 and FF03 notify), checked on a unit reporting model `DYD80`, firmware V1.5.2.
    /// Lujiang printers end a job with `10 FF F1 45` (TiMini-Print, fichero-printer).
    static let d80 = PrinterModel(id: "D80", namePrefixes: ["DP_D80_", "DP-D80_", "D80_", "D80-"],
                                  endJob: [0x10, 0xFF, 0xF1, 0x45])

    static let all: [PrinterModel] = [.c80, .a80, .d80]

    static func matching(name: String) -> PrinterModel? {
        all.first { model in model.namePrefixes.contains { name.hasPrefix($0) } }
    }

    static func withID(_ id: String?) -> PrinterModel? {
        all.first { $0.id == id }
    }
}

/// Byte stream for one page, following the A80 protocol notes (same maker and BLE bridge as the C80).
enum C80Job {
    /// Print head width in dots at 203 dpi; the printer centers narrower rows.
    /// D80: the head has 1728 dots (216 mm) but the paper is 210 mm (~1680 dots): a full-width test page lost
    /// roughly 20-25 dots on each side, so the C80 value (1664, centered) fits inside the paper.
    static let headDots = 1664
    /// A4 length minus the ~16 mm the printer feeds before the first printed row, at 8 dots/mm.
    /// D80: offset unknown, C80 value kept.
    static let maxPageRows = (297 - 16) * 8
    static let bandRows = 256
    /// Feed after the page so the content clears the tear bar (4 mm + 16 mm head-to-bar).
    /// D80: tear bar distance unknown (genai-d80-linux feeds 96 dots between pages), C80 value kept.
    static let feedDots = 8 * 4 + 128

    static let statusQuery: [UInt8] = [0x10, 0xFF, 0x40]
    static let batteryQuery: [UInt8] = [0x10, 0xFF, 0x50, 0xF1]

    static func bytes(for page: RasterPage, darkness: Darkness, model: PrinterModel) -> Data {
        var out = Data(count: 128) // wake-up zeros
        out.append(contentsOf: [0x10, 0xFF, 0xF1, 0x03])                  // start job
        out.append(contentsOf: [0x1F, 0x80, 0x01, 0x10])                  // roll (continuous) media
        out.append(contentsOf: [0x10, 0xFF, 0x10, 0x00, UInt8(darkness.rawValue)])

        let bpr = page.bytesPerRow
        var y = 0
        while y < page.rows {
            let n = min(bandRows, page.rows - y)
            out.append(contentsOf: [0x1D, 0x76, 0x30, 0x00,
                                    UInt8(bpr & 0xFF), UInt8(bpr >> 8),
                                    UInt8(n & 0xFF), UInt8(n >> 8)])
            out.append(page.bits.subdata(in: (y * bpr)..<((y + n) * bpr)))
            y += n
        }

        var feed = feedDots
        while feed > 0 {
            out.append(contentsOf: [0x1B, 0x4A, UInt8(min(feed, 255))])
            feed -= 255
        }
        out.append(contentsOf: model.endJob)                               // end job
        return out
    }
}
