import SwiftUI

/// Opens the voice sheet, with a tick of haptic feedback standing in for the
/// sheet sliding up — the one part of tapping the microphone she cannot see.
/// The sheet starts listening on its own once it is there.
@MainActor
func openVoiceSheet(_ showingVoice: Binding<Bool>) {
    Feedback.shared.play(.opened)
    showingVoice.wrappedValue = true
}

struct ContentView: View {
    private enum AppTab: Hashable {
        case shows
        case latest
        case saved
        case settings
    }

    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var auth: AuthController
    @State private var showingVoice = false
    @State private var voiceInput: VoicePrompt.Input?
    @State private var voiceLaunchID = UUID()
    @State private var shortcutsPresented = false
    @State private var openShow: Show?
    @State private var showingNowPlaying = false
    @State private var selectedTab: AppTab = Self.initialTab
    @State private var lastContentTab: AppTab = Self.initialTab
    @State private var showsOpenEpisode: Episode?
    @State private var latestOpenEpisode: Episode?
    @State private var savedOpenEpisode: Episode?
    @State private var serverGeneration = 0

    @ObservedObject private var metrics = TabBarMetrics.shared
    @ObservedObject private var reader = ArticleControlsModel.shared

    /// Where a screenshot launch asked to start; Following otherwise.
    private static var initialTab: AppTab {
        switch ScreenshotRoute.requested {
        case .latest, .article: .latest
        case .settings: .settings
        case .following, .show, nil: .shows
        }
    }

    /// How far to raise the mini player so it sits on the tab bar rather than
    /// wherever this overlay happens to end. Where that edge lands is
    /// SwiftUI's business and not the same on every screen, so it is asked
    /// rather than assumed.
    private func lift(from proxy: GeometryProxy) -> CGFloat {
        guard let pillTop = metrics.pillTop else { return 0 }
        return max(0, proxy.frame(in: .global).maxY - pillTop)
    }

