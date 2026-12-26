import Foundation

// What a Canon EOS camera says over USB, as plain values: the messages, the settings it reports
// and their codes in photographers' terms. No USB here (CanonCamera.swift has that), so all of
// it is tested without a camera. Canon's SDK isn't used: these are the camera's own PTP
// messages, sent through Apple's ImageCaptureCore.

enum CanonPTP {
    static let ok: UInt16 = 0x2001
    static let setProperty: UInt16 = 0x9110
    static let setRemoteMode: UInt16 = 0x9114
    static let setEventMode: UInt16 = 0x9115
    static let getEvent: UInt16 = 0x9116

    static func command(_ code: UInt16, _ parameters: [UInt32] = []) -> Data {
        var data = Data()
        data.append(le: UInt32(12 + parameters.count * 4))
        data.append(le: UInt16(1))
        data.append(le: code)
        data.append(le: UInt32(0))  // ImageCaptureCore numbers the transactions itself
        parameters.forEach { data.append(le: $0) }
        return data
    }

    /// What goes with `setProperty`.
    static func propertyData(_ property: UInt32, _ value: UInt32) -> Data {
        var data = Data()
        data.append(le: UInt32(12))
        data.append(le: property)
        data.append(le: value)
        return data
    }

    /// The payload, whether or not the 12-byte container header came with it.
    static func payload(_ data: Data) -> Data {
        guard data.count >= 12, data.u32(0) == UInt32(data.count), data.u16(4) == 2 else { return data }
        return Data(data.dropFirst(12))
    }

    static func responseCode(_ data: Data) -> UInt16? {
        data.count >= 12 && data.u16(4) == 3 ? data.u16(6) : nil
    }
}

extension Data {
    mutating func append<T: FixedWidthInteger>(le value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func u16(_ at: Int) -> UInt16? {
        guard at >= 0, at + 2 <= count else { return nil }
        return UInt16(self[startIndex + at]) | UInt16(self[startIndex + at + 1]) << 8
    }

    func u32(_ at: Int) -> UInt32? {
        guard let low = u16(at), let high = u16(at + 2) else { return nil }
        return UInt32(low) | UInt32(high) << 16
    }
}

/// What the camera has said so far: each setting's value, and the values it accepts right now.
struct CanonState: Equatable {
    var values: [UInt32: UInt32] = [:]
    var choices: [UInt32: [UInt32]] = [:]

    /// Reads one GetEvent reply: records of [length][type][payload]. Returns how many it held.
    @discardableResult
    mutating func read(_ data: Data) -> Int {
        var at = 0, records = 0
        while let length = data.u32(at), let type = data.u32(at + 4), length >= 8, Int(length) <= data.count - at {
            if type == 0 { break }
            records += 1
            if type == 0xC189, let property = data.u32(at + 8) {
                // Some values are 1 or 2 bytes, padded or not.
                if length >= 16 {
                    values[property] = data.u32(at + 12)
                } else if length >= 14, let short = data.u16(at + 12) {
                    values[property] = UInt32(short)
                }
            } else if type == 0xC18A, length >= 20, let property = data.u32(at + 8), data.u32(at + 12) == 3,
                      let count = data.u32(at + 16), Int(count) <= (Int(length) - 20) / 4 {
                choices[property] = (0..<Int(count)).compactMap { data.u32(at + 20 + $0 * 4) }
            }
            at += Int(length)
        }
        return records
    }

    func value(_ setting: CanonSetting) -> UInt32? { values[setting.rawValue] }

    /// What can be picked now: the camera's own list, less any code StageView has no words for.
    func options(_ setting: CanonSetting) -> [UInt32] {
        (choices[setting.rawValue] ?? []).filter { setting.label($0) != nil }
    }

