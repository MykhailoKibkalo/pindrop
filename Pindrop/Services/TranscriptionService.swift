//
//  TranscriptionService.swift
//  Pindrop
//
//  Created on 2026-01-25.
//

import AVFoundation
import Foundation
import os.log

@MainActor
@Observable
class TranscriptionService {

    enum State: Equatable {
        case unloaded
        case loading
        case ready
        case transcribing
        case error
    }

    enum TranscriptionError: Error, LocalizedError {
        case modelNotLoaded
        case invalidAudioData
        case transcriptionFailed(String)
        case modelLoadFailed(String)
        case engineSwitchDuringTranscription
        case streamingModelNotAvailable(String)
        case streamingNotReady
        case streamingStartFailed(String)
        case streamingProcessingFailed(String)
        case streamingStopFailed(String)

        var errorDescription: String? {
            switch self {
            case .modelNotLoaded:
                return "Model not loaded. Call loadModel() first."
            case .invalidAudioData:
                return "Invalid audio data. Expected 16kHz mono PCM format."
            case .transcriptionFailed(let message):
                return "Transcription failed: \(message)"
            case .modelLoadFailed(let message):
                return "Model load failed: \(message)"
            case .engineSwitchDuringTranscription:
                return "Cannot switch engines during active transcription"
            case .streamingModelNotAvailable(let path):
                return "Streaming model not available at path: \(path)"
            case .streamingNotReady:
                return "Streaming engine not ready. Call prepareStreamingEngine() first."
            case .streamingStartFailed(let message):
                return "Failed to start streaming transcription: \(message)"
            case .streamingProcessingFailed(let message):
                return "Failed to process streaming audio: \(message)"
            case .streamingStopFailed(let message):
                return "Failed to stop streaming transcription: \(message)"
            }
        }
    }

    private static let sampleRate = 16_000
    private static let diarizationMergeGapSeconds: TimeInterval = 0.30
    private static let minimumSegmentDurationSeconds: TimeInterval = 1.0
    private static let maximumTranscriptChunkDurationSeconds: TimeInterval = 12.0
    private static let maximumTranscriptChunkWordCount = 28
    private static let targetTranscriptChunkWordCount = 20
    /// Longer audio (e.g. hour-long media files) stays on the local engine rather than
    /// being uploaded to the board in one request.
    static let maximumBoardAudioDuration: TimeInterval = 20 * 60

    private(set) var state: State = .unloaded
    private(set) var error: Error?
    private var engine: (any TranscriptionEngine)?
    private var speakerDiarizer: (any SpeakerDiarizer)?
    private var streamingEngine: (any StreamingTranscriptionEngine)?
    private var currentProvider: ModelManager.ModelProvider?
    private var streamingPartialCallback: (@Sendable (String) -> Void)?
    private var streamingFinalUtteranceCallback: (@Sendable (String) -> Void)?

    private let engineFactory: @MainActor (ModelManager.ModelProvider) throws -> any TranscriptionEngine
    private let speakerDiarizerFactory: @MainActor () -> any SpeakerDiarizer
    private let streamingEngineFactory: @MainActor (StreamingChunkProfile) -> any StreamingTranscriptionEngine
    private let appleSpeechEngineFactory: @MainActor () -> (any StreamingTranscriptionEngine)?
    private var streamingChunkProfileProvider: @MainActor () -> StreamingChunkProfile
    private var streamingBackendProvider: @MainActor () -> TranscriptionBackend
    private let speakerIdentityService: SpeakerIdentityManaging?
    private let boardClient: BoardSTTClient
    private let boardConfigurationProvider: @MainActor () -> BoardSTTConfiguration
    private var isBoardOnlyTranscriptionInFlight = false

    /// Where the most recent transcription ran: the home board or the local engine.
    private(set) var lastExecutionLocation: TranscriptionExecutionLocation?

    /// True once this service substituted Parakeet for a user-requested Apple backend
    /// that couldn't be provisioned this run. AppCoordinator reads it to surface a
    /// one-time toast. Consumed and reset by `consumeAppleBackendFallbackFlag()`.
    private(set) var appleBackendFellBackToParakeet: Bool = false

