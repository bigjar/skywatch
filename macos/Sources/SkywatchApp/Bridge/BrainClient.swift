import Foundation

final class BrainClient: NSObject, URLSessionWebSocketDelegate {
    private let host: String
    private let port: Int
    private let token: String

    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var isStopped = false
    private var reconnectAttempt = 0
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    var onConnect: (() -> Void)?
    var onDisconnect: ((Error?) -> Void)?
    var onTextMessage: ((String) -> Void)?
    var onBinaryFrame: ((BinaryFrameType, UInt8, Int, Data) -> Void)?

    init(host: String = "127.0.0.1", port: Int, token: String) {
        self.host = host
        self.port = port
        self.token = token
        super.init()
    }

    func start() {
        isStopped = false
        connect()
    }

    func stop() {
        isStopped = true
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
    }

    private func connect() {
        guard !isStopped else { return }
        var components = URLComponents()
        components.scheme = "ws"
        components.host = host
        components.port = port
        components.path = "/ws"
        if !token.isEmpty {
            components.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        guard let url = components.url else { return }

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        let sess = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = sess
        let wsTask = sess.webSocketTask(with: url)
        wsTask.maximumMessageSize = 16 * 1024 * 1024
        self.task = wsTask
        wsTask.resume()
        receiveLoop(for: wsTask)
    }

    private func scheduleReconnect() {
        guard !isStopped else { return }
        reconnectAttempt += 1
        let delay = min(5.0, 0.5 * Double(reconnectAttempt))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.connect()
        }
    }

    private func receiveLoop(for wsTask: URLSessionWebSocketTask) {
        wsTask.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.onTextMessage?(text)
                case .data(let data):
                    if let decoded = BinaryFraming.decode(data) {
                        self.onBinaryFrame?(decoded.type, decoded.flags, decoded.epochId, decoded.payload)
                    }
                @unknown default:
                    break
                }
                self.receiveLoop(for: wsTask)
            case .failure(let error):
                self.onDisconnect?(error)
                self.scheduleReconnect()
            }
        }
    }

    func sendEnvelope<T: Codable>(type: String, epochId: Int, payload: T) {
        guard let task else { return }
        let env = WireEnvelope(type: type, epochId: epochId, tsMs: nowMs(), payload: payload)
        guard let data = try? encoder.encode(env), let text = String(data: data, encoding: .utf8) else {
            return
        }
        task.send(.string(text)) { error in
            if let error {
                NSLog("[Skywatch][WS] send text failed: \(error.localizedDescription)")
            }
        }
    }

    func sendBinary(_ data: Data) {
        guard let task else { return }
        task.send(.data(data)) { error in
            if let error {
                NSLog("[Skywatch][WS] send binary failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        reconnectAttempt = 0
        onConnect?()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        onDisconnect?(nil)
        scheduleReconnect()
    }
}

final class BrainProcessManager {
    private var process: Process?

    func startIfNeeded(port: Int, token: String) {
        if ProcessInfo.processInfo.environment["SKYWATCH_MANAGED_BRAIN"] == "0" {
            return
        }

        // Locate brain directory relative to repo root or current working directory
        let candidates = [
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("brain"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).deletingLastPathComponent().appendingPathComponent("brain"),
            Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("brain")
        ]

        guard let brainDir = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("pyproject.toml").path) }) else {
            NSLog("[Skywatch] Brain directory not found automatically; expecting external brain on port \(port)")
            return
        }

        let proc = Process()
        proc.currentDirectoryURL = brainDir
        let uvPaths = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/uv").path,
            "/opt/homebrew/bin/uv",
            "/usr/local/bin/uv"
        ]
        if let uv = uvPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            proc.executableURL = URL(fileURLWithPath: uv)
            proc.arguments = ["run", "skywatch-brain"]
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["python3", "-m", "skywatch_brain.main"]
        }

        var env = ProcessInfo.processInfo.environment
        env["SKYWATCH_PORT"] = String(port)
        env["SKYWATCH_TOKEN"] = token
        proc.environment = env

        do {
            try proc.run()
            self.process = proc
            NSLog("[Skywatch] Started managed Python Brain (pid=\(proc.processIdentifier))")
        } catch {
            NSLog("[Skywatch] Failed to launch Python Brain: \(error.localizedDescription)")
        }
    }

    func stop() {
        process?.terminate()
        process = nil
    }
}
