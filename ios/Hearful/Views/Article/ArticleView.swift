import AppIntents
import SwiftUI
import WebKit

/// Render the original HTML so images and links survive alongside spoken text.
struct ArticleView: View {
    let episode: Episode
    private let api: HearfulAPIProtocol
    private let cache: OfflineCache
    private let learnedWordCount: (Int) -> Void

    init(
        episode: Episode,
        api: HearfulAPIProtocol = HearfulAPI(),
        cache: OfflineCache = .shared,
        learnedWordCount: @escaping (Int) -> Void = { _ in }
    ) {
        self.episode = episode
        self.api = api
        self.cache = cache
        self.learnedWordCount = learnedWordCount
    }

    var body: some View {
        // Navigation can replace the selected episode in an existing destination.
        // Scope all reader state to that episode: feed articles commonly share
        // a nil contentID, so a content-version task alone cannot detect a switch.
        ArticleReaderView(
            episode: episode, api: api, cache: cache, learnedWordCount: learnedWordCount
        )
        .id(episode.id)
    }

    /// The gap between one piece of floating furniture and the next.
    static let gap: CGFloat = 10
}

private struct ArticleReaderView: View {
    private let originalEpisode: Episode
    @State private var currentPlaybackID = PlaybackCoordinator.shared.currentEpisode?.id
    @State private var replacementEpisode: Episode?
    private var episode: Episode { replacementEpisode ?? originalEpisode }
    /// Hands the newly available length back to whichever list opened the
    /// article. Its row otherwise keeps the older episode snapshot whose
    /// count was unknown before extraction.
    let learnedWordCount: (Int) -> Void
    @StateObject private var model: ArticleTextModel
    /// The article's own scrolling, handed to the bars so they know what to
    /// get out of the way of. UIKit will hunt for a scroll view to track when
    /// it is not told, and it does not find this one: it belongs to a web
    /// view, three layers inside a representable, rather than to the screen.
    @State private var articleWebView: WKWebView?
    /// The feed page opened from the linked publication name in the byline.
    @State private var openFeed: PodcastResult?
    @State private var linkSaveMessage: String?
    @State private var linkSaveFailed = false
    /// Not read directly — it is here so a change of text size redraws the
    /// page, since the web view is sized in points we hand it rather than by
    /// anything that scales on its own.
    @Environment(\.dynamicTypeSize) private var typeSize