    var body: some View {
        Group {
            TabView(selection: $selectedTab) {
                Tab("Following", systemImage: "square.stack", value: .shows) {
                    LibraryView(
                        showingVoice: $showingVoice,
                        openEpisode: $showsOpenEpisode, openShow: $openShow)
                }
                Tab("Latest", systemImage: "clock", value: .latest) {
                    LatestView(
                        showingVoice: $showingVoice,
                        openEpisode: $latestOpenEpisode)
                }
                Tab("Saved", systemImage: "bookmark", value: .saved) {
                    SavedView(showingVoice: $showingVoice, openEpisode: $savedOpenEpisode)
                }
                Tab("Settings", systemImage: "gearshape", value: .settings) {
                    SettingsView()
                }
            }
            .id(serverGeneration)
            // Floating over the tab bar rather than pinned under it, and
            // taken away with everything else while she reads: the article's
            // own controls sit above this, and three pieces of furniture
            // leaving one at a time is what the reader looked like before.
            .overlay(alignment: .bottom) {
                GeometryReader { proxy in
                    if !reader.hidden {
                        MiniPlayer(showingNowPlaying: $showingNowPlaying)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            // Raised by however far this overlay's own bottom
                            // edge falls below the tab bar. Where that edge
                            // lands is SwiftUI's business and not the same on
                            // every screen, so it is asked rather than assumed.
                            .padding(.bottom, lift(from: proxy) + ArticleView.gap)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
            .background(TabBarProbe())
        }
        .sheet(isPresented: $showingNowPlaying) {
            NowPlayingView(openArticle: openArticleFromPlayer)
        }
        .sheet(isPresented: $shortcutsPresented) {
            NavigationStack {
                SiriShortcutsView().toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { shortcutsPresented = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showingVoice, onDismiss: { voiceInput = nil }) {
            VoiceSheet(
                accountID: auth.user?.id, initialInput: voiceInput,
                launchID: voiceLaunchID,
                viewedEpisode: selectedTab == .shows ? showsOpenEpisode : (selectedTab == .saved ? savedOpenEpisode : latestOpenEpisode)
            )
            // Consent needs a little more room than the microphone, but
            // still opens as a compact app-owned permission sheet rather
            // than a full-screen document. Once accepted, the familiar
            // medium voice sheet takes over.
            .presentationDetents(
                auth.user?.aiDataSharingConsented == true
                    ? [.medium, .large]
                    : [.fraction(0.68), .large]
            )
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await SavedLibrary.shared.refreshIfNeeded() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulRetryOffline)) { note in
            Task { await SavedLibrary.shared.retryIfDue(reset: note.object as? Bool == true) }
        }
        // The Saved tab may be off screen when another view changes the library.
        .onReceive(NotificationCenter.default.publisher(for: .hearfulSavedChanged)) { _ in
            SavedLibrary.shared.invalidateRefresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulEpisodeFiled)) { _ in
            SavedLibrary.shared.invalidateRefresh()
        }
        .task(id: auth.user?.id) {
            if auth.user != nil { await SavedLibrary.shared.refreshIfNeeded() }
        }
        .task {
            // The Ask Magpie intent may have run before this view existed.
            if VoicePrompt.consume() {
                voiceInput = VoicePrompt.takeInput()
                showingVoice = true
            }
            applyShortcutNavigation()
            OfflineRecovery.shared.start()
            await PlaybackRestore.restore()
            await EpisodeDownloads.shared.refreshAutomatic()
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulAskByVoice)) { _ in
            _ = VoicePrompt.consume()
            voiceInput = VoicePrompt.takeInput()
            // Back Tap and Siri must also restart an already-open voice sheet.
            voiceLaunchID = UUID()
            showingVoice = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulShortcutNavigation)) { _ in
            applyShortcutNavigation()
        }
        // Subscribing in the app (or by voice) changes which show names Siri
        // should recognise in phrases; tell it to refetch them.
        .onReceive(NotificationCenter.default.publisher(for: .hearfulSubscriptionsChanged)) { _ in
            HearfulShortcuts.updateAppShortcutParameters()
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulServerChanged)) { _ in
            SavedLibrary.shared.clear()
            OfflineCache.shared.clear()
            EpisodeDownloads.shared.clear()
            PlaybackCoordinator.shared.clear()
            ShortcutLibrary.shared.invalidate()
            serverGeneration += 1
        }
        .onChange(of: selectedTab) { _, tab in
            if tab != .settings { lastContentTab = tab }
        }
        // Playback's clock advances twice a second. Keeping its observer in a
        // tiny sibling means those ticks update the player without rebuilding
        // the tab and navigation hierarchy around a scrolling article.
        .background(PlaybackFailurePresenter())
    }

    private func applyShortcutNavigation() {
        guard let route = ShortcutNavigation.consume() else { return }
        switch route {
        case .destination(let destination):
            switch destination {
            case .latest:
                selectedTab = .latest
                latestOpenEpisode = nil
            case .following:
                selectedTab = .shows
                showsOpenEpisode = nil
                openShow = nil
            case .nowPlaying: showingNowPlaying = true
            case .shortcuts: shortcutsPresented = true
            }
        case .episode(let episode):
            selectedTab = .latest
            latestOpenEpisode = episode
        case .show(let show):
            selectedTab = .shows
            showsOpenEpisode = nil
            openShow = show
        }
    }

    /// Takes the player away and opens the episode without interrupting it.
    /// Settings has no article navigation of its own, so in that one case the
    /// user returns to whichever content tab they most recently used.
    private func openArticleFromPlayer(_ episode: Episode) {
        showingNowPlaying = false

        let destinationTab = selectedTab == .settings ? lastContentTab : selectedTab
        selectedTab = destinationTab
        switch destinationTab {
        case .shows:
            showsOpenEpisode = episode
        case .latest:
            latestOpenEpisode = episode
        case .saved:
            savedOpenEpisode = episode
        case .settings:
            // lastContentTab is only ever Following or Latest.
            break
        }
    }
}

