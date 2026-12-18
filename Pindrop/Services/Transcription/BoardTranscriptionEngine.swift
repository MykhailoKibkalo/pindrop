//
//  BoardTranscriptionEngine.swift
//  Pindrop
//
//  Created on 2026-12-18.
//

import Foundation

/// Speech-to-text on the home board (BC-250) Whisper server. There is no local model to
/// load: the engine is ready as soon as it has a base URL. Availability is decided by
/// `BoardSTTClient.health(baseURL:)` before the engine is used.
@MainActor
final class BoardTranscriptionEngine: TranscriptionEngine, CapabilityReporting {
    static var capabilities: AudioEngineCapabilities { [.transcription] }

    private let client: BoardSTTClient
    let baseURL: URL
    private(set) var state: TranscriptionEngineState = .ready

    init(client: BoardSTTClient, baseURL: URL) {
        self.client = client
        self.baseURL = baseURL
    }

    func loadModel(path: String) async throws {}

    func loadModel(name: String, downloadBase: URL?) async throws {}

    func transcribe(audioData: Data, options: TranscriptionOptions) async throws -> String {
        state = .transcribing
        defer { state = .ready }
        return try await client.transcribe(
            audioData: audioData,
            baseURL: baseURL,
            languageCode: options.language.whisperLanguageCode
        )
    }

    func unloadModel() async {}
}

/// Routes each request to the board first and to the local engine otherwise.
///
/// - No board (disabled, unhealthy, or audio too long) → local engine.
/// - Board fails mid-request (drop, timeout, 5xx) → the board is marked unavailable for the
///   health-cache window and the same audio is retried once on the local engine.
/// - After one board failure the remaining requests of this routing session (diarized
///   segments) go straight to the local engine.
@MainActor
final class BoardFallbackTranscriptionEngine: TranscriptionEngine {
    private let board: BoardTranscriptionEngine?
    private let local: (any TranscriptionEngine)?
    private let onBoardFailure: @MainActor (BoardTranscriptionEngine, Error) -> Void
    private var boardFailed = false

    /// Where the most recent request of this session ran.
    private(set) var lastLocation: TranscriptionExecutionLocation?

    init(
        board: BoardTranscriptionEngine?,
        local: (any TranscriptionEngine)?,
        onBoardFailure: @escaping @MainActor (BoardTranscriptionEngine, Error) -> Void = { _, _ in }
    ) {
        self.board = board
        self.local = local
        self.onBoardFailure = onBoardFailure
    }

    var state: TranscriptionEngineState {
        local?.state ?? board?.state ?? .unloaded
    }

    func loadModel(path: String) async throws {}

    func loadModel(name: String, downloadBase: URL?) async throws {}

    func transcribe(audioData: Data, options: TranscriptionOptions) async throws -> String {
        if let board, !boardFailed {
            do {
                let text = try await board.transcribe(audioData: audioData, options: options)
                lastLocation = .board
                return text
            } catch {
                boardFailed = true
                onBoardFailure(board, error)
                guard local != nil else {
                    throw error
                }
                Log.transcription.warningVisible(
                    "Board transcription failed (\(error.localizedDescription)); retrying locally"
                )
            }
        }

        guard let local else {
            throw TranscriptionService.TranscriptionError.modelNotLoaded
        }
        let text = try await local.transcribe(audioData: audioData, options: options)
        lastLocation = .local
        return text
    }

    func unloadModel() async {}
}
