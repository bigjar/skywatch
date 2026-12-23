import Foundation
import CoreGraphics

// MARK: - Wire Protocol Models

enum AgentProvider: String, Codable, CaseIterable, Identifiable {
    case gemini
    case openai

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .gemini: return "Gemini Live"
        case .openai: return "OpenAI Realtime"
        }
    }
}

enum AgentMode: String, Codable, CaseIterable, Identifiable {
    case guide
    case act

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .guide: return "Guide"
        case .act: return "Act"
        }
    }
}

enum ActionPacing: String, Codable, CaseIterable, Identifiable {
    case deliberate
    case balanced
    case fast

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .deliberate: return "Deliberate"
        case .balanced: return "Balanced"
        case .fast: return "Fast"
        }
    }

    var previewDelayMs: Int {
        switch self {
        case .deliberate: return 400
        case .balanced: return 150
        case .fast: return 0
        }
    }
}

struct WireRect: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: w, height: h)
    }

    init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.w = Double(rect.size.width)
        self.h = Double(rect.size.height)
    }
}

struct ScreenGeometry: Codable {
    var width: Double
    var height: Double
    var scale: Double
}

struct WireEnvelope<T: Codable>: Codable {
    var type: String
    var epochId: Int
    var tsMs: Int64
    var payload: T

    enum CodingKeys: String, CodingKey {
        case type
        case epochId = "epoch_id"
        case tsMs = "ts_ms"
        case payload
    }
}

struct GenericEnvelope: Codable {
    var type: String
    var epochId: Int
    var tsMs: Int64?

    enum CodingKeys: String, CodingKey {
        case type
        case epochId = "epoch_id"
        case tsMs = "ts_ms"
    }
}

// MARK: - Outbound Payloads (Swift -> Brain)

struct SessionHelloPayload: Codable {
    var screen: ScreenGeometry
    var provider: String
    var mode: String
    var pacing: String
}

struct UserTextPayload: Codable {
    var text: String
}

struct UserInterruptPayload: Codable {
    var reason: String
}

struct UIConfigPayload: Codable {
    var provider: String
    var mode: String
    var pacing: String
    var micEnabled: Bool
    var screenEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case provider, mode, pacing
        case micEnabled = "mic_enabled"
        case screenEnabled = "screen_enabled"
    }
}

struct AXElementNode: Codable {
    var id: String
    var role: String
    var subrole: String?
    var title: String?
    var description: String?
    var value: String?
    var frame: WireRect
    var enabled: Bool
}

struct AXWindowSnapshot: Codable {
    var appName: String
    var bundleId: String
    var windowTitle: String
    var windowFrame: WireRect?
    var elements: [AXElementNode]

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case bundleId = "bundle_id"
        case windowTitle = "window_title"
        case windowFrame = "window_frame"
        case elements
    }
}

struct ActionResultPayload: Codable {
    var actionId: String
    var ok: Bool
    var error: String?

    enum CodingKeys: String, CodingKey {
        case actionId = "action_id"
        case ok
        case error
    }
}

struct ConfirmDecisionPayload: Codable {
    var confirmId: String
    var approved: Bool

    enum CodingKeys: String, CodingKey {
        case confirmId = "confirm_id"
        case approved
    }
}

// MARK: - Inbound Payloads (Brain -> Swift)

struct SessionReadyPayload: Codable {
    var provider: String
    var availableProviders: [String]
    var model: String

    enum CodingKeys: String, CodingKey {
        case provider
        case availableProviders = "available_providers"
        case model
    }
}

struct HudStatusPayload: Codable {
    var state: String
    var message: String?
    var transcript: String?
    var agentText: String?
    var latencyMs: Int?

    enum CodingKeys: String, CodingKey {
        case state
        case message
        case transcript
        case agentText = "agent_text"
        case latencyMs = "latency_ms"
    }
}

enum OverlayKind: String, Codable {
    case box
    case circle
    case arrow
    case cursor
    case ripple
    case badge
}

