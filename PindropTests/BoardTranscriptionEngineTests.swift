//
//  BoardTranscriptionEngineTests.swift
//  PindropTests
//
//  Created on 2026-12-18.
//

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
        #expect(BoardSTTConfiguration.baseURL(from: "192.168.50.4")?.absoluteString == "http://192.168.50.4:8177")
        #expect(BoardSTTConfiguration.baseURL(from: "  192.168.50.4:9000 ")?.absoluteString == "http://192.168.50.4:9000")
        #expect(BoardSTTConfiguration.baseURL(from: "http://board.local")?.absoluteString == "http://board.local:8177")
        #expect(BoardSTTConfiguration.baseURL(from: "https://board.local:8443/ignored?x=1")?.absoluteString == "https://board.local:8443")
        #expect(BoardSTTConfiguration.baseURL(from: "") == nil)
        #expect(BoardSTTConfiguration.baseURL(from: "ftp://board.local") == nil)
    }

    @Test func configurationIsActiveOnlyWhenEnabledWithValidAddress() {
        #expect(BoardSTTConfiguration(isEnabled: true, address: "192.168.50.4").isActive)
        #expect(!BoardSTTConfiguration(isEnabled: false, address: "192.168.50.4").isActive)
        #expect(!BoardSTTConfiguration(isEnabled: true, address: " ").isActive)
        #expect(!BoardSTTConfiguration.disabled.isActive)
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