/// Presents a terminal playback failure over whichever screen is open without
/// starting unsolicited speech. VoiceOver can read the alert, and an active
/// voice interaction owns its own spoken responses. Kept outside
/// ContentView's observation graph so ordinary position ticks remain local to
/// the mini/full players that actually draw them.
private struct PlaybackFailurePresenter: View {
    @ObservedObject private var playback = PlaybackCoordinator.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .alert(
                "Playback stopped",
                isPresented: Binding(
                    get: { playback.playbackFailure != nil },
                    set: { if !$0 { playback.dismissPlaybackFailure() } })
            ) {
                Button("Try Again") { playback.retryFailedPlayback() }
                Button("Cancel", role: .cancel) { playback.dismissPlaybackFailure() }
            } message: {
                Text(playback.playbackFailure?.message ?? "The episode could not be played.")
            }
    }
}

/// Asks for something to listen to, from wherever she is.
///
/// Every screen carries one, in the same corner, because the question "play me
/// something" is not about the page she happens to be on. It posts rather than
/// holding a binding: the sheet belongs to the root, and threading a binding
/// down through every navigation stack to reach a toolbar button is a lot of
/// plumbing for one notification.
struct MicToolbarButton: View {
    var body: some View {
        Button {
            Feedback.shared.play(.opened)
            NotificationCenter.default.post(name: .hearfulAskByVoice, object: nil)
        } label: {
            Image(systemName: "mic.fill")
        }
        .accessibilityLabel("Ask Magpie")
    }
}

/// Voice is now one way in among several, so it lives in a sheet rather than
/// being the whole screen. Opening it is itself the request to speak, so it
/// listens straight away; tapping it again asks for the next thing.
struct VoiceSheet: View {
    @StateObject private var controller: VoiceController
    @StateObject private var openingAnnouncement = VoiceOpeningAnnouncement()
    private let initialInput: VoicePrompt.Input?
    private let launchID: UUID
    @State private var showingConsent: AuthController.SessionOwner?
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var auth: AuthController
    @Environment(\.dismiss) private var dismiss

    init(
        accountID: String?, initialInput: VoicePrompt.Input? = nil, launchID: UUID = UUID(),
        viewedEpisode: Episode? = nil
    ) {
        self.initialInput = initialInput
        self.launchID = launchID
        let controller = VoiceController.live(telemetryAccountID: accountID)
        controller.remoteRequestsAllowed = false
        controller.viewedEpisode = viewedEpisode
        let shows = OfflineCache.shared.load([Show].self, for: .shows) ?? []
        let episodes = OfflineCache.shared.load([Episode].self, for: .recentEpisodes) ?? []
        controller.vocabulary = Array((shows.map(\.title) + episodes.prefix(50).map(\.title)).prefix(100))
        _controller = StateObject(wrappedValue: controller)
    }

    var body: some View {
        consentedBody
            .onAppear { controller.remoteRequestsAllowed = auth.user?.aiDataSharingConsented == true }
            .onChange(of: auth.user?.aiDataSharingConsented) { _, granted in
                controller.remoteRequestsAllowed = granted == true
            }
            .onChange(of: auth.sessionOwner) { _, _ in showingConsent = nil }
            .sheet(item: $showingConsent) { owner in
                AIDataSharingConsentView(owner: owner, onNotNow: { showingConsent = nil })
            }
    }

