import Foundation
import CoreBluetooth

enum BudProtocol {
    static let audioService = CBUUID(string: "fdc34961-888e-4a93-abf1-b3490d8b231b")
    static let settingsService = CBUUID(string: "0000fe21-0000-1000-8000-00805f9b34fb")
    static let updateService = CBUUID(string: "c76e1666-e7c3-4432-a995-049d09cb9e90")
    // Used to recognise Sleepbuds by what they advertise, whatever their name is.
    static let knownServices = [audioService, settingsService, updateService]
    static let controlPoint = CBUUID(string: "e81359e0-9f35-483a-a46f-7c6d686daa06")
    static let battery = CBUUID(string: "2A19")
    static let firmware = CBUUID(string: "2A26")
    static let serial = CBUUID(string: "2A25")
    static let settings = CBUUID(string: "5e500c28-33db-4d0a-afc8-c9b6df4269bf")
    static let audio = CBUUID(string: "1cbd5f8f-6c18-4309-9354-703e7d42a74e")
    static let sounds = CBUUID(string: "12a3d434-c7de-4760-88c0-4f743ea55e98")
    static let readable = [battery, firmware, serial, settings, audio, sounds]
    // Names are merely hints; availability is always read from each bud.
    // Both hardware variants (Drowsy and Kingsley) use different file IDs for the same sound.
    static let names: [UInt16: String] = [
        13198: "Rustle", 43402: "Shower", 10972: "Swell", 58776: "Tranquility", 31567: "Warm Static",
        14373: "Rustle", 6626: "Shower", 16444: "Swell", 31258: "Tranquility", 8278: "Warm Static",
        54675: "Sunrise", 54674: "Sunrise", 25575: "Celesta", 25574: "Celesta",
        20000: "Rinse", 20004: "Fabled", 20005: "Starboard", 20007: "Gilded Dream", 20010: "Outbound",
        20017: "Ode", 20018: "Wanderlust", 20019: "Boardwalk", 20028: "Windowseat", 14145: "Boardwalk",
        37901: "Short Ding (alarm)", 3632: "Glockenspiel (alarm)", 32302: "Staccato Bells (alarm)",
        28072: "Gentle Bells (alarm)", 9145: "Xylophone (alarm)",
        37900: "Short Ding (alarm)", 3631: "Glockenspiel (alarm)", 32301: "Staccato Bells (alarm)",
        28071: "Gentle Bells (alarm)", 9144: "Xylophone (alarm)"
    ]
    static func soundIDs(_ data: Data) -> [UInt16] {
        let bytes = [UInt8](data)
        guard bytes.count >= 6 else { return [] }
        var result: [UInt16] = []
        for i in stride(from: 4, to: bytes.count - 1, by: 2) {
            let id = UInt16(bytes[i]) | UInt16(bytes[i+1]) << 8
            if id == 0xffa0 { break }
            if id != 0 { result.append(id) }
        }
        return result
    }
    /// 12-byte frame (firmware 11.x). `legacy` sends only the first 8 bytes, the older
    /// format; shortcut: legacy layout is unverified on hardware, used only if the bud reports 8 bytes.
    static func frame(playing: Bool, volume: UInt8, sound: UInt16, seconds: UInt16 = 0, legacy: Bool = false) -> Data {
        let full = Data([playing ? 1 : 0, volume, UInt8(sound & 255), UInt8(sound >> 8), UInt8(seconds & 255), UInt8(seconds >> 8), UInt8(seconds & 255), UInt8(seconds >> 8), 0, 0, 0, 0])
        return legacy ? Data(full.prefix(8)) : full
    }
}