    /// The settings to show: colour temperature only while the white balance uses it.
    var shown: [CanonSetting] {
        CanonSetting.allCases.filter {
            value($0) != nil && ($0 != .colorTemperature || value(.whiteBalance) == CanonSetting.colorTemperatureMode)
        }
    }
}

/// The settings StageView can change, by the camera's own property codes.
enum CanonSetting: UInt32, CaseIterable, Identifiable {
    case iso = 0xD103
    case aperture = 0xD101
    case shutter = 0xD102
    case whiteBalance = 0xD109
    case colorTemperature = 0xD10A

    var id: UInt32 { rawValue }

    /// White balance set by the colour temperature in kelvin.
    static let colorTemperatureMode: UInt32 = 9

    var name: String {
        switch self {
        case .iso: return "ISO"
        case .aperture: return "Aperture"
        case .shutter: return "Shutter"
        case .whiteBalance: return "White balance"
        case .colorTemperature: return "Colour temperature"
        }
    }

    /// The camera's code in photographers' terms, or nil when it isn't known.
    func label(_ value: UInt32) -> String? {
        switch self {
        case .iso: return Self.isos[value]
        case .aperture: return Self.apertures[value].map { "f/" + $0 }
        case .shutter: return Self.shutters[value].map { "1/" + $0 }
        case .whiteBalance: return Self.whiteBalances[value]
        case .colorTemperature: return (1000...20000).contains(value) ? "\(value) K" : nil
        }
    }

    // Canon's scale: eighths of a stop, eight to the stop.
    private static let isos: [UInt32: String] = [
        0x00: "Auto", 0x40: "50", 0x48: "100", 0x4B: "125", 0x4D: "160", 0x50: "200", 0x53: "250", 0x55: "320",
        0x58: "400", 0x5B: "500", 0x5D: "640", 0x60: "800", 0x63: "1000", 0x65: "1250", 0x68: "1600", 0x6B: "2000",
        0x6D: "2500", 0x70: "3200", 0x73: "4000", 0x75: "5000", 0x78: "6400", 0x7B: "8000", 0x7D: "10000",
        0x80: "12800", 0x83: "16000", 0x85: "20000", 0x88: "25600", 0x8B: "32000", 0x8D: "40000", 0x90: "51200",
        0x93: "64000", 0x95: "80000", 0x98: "102400",
    ]
    private static let apertures: [UInt32: String] = [
        0x08: "1.0", 0x0B: "1.1", 0x0D: "1.2", 0x10: "1.4", 0x13: "1.6", 0x15: "1.8", 0x18: "2.0", 0x1B: "2.2",
        0x1D: "2.5", 0x20: "2.8", 0x23: "3.2", 0x25: "3.5", 0x28: "4.0", 0x2B: "4.5", 0x2D: "5.0", 0x30: "5.6",
        0x33: "6.3", 0x35: "7.1", 0x38: "8", 0x3B: "9", 0x3D: "10", 0x40: "11", 0x43: "13", 0x45: "14", 0x48: "16",
        0x4B: "18", 0x4D: "20", 0x50: "22", 0x53: "25", 0x55: "29", 0x58: "32",
    ]
    private static let shutters: [UInt32: String] = [
        0x48: "8", 0x4B: "10", 0x4D: "13", 0x50: "15", 0x53: "20", 0x55: "25", 0x58: "30", 0x5B: "40", 0x5D: "50",
        0x60: "60", 0x63: "80", 0x65: "100", 0x68: "125", 0x6B: "160", 0x6D: "200", 0x70: "250", 0x73: "320",
        0x75: "400", 0x78: "500", 0x7B: "640", 0x7D: "800", 0x80: "1000", 0x83: "1250", 0x85: "1600", 0x88: "2000",
        0x8B: "2500", 0x8D: "3200", 0x90: "4000", 0x93: "5000", 0x95: "6400", 0x98: "8000",
    ]
    private static let whiteBalances: [UInt32: String] = [
        0: "Auto", 23: "Auto (white priority)", 1: "Daylight", 8: "Shade", 2: "Cloudy", 3: "Tungsten",
        4: "Fluorescent", 5: "Flash", 6: "Custom", colorTemperatureMode: "Colour temperature",
    ]
}

/// The camera model, from its USB product number.
struct CanonModel: Equatable {
    static let vendor = 0x04A9

