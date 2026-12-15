import AVFoundation
import Combine
import OSLog

/// The word the system voice is about to speak, in the complete plain-text
/// article. AVSpeechSynthesizer and NSString both count UTF-16 code units, so
/// the range can travel from the voice to WebKit without lossy conversion.
nonisolated struct ArticleSpokenLocation: Equatable, Sendable {
    let episodeID: Int
    let rangeInArticle: NSRange
}

/// An immutable source identity and a text coordinate, retained when the reading
/// marker disappears. Events carry their own outgoing item rather than inspecting
/// whichever item the coordinator has selected by the time a report runs.
nonisolated struct ArticlePlaybackContext: Equatable, Sendable {
    let episodeID: Int
    let playbackID: UUID
    let progress: ArticleProgressState
    var offsetUTF16: Int
    var completed = false
    var hasPlayed = false
    var sample: ArticleProgressSample {
        ArticleProgressSample(textVersion: progress.textVersion, contentID: progress.contentID,
            offsetUTF16: offsetUTF16, completed: completed)
    }
}
nonisolated enum ArticlePlaybackEvent: Sendable {
    case prepared(ArticlePlaybackContext)
    case sample(ArticlePlaybackContext, flush: Bool)
}

/// Reads articles aloud with the on-device voice, presenting itself to the
/// rest of the app exactly like audio playback: an (estimated) timeline in
/// seconds, so the scrubber, skip buttons, saved positions and lock screen
/// behave the same as for podcast audio.
///
/// Speech is spoken live by AVSpeechSynthesizer — the identical pipeline to
/// Speak Screen and VoiceOver, and the only one Apple's higher-quality
/// voices render cleanly. (Offline rendering via `write()` produced clipped
/// syllables with enhanced/premium voices; an earlier time-stretching design
/// needed it, but speed now comes from the synthesiser's own speaking rate,
/// so nothing does.) Chunks map speech onto the timeline and keep seeking
/// responsive; the per-word callback drives progress within a chunk.
///
/// If article audio is ever rendered server-side (ElevenLabs et al.), those
/// items arrive as ordinary episodes with an audio_url and never reach this
/// class — nothing here needs to change.
@MainActor
final class ArticlePlayer: ObservableObject, SpeechSynthesizingDelegate {
    /// One player for the whole app, for the same reason as AudioPlayer: Siri
    /// intents run without any UI.
    static let shared = ArticlePlayer()

    @Published private(set) var currentEpisode: Episode?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published var isScrubbing = false
    @Published private(set) var playbackRate: Float = 1.0
    /// Exact text position for the on-screen reading marker. Nil before an
    /// article has started, and whenever article speech is no longer active.
    @Published private(set) var spokenLocation: ArticleSpokenLocation?

    private(set) var progressContext: ArticlePlaybackContext?
    let progressEvents = PassthroughSubject<ArticlePlaybackEvent, Never>()
    let bookmarkJournal: ArticleProgressJournal
    let progressScope: () -> String?
    var progressDrain: (() async -> Void)?
    private var sourceUTF16: [UInt16] = []
    @Published var progressError: String?

    private var synthesizer: SpeechSynthesizing
    private let makeSynthesizer: @MainActor () -> SpeechSynthesizing
    private let makeFallbackSynthesizer: @MainActor () -> SpeechSynthesizing
    /// Read the current passage with the system voice: the chosen one has
    /// failed on it twice. The next passage goes back to the chosen voice.
    private var useFallbackVoice = false
    private let activateAudioSession: @MainActor () throws -> Void
    private let isOffline: @MainActor () -> Bool
    private let loadDeadlineSleep: @MainActor @Sendable (Duration) async throws -> Void
    private(set) var awaitingWordPause = false
    private var needsInterruptionRecovery = false
    /// Speech failures on one passage. Counted per passage, not reset by
    /// hearing a word: a passage whose first sentences play and whose third
    /// always fails would otherwise restart every 20 seconds for ever.
    private var failuresInPassage = 0
    private var failedPassage: Int?
    /// Which voice `synthesizer` reads with; when Settings changes it, the next chunk gets a new synthesiser.
    private var synthesizerIdentity = SpeechSynthesizers.identity()
    private let api: HearfulAPIProtocol
    private let cache: OfflineCache
    private let defaults: UserDefaults
    private(set) var loadingError: String?
    var isReadyToPlay: Bool { script != nil }
    private var script: ArticleScript?
    private var chunkIndex = 0
    /// True once she asked for sound: speech starts as soon as text arrives.
    private var wantsPlayback = false
    /// Identity of the utterance now speaking; delegate callbacks for
    /// anything else (cancelled by a seek, a rate change, a new article)
    /// are stale and ignored.
    private var currentUtterance: ObjectIdentifier?
    private var loadTask: Task<Void, Never>?
    /// Mirrors the backend's teaser boundary. A linked saved copy below this
    /// size may have come from the old failed-extraction fallback, so give the
    /// server one chance to replace it before speaking it.
    private static let likelyTeaserCharacterLimit = 600
    /// Sounded when an article is read to the end. Injectable for tests.
    var feedback: FeedbackPlaying = Feedback.shared
    /// Announces that the article has been read to the end, for the
    /// coordinator to act on.
    let finished = PassthroughSubject<Void, Never>()