    init(
        episode: Episode,
        api: HearfulAPIProtocol = HearfulAPI(),
        cache: OfflineCache = .shared,
        learnedWordCount: @escaping (Int) -> Void = { _ in }
    ) {
        self.originalEpisode = episode
        self.learnedWordCount = learnedWordCount
        _model = StateObject(wrappedValue: ArticleTextModel(api: api, cache: cache))
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        // NSUserActivity provides Siri context on the Xcode 26 SDK too; the
        // direct SwiftUI appEntityIdentifier modifier needs a newer SDK.
        .userActivity("com.henrydashwood.hearful.readArticle", element: episode) { episode, activity in
            activity.title = episode.title
            activity.appEntityIdentifier = EntityIdentifier(for: EpisodeEntity.self, identifier: episode.id)
            activity.isEligibleForHandoff = false
        }
        .onAppear {
            ShortcutNavigation.viewedEpisodeID = episode.id
            ArticleFollowControl.shared.showReader(episodeID: episode.id)
        }
        .onDisappear {
            ArticleFollowControl.shared.hideReader(episodeID: episode.id)
            if ShortcutNavigation.viewedEpisodeID == episode.id { ShortcutNavigation.viewedEpisodeID = nil }
        }
        // The article runs the whole height of the screen, under the back
        // button and the clock at one end and under the tab bar at the other,
        // rather than stopping dead against them. Prose that ends in a hard
        // line an inch above the bottom of the screen looks like a page torn
        // off; prose that slides under a pane of glass looks like a page.
        //
        // It is also what the bars themselves are waiting for. They shrink out
        // of the way of a scroll only while something is scrolling underneath
        // them, so this is the difference between bars that get out of the way
        // and bars that sit there.
        .ignoresSafeArea()
        // No title in the bar: it is the same sentence as the heading the
        // article opens with, a foot below it, and the article's own is the
        // one that belongs to the page.
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .alert(
            linkSaveFailed ? "Could not save link" : "Link saved",
            isPresented: Binding(
                get: { linkSaveMessage != nil },
                set: { if !$0 { linkSaveMessage = nil } })
        ) {
            Button("OK", role: .cancel) { linkSaveMessage = nil }
        } message: {
            Text(linkSaveMessage ?? "")
        }
        .toolbar {
            // Native items keep every action available on iOS 26 as well as
            // newer runtimes, and provide the toolbar's standard hit targets.
            ToolbarItemGroup(placement: .topBarTrailing) {
                if currentPlaybackID != episode.id {
                    Button("Listen", systemImage: "play.fill") {
                        PlaybackCoordinator.shared.playReportingFailure(episode)
                    }
                }
                if episode.audioURL != nil {
                    DownloadButton(episode: episode)
                }
                if episode.link != nil || episode.audioURL == nil {
                    ArticleShareButton(episode: episode, contentID: model.exportContentID,
                                       textVersion: model.exportTextVersion, pdfReady: model.exportTextVersion != nil)
                }
                Button {
                    articleWebView?.findInteraction?.presentFindNavigator(showingReplace: false)
                } label: {
                    Image(systemName: "magnifyingglass")
                        .frame(width: 24, height: 24)
                }
                .accessibilityLabel("Find in this page")
                .disabled(articleWebView == nil)
                Button {
                    Feedback.shared.play(.opened)
                    NotificationCenter.default.post(name: .hearfulAskByVoice, object: nil)
                } label: {
                    Image(systemName: "mic.fill")
                        .frame(width: 24, height: 24)
                }
                .accessibilityLabel("Ask Magpie")
            }
        }
        // Both bars get out of the way when she scrolls, and the capsule with
        // them. Their views stay in the layout and fade rather than being
        // removed: changing the web view's automatic insets in the middle of
        // a drag is visible as a jump in the article.
        .background(ArticleChrome(tracking: articleWebView?.scrollView))
        .navigationDestination(item: $openFeed) { PodcastPreviewView(podcast: $0) }
        .onReceive(PlaybackCoordinator.shared.$currentEpisode) { current in
            currentPlaybackID = current?.id
            if episode.contentID == nil, let current, current.id == episode.id, current.contentID != nil {
                replacementEpisode = current
            }
        }
        .onReceive(SavedLibrary.shared.$episodes) { saved in
            if let updated = saved.first(where: { $0.id == episode.id }),
                updated.contentID != episode.contentID
            {
                replacementEpisode = updated
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulArticleCached)) { note in
            if note.object as? Int == episode.id {
                model.recoverCached(episodeID: episode.id, contentID: episode.contentID)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hearfulRetryOffline)) { _ in
            guard model.needsRetry else { return }
            Task { await model.load(episodeID: episode.id, contentID: episode.contentID) }
        }
        .task(id: episode.contentID) {
            if let wordCount = await model.load(episodeID: episode.id, contentID: episode.contentID) {
                learnedWordCount(wordCount)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            Spacer()
            ProgressView("Loading the article…")
            Spacer()
        case .failed(let message):
            // A podcast episode usually has no article behind it, but it does
            // have the blurb the feed carries, and that is what she opened the
            // page to read. An error here would be the app reporting that the
            // episode is not the kind of thing it happens to be.
            if let blurb = episode.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                !blurb.isEmpty
            {
                ArticleWebView(
                    document: ArticleDocument.page(
                        body: ArticleDocument.header(
                            title: episode.title, feedTitle: episode.feedTitle,
                            feedURL: episode.feedURL, author: episode.author,
                            publishedAt: episode.publishedAt)
                            + ArticleDocument.paragraphs(blurb),
                        pointSize: UIFont.preferredFont(forTextStyle: .body).pointSize, baseURL: episode.link),
                    baseURL: episode.link,
                    episodeID: episode.id,
                    speechText: nil,
                    openFeed: openContainingFeed,
                    saveLink: saveLink,
                    ready: { articleWebView = $0 })
            } else {
                // The same sentence the player would have read out, shown
                // instead.
                ContentUnavailableView(
                    "Nothing to show for this episode", systemImage: "doc.questionmark",
                    description: Text(message))
            }
        case .loaded(let article):
            VStack(spacing: 0) {
                if model.isOffline {
                    Label(
                        "Offline — showing saved text; images and videos need a connection",
                        systemImage: "wifi.slash"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }
                ArticleWebView(
                    document: document(for: article),
                    // Feeds write their pictures and links relative to the
                    // site they came from, so without the article's own
                    // address every image is a broken one.
                    baseURL: episode.link,
                    episodeID: episode.id,
                    speechText: article.text,
                    openFeed: openContainingFeed,
                    saveLink: saveLink,
                    ready: { articleWebView = $0 })
            }
        }
    }

    private func document(for article: ArticleTextModel.Article) -> String {
        ArticleDocument.page(
            body: ArticleDocument.header(
                title: episode.title, feedTitle: episode.feedTitle,
                feedURL: episode.feedURL, author: episode.author,
                publishedAt: episode.publishedAt)
                + ArticleDocument.articleBody(article.body),
            pointSize: UIFont.preferredFont(forTextStyle: .body).pointSize, baseURL: episode.link)
    }

    private func openContainingFeed() {
        guard let title = episode.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty,
            let feedURL = episode.feedURL
        else { return }
        openFeed = PodcastResult(
            title: title,
            feedURL: feedURL,
            publisher: nil,
            episodeCount: nil,
            artworkURL: episode.imageURL)
    }

    private func saveLink(_ url: URL) {
        do {
            try SavedLibrary.shared.queueLink(url)
            linkSaveFailed = false
            linkSaveMessage = "Saved on this device. Magpie will prepare the linked article when connected."
            Task { await SavedLibrary.shared.prepareQueuedLinks() }
        } catch {
            linkSaveFailed = true
            linkSaveMessage = error.localizedDescription
            Feedback.shared.play(.failed)
        }
    }
}
