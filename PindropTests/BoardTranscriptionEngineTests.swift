//
//  BoardTranscriptionEngineTests.swift
//  PindropTests
//
//  Created on 2026-12-18.
//

import AVFoundation
import Foundation
import Testing
@testable import Pindrop

/// Contract tests for the home board (BC-250) STT engine against a real HTTP server on
/// 127.0.0.1 that imitates the board: 200, 503, timeouts, and connections dropped mid-request.
@MainActor
@Suite(.serialized)
struct BoardTranscriptionEngineTests {
    private static let healthPath = "/health"
    private static let transcriptionPath = "/v1/audio/transcriptions"
    private static let healthyBody = #"{"status":"ok"}"#

    // MARK: - Configuration

    @Test func baseURLNormalizesBareHostsAndPorts() {
        #expect(BoardSTTConfiguration.baseURL(from: "100.113.175.6")?.absoluteString == "http://100.113.175.6:8177")
        #expect(BoardSTTConfiguration.baseURL(from: "  192.168.50.4:9000 ")?.absoluteString == "http://192.168.50.4:9000")
        #expect(BoardSTTConfiguration.baseURL(from: "http://board.local")?.absoluteString == "http://board.local:8177")
        #expect(BoardSTTConfiguration.baseURL(from: "https://board.local:8443/ignored?x=1")?.absoluteString == "https://board.local:8443")
        #expect(BoardSTTConfiguration.baseURL(from: "") == nil)
        #expect(BoardSTTConfiguration.baseURL(from: "ftp://board.local") == nil)
    }

    @Test func configurationIsActiveOnlyWhenEnabledWithValidAddress() {
        #expect(BoardSTTConfiguration(isEnabled: true, address: "100.113.175.6").isActive)
        #expect(!BoardSTTConfiguration(isEnabled: false, address: "100.113.175.6").isActive)
        #expect(!BoardSTTConfiguration(isEnabled: true, address: " ").isActive)
        #expect(!BoardSTTConfiguration.disabled.isActive)
    }

    @Test func legacyLANDefaultMigratesToTheTailscaleAddress() {
        #expect(BoardSTTConfiguration.defaultHost == "100.113.175.6")
        #expect(BoardSTTConfiguration.legacyDefaultHost == "192.168.50.4")

        // A stored value that still equals the old default was never customized.
        #expect(BoardSTTConfiguration.migratingLegacyAddress("192.168.50.4") == "100.113.175.6")
        #expect(BoardSTTConfiguration.migratingLegacyAddress(" 192.168.50.4 ") == "100.113.175.6")

        // Anything else is the user's own input and stays untouched.
        #expect(BoardSTTConfiguration.migratingLegacyAddress("100.113.175.6") == "100.113.175.6")
        #expect(BoardSTTConfiguration.migratingLegacyAddress("192.168.50.4:9000") == "192.168.50.4:9000")
        #expect(BoardSTTConfiguration.migratingLegacyAddress("board.local") == "board.local")
    }

    @Test func localNetworkAdviceOnlyAppliesToLANHosts() {
        #expect(BoardSTTConfiguration.isLocalNetworkHost("192.168.50.4"))
        #expect(BoardSTTConfiguration.isLocalNetworkHost("10.0.0.7"))
        #expect(BoardSTTConfiguration.isLocalNetworkHost("172.16.4.2"))
        #expect(BoardSTTConfiguration.isLocalNetworkHost("127.0.0.1"))
        #expect(BoardSTTConfiguration.isLocalNetworkHost("board.local"))
        #expect(BoardSTTConfiguration.isLocalNetworkHost("board"))
        #expect(BoardSTTConfiguration.isLocalNetworkHost("fe80::1a:2b"))
        #expect(BoardSTTConfiguration.isLocalNetworkHost("fd00::5"))

        // The board's Tailscale range is not a LAN peer: the Local Network permission
        // never applies to it, so the app must not advise enabling it.
        #expect(!BoardSTTConfiguration.isLocalNetworkHost("100.113.175.6"))
        #expect(!BoardSTTConfiguration.isLocalNetworkHost("example.com"))
        #expect(!BoardSTTConfiguration.isLocalNetworkHost("8.8.8.8"))
    }