    init(
        engineFactory: @escaping @MainActor (ModelManager.ModelProvider) throws -> any TranscriptionEngine = {
            try TranscriptionService.defaultEngineFactory(provider: $0)
        },
        diarizerFactory: @escaping @MainActor () -> any SpeakerDiarizer = {
            FluidSpeakerDiarizer()
        },
        streamingEngineFactory: @escaping @MainActor (StreamingChunkProfile) -> any StreamingTranscriptionEngine = {
            ParakeetStreamingEngine(chunkProfile: $0)
        },
        appleSpeechEngineFactory: @escaping @MainActor () -> (any StreamingTranscriptionEngine)? = {
            if #available(macOS 26, *) {
                return AppleSpeechTranscriberEngine()
            }
            return nil
        },
        streamingChunkProfileProvider: @escaping @MainActor () -> StreamingChunkProfile = { .standard },
        streamingBackendProvider: @escaping @MainActor () -> TranscriptionBackend = { .parakeet },
        speakerIdentityService: SpeakerIdentityManaging? = nil,
        boardClient: BoardSTTClient? = nil,
        boardConfigurationProvider: @escaping @MainActor () -> BoardSTTConfiguration = { .disabled }
    ) {
        self.engineFactory = engineFactory
        self.speakerDiarizerFactory = diarizerFactory
        self.streamingEngineFactory = streamingEngineFactory
        self.appleSpeechEngineFactory = appleSpeechEngineFactory
        self.streamingChunkProfileProvider = streamingChunkProfileProvider
        self.streamingBackendProvider = streamingBackendProvider
        self.speakerIdentityService = speakerIdentityService
        self.boardClient = boardClient ?? BoardSTTClient()
        self.boardConfigurationProvider = boardConfigurationProvider
    }

    /// Replace the provider that resolves which streaming chunk profile to use. Safe to
    /// call post-init (AppCoordinator composes the TranscriptionService before the
    /// SettingsStore exists in its own init ordering).
    func setStreamingChunkProfileProvider(_ provider: @escaping @MainActor () -> StreamingChunkProfile) {
        self.streamingChunkProfileProvider = provider
    }

    /// Replace the provider that resolves which streaming backend to use (Parakeet vs
    /// Apple SpeechTranscriber).
    func setStreamingBackendProvider(_ provider: @escaping @MainActor () -> TranscriptionBackend) {
        self.streamingBackendProvider = provider
    }

    /// Warm the board health cache (~300 ms probe, cached ~30 s) so the stop-of-recording path
    /// does not wait on it. Call when a recording starts.
    func prefetchBoardHealth() async {
        let configuration = boardConfigurationProvider()
        guard configuration.isActive, let baseURL = configuration.baseURL else { return }
        let status = await boardClient.health(baseURL: baseURL)
        Log.transcription.debug("Board health prefetch: \(String(describing: status))")
    }

    /// Final text for a streaming session: the board's transcript of the whole recording when
    /// the board is reachable, otherwise nil (the caller keeps the local streamed text).
    /// Does not touch `state`, so it can run while the streaming engine finalizes.
    func transcribeOnBoardIfAvailable(audioData: Data, options: TranscriptionOptions) async -> String? {
        guard !audioData.isEmpty,
              let board = await availableBoardEngine(
                configuration: boardConfigurationProvider(),
                audioByteCount: audioData.count
              )
        else {
            lastExecutionLocation = .local
            Log.transcription.infoVisible("Final streaming text executed on \(TranscriptionExecutionLocation.local.logLabel)")
            return nil
        }

        let startTime = Date()
        do {
            let text = try await board.transcribe(audioData: audioData, options: options)
            lastExecutionLocation = .board
            Log.transcription.infoVisible(
                "Final streaming text executed on \(TranscriptionExecutionLocation.board.logLabel) in \(String(format: "%.2f", Date().timeIntervalSince(startTime)))s"
            )
            return text
        } catch {
            boardClient.markUnavailable(baseURL: board.baseURL, reason: error.localizedDescription)
            lastExecutionLocation = .local
            Log.transcription.warningVisible(
                "Board transcription failed (\(error.localizedDescription)); keeping local streamed text"
            )
            return nil
        }
    }

    /// Read-and-clear the Apple fallback flag. Returns true exactly once after a
    /// fallback happens.
    func consumeAppleBackendFallbackFlag() -> Bool {
        let value = appleBackendFellBackToParakeet
        appleBackendFellBackToParakeet = false
        return value
    }

    func loadModel(modelName: String = "tiny", provider: ModelManager.ModelProvider = .whisperKit) async throws {
        if state == .transcribing {
            throw TranscriptionError.engineSwitchDuringTranscription
        }

        if currentProvider != nil && currentProvider != provider {
            await unloadModel()
        }

        state = .loading
        error = nil

        let loadStarted = CFAbsoluteTimeGetCurrent()
        Log.transcription.info("Loading model: \(modelName) with provider: \(provider.rawValue)...")
        Log.boot.info("TranscriptionService.loadModel begin name=\(modelName) provider=\(provider.rawValue) state=loading")

        do {
            let newEngine = try engineFactory(provider)
            Log.boot.info("TranscriptionService.loadModel engine instance created provider=\(provider.rawValue) elapsed=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted))")

            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    Log.boot.info("TranscriptionService.loadModel engine.loadModel task started name=\(modelName)")
                    let engineLoadStart = CFAbsoluteTimeGetCurrent()
                    try await newEngine.loadModel(name: modelName, downloadBase: self.getDownloadBase())
                    Log.boot.info("TranscriptionService.loadModel engine.loadModel task finished elapsed=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - engineLoadStart))")
                }

                group.addTask {
                    try await Task.sleep(for: .seconds(600))
                    throw TranscriptionError.modelLoadFailed("Model loading timed out after 600s. The first launch after a macOS or app update can take several minutes while the model compiles for the Neural Engine. Try restarting the app, or delete and re-download the model from Settings.")
                }

                try await group.next()
                group.cancelAll()
            }

            engine = newEngine
            currentProvider = provider
            Log.transcription.info("Model loaded successfully with \(provider.rawValue) engine")
            Log.boot.info("TranscriptionService.loadModel success totalElapsed=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted))")
            state = .ready
        } catch let error as TranscriptionError {
            Log.transcription.error("Model load failed: \(error)")
            Log.boot.error("TranscriptionService.loadModel failed TranscriptionError after \(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted)) \(error.localizedDescription)")
            self.error = error
            state = .error
            throw error
        } catch {
            Log.transcription.error("Model load failed: \(error)")
            let loadError = TranscriptionError.modelLoadFailed(error.localizedDescription)
            Log.boot.error("TranscriptionService.loadModel failed after \(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted)) \(error.localizedDescription)")
            self.error = loadError
            state = .error
            throw loadError
        }
    }

    func loadModel(modelPath: String) async throws {
        if state == .transcribing {
            throw TranscriptionError.engineSwitchDuringTranscription
        }

        if currentProvider != nil {
            await unloadModel()
        }

        state = .loading
        error = nil

        let loadStarted = CFAbsoluteTimeGetCurrent()
        Log.transcription.info("Loading model from path: \(modelPath) with prewarm enabled...")
        Log.boot.info("TranscriptionService.loadModel(path) begin")

        do {
            let newEngine = WhisperKitEngine()
            Log.boot.info("TranscriptionService.loadModel(path) WhisperKitEngine created elapsed=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted))")

            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    Log.boot.info("TranscriptionService.loadModel(path) engine.loadModel(path) task started")
                    try await newEngine.loadModel(path: modelPath)
                    Log.boot.info("TranscriptionService.loadModel(path) engine.loadModel(path) task finished")
                }

                group.addTask {
                    try await Task.sleep(for: .seconds(600))
                    throw TranscriptionError.modelLoadFailed("Model loading timed out after 600s. The first launch after a macOS or app update can take several minutes while the model compiles for the Neural Engine. Try restarting the app, or delete and re-download the model from Settings.")
                }

                try await group.next()
                group.cancelAll()
            }

            engine = newEngine
            currentProvider = .whisperKit
            Log.transcription.info("Model loaded and prewarmed successfully")
            Log.boot.info("TranscriptionService.loadModel(path) success totalElapsed=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted))")
            state = .ready
        } catch let error as TranscriptionError {
            Log.transcription.error("Model load failed: \(error)")
            Log.boot.error("TranscriptionService.loadModel(path) TranscriptionError after \(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted)) \(error.localizedDescription)")
            self.error = error
            state = .error
            throw error
        } catch {
            Log.transcription.error("Model load failed: \(error)")
            let loadError = TranscriptionError.modelLoadFailed(error.localizedDescription)
            Log.boot.error("TranscriptionService.loadModel(path) failed after \(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - loadStarted)) \(error.localizedDescription)")
            self.error = loadError
            state = .error
            throw loadError
        }
    }

    func transcribe(audioData: Data) async throws -> String {
        try await transcribe(audioData: audioData, options: TranscriptionOptions())
    }

    func transcribe(audioData: Data, options: TranscriptionOptions) async throws -> String {
        try await transcribe(audioData: audioData, diarizationEnabled: false, options: options).text
    }

    func transcribe(audioData: Data, diarizationEnabled: Bool) async throws -> TranscriptionOutput {
        try await transcribe(
            audioData: audioData,
            diarizationEnabled: diarizationEnabled,
            options: TranscriptionOptions()
        )
    }

    func transcribe(
        audioData: Data,
        diarizationEnabled: Bool,
        options: TranscriptionOptions
    ) async throws -> TranscriptionOutput {
        Log.transcription.debug("Transcribe called with \(audioData.count) bytes, state: \(String(describing: self.state))")

        // The board can transcribe while no local model is loaded yet (e.g. a first-launch
        // Neural Engine compile); without either there is nothing to run.
        let boardConfiguration = boardConfigurationProvider()
        let localEngine = engine
        guard localEngine != nil || boardConfiguration.isActive else {
            throw TranscriptionError.modelNotLoaded
        }

        guard !audioData.isEmpty else {
            throw TranscriptionError.invalidAudioData
        }

        guard state != .transcribing, !isBoardOnlyTranscriptionInFlight else {
            throw TranscriptionError.transcriptionFailed("Transcription already in progress")
        }

        // Only drive `state` when a local engine is loaded; a board-only request must not
        // clobber an in-progress model load (`.loading`).
        let drivesState = localEngine != nil
        if drivesState {
            state = .transcribing
        } else {
            isBoardOnlyTranscriptionInFlight = true
        }
        defer {
            if drivesState {
                state = .ready
            } else {
                isBoardOnlyTranscriptionInFlight = false
            }
        }

        do {
            let floatCount = audioData.count / MemoryLayout<Float>.size
            let duration = Double(floatCount) / Double(Self.sampleRate)

            let board = await availableBoardEngine(
                configuration: boardConfiguration,
                audioByteCount: audioData.count
            )
            guard board != nil || localEngine != nil else {
                throw TranscriptionError.modelNotLoaded
            }
            let routedEngine = BoardFallbackTranscriptionEngine(
                board: board,
                local: localEngine,
                onBoardFailure: { [weak self] board, error in
                    self?.boardClient.markUnavailable(baseURL: board.baseURL, reason: error.localizedDescription)
                }
            )

            let providerName = board != nil ? "board" : (currentProvider?.rawValue ?? "unknown")
            Log.transcription.info("Transcribing \(floatCount) samples (\(String(format: "%.2f", duration))s) using \(providerName)")

            let startTime = Date()
            let samples = dataToFloatArray(audioData)

            let output = try await transcribeWithOptionalDiarization(
                engine: routedEngine,
                audioData: audioData,
                samples: samples,
                sampleRate: Self.sampleRate,
                diarizationEnabled: diarizationEnabled,
                options: options
            )

            let elapsed = Date().timeIntervalSince(startTime)
            let location = routedEngine.lastLocation ?? .local
            lastExecutionLocation = location
            Log.transcription.infoVisible(
                "Transcription executed on \(location.logLabel) in \(String(format: "%.2f", elapsed))s"
            )

            Log.transcription.debug("Result redacted (chars=\(output.text.count), diarizedSegments=\(output.diarizedSegments?.count ?? 0))")
            return output
        } catch let error as TranscriptionError {
            throw error
        } catch {
            throw TranscriptionError.transcriptionFailed(error.localizedDescription)
        }
    }

    /// A board engine when the board is enabled, healthy (cached probe), and the audio is
    /// short enough to upload; nil means "use the local engine".
    private func availableBoardEngine(
        configuration: BoardSTTConfiguration,
        audioByteCount: Int
    ) async -> BoardTranscriptionEngine? {
        guard configuration.isActive, let baseURL = configuration.baseURL else {
            return nil
        }

        let duration = Double(audioByteCount / MemoryLayout<Float>.size) / Double(Self.sampleRate)
        guard duration <= Self.maximumBoardAudioDuration else {
            Log.transcription.info("Audio is \(Int(duration))s, longer than the board limit; using local engine")
            return nil
        }

        let health = await boardClient.health(baseURL: baseURL)
        guard health.isAvailable else {
            if health == .localNetworkDenied {
                Log.transcription.warningVisible(
                    "macOS blocks local network access for Pindrop; allow it in System Settings → Privacy & Security → Local Network. Using local engine."
                )
            } else {
                Log.transcription.info("Board unavailable (\(String(describing: health))); using local engine")
            }
            return nil
        }
        return BoardTranscriptionEngine(client: boardClient, baseURL: baseURL)
    }

    func unloadModel() async {
        await engine?.unloadModel()
        await speakerDiarizer?.unloadModels()
        await streamingEngine?.unloadModel()
        engine = nil
        speakerDiarizer = nil
        streamingEngine = nil
        currentProvider = nil
        state = .unloaded
        error = nil
    }

    func setStreamingCallbacks(
        onPartial: (@Sendable (String) -> Void)? = nil,
        onFinalUtterance: (@Sendable (String) -> Void)? = nil
    ) {
        streamingPartialCallback = onPartial
        streamingFinalUtteranceCallback = onFinalUtterance
        applyStreamingCallbacks()
    }

    func prepareStreamingEngine() async throws {
        let profile = streamingChunkProfileProvider()
        let requestedBackend = streamingBackendProvider()

        // Resolve the backend we can actually run. Apple's SpeechTranscriber only exists
        // on macOS 26+; on older hosts fall back to Parakeet and remember to surface a
        // toast to the user.
        let effectiveBackend: TranscriptionBackend
        if requestedBackend == .appleSpeechTranscriber, appleSpeechEngineFactory() == nil {
            effectiveBackend = .parakeet
            appleBackendFellBackToParakeet = true
            Log.transcription.warning(
                "Apple SpeechTranscriber requested but unavailable on this host; falling back to Parakeet"
            )
        } else {
            effectiveBackend = requestedBackend
        }

        // Recreate the engine when the backend changes or, for Parakeet, when the chunk
        // profile changes.
        if let existing = streamingEngine {
            let existingBackend = Self.backendFor(engine: existing)
            var recreate = existingBackend != effectiveBackend
            if !recreate, effectiveBackend == .parakeet,
               let parakeet = existing as? ParakeetStreamingEngine,
               parakeet.chunkProfile != profile
            {
                await parakeet.updateChunkProfile(profile)
                recreate = true
            }
            if recreate {
                await existing.unloadModel()
                streamingEngine = nil
            }
        }

        if streamingEngine == nil {
            let created: any StreamingTranscriptionEngine
            switch effectiveBackend {
            case .parakeet:
                created = streamingEngineFactory(profile)
            case .appleSpeechTranscriber:
                guard let apple = appleSpeechEngineFactory() else {
                    // Shouldn't happen — handled above — but stay defensive.
                    appleBackendFellBackToParakeet = true
                    created = streamingEngineFactory(profile)
                    break
                }
                created = apple
            }
            streamingEngine = created
            applyStreamingCallbacks()
        }

        guard let streamingEngine else {
            throw TranscriptionError.streamingNotReady
        }

        switch streamingEngine.state {
        case .ready, .streaming, .paused:
            if state == .unloaded || state == .error {
                state = .ready
            }
            return
        case .loading:
            return
        case .unloaded, .error:
            break
        }

        // Model path is only relevant for Parakeet; the Apple engine ignores `name`.
        let modelPath: String
        switch effectiveBackend {
        case .parakeet:
            modelPath = FeatureModelType.streamingRepoFolderName(for: profile)
        case .appleSpeechTranscriber:
            modelPath = ""
        }
        do {
            try await streamingEngine.loadModel(name: modelPath)
            if state == .unloaded || state == .error {
                state = .ready
            }
        } catch {
            switch effectiveBackend {
            case .parakeet:
                let path = getStreamingModelBase()
                    .appendingPathComponent(modelPath, isDirectory: true)
                    .path
                let streamingError = TranscriptionError.streamingModelNotAvailable(path)
                self.error = streamingError
                state = .error
                throw streamingError
            case .appleSpeechTranscriber:
                let streamingError = TranscriptionError.streamingStartFailed(
                    error.localizedDescription)
                self.error = streamingError
                state = .error
                throw streamingError
            }
        }
    }

    /// Map an existing engine instance back to the `TranscriptionBackend` that produced it.
    private static func backendFor(engine: any StreamingTranscriptionEngine) -> TranscriptionBackend {
        if engine is ParakeetStreamingEngine {
            return .parakeet
        }
        if #available(macOS 26, *) {
            if engine is AppleSpeechTranscriberEngine {
                return .appleSpeechTranscriber
            }
        }
        return .parakeet
    }

    func startStreaming() async throws {
        guard state != .transcribing else {
            throw TranscriptionError.transcriptionFailed("Transcription already in progress")
        }

        do {
            try await prepareStreamingEngine()
            guard let streamingEngine else {
                throw TranscriptionError.streamingNotReady
            }
            try await streamingEngine.startStreaming()
            state = .transcribing
            error = nil
        } catch let error as TranscriptionError {
            self.error = error
            throw error
        } catch {
            let streamingError = TranscriptionError.streamingStartFailed(error.localizedDescription)
            self.error = streamingError
            throw streamingError
        }
    }

    func processStreamingAudioBuffer(_ buffer: AVAudioPCMBuffer) async throws {
        guard state == .transcribing else {
            throw TranscriptionError.streamingNotReady
        }

        guard let streamingEngine else {
            throw TranscriptionError.streamingNotReady
        }

        do {
            try await streamingEngine.processAudioBuffer(buffer)
        } catch let error as TranscriptionError {
            throw error
        } catch {
            let streamingError = TranscriptionError.streamingProcessingFailed(error.localizedDescription)
            self.error = streamingError
            throw streamingError
        }
    }

    func stopStreaming() async throws -> String {
        guard let streamingEngine else {
            throw TranscriptionError.streamingNotReady
        }

        do {
            let finalText = try await streamingEngine.stopStreaming()
            state = .ready
            return finalText
        } catch let error as TranscriptionError {
            state = .ready
            throw error
        } catch {
            let streamingError = TranscriptionError.streamingStopFailed(error.localizedDescription)
            self.error = streamingError
            state = .ready
            throw streamingError
        }
    }

    func cancelStreaming() async {
        await streamingEngine?.reset()
        if engine != nil || streamingEngine != nil {
            state = .ready
        } else {
            state = .unloaded
        }
    }

    private func transcribeWithOptionalDiarization(
        engine: any TranscriptionEngine,
        audioData: Data,
        samples: [Float],
        sampleRate: Int,
        diarizationEnabled: Bool,
        options: TranscriptionOptions
    ) async throws -> TranscriptionOutput {
        guard diarizationEnabled else {
            return try await transcribeWithoutDiarization(engine: engine, audioData: audioData, options: options)
        }

        Log.transcription.info("Speaker diarization enabled for current transcription")

        do {
            let diarizer = try await prepareSpeakerDiarizer()
            try await diarizer.loadModels()
            let diarizationResult = try await diarizer.diarize(samples: samples, sampleRate: sampleRate)
            let normalizedSegments = normalizedDiarizationSegments(
                diarizationResult.segments,
                audioDuration: diarizationResult.audioDuration
            )

            guard !normalizedSegments.isEmpty else {
                Log.transcription.warning("Speaker diarization returned no usable segments. Falling back to plain transcript.")
                return try await transcribeWithoutDiarization(engine: engine, audioData: audioData, options: options)
            }

            let output = try await transcribeBySpeakerSegments(
                engine: engine,
                samples: samples,
                sampleRate: sampleRate,
                segments: normalizedSegments,
                options: options
            )

            if let diarizedSegments = output.diarizedSegments, !diarizedSegments.isEmpty {
                Log.transcription.info("Speaker diarization succeeded with \(diarizedSegments.count) segments")
                return output
            }

            Log.transcription.warning("Speaker diarization produced no transcript text. Falling back to plain transcript.")
            return try await transcribeWithoutDiarization(engine: engine, audioData: audioData, options: options)
        } catch {
            Log.transcription.warning("Speaker diarization unavailable, falling back to plain transcript: \(error.localizedDescription)")
            return try await transcribeWithoutDiarization(engine: engine, audioData: audioData, options: options)
        }
    }

    private func transcribeWithoutDiarization(
        engine: any TranscriptionEngine,
        audioData: Data,
        options: TranscriptionOptions
    ) async throws -> TranscriptionOutput {
        let text = try await engine.transcribe(audioData: audioData, options: options)
        return TranscriptionOutput(text: text, diarizedSegments: nil)
    }

    private func transcribeBySpeakerSegments(
        engine: any TranscriptionEngine,
        samples: [Float],
        sampleRate: Int,
        segments: [SpeakerSegment],
        options: TranscriptionOptions
    ) async throws -> TranscriptionOutput {
        let speakerLabelsByID = try speakerLabelsByID(from: segments)
        var transcriptSegments: [DiarizedTranscriptSegment] = []
        var textLines: [String] = []

        for segment in segments {
            guard let segmentData = extractAudioData(
                samples: samples,
                sampleRate: sampleRate,
                startTime: segment.startTime,
                endTime: segment.endTime
            ) else {
                continue
            }

            let segmentText = try await engine.transcribe(audioData: segmentData, options: options)
            let trimmed = segmentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let speakerID = segment.speaker.id
            let speakerLabel = speakerLabelsByID[speakerID] ?? "Speaker 1"

            let diarizedSegment = DiarizedTranscriptSegment(
                speakerId: speakerID,
                speakerLabel: speakerLabel,
                speakerEmbedding: segment.speaker.embedding,
                startTime: segment.startTime,
                endTime: segment.endTime,
                confidence: segment.confidence,
                text: trimmed
            )

            let splitSegments = splitTranscriptSegmentIfNeeded(diarizedSegment)
            transcriptSegments.append(contentsOf: splitSegments)
            textLines.append(contentsOf: splitSegments.map { "\(speakerLabel): \($0.text)" })
        }

        let mergedText: String
        if speakerLabelsByID.count <= 1 {
            if !transcriptSegments.isEmpty {
                Log.transcription.info("Speaker diarization detected a single speaker; omitting labels from transcript output")
            }
            mergedText = transcriptSegments
                .map(\.text)
                .joined(separator: " ")
        } else {
            mergedText = textLines.joined(separator: "\n")
        }

        return TranscriptionOutput(
            text: mergedText,
            diarizedSegments: transcriptSegments.isEmpty ? nil : transcriptSegments
        )
    }

    private func speakerLabelsByID(from segments: [SpeakerSegment]) throws -> [String: String] {
        let knownSpeakerIDs = Set((try speakerIdentityService?.knownSpeakers() ?? []).map(\.id))
        let matchedLabelsByID = try matchedSpeakerLabelsByID(from: segments)
        var labelsByID: [String: String] = [:]
        var fallbackSpeakerIndex = 1

        for segment in segments {
            let speakerID = segment.speaker.id
            guard labelsByID[speakerID] == nil else { continue }

            if let matchedLabel = matchedLabelsByID[speakerID] {
                labelsByID[speakerID] = matchedLabel
                continue
            }

            let providedLabel = segment.speaker.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !providedLabel.isEmpty && !knownSpeakerIDs.contains(speakerID) {
                labelsByID[speakerID] = providedLabel
            } else {
                labelsByID[speakerID] = "Speaker \(fallbackSpeakerIndex)"
                fallbackSpeakerIndex += 1
            }
        }

        return labelsByID
    }

    private func matchedSpeakerLabelsByID(from segments: [SpeakerSegment]) throws -> [String: String] {
        guard let speakerIdentityService else { return [:] }

        var segmentsBySpeakerID: [String: [SpeakerSegment]] = [:]
        for segment in segments {
            segmentsBySpeakerID[segment.speaker.id, default: []].append(segment)
        }

        var labelsByID: [String: String] = [:]
        for (speakerID, speakerSegments) in segmentsBySpeakerID {
            guard let representativeEmbedding = representativeEmbedding(from: speakerSegments),
                  let match = try speakerIdentityService.bestMatch(for: representativeEmbedding) else {
                continue
            }

            labelsByID[speakerID] = match.displayName
        }

        return labelsByID
    }

    private func representativeEmbedding(from segments: [SpeakerSegment]) -> [Float]? {
        segments
            .sorted { lhs, rhs in
                if lhs.duration == rhs.duration {
                    return lhs.confidence > rhs.confidence
                }
                return lhs.duration > rhs.duration
            }
            .compactMap(\.speaker.embedding)
            .first(where: { !$0.isEmpty })
    }

    private func splitTranscriptSegmentIfNeeded(
        _ segment: DiarizedTranscriptSegment
    ) -> [DiarizedTranscriptSegment] {
        let duration = max(segment.endTime - segment.startTime, 0)
        let totalWords = wordCount(in: segment.text)

        guard duration > Self.maximumTranscriptChunkDurationSeconds ||
                totalWords > Self.maximumTranscriptChunkWordCount else {
            return [segment]
        }

        let textualUnits = transcriptTextUnits(from: segment.text)
        guard textualUnits.count > 1 || totalWords > Self.maximumTranscriptChunkWordCount else {
            return [segment]
        }

        let chunkTexts = packedTranscriptChunks(from: textualUnits)
        guard chunkTexts.count > 1 else {
            return [segment]
        }

        let weightedChunkWordCounts = chunkTexts.map { max(1, wordCount(in: $0)) }
        let totalWeightedWords = max(1, weightedChunkWordCounts.reduce(0, +))

        var splitSegments: [DiarizedTranscriptSegment] = []
        splitSegments.reserveCapacity(chunkTexts.count)

        var chunkStart = segment.startTime

        for (index, chunkText) in chunkTexts.enumerated() {
            let chunkEnd: TimeInterval
            if index == chunkTexts.count - 1 {
                chunkEnd = segment.endTime
            } else {
                let proportionalDuration = duration * (Double(weightedChunkWordCounts[index]) / Double(totalWeightedWords))
                chunkEnd = min(segment.endTime, max(chunkStart, chunkStart + proportionalDuration))
            }

            splitSegments.append(
                DiarizedTranscriptSegment(
                    speakerId: segment.speakerId,
                    speakerLabel: segment.speakerLabel,
                    speakerEmbedding: segment.speakerEmbedding,
                    startTime: chunkStart,
                    endTime: chunkEnd,
                    confidence: segment.confidence,
                    text: chunkText
                )
            )
            chunkStart = chunkEnd
        }

        return splitSegments
    }

    private func transcriptTextUnits(from text: String) -> [String] {
        let sentenceUnits = sentenceUnits(from: text)
        let baseUnits = sentenceUnits.isEmpty ? [text] : sentenceUnits

        return baseUnits.flatMap { sentence in
            let trimmedSentence = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSentence.isEmpty else { return [String]() }

            if wordCount(in: trimmedSentence) <= Self.maximumTranscriptChunkWordCount {
                return [trimmedSentence]
            }

            return splitTextByWordCount(trimmedSentence, maximumWords: Self.targetTranscriptChunkWordCount)
        }
    }

    private func sentenceUnits(from text: String) -> [String] {
        let nsText = text as NSString
        var units: [String] = []

        nsText.enumerateSubstrings(
            in: NSRange(location: 0, length: nsText.length),
            options: [.bySentences, .substringNotRequired]
        ) { _, range, _, _ in
            guard range.location != NSNotFound else { return }
            let sentence = nsText.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sentence.isEmpty else { return }
            units.append(sentence)
        }

        return units
    }

    private func packedTranscriptChunks(from units: [String]) -> [String] {
        guard !units.isEmpty else { return [] }

        var chunks: [String] = []
        var currentUnits: [String] = []
        var currentWordCount = 0

        for unit in units {
            let unitWordCount = max(1, wordCount(in: unit))
            let exceedsWordLimit = !currentUnits.isEmpty &&
                (currentWordCount + unitWordCount) > Self.maximumTranscriptChunkWordCount

            if exceedsWordLimit {
                chunks.append(currentUnits.joined(separator: " "))
                currentUnits = [unit]
                currentWordCount = unitWordCount
                continue
            }

            currentUnits.append(unit)
            currentWordCount += unitWordCount
        }

        if !currentUnits.isEmpty {
            chunks.append(currentUnits.joined(separator: " "))
        }

        return chunks
    }

    private func splitTextByWordCount(_ text: String, maximumWords: Int) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return [] }

        var chunks: [String] = []
        var startIndex = 0

        while startIndex < words.count {
            let endIndex = min(startIndex + maximumWords, words.count)
            let chunk = words[startIndex..<endIndex].joined(separator: " ")
            chunks.append(chunk)
            startIndex = endIndex
        }

        return chunks
    }

    private func wordCount(in text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    private func normalizedDiarizationSegments(
        _ segments: [SpeakerSegment],
        audioDuration: TimeInterval
    ) -> [SpeakerSegment] {
        let clampedSegments: [SpeakerSegment] = segments
            .compactMap { segment in
                let start = max(0, min(segment.startTime, audioDuration))
                let end = max(0, min(segment.endTime, audioDuration))
                guard end > start else { return nil }
                return SpeakerSegment(
                    speaker: segment.speaker,
                    startTime: start,
                    endTime: end,
                    confidence: segment.confidence
                )
            }
            .sorted { $0.startTime < $1.startTime }

        guard !clampedSegments.isEmpty else { return [] }

        var mergedSegments: [SpeakerSegment] = []
        mergedSegments.reserveCapacity(clampedSegments.count)

        for segment in clampedSegments {
            guard let previous = mergedSegments.last else {
                mergedSegments.append(segment)
                continue
            }

            let gap = segment.startTime - previous.endTime
            let sameSpeaker = previous.speaker.id == segment.speaker.id

            if sameSpeaker && gap <= Self.diarizationMergeGapSeconds {
                let previousDuration = max(previous.duration, 0.001)
                let currentDuration = max(segment.duration, 0.001)
                let combinedDuration = previousDuration + currentDuration
                let weightedConfidence = (
                    previous.confidence * Float(previousDuration) +
                    segment.confidence * Float(currentDuration)
                ) / Float(combinedDuration)

                let mergedSpeaker = Speaker(
                    id: previous.speaker.id,
                    label: previous.speaker.label,
                    embedding: previous.speaker.embedding ?? segment.speaker.embedding
                )

                let merged = SpeakerSegment(
                    speaker: mergedSpeaker,
                    startTime: previous.startTime,
                    endTime: max(previous.endTime, segment.endTime),
                    confidence: weightedConfidence
                )

                mergedSegments[mergedSegments.count - 1] = merged
            } else {
                mergedSegments.append(segment)
            }
        }

        return mergedSegments
    }

    private func extractAudioData(
        samples: [Float],
        sampleRate: Int,
        startTime: TimeInterval,
        endTime: TimeInterval
    ) -> Data? {
        guard sampleRate > 0, !samples.isEmpty else { return nil }

        let startIndex = max(0, min(samples.count - 1, Int((startTime * Double(sampleRate)).rounded(.down))))
        let endIndex = max(startIndex, min(samples.count, Int((endTime * Double(sampleRate)).rounded(.up))))
        guard endIndex > startIndex else { return nil }

        let minimumSamples = Int(Double(sampleRate) * Self.minimumSegmentDurationSeconds)
        guard (endIndex - startIndex) >= minimumSamples else { return nil }

        let segmentSamples = Array(samples[startIndex..<endIndex])
        return segmentSamples.withUnsafeBufferPointer { pointer in
            Data(buffer: pointer)
        }
    }

    private func prepareSpeakerDiarizer() async throws -> any SpeakerDiarizer {
        let diarizer = getOrCreateSpeakerDiarizer()
        await diarizer.clearKnownSpeakers()

        guard let speakerIdentityService else {
            return diarizer
        }

        for speaker in try speakerIdentityService.knownSpeakers() {
            try await diarizer.registerKnownSpeaker(speaker)
        }

        return diarizer
    }

    private func getOrCreateSpeakerDiarizer() -> any SpeakerDiarizer {
        if let speakerDiarizer {
            return speakerDiarizer
        }

        let created = speakerDiarizerFactory()
        speakerDiarizer = created
        return created
    }

    private static func defaultEngineFactory(
        provider: ModelManager.ModelProvider
    ) throws -> any TranscriptionEngine {
        switch provider {
        case .whisperKit:
            return WhisperKitEngine()
        case .parakeet:
            return ParakeetEngine()
        case .appleSpeech:
            return AppleSpeechEngine()
        default:
            throw TranscriptionError.modelLoadFailed("Provider \(provider.rawValue) not supported locally")
        }
    }

    private func getDownloadBase() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Pindrop", isDirectory: true)
    }

    private func getStreamingModelBase() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    private func applyStreamingCallbacks() {
        guard let streamingEngine else { return }

        streamingEngine.setTranscriptionCallback { [weak self] result in
            guard !result.isFinal else { return }
            Task { @MainActor [weak self] in
                self?.streamingPartialCallback?(result.text)
            }
        }

        streamingEngine.setEndOfUtteranceCallback { [weak self] text in
            Task { @MainActor [weak self] in
                self?.streamingFinalUtteranceCallback?(text)
            }
        }
    }

    private func dataToFloatArray(_ data: Data) -> [Float] {
        let floatCount = data.count / MemoryLayout<Float>.size
        var floatArray = [Float](repeating: 0, count: floatCount)

        data.withUnsafeBytes { rawBuffer in
            let floatBuffer = rawBuffer.bindMemory(to: Float.self)
            for index in 0..<floatCount {
                floatArray[index] = floatBuffer[index]
            }
        }

        return floatArray
    }
}
