//
//  BoardSTTClient.swift
//  Pindrop
//
//  Created on 2026-12-18.
//

import Foundation

/// Where a transcription actually ran. Surfaced in logs and the Models settings card.
enum TranscriptionExecutionLocation: String, Sendable, Equatable {
    /// The home board (BC-250) Whisper server.
    case board
    /// The on-device engine (WhisperKit / Parakeet / Apple Speech).
    case local

    var logLabel: String {
        switch self {
        case .board: return "board (BC-250)"
        case .local: return "local"
        }
    }
}

/// User-facing configuration for the home board speech-to-text server.
struct BoardSTTConfiguration: Equatable, Sendable {
    /// Permanent Tailscale address of the board (BC-250). The board moved from the wired
    /// LAN to Wi-Fi, so its router-assigned IP changes; the Tailscale address never does.
    static let defaultHost = "100.113.175.6"
    /// The pre-Tailscale LAN default. A stored address still equal to it was never
    /// customized by the user — see `migratingLegacyAddress`.
    static let legacyDefaultHost = "192.168.50.4"
    static let defaultPort = 8177
    static let disabled = BoardSTTConfiguration(isEnabled: false, address: defaultHost)

    var isEnabled: Bool
    var address: String

    /// Base URL of the STT server, or nil when the address can't be parsed.
    var baseURL: URL? { Self.baseURL(from: address) }

    /// True when the board should be tried before the local engine.
    var isActive: Bool { isEnabled && baseURL != nil }

    /// Accepts `100.113.175.6`, `100.113.175.6:8177`, `board.local`, or a full
    /// `http://host:port` URL. Bare hosts get `http://` and the default STT port.
    static func baseURL(from address: String) -> URL? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else {
            return nil
        }

        if components.port == nil {
            components.port = defaultPort
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Moves a stored address that still equals the pre-Tailscale LAN default to the current
    /// default. Any other value — including a legacy-shaped host with a port — is the user's
    /// own input and is returned untouched. Applied once at app start.
    static func migratingLegacyAddress(_ address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == legacyDefaultHost ? defaultHost : address
    }

    /// True for hosts macOS's Local Network privacy can gate: loopback, link-local,
    /// RFC 1918 addresses, mDNS-style names, and bare hostnames resolved on the LAN.
    /// The board's Tailscale range (`100.64.0.0/10`) is deliberately not "local network":
    /// the Local Network permission never applies to it, so a failure there must not be
    /// reported as a Local Network denial.
    static func isLocalNetworkHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        if normalized == "localhost"
            || normalized.hasSuffix(".local")
            || normalized.hasSuffix(".home.arpa")
            || normalized.hasSuffix(".internal")
        {
            return true
        }
        // A bare single-label name (e.g. `board`) resolves through the LAN search domain.
        if !normalized.contains("."), !normalized.contains(":") { return true }
        if normalized.contains(":") {  // IPv6 literal: ULA fc00::/7 and link-local fe80::/10.
            if normalized == "::1" { return true }
            guard let firstGroup = normalized.split(separator: ":").first,
                  let value = UInt16(firstGroup, radix: 16)
            else { return false }
            return (value & 0xfe00) == 0xfc00 || (value & 0xffc0) == 0xfe80
        }
        // IPv4 literal: loopback, RFC 1918, link-local. Tailscale's 100.64.0.0/10 is not.
        let octets = normalized.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (octets[0], octets[1]) {
        case (127, _), (10, _): return true
        case (169, 254), (192, 168): return true
        case (172, 16...31): return true
        default: return false
        }
    }
}

enum BoardSTTError: Error, LocalizedError, Equatable {
    case invalidAddress
    case serviceUnavailable
    case httpStatus(Int)
    case invalidResponse
    case timedOut
    case connectionFailed(String)
    /// macOS Local Network privacy blocks this app from reaching LAN hosts. Never applies
    /// to the Tailscale board address — see `isLocalNetworkHost`.
    case localNetworkDenied

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Board address is invalid"
        case .serviceUnavailable:
            return "Board speech service is unavailable (HTTP 503)"
        case .httpStatus(let code):
            return "Board speech service returned HTTP \(code)"
        case .invalidResponse:
            return "Board speech service returned an unexpected response"
        case .timedOut:
            return "Board speech service timed out"
        case .connectionFailed(let reason):
            return "Board connection failed: \(reason)"
        case .localNetworkDenied:
            return "macOS blocks local network access for Pindrop (System Settings → Privacy & Security → Local Network)"
        }
    }
}