    @Test func wavEncodingWrites16kMono16BitPCM() throws {
        let pcm = floatData([0, 0.5, -0.5, 2.0, -2.0])
        let wav = BoardAudioEncoding.wavData(fromFloat32PCM: pcm, sampleRate: 16_000)

        #expect(wav.count == 44 + 5 * 2)
        #expect(String(decoding: wav[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<12], as: UTF8.self) == "WAVE")
        #expect(readUInt16(wav, at: 20) == 1)       // PCM
        #expect(readUInt16(wav, at: 22) == 1)       // mono
        #expect(readUInt32(wav, at: 24) == 16_000)  // sample rate
        #expect(readUInt16(wav, at: 34) == 16)      // bits per sample
        #expect(readUInt32(wav, at: 40) == 10)      // data size
        #expect(Int16(bitPattern: readUInt16(wav, at: 46)) == Int16(0.5 * Float(Int16.max)))
        #expect(Int16(bitPattern: readUInt16(wav, at: 50)) == Int16.max)    // clamped
        #expect(Int16(bitPattern: readUInt16(wav, at: 52)) == -Int16.max)   // clamped
    }

    @Test func localNetworkPrivacyDenialIsRecognized() {
        // Shape observed live on macOS when the app lacks Local Network permission. With no
        // failing URL to inspect, the denial keeps its legacy classification.
        let underlying = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: -1009,
            userInfo: ["_NSURLErrorNWPathKey": "unsatisfied (Local network prohibited), interface: en0[802.11], ipv4, uses wifi"]
        )
        let denied = URLError(.notConnectedToInternet, userInfo: [NSUnderlyingErrorKey: underlying])
        let offline = URLError(.notConnectedToInternet)