    private var consentedBody: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 24) {
                if auth.user?.aiDataSharingConsented != true {
                    Text("Playback commands work on this device.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Enable other voice requests") {
                        if auth.user == nil { Task { await auth.refreshUser() } }
                        else { showingConsent = auth.sessionOwner }
                    }
                }

                // The whole area is one button rather than a tap gesture over
                // a plain stack. Visually identical — she can still tap
                // anywhere without aiming, which is the point — but it is now
                // a control VoiceOver can find and describe, instead of an
                // invisible gesture sitting on top of some text.
                Button {
                    activate()
                } label: {
                    VStack(spacing: 24) {
                        Image(systemName: icon)
                            .font(.system(size: 96))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text(caption)
                            .font(.title3)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Ask Magpie")
                .accessibilityValue(caption)
                .accessibilityHint(
                    controller.state == .listening
                        ? "Double tap when you have finished speaking"
                        : "Double tap to interrupt and ask for something to listen to")

                // What the app believes it heard, which is the one thing she
                // cannot check by listening — and the thing that explains most
                // answers that look like the model being stupid. It is also
                // what gets sent back with her next sentence, so the exchange
                // on screen is exactly the exchange the model reads.
                if !controller.conversation.isEmpty
                    || !controller.liveUserText.isEmpty
                    || !controller.liveAssistantText.isEmpty
                {
                    TranscriptView(
                        turns: controller.conversation.turns,
                        liveUserText: controller.liveUserText,
                        liveAssistantText: controller.liveAssistantText
                    )
                    // Between the microphone and the close button: it is
                    // the record of what happened, which matters more than
                    // the escape hatch and less than the thing she came for.
                    .accessibilitySortPriority(0.5)
                }

                if let question = controller.clarification, controller.canChooseClarification {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(question.choices) { choice in
                                Button(choice.label) { Task { await controller.choose(choice) } }
                                    .buttonStyle(.bordered)
                                    .frame(minHeight: 44)
                                    .accessibilityHint("Answers Magpie's question")
                            }
                        }
                    }
                    .frame(maxHeight: 180)
                }

                // Only when listening has actually been refused: the trip to
                // Settings is otherwise a hunt through someone else's app.
                // Outside the button above, so it is reachable on its own.
                if controller.needsPermission {
                    Button("Open Settings") {
                        guard let url = URL(string: UIApplication.openSettingsURLString) else {
                            return
                        }
                        UIApplication.shared.open(url)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint(
                        "Opens Magpie's settings, where you can turn on the microphone"
                    )
                    .padding(.bottom, 32)
                }
            }
            .padding(.top, 40)
            // Read before the close button, which sits higher up the screen
            // and would otherwise be reached first. Landing on "Close" while
            // the screen says "double tap to speak" makes the instruction a
            // trap: the obvious gesture does the opposite of what it says.
            .accessibilitySortPriority(1)

            // The same reasoning as the player: a sheet you can open and not
            // close is worse than one you cannot open. Swiping it away has no
            // discoverable VoiceOver equivalent.
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityHint("Closes without asking for anything")
            // Last, deliberately. It is the escape hatch, not the purpose of
            // the screen, and the purpose should be what she meets first.
            .accessibilitySortPriority(0)
            .padding(.trailing, 8)
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityAction(.magicTap) { activate() }
        .accessibilityAction(.escape) { dismiss() }
        .onChange(of: controller.conversationEnded) { _, ended in
            if ended { dismiss() }
        }
        .onChange(of: controller.state) { _, state in
            // Once something is playing, the sheet has done its job.
            if case .playing = state { dismiss() }
        }
        // Closing the sheet is a change of mind, and it must reach the
        // microphone. Nothing here stops on its own: the recogniser would go
        // on listening to an empty room and then announce, seconds later and
        // over whatever she is doing by then, that it did not hear anything.
        //
        // On disappear rather than in the close button, because swiping the
        // sheet away is the other half of how it gets closed.
        .onDisappear { stopConversation() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { stopConversation() }
        }
        .task(id: launchID) {
            controller.cancel()
            if initialInput?.transcript == nil {
                guard await openingAnnouncement.prepare() else { return }
            }
            guard !Task.isCancelled, scenePhase != .background else { return }
            controller.remoteRequestsAllowed = auth.user?.aiDataSharingConsented == true
            await controller.beginCommand(
                transcript: initialInput?.transcript, recovering: initialInput?.recovering ?? false)
        }
    }

    private func activate() {
        openingAnnouncement.cancel()
        Task { await controller.activate() }
    }

    private func stopConversation() {
        openingAnnouncement.cancel()
        controller.cancel()
    }

    private var icon: String {
        switch controller.state {
        case .idle: "mic.circle.fill"
        case .preparing: "mic.circle"
        case .listening: "waveform.circle.fill"
        case .finalizing, .thinking: "ellipsis.circle.fill"
        case .playing: "speaker.wave.2.circle.fill"
        }
    }

    private var caption: String {
        if openingAnnouncement.isWaiting { return "Getting ready…" }
        return switch controller.state {
        case .idle:
            // "Tap anywhere" is right when a tap is what starts it. Under
            // VoiceOver the gesture is a double tap on the focused control,
            // and telling her to tap anywhere would be telling her to do the
            // one thing VoiceOver has taken away.
            controller.lastSpokenResponse.isEmpty
                ? (UIAccessibility.isVoiceOverRunning
                    ? "Double tap to say what you would like"
                    : "Tap anywhere and say what you would like")
                : controller.lastSpokenResponse
        case .preparing: "Getting ready…"
        case .listening: "Listening…"
        case .finalizing: "Finishing transcription…"
        case .thinking: "Thinking…"
        case .playing(let episode): "Playing \(episode.title)"
        }
    }
}