enum BoardHealthStatus: Equatable, Sendable {
    case available
    case unavailable(String)
    /// The board may be fine, but macOS denies this app local network access
    /// (LAN board addresses only).
    case localNetworkDenied

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// HTTP client for the board STT contract:
///
/// - `GET /health` → 200 `{"status":"ok"}` when the model is ready; 503 or a refused
///   connection while the service is stopped (GPU jobs, games) or the Mac is away from home.
/// - `POST /v1/audio/transcriptions` (OpenAI-compatible multipart): `file` = 16 kHz mono
///   WAV, `language`, `response_format=json` → `{"text": "..."}`.
///
/// Health results are cached for `healthCacheTTL` so a dictation never waits on more than
/// one ~300 ms probe.
///
/// Cold start: the board starts Whisper on demand after idle, so the first `/health` can take
/// several seconds. The 300 ms decision still says "unavailable" (that dictation goes local),
/// but the request keeps running for up to `healthWarmup` and its late answer refreshes the
/// cache, so the board is picked up as soon as it is warm instead of 30 s later.
@MainActor
final class BoardSTTClient {
    struct Timeouts: Sendable {
        var health: TimeInterval = 0.3
        var healthWarmup: TimeInterval = 10
        var transcriptionBase: TimeInterval = 8
        var transcriptionPerAudioSecond: TimeInterval = 0.5

        func transcription(forAudioDuration duration: TimeInterval) -> TimeInterval {
            transcriptionBase + max(0, duration) * transcriptionPerAudioSecond
        }
    }

    static let transcriptionPath = "v1/audio/transcriptions"
    static let healthPath = "health"

    private struct CachedHealth {
        let baseURL: URL
        let status: BoardHealthStatus
        let checkedAt: Date
        /// Probe that produced this entry. A slow probe's late answer may only replace the
        /// entry it created, never a newer probe or a `markUnavailable` failure.
        let probeID: UInt64?
    }

    private let session: URLSession
    private let timeouts: Timeouts
    private let healthCacheTTL: TimeInterval
    private let now: () -> Date
    private var cachedHealth: CachedHealth?
    private var inFlightHealth: (baseURL: URL, task: Task<BoardHealthStatus, Never>)?
    private var lastProbeID: UInt64 = 0

    init(
        session: URLSession = BoardSTTClient.makeDefaultSession(),
        timeouts: Timeouts = Timeouts(),
        healthCacheTTL: TimeInterval = 30,
        now: @escaping () -> Date = Date.init
    ) {
        self.session = session
        self.timeouts = timeouts
        self.healthCacheTTL = healthCacheTTL
        self.now = now
    }

    nonisolated static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    // MARK: - Health

    /// Returns the board's health, using the cached result when it is younger than the TTL.
    /// Concurrent callers share one in-flight probe.
    func health(baseURL: URL, forceRefresh: Bool = false) async -> BoardHealthStatus {
        if !forceRefresh, let cachedHealth, cachedHealth.baseURL == baseURL,
           now().timeIntervalSince(cachedHealth.checkedAt) < healthCacheTTL {
            return cachedHealth.status
        }

        if let inFlightHealth, inFlightHealth.baseURL == baseURL {
            return await inFlightHealth.task.value
        }

        lastProbeID &+= 1
        let probeID = lastProbeID
        let task = Task { await self.probeHealth(baseURL: baseURL, probeID: probeID) }
        inFlightHealth = (baseURL, task)
        let status = await task.value
        if inFlightHealth?.baseURL == baseURL {
            inFlightHealth = nil
        }
        return status
    }

