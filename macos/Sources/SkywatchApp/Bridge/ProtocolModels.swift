import Foundation
import CoreGraphics

// MARK: - Enums & Shared Geometry

enum AgentProvider: String, Codable, CaseIterable, Identifiable {
    case gemini
    case openai
    case ollama

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .gemini: return "Gemini"
        case .openai: return "OpenAI"
        case .ollama: return "Ollama (本地)"
        }
    }

    var shortName: String {
        switch self {
        case .gemini: return "Gemini"
        case .openai: return "OpenAI"
        case .ollama: return "Ollama"
        }
    }
}

enum AgentMode: String, Codable, CaseIterable, Identifiable {
    case guide
    case background
    case act

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .guide: return "引导"
        case .background: return "后台"
        case .act: return "操控"
        }
    }

    var nextMode: AgentMode {
        switch self {
        case .guide: return .background
        case .background: return .act
        case .act: return .guide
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
        case .deliberate: return 380
        case .balanced: return 140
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

struct ScreenGeometry: Codable, Equatable {
    var width: Double
    var height: Double
    var scale: Double
}

struct DisplayDescriptor: Codable, Equatable {
    var id: UInt32
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var scale: Double
    var isPrimary: Bool

    enum CodingKeys: String, CodingKey {
        case id, x, y, width, height, scale
        case isPrimary = "is_primary"
    }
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

struct EmptyPayload: Codable {}

// MARK: - Outbound Payloads (Swift -> Brain)

struct SessionHelloPayload: Codable {
    var screen: ScreenGeometry
    var displays: [DisplayDescriptor]
    var provider: String
    var mode: String
    var pacing: String
    var plannerEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case screen, displays, provider, mode, pacing
        case plannerEnabled = "planner_enabled"
    }
}

struct UserTextPayload: Codable {
    var text: String
    var usePlanner: Bool?

    enum CodingKeys: String, CodingKey {
        case text
        case usePlanner = "use_planner"
    }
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
    var plannerEnabled: Bool
    var liveVoiceEnabled: Bool?

    enum CodingKeys: String, CodingKey {
        case provider, mode, pacing
        case micEnabled = "mic_enabled"
        case screenEnabled = "screen_enabled"
        case plannerEnabled = "planner_enabled"
        case liveVoiceEnabled = "live_voice_enabled"
    }
}

struct SettingsUpdatePayload: Codable {
    var geminiApiKey: String?
    var openaiApiKey: String?
    var defaultProvider: String?
    var geminiLiveModel: String?
    var geminiVisionModel: String?
    var openaiRealtimeModel: String?
    var openaiVisionModel: String?
    var ollamaBaseUrl: String?
    var ollamaModel: String?
    var sttMode: String?
    var whisperLocalUrl: String?
    var plannerEnabled: Bool?
    var requireAppAuth: Bool?
    var privacyBlockedApps: [String]?

    enum CodingKeys: String, CodingKey {
        case geminiApiKey = "gemini_api_key"
        case openaiApiKey = "openai_api_key"
        case defaultProvider = "default_provider"
        case geminiLiveModel = "gemini_live_model"
        case geminiVisionModel = "gemini_vision_model"
        case openaiRealtimeModel = "openai_realtime_model"
        case openaiVisionModel = "openai_vision_model"
        case ollamaBaseUrl = "ollama_base_url"
        case ollamaModel = "ollama_model"
        case sttMode = "stt_mode"
        case whisperLocalUrl = "whisper_local_url"
        case plannerEnabled = "planner_enabled"
        case requireAppAuth = "require_app_auth"
        case privacyBlockedApps = "privacy_blocked_apps"
    }
}

struct AXElementNode: Codable, Equatable {
    var id: String
    var num: Int?
    var role: String
    var subrole: String?
    var title: String?
    var description: String?
    var value: String?
    var ancestor: String?
    var frame: WireRect
    var enabled: Bool
}

struct AXWindowSnapshot: Codable, Equatable {
    var appName: String
    var bundleId: String
    var pid: Int32?
    var windowTitle: String
    var windowFrame: WireRect?
    var elements: [AXElementNode]

    enum CodingKeys: String, CodingKey {
        case appName = "app_name"
        case bundleId = "bundle_id"
        case pid
        case windowTitle = "window_title"
        case windowFrame = "window_frame"
        case elements
    }
}

struct ActionResultPayload: Codable {
    var actionId: String
    var ok: Bool
    var error: String?
    var uiChanged: Bool?
    var output: String?
    var postAx: AXWindowSnapshot?

    enum CodingKeys: String, CodingKey {
        case ok, error, output
        case actionId = "action_id"
        case uiChanged = "ui_changed"
        case postAx = "post_ax"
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

struct AppAuthDecisionPayload: Codable {
    var authId: String
    var decision: String // allow_once | always_allow | guide_only | deny

    enum CodingKeys: String, CodingKey {
        case authId = "auth_id"
        case decision
    }
}

struct AppAuthUpdatePayload: Codable {
    var bundleId: String
    var appName: String?
    var decision: String // always_allow | guide_only | remove

    enum CodingKeys: String, CodingKey {
        case bundleId = "bundle_id"
        case appName = "app_name"
        case decision
    }
}

struct AppPermissionEntry: Codable, Identifiable, Equatable {
    var bundleId: String
    var appName: String
    var decision: String
    var updatedAt: Int?

    var id: String { bundleId }

    enum CodingKeys: String, CodingKey {
        case bundleId = "bundle_id"
        case appName = "app_name"
        case decision
        case updatedAt = "updated_at"
    }
}

struct ModeSyncPayload: Codable {
    var mode: String
}

// MARK: - Inbound Payloads (Brain -> Swift)

struct SessionReadyPayload: Codable {
    var provider: String
    var availableProviders: [String]
    var model: String
    var hasGeminiKey: Bool?
    var hasOpenaiKey: Bool?
    var plannerEnabled: Bool?

    enum CodingKeys: String, CodingKey {
        case provider, model
        case availableProviders = "available_providers"
        case hasGeminiKey = "has_gemini_key"
        case hasOpenaiKey = "has_openai_key"
        case plannerEnabled = "planner_enabled"
    }
}

struct SettingsStatePayload: Codable {
    var hasGeminiKey: Bool
    var hasOpenaiKey: Bool
    var geminiKeyHint: String
    var openaiKeyHint: String
    var defaultProvider: String
    var geminiLiveModel: String
    var geminiVisionModel: String
    var openaiRealtimeModel: String
    var openaiVisionModel: String
    var ollamaBaseUrl: String?
    var ollamaModel: String?
    var sttMode: String?
    var whisperLocalUrl: String?
    var plannerEnabled: Bool
    var requireAppAuth: Bool?
    var privacyBlockedApps: [String]
    var appPermissions: [AppPermissionEntry]?
    var auditLogPath: String

    enum CodingKeys: String, CodingKey {
        case hasGeminiKey = "has_gemini_key"
        case hasOpenaiKey = "has_openai_key"
        case geminiKeyHint = "gemini_key_hint"
        case openaiKeyHint = "openai_key_hint"
        case defaultProvider = "default_provider"
        case geminiLiveModel = "gemini_live_model"
        case geminiVisionModel = "gemini_vision_model"
        case openaiRealtimeModel = "openai_realtime_model"
        case openaiVisionModel = "openai_vision_model"
        case ollamaBaseUrl = "ollama_base_url"
        case ollamaModel = "ollama_model"
        case sttMode = "stt_mode"
        case whisperLocalUrl = "whisper_local_url"
        case plannerEnabled = "planner_enabled"
        case requireAppAuth = "require_app_auth"
        case privacyBlockedApps = "privacy_blocked_apps"
        case appPermissions = "app_permissions"
        case auditLogPath = "audit_log_path"
    }
}

struct SessionMetrics: Codable, Equatable {
    var axHits: Int
    var somHits: Int
    var visionHits: Int
    var framesSent: Int
    var actionsOk: Int

    enum CodingKeys: String, CodingKey {
        case axHits = "ax_hits"
        case somHits = "som_hits"
        case visionHits = "vision_hits"
        case framesSent = "frames_sent"
        case actionsOk = "actions_ok"
    }
}

struct HudStatusPayload: Codable {
    var state: String
    var message: String?
    var transcript: String?
    var agentText: String?
    var latencyMs: Int?
    var metrics: SessionMetrics?

    enum CodingKeys: String, CodingKey {
        case state, message, transcript, metrics
        case agentText = "agent_text"
        case latencyMs = "latency_ms"
    }
}

struct PlanStepItem: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var status: String // pending | in_progress | done | failed | skipped
    var detail: String?
    var source: String?
}

struct PlanUpdatePayload: Codable, Equatable {
    var planId: String
    var goal: String
    var status: String // running | done | failed | cancelled
    var steps: [PlanStepItem]

    enum CodingKeys: String, CodingKey {
        case goal, status, steps
        case planId = "plan_id"
    }
}

struct ActivityEventPayload: Codable, Identifiable, Equatable {
    var id: String
    var tsMs: Int64
    var role: String // user | agent | tool | safety | system
    var title: String
    var detail: String?
    var badge: String?

    enum CodingKeys: String, CodingKey {
        case id, role, title, detail, badge
        case tsMs = "ts_ms"
    }
}

enum OverlayKind: String, Codable {
    case box
    case circle
    case arrow
    case cursor
    case ripple
    case badge
    case spotlight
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
    var stepNumber: Int?
    var color: OverlayColor?
    var ttlMs: Int?

    enum CodingKeys: String, CodingKey {
        case id, kind, x, y, w, h, label, color
        case toX = "to_x"
        case toY = "to_y"
        case stepNumber = "step_number"
        case ttlMs = "ttl_ms"
    }
}

struct OverlayDrawPayload: Codable {
    var items: [OverlayItem]
    var replace: Bool?
    var edgeState: String?

    enum CodingKeys: String, CodingKey {
        case items, replace
        case edgeState = "edge_state"
    }
}

struct OverlayClearPayload: Codable {
    var ids: [String]?
}

struct ActionCommandPayload: Codable {
    var actionId: String
    var kind: String
    var elementNum: Int?
    var x: Double?
    var y: Double?
    var toX: Double?
    var toY: Double?
    var dx: Double?
    var dy: Double?
    var text: String?
    var keys: [String]?
    var appName: String?
    var url: String?
    var script: String?
    var ms: Int?
    var previewMs: Int?
    var verifyAfter: Bool?
    var executionMode: String?
    var targetPid: Int32?

    enum CodingKeys: String, CodingKey {
        case kind, x, y, dx, dy, text, keys, url, script, ms
        case actionId = "action_id"
        case elementNum = "element_num"
        case toX = "to_x"
        case toY = "to_y"
        case appName = "app_name"
        case previewMs = "preview_ms"
        case verifyAfter = "verify_after"
        case executionMode = "execution_mode"
        case targetPid = "target_pid"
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

struct AppAuthRequestPayload: Codable, Identifiable, Equatable {
    var authId: String
    var bundleId: String
    var appName: String
    var actionSummary: String
    var targetRect: WireRect?

    var id: String { authId }

    enum CodingKeys: String, CodingKey {
        case authId = "auth_id"
        case bundleId = "bundle_id"
        case appName = "app_name"
        case actionSummary = "action_summary"
        case targetRect = "target_rect"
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
    case pttWAV = 0x04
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