        #expect(BoardSTTClient.mapTransportError(denied) == .localNetworkDenied)
        #expect(BoardSTTClient.mapTransportError(offline) == .connectionFailed("URLError -1009"))
    }

    @Test func tailscaleHostDoesNotGetTheLocalNetworkAdvice() {
        // The same denial shape, carried by a request to the board's Tailscale address,
        // is a plain connection failure: the Local Network permission never applies there.
        let underlying = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: -1009,
            userInfo: ["_NSURLErrorNWPathKey": "unsatisfied (Local network prohibited), interface: utun8, ipv4"]
        )
        func denial(failingURL: String) -> URLError {
            URLError(
                .notConnectedToInternet,
                userInfo: [
                    NSUnderlyingErrorKey: underlying,
                    NSURLErrorFailingURLStringErrorKey: failingURL,
                ]
            )
        }

        #expect(
            BoardSTTClient.mapTransportError(denial(failingURL: "http://100.113.175.6:8177/health"))
                == .connectionFailed("URLError -1009")
        )
        #expect(
            BoardSTTClient.mapTransportError(denial(failingURL: "http://192.168.50.4:8177/health"))
                == .localNetworkDenied
        )
    }

    // MARK: - Health

    @Test func healthIsAvailableOn200() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)

        let status = await BoardSTTClient().health(baseURL: server.baseURL)

        #expect(status == .available)
    }

    @Test func healthIsUnavailableOn503() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 503, body: #"{"status":"stopped"}"#), method: "GET", path: Self.healthPath)

        let status = await BoardSTTClient().health(baseURL: server.baseURL)

        #expect(!status.isAvailable)
    }

    @Test func healthIsUnavailableWhenStatusIsNotOK() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: #"{"status":"loading"}"#), method: "GET", path: Self.healthPath)

        let status = await BoardSTTClient().health(baseURL: server.baseURL)

        #expect(!status.isAvailable)
    }

    @Test func healthIsUnavailableWhenConnectionIsRefused() async throws {
        let server = try await makeServer()
        let baseURL = server.baseURL
        server.stop()

        let status = await BoardSTTClient().health(baseURL: baseURL)

        #expect(!status.isAvailable)
    }

    @Test func healthTimesOutQuicklyWhenBoardHangs() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.hang, method: "GET", path: Self.healthPath)

        let started = Date()
        let status = await BoardSTTClient().health(baseURL: server.baseURL)

        #expect(!status.isAvailable)
        #expect(Date().timeIntervalSince(started) < 2.0, "Health probe must give up after ~300 ms")
    }

    @Test func healthResultIsCachedForTTL() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        let clock = TestClock()
        let sut = BoardSTTClient(healthCacheTTL: 30, now: { clock.now })

        #expect(await sut.health(baseURL: server.baseURL) == .available)

        server.setBehavior(.respond(status: 503, body: "{}"), method: "GET", path: Self.healthPath)
        clock.advance(by: 29)
        #expect(await sut.health(baseURL: server.baseURL) == .available, "Cached result within TTL")
        #expect(server.requests(path: Self.healthPath).count == 1)

        clock.advance(by: 2)
        #expect(!(await sut.health(baseURL: server.baseURL)).isAvailable, "Re-probed after TTL")
        #expect(server.requests(path: Self.healthPath).count == 2)
    }

    @Test func coldStartLateHealthAnswerRefreshesCache() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(
            .respondAfter(delay: 0.8, status: 200, body: Self.healthyBody),
            method: "GET",
            path: Self.healthPath
        )
        let sut = BoardSTTClient()

        let started = Date()
        let first = await sut.health(baseURL: server.baseURL)
        #expect(!first.isAvailable, "Decision is made at the 300 ms deadline while Whisper warms up")
        #expect(Date().timeIntervalSince(started) < 0.7)

        try await Task.sleep(nanoseconds: 1_300_000_000)

        #expect(await sut.health(baseURL: server.baseURL) == .available, "Late answer refreshed the cache")
        #expect(server.requests(path: Self.healthPath).count == 1, "No second probe was needed")
    }

    @Test func lateHealthAnswerDoesNotOverrideMidRequestFailure() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(
            .respondAfter(delay: 0.6, status: 200, body: Self.healthyBody),
            method: "GET",
            path: Self.healthPath
        )
        let sut = BoardSTTClient()

        _ = await sut.health(baseURL: server.baseURL)
        sut.markUnavailable(baseURL: server.baseURL, reason: "transcription dropped")
        try await Task.sleep(nanoseconds: 1_100_000_000)

        #expect(!(await sut.health(baseURL: server.baseURL)).isAvailable)
    }

    @Test func markUnavailableOverridesCachedHealth() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        let sut = BoardSTTClient()

        #expect(await sut.health(baseURL: server.baseURL) == .available)
        sut.markUnavailable(baseURL: server.baseURL, reason: "dropped")

        #expect(!(await sut.health(baseURL: server.baseURL)).isAvailable)
        #expect(server.requests(path: Self.healthPath).count == 1)
    }

    // MARK: - Transcription contract

    @Test func transcribeSendsOpenAICompatibleMultipart() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(
            .respond(status: 200, body: #"{"text":"  Привіт, світе  "}"#),
            method: "POST",
            path: Self.transcriptionPath
        )
        let engine = BoardTranscriptionEngine(client: BoardSTTClient(), baseURL: server.baseURL)

        let text = try await engine.transcribe(
            audioData: oneSecondOfAudio(),
            options: TranscriptionOptions(language: .ukrainian)
        )

        #expect(text == "Привіт, світе")
        let request = try #require(server.requests(path: Self.transcriptionPath).first)
        #expect(request.method == "POST")
        let contentType = try #require(request.headers["content-type"])
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))

        let body = String(decoding: request.body, as: UTF8.self)
        #expect(body.contains("name=\"language\"\r\n\r\nuk\r\n"))
        #expect(body.contains("name=\"response_format\"\r\n\r\njson\r\n"))
        #expect(body.contains("name=\"file\"; filename=\"audio.wav\""))
        #expect(body.contains("Content-Type: audio/wav"))
        #expect(request.body.range(of: Data("RIFF".utf8)) != nil)
        #expect(request.body.range(of: Data("WAVE".utf8)) != nil)
        // 1 s of 16 kHz 16-bit mono PCM plus the WAV header.
        #expect(request.body.count > 32_000 + 44)
    }

    @Test func transcribeCollapsesSegmentNewlines() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(
            .respond(status: 200, body: #"{"text":" Купити корм для Бублика\n і Чіпи.\n\nДякую. "}"#),
            method: "POST",
            path: Self.transcriptionPath
        )
        let engine = BoardTranscriptionEngine(client: BoardSTTClient(), baseURL: server.baseURL)

        let text = try await engine.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == "Купити корм для Бублика і Чіпи. Дякую.")
    }

    @Test func transcribeOmitsLanguageForAutomaticDetection() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: #"{"text":"ok"}"#), method: "POST", path: Self.transcriptionPath)
        let engine = BoardTranscriptionEngine(client: BoardSTTClient(), baseURL: server.baseURL)

        _ = try await engine.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .automatic))

        let request = try #require(server.requests(path: Self.transcriptionPath).first)
        #expect(!String(decoding: request.body, as: UTF8.self).contains("name=\"language\""))
    }

    @Test func transcribeThrowsServiceUnavailableOn503() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 503, body: "{}"), method: "POST", path: Self.transcriptionPath)
        let engine = BoardTranscriptionEngine(client: BoardSTTClient(), baseURL: server.baseURL)

        await #expect(throws: BoardSTTError.serviceUnavailable) {
            _ = try await engine.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
        }
    }

    @Test func transcribeTimesOutWhenBoardHangs() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.hang, method: "POST", path: Self.transcriptionPath)
        let client = BoardSTTClient(timeouts: fastTimeouts())
        let engine = BoardTranscriptionEngine(client: client, baseURL: server.baseURL)

        await #expect(throws: BoardSTTError.timedOut) {
            _ = try await engine.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
        }
    }

    @Test func transcribeFailsWhenConnectionDropsMidRequest() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.dropMidRequest, method: "POST", path: Self.transcriptionPath)
        let engine = BoardTranscriptionEngine(client: BoardSTTClient(timeouts: fastTimeouts()), baseURL: server.baseURL)

        do {
            _ = try await engine.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
            Issue.record("A dropped connection must surface as an error")
        } catch let error as BoardSTTError {
            switch error {
            case .connectionFailed, .timedOut:
                break
            default:
                Issue.record("Unexpected board error: \(error)")
            }
        }
    }

    @Test func transcribeRejectsResponseWithoutText() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: #"{"result":"x"}"#), method: "POST", path: Self.transcriptionPath)
        let engine = BoardTranscriptionEngine(client: BoardSTTClient(), baseURL: server.baseURL)

        await #expect(throws: BoardSTTError.invalidResponse) {
            _ = try await engine.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
        }
    }

    // MARK: - Routing through TranscriptionService

    @Test func serviceUsesBoardWhenHealthy() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        server.setBehavior(.respond(status: 200, body: #"{"text":"текст з плати"}"#), method: "POST", path: Self.transcriptionPath)
        let local = RecordingLocalEngine()
        let sut = try await makeService(server: server, local: local)

        let text = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == "текст з плати")
        #expect(sut.lastExecutionLocation == .board)
        #expect(local.transcribeCallCount == 0)
        #expect(sut.state == .ready)
    }

    @Test func serviceFallsBackToLocalWhenBoardReports503() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 503, body: "{}"), method: "GET", path: Self.healthPath)
        let local = RecordingLocalEngine()
        let sut = try await makeService(server: server, local: local)

        let text = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == local.text)
        #expect(sut.lastExecutionLocation == .local)
        #expect(server.requests(path: Self.transcriptionPath).isEmpty)
    }

    @Test func serviceFallsBackToLocalWhenBoardIsOffline() async throws {
        let server = try await makeServer()
        let local = RecordingLocalEngine()
        let sut = try await makeService(server: server, local: local)
        server.stop()

        let text = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == local.text)
        #expect(sut.lastExecutionLocation == .local)
    }

    @Test func serviceRetriesLocallyOnceWhenBoardDropsMidRequest() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        server.setBehavior(.dropMidRequest, method: "POST", path: Self.transcriptionPath)
        let local = RecordingLocalEngine()
        let sut = try await makeService(server: server, local: local)

        let text = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == local.text)
        #expect(local.transcribeCallCount == 1)
        #expect(sut.lastExecutionLocation == .local)
        #expect(server.requests(path: Self.transcriptionPath).count == 1)

        // The failure is remembered for the cache window: the next dictation goes local
        // without touching the board again.
        _ = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
        #expect(local.transcribeCallCount == 2)
        #expect(server.requests(path: Self.transcriptionPath).count == 1)
        #expect(server.requests(path: Self.healthPath).count == 1)
    }

    @Test func serviceFallsBackToLocalWhenBoardTimesOut() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        server.setBehavior(.hang, method: "POST", path: Self.transcriptionPath)
        let local = RecordingLocalEngine()
        let sut = try await makeService(server: server, local: local, timeouts: fastTimeouts())

        let text = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == local.text)
        #expect(local.transcribeCallCount == 1)
        #expect(sut.lastExecutionLocation == .local)
    }

    @Test func firstDictationAfterBoardIdleGoesLocalThenBoardOnceWarm() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(
            .respondAfter(delay: 0.8, status: 200, body: Self.healthyBody),
            method: "GET",
            path: Self.healthPath
        )
        server.setBehavior(.respond(status: 200, body: #"{"text":"з плати"}"#), method: "POST", path: Self.transcriptionPath)
        let local = RecordingLocalEngine()
        let sut = try await makeService(server: server, local: local)

        // Recording starts: the prefetch wakes the board but cannot wait for it.
        await sut.prefetchBoardHealth()
        let quick = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
        #expect(quick == local.text)
        #expect(sut.lastExecutionLocation == .local)

        // The user keeps talking long enough for Whisper to come up.
        try await Task.sleep(nanoseconds: 1_300_000_000)
        let warm = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
        #expect(warm == "з плати")
        #expect(sut.lastExecutionLocation == .board)
        #expect(server.requests(path: Self.healthPath).count == 1)
    }

    @Test func serviceNeverContactsBoardWhenDisabled() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        let local = RecordingLocalEngine()
        let sut = try await makeService(server: server, local: local, enabled: false)

        let text = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == local.text)
        #expect(sut.lastExecutionLocation == .local)
        #expect(server.receivedRequests.isEmpty)
    }

    @Test func serviceTranscribesOnBoardBeforeLocalModelIsLoaded() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        server.setBehavior(.respond(status: 200, body: #"{"text":"плата"}"#), method: "POST", path: Self.transcriptionPath)
        let sut = makeServiceWithoutLocalModel(server: server)

        let text = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))

        #expect(text == "плата")
        #expect(sut.lastExecutionLocation == .board)
        #expect(sut.state == .unloaded, "A board-only request must not fake a loaded local model")
    }

    @Test func serviceThrowsModelNotLoadedWhenBoardDownAndNoLocalModel() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 503, body: "{}"), method: "GET", path: Self.healthPath)
        let sut = makeServiceWithoutLocalModel(server: server)

        await #expect(throws: TranscriptionService.TranscriptionError.self) {
            _ = try await sut.transcribe(audioData: oneSecondOfAudio(), options: TranscriptionOptions(language: .ukrainian))
        }
    }

    @Test func streamingFinalTextComesFromBoardWhenAvailable() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        server.setBehavior(.respond(status: 200, body: #"{"text":"фінальний текст"}"#), method: "POST", path: Self.transcriptionPath)
        let sut = makeServiceWithoutLocalModel(server: server)

        let text = await sut.transcribeOnBoardIfAvailable(
            audioData: oneSecondOfAudio(),
            options: TranscriptionOptions(language: .ukrainian)
        )

        #expect(text == "фінальний текст")
        #expect(sut.lastExecutionLocation == .board)
    }

    @Test func streamingFinalTextIsNilWhenBoardFailsMidRequest() async throws {
        let server = try await makeServer()
        defer { server.stop() }
        server.setBehavior(.respond(status: 200, body: Self.healthyBody), method: "GET", path: Self.healthPath)
        server.setBehavior(.dropMidRequest, method: "POST", path: Self.transcriptionPath)
        let sut = makeServiceWithoutLocalModel(server: server)

        let text = await sut.transcribeOnBoardIfAvailable(
            audioData: oneSecondOfAudio(),
            options: TranscriptionOptions(language: .ukrainian)
        )

        #expect(text == nil)
        #expect(sut.lastExecutionLocation == .local)
    }

    // MARK: - Fixtures

    private func makeServer() async throws -> LocalHTTPTestServer {
        let server = LocalHTTPTestServer()
        try await server.start()
        return server
    }

    private func fastTimeouts() -> BoardSTTClient.Timeouts {
        BoardSTTClient.Timeouts(health: 0.3, transcriptionBase: 0.5, transcriptionPerAudioSecond: 0)
    }

    private func makeService(
        server: LocalHTTPTestServer,
        local: RecordingLocalEngine,
        enabled: Bool = true,
        timeouts: BoardSTTClient.Timeouts = BoardSTTClient.Timeouts()
    ) async throws -> TranscriptionService {
        let configuration = BoardSTTConfiguration(isEnabled: enabled, address: server.baseURL.absoluteString)
        let service = TranscriptionService(
            engineFactory: { _ in local },
            boardClient: BoardSTTClient(timeouts: timeouts),
            boardConfigurationProvider: { configuration }
        )
        try await service.loadModel(modelName: "mock-local", provider: .whisperKit)
        return service
    }

    private func makeServiceWithoutLocalModel(server: LocalHTTPTestServer) -> TranscriptionService {
        let configuration = BoardSTTConfiguration(isEnabled: true, address: server.baseURL.absoluteString)
        return TranscriptionService(
            boardClient: BoardSTTClient(),
            boardConfigurationProvider: { configuration }
        )
    }

    private func oneSecondOfAudio() -> Data {
        floatData(Array(repeating: 0.1, count: 16_000))
    }

    private func floatData(_ samples: [Float]) -> Data {
        samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | (UInt32(data[offset + $1]) << (8 * UInt32($1))) }
    }
}