    /// Records a mid-request failure so the next recordings go local until the cache expires.
    func markUnavailable(baseURL: URL, reason: String) {
        cachedHealth = CachedHealth(baseURL: baseURL, status: .unavailable(reason), checkedAt: now(), probeID: nil)
    }

    func invalidateHealthCache() {
        cachedHealth = nil
    }

    /// Decides within `timeouts.health`; a slower answer is stored later (see type docs).
    /// The probe writes the cache itself, before resuming the caller, so a late answer can
    /// never be overwritten by its own "no answer yet" entry.
    private func probeHealth(baseURL: URL, probeID: UInt64) async -> BoardHealthStatus {
        let decision = HealthDecision()
        let started = now()
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                let status = await self.fetchHealth(baseURL: baseURL)
                if decision.claim() {
                    self.storeHealth(status, baseURL: baseURL, probeID: probeID)
                    continuation.resume(returning: status)
                } else if self.cachedHealth?.probeID == probeID {
                    self.storeHealth(status, baseURL: baseURL, probeID: probeID)
                    Log.transcription.info(
                        "Board health answered after \(String(format: "%.2f", self.now().timeIntervalSince(started)))s (cold start): \(String(describing: status))"
                    )
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(self.timeouts.health * 1_000_000_000))
                if decision.claim() {
                    let pending = BoardHealthStatus.unavailable(
                        "no answer within \(Int(self.timeouts.health * 1000)) ms"
                    )
                    self.storeHealth(pending, baseURL: baseURL, probeID: probeID)
                    continuation.resume(returning: pending)
                }
            }
        }
    }

    private func storeHealth(_ status: BoardHealthStatus, baseURL: URL, probeID: UInt64) {
        cachedHealth = CachedHealth(baseURL: baseURL, status: status, checkedAt: now(), probeID: probeID)
    }

    private func fetchHealth(baseURL: URL) async -> BoardHealthStatus {
        var request = URLRequest(url: baseURL.appendingPathComponent(Self.healthPath))
        request.httpMethod = "GET"
        request.timeoutInterval = max(timeouts.health, timeouts.healthWarmup)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .unavailable("non-HTTP response")
            }
            guard http.statusCode == 200 else {
                return .unavailable("HTTP \(http.statusCode)")
            }
            if let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let status = payload["status"] as? String,
               status.lowercased() != "ok" {
                return .unavailable("status=\(status)")
            }
            return .available
        } catch {
            let mapped = Self.mapTransportError(error)
            return mapped == .localNetworkDenied ? .localNetworkDenied : .unavailable(mapped.localizedDescription)
        }
    }

    // MARK: - Transcription

    /// Sends 16 kHz mono Float32 PCM to the board and returns the recognized text.
    func transcribe(audioData: Data, baseURL: URL, languageCode: String?) async throws -> String {
        let wav = BoardAudioEncoding.wavData(fromFloat32PCM: audioData, sampleRate: 16_000)
        let duration = Double(audioData.count / MemoryLayout<Float>.size) / 16_000
        let boundary = "pindrop-\(UUID().uuidString)"

        var fields: [(String, String)] = [("response_format", "json")]
        if let languageCode, !languageCode.isEmpty {
            fields.insert(("language", languageCode), at: 0)
        }

        var request = URLRequest(url: baseURL.appendingPathComponent(Self.transcriptionPath))
        request.httpMethod = "POST"
        request.timeoutInterval = timeouts.transcription(forAudioDuration: duration)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body = BoardAudioEncoding.multipartBody(
            boundary: boundary,
            fields: fields,
            fileField: "file",
            fileName: "audio.wav",
            fileContentType: "audio/wav",
            fileData: wav
        )

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: body)
        } catch {
            throw Self.mapTransportError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw BoardSTTError.invalidResponse
        }
        switch http.statusCode {
        case 200..<300:
            break
        case 503:
            throw BoardSTTError.serviceUnavailable
        default:
            throw BoardSTTError.httpStatus(http.statusCode)
        }

        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = payload["text"] as? String
        else {
            throw BoardSTTError.invalidResponse
        }
        return Self.collapsingWhitespace(text)
    }

    /// The board joins Whisper segments with newlines ("…для боблика\n і чіпи"). Dictation
    /// must not type a Return mid-sentence, so all whitespace runs become single spaces.
    nonisolated static func collapsingWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    nonisolated static func mapTransportError(_ error: Error) -> BoardSTTError {
        if let boardError = error as? BoardSTTError {
            return boardError
        }
        guard let urlError = error as? URLError else {
            return .connectionFailed(error.localizedDescription)
        }
        switch urlError.code {
        case .timedOut:
            return .timedOut
        case .notConnectedToInternet
        where isLocalNetworkDenied(urlError) && localNetworkAdviceApplies(to: urlError):
            return .localNetworkDenied
        default:
            return .connectionFailed("URLError \(urlError.code.rawValue)")
        }
    }
}