enum OverlayColor: String, Codable {
    case sky
    case amber
    case emerald
    case rose
}

struct OverlayItem: Codable, Identifiable, Equatable {
    var id: String
    var kind: OverlayKind
    var x: Double
    var y: Double
    var w: Double?
    var h: Double?
    var toX: Double?
    var toY: Double?
    var label: String?
    var color: OverlayColor?
    var ttlMs: Int?

    enum CodingKeys: String, CodingKey {
        case id, kind, x, y, w, h, label, color
        case toX = "to_x"
        case toY = "to_y"
        case ttlMs = "ttl_ms"
    }
}

struct OverlayDrawPayload: Codable {
    var items: [OverlayItem]
    var replace: Bool?
}

struct OverlayClearPayload: Codable {
    var ids: [String]?
}

struct ActionCommandPayload: Codable {
    var actionId: String
    var kind: String
    var x: Double?
    var y: Double?
    var toX: Double?
    var toY: Double?
    var dx: Double?
    var dy: Double?
    var text: String?
    var keys: [String]?
    var appName: String?
    var ms: Int?
    var previewMs: Int?

    enum CodingKeys: String, CodingKey {
        case kind, x, y, dx, dy, text, keys, ms
        case actionId = "action_id"
        case toX = "to_x"
        case toY = "to_y"
        case appName = "app_name"
        case previewMs = "preview_ms"
    }
}

struct ConfirmRequestPayload: Codable, Identifiable, Equatable {
    var confirmId: String
    var title: String
    var reason: String
    var risk: String
    var targetRect: WireRect?
    var actionSummary: String

    var id: String { confirmId }

    enum CodingKeys: String, CodingKey {
        case title, reason, risk
        case confirmId = "confirm_id"
        case targetRect = "target_rect"
        case actionSummary = "action_summary"
    }
}

struct CaptureHDRequestPayload: Codable {
    var requestId: String
    var roi: WireRect?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case roi
    }
}

struct HDFrameMetadata: Codable {
    var requestId: String
    var originX: Double
    var originY: Double
    var logicalW: Double
    var logicalH: Double

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case originX = "origin_x"
        case originY = "origin_y"
        case logicalW = "logical_w"
        case logicalH = "logical_h"
    }
}

// MARK: - Binary Framing (4-byte header: type, flags, epoch_id BE)

enum BinaryFrameType: UInt8 {
    case micPCM16 = 0x01
    case screenJPEG = 0x02
    case hdScreenJPEG = 0x03
    case agentPCM16 = 0x11
}

enum BinaryFraming {
    static func encode(type: BinaryFrameType, flags: UInt8 = 0, epochId: Int, payload: Data) -> Data {
        var data = Data(capacity: 4 + payload.count)
        let epochU16 = UInt16(truncatingIfNeeded: max(0, epochId))
        data.append(type.rawValue)
        data.append(flags)
        data.append(UInt8((epochU16 >> 8) & 0xFF))
        data.append(UInt8(epochU16 & 0xFF))
        data.append(payload)
        return data
    }

    static func decode(_ data: Data) -> (type: BinaryFrameType, flags: UInt8, epochId: Int, payload: Data)? {
        guard data.count >= 4, let frameType = BinaryFrameType(rawValue: data[0]) else {
            return nil
        }
        let flags = data[1]
        let epoch = (Int(data[2]) << 8) | Int(data[3])
        return (frameType, flags, epoch, data.subdata(in: 4..<data.count))
    }

    static func encodeHDFrame(metadata: HDFrameMetadata, jpegData: Data, epochId: Int) throws -> Data {
        let metaBytes = try JSONEncoder().encode(metadata)
        var payload = Data(capacity: 2 + metaBytes.count + jpegData.count)
        let len = UInt16(metaBytes.count)
        payload.append(UInt8((len >> 8) & 0xFF))
        payload.append(UInt8(len & 0xFF))
        payload.append(metaBytes)
        payload.append(jpegData)
        return encode(type: .hdScreenJPEG, epochId: epochId, payload: payload)
    }
}

func nowMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
}