/// Live checks against the real home board. Off by default; run at home with
/// `TEST_RUNNER_PINDROP_BOARD_LIVE_URL=http://100.113.175.6:8177 xcodebuild test … -only-testing:PindropTests/BoardLiveTests`.
/// Audio is synthesized with the macOS Ukrainian voice (`say -v Lesya`); the local engine is a
/// recording stub, so any local call means the board was not chosen.
@MainActor
@Suite(
    .serialized,
    .enabled(
        if: !(ProcessInfo.processInfo.environment["PINDROP_BOARD_LIVE_URL"] ?? "").isEmpty,
        "Set PINDROP_BOARD_LIVE_URL to run against the real board."
    )
)
struct BoardLiveTests {
    private static let phrases = [
        "Ні, дякую.",
        "Я вже йду.",
        "Нагадай мені завтра купити корм для Бублика і Чіпи.",
    ]

    private var liveURL: String {
        ProcessInfo.processInfo.environment["PINDROP_BOARD_LIVE_URL"] ?? ""
    }

    @Test func liveBoardIsChosenOverLocalEngine() async throws {
        let local = RecordingLocalEngine()
        let sut = TranscriptionService(
            engineFactory: { _ in local },
            boardConfigurationProvider: { [liveURL] in BoardSTTConfiguration(isEnabled: true, address: liveURL) }
        )
        try await sut.loadModel(modelName: "stub-local", provider: .whisperKit)

        let baseURL = try #require(BoardSTTConfiguration.baseURL(from: liveURL))
        let health = await BoardSTTClient().health(baseURL: baseURL)
        try #require(
            health != .localNetworkDenied,
            "macOS denies Local Network access to the test host Pindrop.app. Allow it in System Settings → Privacy & Security → Local Network, then rerun."
        )
        await sut.prefetchBoardHealth()