/// The exchange so far, oldest at the top.
///
/// Deliberately plain text rather than chat bubbles. Two people read this: she
/// hears it and does not need it, and whoever is helping her works out from it
/// why a request went wrong — for which the useful thing is an unambiguous
/// "this is what you said, this is what it heard", not a shape and a colour.
/// Each turn names its speaker in words, so it survives being read aloud, seen
/// at large type, or seen by someone who cannot tell the two tints apart.
struct TranscriptView: View {
    let turns: [ConversationTurn]
    var liveUserText = ""
    var liveAssistantText = ""

    /// Enough for the last few exchanges without crowding out the microphone,
    /// which she has to be able to hit without aiming. The sheet's large
    /// detent is how a longer history gets read.
    private static let maxHeight: CGFloat = 200

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Indices are stable identity here: the list only ever grows
                // within one exchange, and is cleared whole rather than
                // trimmed, so turn three stays turn three.
                ForEach(Array(turns.enumerated()), id: \.offset) { _, turn in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.name(of: turn.speaker))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(turn.text)
                            .font(.body)
                            .foregroundStyle(turn.speaker == .her ? .primary : .secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // One utterance is one thing to swipe past, and it reads
                    // as a sentence: "You said, play the Athelstan one."
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(Self.name(of: turn.speaker)) said: \(turn.text)")
                }
                if !liveUserText.isEmpty {
                    liveTurn(name: "You", text: liveUserText, isUser: true)
                }
                if !liveAssistantText.isEmpty {
                    liveTurn(name: "Magpie", text: liveAssistantText, isUser: false)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
        }
        // The newest turn is the one that matters, and it is at the bottom.
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: Self.maxHeight)
        // A container VoiceOver can step into and out of, rather than a run of
        // loose text between the microphone and the close button.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation")
    }

    private func liveTurn(name: String, text: String, isUser: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.body)
                .foregroundStyle(isUser ? .primary : .secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Partial dictation changes word by word. Let VoiceOver read the final
        // turn once rather than repeatedly interrupting itself for every edit.
        .accessibilityHidden(true)
    }

    private static func name(of speaker: ConversationTurn.Speaker) -> String {
        switch speaker {
        case .her: "You"
        case .app: "Magpie"
        }
    }
}

extension VoiceController {
    /// The real wiring. Kept out of the initialiser so tests can inject fakes.
    @MainActor
    static func live(telemetryAccountID: String? = nil) -> VoiceController {
        let canned = ProcessInfo.processInfo.environment["HEARFUL_FAKE_TRANSCRIPT"]
        let api = HearfulAPI()
        // Apple's DictationTranscriber uses the same model family as keyboard
        // Dictation, which is both faster and more accurate for these short
        // commands in real-device testing. The older Apple recogniser remains
        // available when the newer on-device model cannot initialise.
        let speech = FallbackSpeechRecognizer(
            preferred: AnalyzerSpeechRecognizer(), backup: SpeechRecognizer())
        return VoiceController(
            api: api,
            speech: canned.map(CannedSpeechRecognizer.init(transcript:)) ?? speech,
            speaker: Speaker(),
            player: PlaybackCoordinator.shared,
            feedback: Feedback.shared,
            telemetry: TelemetryReporter(api: api, accountID: telemetryAccountID),
            sessionContext: VoiceSessionContext.forAccount(telemetryAccountID, server: api.baseURL),
            conversationPreferences: { .load() })
    }
}

#Preview {
    ContentView()
}