/// Network.framework reports the privacy denial only in the underlying path description
/// ("unsatisfied (Local network prohibited)") of an otherwise generic -1009 error.
private func isLocalNetworkDenied(_ error: URLError) -> Bool {
    String(describing: (error as NSError).userInfo).localizedCaseInsensitiveContains("local network prohibited")
}

/// The Local Network advice only fits LAN targets (see `BoardSTTConfiguration.isLocalNetworkHost`).
/// A "Local network prohibited" report against the board's Tailscale address is surfaced as a
/// plain connection failure — that permission never applies there, so the app must not tell the
/// user to enable it. When the failing URL is unknown, keep the legacy classification.
private func localNetworkAdviceApplies(to error: URLError) -> Bool {
    guard let failingURL = (error as NSError).userInfo[NSURLErrorFailingURLStringErrorKey] as? String,
          let host = URL(string: failingURL)?.host
    else { return true }
    return BoardSTTConfiguration.isLocalNetworkHost(host)
}

/// First-come latch for the health probe race (network answer vs. decision deadline).
@MainActor
private final class HealthDecision {
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

/// Encoding helpers for the board upload: Float32 PCM → 16-bit WAV, multipart/form-data.
enum BoardAudioEncoding {
    static func wavData(fromFloat32PCM pcm: Data, sampleRate: Int) -> Data {
        let sampleCount = pcm.count / MemoryLayout<Float>.size
        var samples = [Int16](repeating: 0, count: sampleCount)
        pcm.withUnsafeBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            for index in 0..<sampleCount {
                let clamped = max(-1, min(1, floats[index]))
                samples[index] = Int16(clamped * Float(Int16.max)).littleEndian
            }
        }

        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(sampleCount * MemoryLayout<Int16>.size)

        var wav = Data()
        wav.reserveCapacity(44 + Int(dataSize))
        wav.append(contentsOf: Array("RIFF".utf8))
        wav.appendLittleEndian(UInt32(36) + dataSize)
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8))
        wav.appendLittleEndian(UInt32(16))
        wav.appendLittleEndian(UInt16(1))  // PCM
        wav.appendLittleEndian(channels)
        wav.appendLittleEndian(UInt32(sampleRate))
        wav.appendLittleEndian(byteRate)
        wav.appendLittleEndian(blockAlign)
        wav.appendLittleEndian(bitsPerSample)
        wav.append(contentsOf: Array("data".utf8))
        wav.appendLittleEndian(dataSize)
        samples.withUnsafeBytes { wav.append(contentsOf: $0) }
        return wav
    }

    static func multipartBody(
        boundary: String,
        fields: [(String, String)],
        fileField: String,
        fileName: String,
        fileContentType: String,
        fileData: Data
    ) -> Data {
        var body = Data()
        func append(_ string: String) {
            body.append(contentsOf: Array(string.utf8))
        }

        for (name, value) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(value)\r\n")
        }

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(fileName)\"\r\n")
        append("Content-Type: \(fileContentType)\r\n\r\n")
        body.append(fileData)
        append("\r\n--\(boundary)--\r\n")
        return body
    }
}

private extension Data {
    mutating func appendLittleEndian(_ value: UInt16) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt32) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