    init(
        api: HearfulAPIProtocol = HearfulAPI(),
        cache: OfflineCache = .shared,
        synthesizer: SpeechSynthesizing? = nil,
        defaults: UserDefaults = .standard,
        bookmarkJournal: ArticleProgressJournal = .shared,
        progressScope: @escaping () -> String? = { ShortcutScope.current },
        makeSynthesizer: @escaping @MainActor () -> SpeechSynthesizing = SpeechSynthesizers.make,
        makeFallbackSynthesizer: @escaping @MainActor () -> SpeechSynthesizing = SpeechSynthesizers.makeFallback,
        activateAudioSession: @escaping @MainActor () throws -> Void = AudioSession.configureForPlayback,
        isOffline: @escaping @MainActor () -> Bool = { OfflineRecovery.shared.isOffline },
        loadDeadlineSleep: @escaping @MainActor @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) {
        self.api = api
        self.cache = cache
        self.bookmarkJournal = bookmarkJournal
        self.progressScope = progressScope
        let synthesizer = synthesizer ?? makeSynthesizer()
        self.synthesizer = synthesizer
        self.makeSynthesizer = makeSynthesizer
        self.makeFallbackSynthesizer = makeFallbackSynthesizer
        self.activateAudioSession = activateAudioSession
        self.isOffline = isOffline
        self.loadDeadlineSleep = loadDeadlineSleep
        self.defaults = defaults
        synthesizer.delegate = self
        playbackRate = PlaybackSpeedPreference.load(.article, defaults: defaults)
    }

    var progress: Double {
        duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
    }

    // MARK: - Playback

    /// Loads the article's text without speaking, so the network fetch
    /// overlaps the spoken confirmation instead of following it.
    func prepare(_ episode: Episode) {
        guard episode.id != currentEpisode?.id || episode.contentID != currentEpisode?.contentID else { return }
        load(episode, andPlay: false)
    }

    /// Brings back the article she was reading, paused, with her position.
    /// Preloading the text also rebuilds its estimated timeline, so the
    /// scrubber can show the saved position and time remaining before she
    /// presses Play.
    func restore(_ episode: Episode) {
        guard currentEpisode == nil else { return }
        load(episode, andPlay: false)
    }

    func play(_ episode: Episode) {
        var selected = episode
        if episode.id == currentEpisode?.id, episode.contentID == currentEpisode?.contentID, script != nil {
            // Older servers still resume locally when offline. A modern text
            // bookmark replaces this fallback after the explicit refresh.
            selected.positionSeconds = currentTime
        }
        load(selected, andPlay: true)
    }

    func pause() {
        wantsPlayback = false
        if synthesizer.isSpeaking, !awaitingWordPause {
            // .word, not .immediate: stopping mid-word sounds like a fault.
            let accepted = synthesizer.pauseSpeaking(at: .word)
            awaitingWordPause = accepted && !synthesizer.isPaused && currentUtterance != nil
        }
        isPlaying = false
        publishProgress(flush: true)
    }

    /// A call or an alarm has taken the audio.
    ///
    /// Retire the speech engine as well as its utterance: after Siri, even a
    /// new utterance on the old engine can be silently ignored. Recreate it
    /// once the session can activate again, keeping the article and passage.
    func pauseForInterruption() {
        wantsPlayback = false
        needsInterruptionRecovery = true
        cancelSpeech(clearingLocation: false)
        isPlaying = false
        publishProgress(flush: true)
    }