    let name: String
    /// Tried with StageView's controls on a real camera. Others connect only when asked to.
    let tested: Bool
    /// The value that takes control: the EOS M line has its own, except the M6 Mark II.
    let remoteMode: UInt32

    init(product: Int, reportedName: String? = nil) {
        let known = Self.names[product]
        name = known ?? reportedName ?? "Canon camera"
        tested = known == "EOS R"
        remoteMode = known.map { $0.hasPrefix("EOS M") && $0 != "EOS M6 Mark II" } == true ? 0x15 : 1
    }

    private static let names: [Int: String] = [
        0x32DA: "EOS R", 0x330C: "EOS R8",
        0x323D: "EOS M", 0x3273: "EOS M2", 0x3299: "EOS M3", 0x32A0: "EOS M10", 0x32BB: "EOS M5", 0x32C5: "EOS M6",
        0x32D1: "EOS M100", 0x32D2: "EOS M50", 0x32E7: "EOS M6 Mark II", 0x32EF: "EOS M200", 0x32F9: "EOS M50 Mark II",
    ]
}

struct CanonProblem: Error, Equatable {
    let text: String
    init(_ text: String) { self.text = text }
}

/// Sends one command and waits for the camera's answer: its payload, or a throw when it refuses.
protocol CanonTransport: AnyObject {
    func send(_ code: UInt16, _ parameters: [UInt32], data: Data?) throws -> Data
}

/// The conversation with one camera. Blocks while the camera answers, so it runs on the
/// camera's own queue, never the main thread.
///
/// Measured on an EOS R: its HDMI picture goes dark while a Mac is connected without having taken
/// control, and comes back once it has. So control is the first thing asked for, it's held for as
/// long as the camera is connected, and `release` ends by taking it once more.
final class CanonSession {
    private let transport: CanonTransport
    private let remoteMode: UInt32
    private let pause: (TimeInterval) -> Void
    private(set) var state = CanonState()

    init(transport: CanonTransport, remoteMode: UInt32, pause: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) {
        self.transport = transport
        self.remoteMode = remoteMode
        self.pause = pause
    }

    func takeControl() throws {
        _ = try transport.send(CanonPTP.setRemoteMode, [remoteMode], data: nil)
        _ = try transport.send(CanonPTP.setEventMode, [1], data: nil)
        pause(0.5)
        try refresh()
    }

    /// Asks for news until there's none.
    func refresh() throws {
        for _ in 0..<25 {
            if state.read(try transport.send(CanonPTP.getEvent, [], data: nil)) == 0 { return }
            pause(0.1)
        }
    }

    /// Changes a setting to one of the values the camera offers, and waits for it to say so.
    func change(_ setting: CanonSetting, to value: UInt32) throws {
        guard state.choices[setting.rawValue]?.contains(value) == true else {
            throw CanonProblem("The camera doesn't offer that \(setting.name) right now.")
        }
        _ = try transport.send(CanonPTP.setProperty, [], data: CanonPTP.propertyData(setting.rawValue, value))
        for _ in 0..<12 {
            try refresh()
            if state.value(setting) == value { return }
            pause(0.25)
        }
        let now = state.value(setting).flatMap(setting.label)
        throw CanonProblem("\(setting.name) didn't change" + (now.map { ". The camera is still on \($0)." } ?? "."))
    }

    /// The order that left the EOS R's picture on after the app had gone. Every step is tried.
    func release() {
        for (code, value) in [(CanonPTP.setRemoteMode, UInt32(0)), (CanonPTP.setRemoteMode, remoteMode), (CanonPTP.setEventMode, 0)] {
            _ = try? transport.send(code, [value], data: nil)
        }
    }
}