        for phrase in Self.phrases {
            let audio = try synthesize(phrase)
            let started = Date()
            let text = try await sut.transcribe(audioData: audio, options: TranscriptionOptions(language: .ukrainian))
            let elapsed = Date().timeIntervalSince(started)
            print(String(format: "[BoardLive] %.2fs audio=%.2fs location=%@ text=%@",
                         elapsed, Double(audio.count / 4) / 16_000,
                         sut.lastExecutionLocation?.rawValue ?? "nil", text))

            #expect(sut.lastExecutionLocation == .board)
            #expect(text.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }, "Expected Cyrillic text")
            #expect(!text.contains("\n"))
        }
        #expect(local.transcribeCallCount == 0)
    }

    @Test func unreachableBoardFallsBackLocallyWithoutHanging() async throws {
        let host = URL(string: liveURL)?.host ?? BoardSTTConfiguration.defaultHost
        let local = RecordingLocalEngine()
        let sut = TranscriptionService(
            engineFactory: { _ in local },
            boardConfigurationProvider: { BoardSTTConfiguration(isEnabled: true, address: "\(host):8199") }
        )
        try await sut.loadModel(modelName: "stub-local", provider: .whisperKit)
        let audio = try synthesize(Self.phrases[0])

        let started = Date()
        let text = try await sut.transcribe(audioData: audio, options: TranscriptionOptions(language: .ukrainian))
        let elapsed = Date().timeIntervalSince(started)
        print(String(format: "[BoardLive] dead port fallback %.3fs location=%@", elapsed, sut.lastExecutionLocation?.rawValue ?? "nil"))

        #expect(text == local.text)
        #expect(sut.lastExecutionLocation == .local)
        #expect(elapsed < 1.0)
    }

    private func synthesize(_ phrase: String) throws -> Data {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pindrop-board-live-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Lesya", "-o", url.path, "--data-format=LEF32@16000", phrase]
        try say.run()
        say.waitUntilExit()

        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        // Pad with silence like a real dictation (and to stay above 1 s).
        let silence = [Float](repeating: 0, count: 8_000)
        var samples = silence
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        samples.append(contentsOf: silence)
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

@MainActor
private final class RecordingLocalEngine: TranscriptionEngine {
    private(set) var state: TranscriptionEngineState = .unloaded
    let text = "локальний текст"
    private(set) var transcribeCallCount = 0

    func loadModel(path: String) async throws {
        state = .ready
    }

    func loadModel(name: String, downloadBase: URL?) async throws {
        state = .ready
    }

    func transcribe(audioData: Data, options: TranscriptionOptions) async throws -> String {
        transcribeCallCount += 1
        return text
    }

    func unloadModel() async {
        state = .unloaded
    }
}

private final class TestClock: @unchecked Sendable {
    private(set) var now = Date(timeIntervalSince1970: 1_000_000)

    func advance(by seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}