    /// A refused audio-session activation is retriable by the coordinator.
    var isStuckAfterPlayRequest: Bool { wantsPlayback && script != nil && !isPlaying }

    private enum ResumeAction {
        case awaitWordBoundary
        case continueQueuedSpeech
        case speakCurrentChunk
        case loadText
    }

    private var resumeAction: ResumeAction {
        if synthesizer.isPaused && !needsInterruptionRecovery { return .continueQueuedSpeech }
        if awaitingWordPause { return .awaitWordBoundary }
        return script == nil ? .loadText : .speakCurrentChunk
    }

    /// A live speech queue can continue immediately without reloading text.
    var hasPausedSpeech: Bool { resumeAction == .continueQueuedSpeech }

    func resume() {
        guard let episode = currentEpisode else { return }
        wantsPlayback = true
        switch resumeAction {
        case .awaitWordBoundary:
            // The current utterance is still speaking. Keep Play/Pause responsive
            // while the delegate waits for the engine to reach the boundary.
            isPlaying = true
        case .continueQueuedSpeech:
            awaitingWordPause = false
            guard activateSessionForSpeech() else { return }
            synthesizer.continueSpeaking()
            isPlaying = true
            progressContext?.hasPlayed = true
            publishProgress(flush: false)
        case .speakCurrentChunk:
            speakCurrentChunk()
        case .loadText:
            load(episode, andPlay: true)
        }
    }

    func toggle() {
        isPlaying ? pause() : resume()
    }

    func skip(by seconds: TimeInterval) {
        seek(to: currentTime + seconds)
    }

    func seek(to seconds: TimeInterval) {
        guard let script, let index = script.index(at: min(max(seconds, 0), script.duration)) else {
            // Text not loaded yet (restored, never resumed): remember where
            // she wants to be, and the load will start there.
            currentTime = max(seconds, 0)
            return
        }
        chunkIndex = index
        if wantsPlayback {
            // Deliberately not set here as well: speakCurrentChunk lands
            // currentTime on this chunk's start itself, and setting it twice
            // publishes the same position to everything downstream twice.
            speakCurrentChunk()
        } else {
            currentTime = script.chunks[index].start
            cancelSpeech()
            publishChunkStart(index, in: script)
        }
        publishProgress(flush: true)
    }

    /// Restarts the current chunk at the new speaking rate — a small rewind,
    /// the price of the voice actually talking faster rather than being
    /// stretched (stretching is what made fast speech sound smeared).
    func setPlaybackRate(_ rate: Float) {
        let clamped = PlaybackSpeedPreference.clamped(rate)
        guard clamped != playbackRate else { return }
        playbackRate = clamped
        PlaybackSpeedPreference.save(clamped, for: .article, defaults: defaults)
        if wantsPlayback, script != nil {
            speakCurrentChunk()
        }
    }

    /// The synthesiser's rate knob for a listener-facing multiplier.
    ///
    /// The scale is nonlinear: 0.0–1.0, where 0.5 is normal speech and 1.0
    /// is roughly four times it. Mapping the multiplier onto that quarter
    /// slope keeps spoken speeds close to their labels; being a shade off is
    /// fine — what matters is natural-sounding steps, not stopwatch accuracy.
    static func utteranceRate(for multiplier: Float) -> Float {
        if multiplier == 1 { return AVSpeechUtteranceDefaultSpeechRate }
        if multiplier > 1 {
            return min(0.5 + (multiplier - 1) / 4, 0.95)
        }
        // Below normal the same slope feels too subtle; slowing is rare and
        // gentle steps are kinder than a crawl.
        return max(0.5 - (1 - multiplier) * 0.3, 0.3)
    }

    /// Called when audio playback takes over: stop making sound, keep state.
    func deactivate() {
        publishProgress(flush: true)
        wantsPlayback = false
        cancelSpeech()
        isPlaying = false
    }

    /// Stops and unloads, leaving nothing loaded at all. The episode is
    /// published as nil before the clock is wound back, for the reason given
    /// on AudioPlayer.clear().
    func clear() {
        loadTask?.cancel()
        loadTask = nil
        deactivate()
        currentEpisode = nil
        progressContext = nil
        sourceUTF16 = []
        progressError = nil
        loadingError = nil
        script = nil
        chunkIndex = 0
        currentTime = 0
        duration = 0
    }

    // MARK: - Loading

    /// Wait for the current load, including bookmark reconciliation or cache fallback.
    func waitForPendingLoad() async { await loadTask?.value }

    private func load(_ episode: Episode, andPlay: Bool) {
        // Resuming reloads the text to reconcile its bookmark. Its length is
        // already known; zeroing it until the reload lands showed the saved
        // position against a zero-length article, the bar pinned to the end.
        let sameText = script != nil && episode.id == currentEpisode?.id
            && episode.contentID == currentEpisode?.contentID
        loadTask?.cancel()
        deactivate()
        wantsPlayback = andPlay
        currentEpisode = episode
        progressContext = nil
        sourceUTF16 = []
        loadingError = nil
        script = nil
        chunkIndex = 0
        // Resume where she left off, same rules as audio: not if finished,
        // and not for the first few seconds.
        let resumeAt = episode.completed == true ? 0 : (episode.positionSeconds ?? 0)
        currentTime = resumeAt > 5 ? resumeAt : 0
        if !sameText { duration = 0 }
        PlaybackRestore.remember(episode, defaults: defaults)

        if andPlay { SpeechSynthesizers.warmUp() }

        loadTask = Task { [weak self, api, cache, loadDeadlineSleep] in
            guard !Task.isCancelled else { return }
            // ArticleView has already saved this exact payload after showing
            // it. Reading must use the same copy first: asking the server for
            // text we can see makes a brief outage turn a readable article
            // into a spoken network error.
            let scope = ShortcutScope.current
            let saved = cache.article(episodeID: episode.id, contentID: episode.contentID, retainAutomatic: true)
            let savedMayBeFeedTeaser =
                episode.link != nil
                && (saved?.text.count ?? Self.likelyTeaserCharacterLimit)
                    < Self.likelyTeaserCharacterLimit
            if let saved, !saved.text.isEmpty, (!andPlay && !savedMayBeFeedTeaser) || self?.isOffline() == true {
                guard let self, !Task.isCancelled, self.currentEpisode?.id == episode.id else {
                    return
                }
                self.textLoaded(saved)
                return
            }

            do {
                // Existing text remains playable even when bookmark reconciliation
                // or an apparently connected network stalls. Late results cannot
                // replace a playback session that has already started locally.
                let (selection, article) = try await withVoiceDeadline(
                    seconds: saved == nil ? 20 : 2, sleep: loadDeadlineSleep
                ) { [weak self] in
                    if andPlay { await self?.progressDrain?() }
                    try Task.checkCancellation()
                    var selection = episode
                    if andPlay, let saved, saved.articleProgress != nil {
                        if let playback = try await api.articlePlayback(id: episode.id) {
                            if !savedMayBeFeedTeaser, let copy = playback.validatedCopy(saved) {
                                return (playback.episode, copy)
                            }
                            selection = playback.episode
                        } else {
                            selection = try await api.episode(id: episode.id)
                        }
                    }
                    try Task.checkCancellation()
                    let article = try await api.articleText(episodeID: episode.id, contentID: selection.contentID)
                    try Task.checkCancellation()
                    return (selection, article)
                }
                guard let self, !Task.isCancelled, self.currentEpisode?.id == episode.id,
                      ShortcutScope.current == scope else { return }
                if article.episodeID != episode.id || (selection.contentID != nil && article.contentID != selection.contentID) {
                    throw APIError(underlying: "The server returned a different article version")
                }
                guard !article.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw APIError(underlying: "The article has no readable text yet")
                }
                cache.saveArticle(article)
                self.currentEpisode = selection
                self.textLoaded(article)
            } catch {
                guard let self, !Task.isCancelled, self.currentEpisode?.id == episode.id,
                      ShortcutScope.current == scope else { return }
                // A suspicious short copy is still better than silence when
                // she is genuinely offline. Keep it as a fallback, but do not
                // use it to conceal an expired sign-in session.
                if (error as? APIError)?.isAuthFailure != true,
                    let saved,
                    !saved.text.isEmpty
                {
                    // Draining progress can acknowledge a pause report and
                    // advance both the journal revision and cached bookmark.
                    // The snapshot taken before that wait no longer matches
                    // the journal and would rewind to the previous session.
                    let latest = cache.article(episodeID: saved.episodeID, contentID: saved.contentID) ?? saved
                    self.textLoaded(latest)
                    return
                }
                self.loadFailed(with: error)
            }
        }
    }

    private func textLoaded(_ article: EpisodeText) {
        // A stale list can carry seconds from the old unversioned feed copy.
        // Learning a different version must never apply those seconds to it.
        if currentEpisode?.contentID != article.contentID {
            currentTime = 0
            currentEpisode?.positionSeconds = 0
            currentEpisode?.completed = false
        }
        currentEpisode?.contentID = article.contentID
        if let episode = currentEpisode { PlaybackRestore.remember(episode, defaults: defaults) }
        sourceUTF16 = Array(article.text.utf16)
        let loaded = ArticleScript(text: article.text)
        if let progress = article.articleProgress {
            guard progress.isValid, progress.textVersion == ArticleScript.textVersion(article.text),
                progress.contentID == article.contentID,
                progress.bookmark.map({ ArticleScript.isScalarBoundary($0.offsetUTF16, in: article.text) }) ?? true,
                let episode = currentEpisode
            else { loadFailed(with: APIError(underlying: "Invalid article bookmark")); return }
            var offset = episode.completed == true ? 0 : progress.bookmark?.offsetUTF16 ?? 0
            if let owner = progressScope() {
                do {
                    if let local = try bookmarkJournal.resume(owner: owner, episodeID: episode.id, progress: progress) {
                        offset = local.completed ? 0 : local.offsetUTF16
                    }
                } catch { progressError = "Your saved listening progress could not be read." }
            }
            guard ArticleScript.isScalarBoundary(offset, in: article.text) else {
                loadFailed(with: APIError(underlying: "Invalid saved article bookmark")); return
            }
            currentTime = loaded.index(atUTF16: offset).map { loaded.chunks[$0].start } ?? 0
            progressContext = ArticlePlaybackContext(episodeID: episode.id, playbackID: UUID(), progress: progress, offsetUTF16: offset)
            progressEvents.send(.prepared(progressContext!))
        }
        scriptLoaded(loaded)
    }

    private func scriptLoaded(_ loaded: ArticleScript) {
        loadingError = nil
        guard !loaded.isEmpty else {
            loadFailed(with: APIError(underlying: "article text was empty"))
            return
        }
        script = loaded
        duration = loaded.duration
        // Land on the chunk her saved position falls in; start exactly at its
        // beginning so no words are silently skipped.
        if let index = loaded.index(at: min(currentTime, loaded.duration)) {
            chunkIndex = index
            currentTime = loaded.chunks[index].start
        }
        if wantsPlayback {
            speakCurrentChunk()
        }
    }

    private func loadFailed(with error: Error) {
        loadingError =
            (error as? APIError)?.spokenResponse ?? "Sorry, I could not get the text of that article."
        let shouldSpeak = wantsPlayback
        wantsPlayback = false
        isPlaying = false
        // A launch restore and prepare() are silent preloads. If the network
        // is unavailable, leave the saved position waiting and try again when
        // she actually presses Play rather than announcing an error she did
        // not trigger.
        guard shouldSpeak else { return }
        // Silence tells a blind listener nothing: read the failure out.
        let message =
            (error as? APIError)?.spokenResponse
            ?? "Sorry, I could not get the text of that article."
        let utterance = AVSpeechUtterance(string: message)
        utterance.voice = SpeechVoice.current
        try? AudioSession.configureForPlayback()
        currentUtterance = nil  // its delegate callbacks must not advance chunks
        synthesizer.speak(utterance)
    }

    // MARK: - Speaking

    private func speakCurrentChunk() {
        guard let script, chunkIndex < script.chunks.count else { return }
        guard activateSessionForSpeech() else { return }
        let identity = useFallbackVoice ? "fallback" : SpeechSynthesizers.identity()
        if needsInterruptionRecovery || identity != synthesizerIdentity {
            cancelSpeech(clearingLocation: false)
            synthesizer.delegate = nil
            synthesizer = useFallbackVoice ? makeFallbackSynthesizer() : makeSynthesizer()
            synthesizer.delegate = self
            synthesizerIdentity = identity
            needsInterruptionRecovery = false
        }
        useFallbackVoice = false
        // Keep the marker present while one utterance replaces another; the
        // exact first word follows with the synthesiser's next callback.
        cancelSpeech(clearingLocation: false)
        currentTime = script.chunks[chunkIndex].start
        publishChunkStart(chunkIndex, in: script)
        let utterance = AVSpeechUtterance(string: script.chunks[chunkIndex].text)
        utterance.voice = SpeechVoice.current
        utterance.rate = Self.utteranceRate(for: playbackRate)
        utterance.postUtteranceDelay = 0.15
        currentUtterance = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
        if chunkIndex + 1 < script.chunks.count {
            synthesizer.prepare(
                script.chunks[chunkIndex + 1].text,
                startsNewParagraph: script.chunks[chunkIndex].endsParagraph)
        }
        progressContext?.hasPlayed = true
        isPlaying = true
        publishProgress(flush: false)
    }

    private func activateSessionForSpeech() -> Bool {
        do {
            try activateAudioSession()
            return true
        } catch {
            // Siri can announce its end before releasing the audio session.
            // Keep Play available, and do not enqueue speech into that session.
            cancelSpeech(clearingLocation: false)
            needsInterruptionRecovery = true
            isPlaying = false
            Logger(subsystem: "com.henrydashwood.hearful", category: "playback")
                .notice("Speech session is not ready to resume: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// Stops the synthesiser without letting stale delegate callbacks act:
    /// only didFinish for the current utterance advances playback, and a
    /// deliberate stop arrives as didCancel, which is ignored.
    private func cancelSpeech(clearingLocation: Bool = true) {
        awaitingWordPause = false
        currentUtterance = nil
        if clearingLocation { spokenLocation = nil }
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - SpeechSynthesizingDelegate

    func speechPaused(_ utterance: UtteranceID) {
        guard utterance == currentUtterance, awaitingWordPause, synthesizer.isPaused else { return }
        awaitingWordPause = false
        if wantsPlayback { resume() }
    }

    func speechFinished(_ utterance: UtteranceID) {
        chunkFinished(utterance)
    }

    func speechProgressed(to range: NSRange, of utterance: UtteranceID) {
        progressed(to: range, of: utterance)
    }

    func speechFailed(_ utterance: UtteranceID) {
        guard utterance == currentUtterance else { return }
        awaitingWordPause = false
        guard wantsPlayback, script != nil else { return }
        if failedPassage != chunkIndex {
            failedPassage = chunkIndex
            failuresInPassage = 0
        }
        failuresInPassage += 1
        let log = Logger(subsystem: "com.henrydashwood.hearful", category: "playback")
        // Rebuild the synthesiser, as after an interruption: its audio engine
        // or its renderer is the thing that died. The passage restarts from
        // its beginning. A second failure reads the passage with the system
        // voice, so one passage the natural voice cannot manage does not
        // strand her at the same spot every time she presses play.
        needsInterruptionRecovery = true
        switch failuresInPassage {
        case 1:
            log.error("Speech failed; restarting the passage on a new synthesiser")
        case 2:
            log.error("Speech failed again; reading the passage with the system voice")
            useFallbackVoice = true
        default:
            log.error("Speech failed on the system voice too; pausing")
            failedPassage = nil
            currentUtterance = nil
            wantsPlayback = false
            isPlaying = false
            publishProgress(flush: true)
            feedback.play(.failed)
            return
        }
        speakCurrentChunk()
    }

    private func chunkFinished(_ finished: ObjectIdentifier) {
        guard finished == currentUtterance else { return }
        awaitingWordPause = false
        guard wantsPlayback, let script else { return }
        failedPassage = nil
        chunkIndex += 1
        if chunkIndex < script.chunks.count {
            speakCurrentChunk()
        } else {
            // Only the final utterance finishing completes the article.
            wantsPlayback = false
            progressContext?.offsetUTF16 = sourceUTF16.count
            progressContext?.completed = true
            publishProgress(flush: true)
            isPlaying = false
            currentTime = duration
            chunkIndex = 0
            currentUtterance = nil
            // The same marker a finished episode gets: an article simply
            // stopping mid-silence reads as a fault.
            feedback.play(.finished)
            // Qualified: the parameter of this method shadows the subject.
            self.finished.send()
        }
    }

    private func progressed(to range: NSRange, of speaking: ObjectIdentifier) {
        guard speaking == currentUtterance, isPlaying, !isScrubbing,
            let episode = currentEpisode, let script, chunkIndex < script.chunks.count
        else { return }
        let chunk = script.chunks[chunkIndex]
        let utteranceLength = (chunk.text as NSString).length
        let location = min(max(range.location, 0), utteranceLength)
        let available = max(utteranceLength - location, 0)
        let length = min(max(range.length, 0), available)
        spokenLocation = ArticleSpokenLocation(
            episodeID: episode.id,
            rangeInArticle: NSRange(
                location: chunk.textRange.location + location,
                length: length))
        if ArticleScript.isScalarBoundary(chunk.textRange.location + location, inUTF16: sourceUTF16) {
            progressContext?.offsetUTF16 = chunk.textRange.location + location
            publishProgress(flush: false)
        }
        let fraction = Double(location) / Double(max(utteranceLength, 1))
        currentTime = chunk.start + chunk.duration * min(fraction, 1)
    }

    /// A seek and a chunk transition have a meaningful position before the
    /// voice begins its next word. Publishing the zero-width start keeps the
    /// marker from lingering on the old line during that short gap.
    func cachedArticleProgress(episodeID: Int, contentID: Int?) -> ArticleProgressState? {
        return cache.article(episodeID: episodeID, contentID: contentID)?.articleProgress
    }

    func acceptArticleProgress(_ receipt: ArticleProgressReceipt, replacing observed: ArticleProgressState?, playbackID: UUID?) {
        let key: OfflineCache.Key = receipt.progress.contentID.map {
            .articleVersion(episodeID: receipt.episode.id, contentID: $0)
        } ?? .articleText(episodeID: receipt.episode.id)
        if var text = cache.load(EpisodeText.self, for: key), text.articleProgress == observed,
            ArticleScript.textVersion(text.text) == receipt.progress.textVersion, text.contentID == receipt.progress.contentID {
            text.articleProgress = receipt.progress
            cache.saveArticle(text, select: false)
        }
        if currentEpisode?.id == receipt.episode.id, progressContext?.playbackID == playbackID,
            currentEpisode?.contentID == receipt.episode.contentID {
            currentEpisode?.articleBookmark = receipt.progress.bookmark
            currentEpisode?.completed = receipt.episode.completed
            currentEpisode?.dismissed = receipt.episode.dismissed
        }
    }

    func applyRemoteBookmarkWhilePaused(_ receipt: ArticleProgressReceipt, playbackID: UUID?) {
        guard !wantsPlayback, !isPlaying, !isScrubbing,
            let context = progressContext, context.playbackID == playbackID,
            context.episodeID == receipt.episode.id, context.progress.contentID == receipt.progress.contentID,
            context.progress.textVersion == receipt.progress.textVersion,
            receipt.episode.completed != true, receipt.episode.dismissed != true,
            let bookmark = receipt.progress.bookmark, bookmark.textVersion == context.progress.textVersion,
            ArticleScript.isScalarBoundary(bookmark.offsetUTF16, inUTF16: sourceUTF16),
            let script, let index = script.index(atUTF16: bookmark.offsetUTF16)
        else { return }
        // Discard the paused utterance so lock-screen Play cannot continue its old word.
        cancelSpeech()
        chunkIndex = index
        currentTime = script.chunks[index].start
        publishChunkStart(index, in: script)
    }

    private func publishProgress(flush: Bool) {
        guard let context = progressContext, context.hasPlayed else { return }
        progressEvents.send(.sample(context, flush: flush))
    }

    private func publishChunkStart(_ index: Int, in script: ArticleScript) {
        guard let episode = currentEpisode, script.chunks.indices.contains(index) else { return }
        progressContext?.offsetUTF16 = script.chunks[index].textRange.location
        spokenLocation = ArticleSpokenLocation(
            episodeID: episode.id,
            rangeInArticle: NSRange(location: script.chunks[index].textRange.location, length: 0))
    }
}
