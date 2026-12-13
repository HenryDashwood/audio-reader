import Combine
import SwiftUI
import WebKit

/// Disable page scripts even for server-sanitised markup.
struct ArticleWebView: UIViewRepresentable {
    let document: String
    let baseURL: URL?
    let episodeID: Int
    /// The exact plain text handed to AVSpeechSynthesizer. Nil for a fallback
    /// blurb that is visible but is not this article player's script.
    let speechText: String?
    /// Opens the containing podcast or blog inside Magpie. All other links
    /// still leave for Safari.
    let openFeed: @MainActor () -> Void
    let saveLink: @MainActor (URL) -> Void
    /// Handed out so the bars can be told what to track, and so the toolbar
    /// has something to ask for a find bar.
    let ready: (WKWebView) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        ArticleVideoScript.add(to: configuration)
        ArticleHeadlineScript.add(to: configuration)
        // Article images still come from their publishers, but cookies and
        // other website data must not become a lasting browsing profile inside
        // a podcast app.
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        // The page paints no background of its own, so the app's shows
        // through and the article is the right colour in both appearances
        // without the web view having to be told which one it is in.
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        // WKWebView locks a drag to its initially detected axis; SwiftUI's
        // lists do not. An article is vertically scrollable too, so keeping
        // that lock only adds a small hesitation before the page follows a
        // changing finger direction.
        view.scrollView.isDirectionalLockEnabled = false
        configureScrollIndicator(
            on: view.scrollView,
            colorScheme: context.environment.colorScheme)
        // The page sits behind both bars, so its own content has to start and
        // stop clear of them — otherwise the first line is under the clock and
        // the last is under the tab bar for good.
        view.scrollView.contentInsetAdjustmentBehavior = .always
        // Out of the update pass: this is a value the enclosing view keeps,
        // and handing it over while that view is being built is a write in the
        // middle of a read.
        // WebKit's own find bar, which needs no script from us.
        view.isFindInteractionEnabled = true
        context.coordinator.attach(to: view, episodeID: episodeID, speechText: speechText)
        DispatchQueue.main.async { ready(view) }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        updateScrollIndicatorStyle(
            on: view.scrollView,
            colorScheme: context.environment.colorScheme)
        let documentChanged = context.coordinator.loaded != document
        context.coordinator.update(
            episodeID: episodeID,
            speechText: speechText,
            pageWillReload: documentChanged)
        // Reloading throws away the scroll position, so only when the page
        // has actually changed — which it does on a text-size change, and
        // otherwise on every redraw the player causes by ticking.
        guard documentChanged else { return }
        context.coordinator.loaded = document
        view.loadHTMLString(document, baseURL: ArticleVideoScript.readerURL)
    }

    /// WKWebView's default indicator is dark even when its transparent page
    /// sits over the app's dark background. Match SwiftUI lists by keeping the
    /// native indicator enabled and choosing a contrasting style explicitly.
    ///
    /// The article content still follows the safe areas, but the indicator
    /// has one fixed track. If UIKit adjusts that track for the floating bars,
    /// its thumb jumps whenever their controls fade in or out even though the
    /// content offset has not moved.
    private func configureScrollIndicator(on scrollView: UIScrollView, colorScheme: ColorScheme) {
        scrollView.showsVerticalScrollIndicator = true
        scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: 8, left: 0, bottom: 8, right: 2)
        updateScrollIndicatorStyle(on: scrollView, colorScheme: colorScheme)
    }

    /// Appearance can change while this view is alive. The indicator's
    /// geometry cannot: writing its insets again while a chrome transition
    /// redraws the representable makes the thumb recalculate in mid-drag.
    private func updateScrollIndicatorStyle(
        on scrollView: UIScrollView,
        colorScheme: ColorScheme
    ) {
        let style: UIScrollView.IndicatorStyle = colorScheme == .dark ? .white : .black
        guard scrollView.indicatorStyle != style else { return }
        scrollView.indicatorStyle = style
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.pauseAllMediaPlayback(completionHandler: nil)
        coordinator.detach(from: view)
    }

    func makeCoordinator() -> Coordinator { Coordinator(openFeed: openFeed, saveLink: saveLink) }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var loaded: String?
        let openFeed: @MainActor () -> Void
        let saveLink: @MainActor (URL) -> Void
        private weak var webView: WKWebView?
        private var spokenLocation: ArticleSpokenLocation?
        private var markerSubscription: AnyCancellable?
        private var episodeID = 0
        private var speechText: String?
        private var pageIsReady = false
        private var navigationGeneration = 0
        private var followState = ArticleReadingFollowState()
        private let marker = ArticleReadingMarkerView()
        private let followOwner = UUID()

        init(openFeed: @escaping @MainActor () -> Void, saveLink: @escaping @MainActor (URL) -> Void) {
            self.openFeed = openFeed
            self.saveLink = saveLink
        }

        func webView(
            _ webView: WKWebView,
            contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
            completionHandler: @escaping @MainActor (UIContextMenuConfiguration?) -> Void
        ) {
            completionHandler(ArticleLinkMenu.configuration(for: elementInfo.linkURL, save: saveLink))
        }

        func attach(to view: WKWebView, episodeID: Int, speechText: String?) {
            webView = view
            self.episodeID = episodeID
            self.speechText = speechText
            marker.alpha = 0
            view.scrollView.addSubview(marker)
            view.scrollView.panGestureRecognizer.addTarget(
                self, action: #selector(scrollGestureChanged(_:)))
            markerSubscription = ArticlePlayer.shared.$spokenLocation
                .removeDuplicates()
                .sink { [weak self] location in self?.receive(location) }
        }

        func update(episodeID: Int, speechText: String?, pageWillReload: Bool) {
            let episodeChanged = self.episodeID != episodeID
            let contentChanged = episodeChanged || self.speechText != speechText
            self.episodeID = episodeID
            self.speechText = speechText
            if episodeChanged {
                followState.reset()
                ArticleFollowControl.shared.clear(owner: followOwner)
            }
            if pageWillReload {
                navigationGeneration += 1
                pageIsReady = false
                marker.alpha = 0
                ArticleFollowControl.shared.clear(owner: followOwner)
                return
            }
            guard contentChanged else { return }
            marker.alpha = 0
            if pageIsReady { configureMarker() }
        }

        func detach(from view: WKWebView) {
            view.scrollView.panGestureRecognizer.removeTarget(
                self, action: #selector(scrollGestureChanged(_:)))
            markerSubscription = nil
            marker.removeFromSuperview()
            ArticleFollowControl.shared.clear(owner: followOwner)
            webView = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageIsReady = true
            // Reveal the affordance once when an article opens; after that it
            // behaves like every native list indicator and appears on scroll.
            webView.scrollView.flashScrollIndicators()
            configureMarker()
        }

        private func configureMarker() {
            guard pageIsReady, let webView, let speechText else { return }
            let generation = navigationGeneration
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                do {
                    // The page remains unable to run scripts. This app-owned
                    // bridge is explicitly installed in an isolated world.
                    try await ArticleReadingMarkerScript.install(in: webView)
                    guard self.pageIsReady, self.navigationGeneration == generation else { return }
                    _ = try await webView.callAsyncJavaScript(
                        "return globalThis.hearfulArticleMarker.configure(text);",
                        arguments: ["text": speechText],
                        in: nil,
                        contentWorld: ArticleReadingMarkerScript.world)
                    guard self.pageIsReady, self.navigationGeneration == generation else { return }
                    show(self.spokenLocation)
                } catch {
                    // A visual aid must never make the readable article fail.
                    if self.navigationGeneration == generation { marker.alpha = 0 }
                }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let loaded else { return }
            pageIsReady = false
            webView.loadHTMLString(loaded, baseURL: ArticleVideoScript.readerURL)
        }

        private func receive(_ location: ArticleSpokenLocation?) {
            spokenLocation = location
            show(location)
        }

        private func show(
            _ location: ArticleSpokenLocation?,
            forceFollow: Bool = false
        ) {
            guard pageIsReady, location?.episodeID == episodeID,
                let location, let webView, speechText != nil
            else {
                marker.alpha = 0
                ArticleFollowControl.shared.clear(owner: followOwner)
                return
            }
            let range = location.rangeInArticle
            let generation = navigationGeneration
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                do {
                    let result = try await webView.callAsyncJavaScript(
                        "return globalThis.hearfulArticleMarker.rectForRange(location, length);",
                        arguments: ["location": range.location, "length": range.length],
                        in: nil,
                        contentWorld: ArticleReadingMarkerScript.world)
                    guard location == self.spokenLocation,
                        self.pageIsReady, self.navigationGeneration == generation
                    else { return }
                    guard let values = result as? [String: Any],
                        let top = (values["top"] as? NSNumber)?.doubleValue,
                        let height = (values["height"] as? NSNumber)?.doubleValue
                    else {
                        self.marker.alpha = 0
                        return
                    }
                    self.placeMarker(
                        top: CGFloat(top),
                        height: CGFloat(height),
                        forceFollow: forceFollow,
                        in: webView)
                } catch {
                    if self.navigationGeneration == generation { marker.alpha = 0 }
                }
            }
        }

        private func placeMarker(
            top: CGFloat,
            height: CGFloat,
            forceFollow: Bool,
            in webView: WKWebView
        ) {
            let scrollView = webView.scrollView
            scrollView.bringSubviewToFront(marker)
            marker.backgroundColor = webView.tintColor
            let visibleTop = ArticleReadingMarkerLayout.visibleTop(
                domTop: top,
                adjustedContentInset: scrollView.adjustedContentInset)
            let frame = ArticleReadingMarkerLayout.frame(
                domTop: top,
                height: height,
                contentOffset: scrollView.contentOffset,
                adjustedContentInset: scrollView.adjustedContentInset)
            let changes = {
                self.marker.frame = frame
                self.marker.layer.cornerRadius = 2
                self.marker.alpha = 1
            }
            if UIAccessibility.isReduceMotionEnabled {
                changes()
            } else {
                UIView.animate(
                    withDuration: 0.2,
                    delay: 0,
                    options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut],
                    animations: changes)
            }

            updateFollowControl()

            guard forceFollow || followState.isFollowing,
                forceFollow || !UIAccessibility.isVoiceOverRunning,
                forceFollow || (!scrollView.isDragging && !scrollView.isDecelerating)
            else { return }
            let upperBand = max(webView.safeAreaInsets.top + 64, webView.bounds.height * 0.2)
            let lowerBand = webView.bounds.height * 0.72
            guard forceFollow || visibleTop < upperBand || visibleTop + height > lowerBand
            else { return }
            let minimumY = -scrollView.adjustedContentInset.top
            let maximumY = max(
                minimumY,
                scrollView.contentSize.height - scrollView.bounds.height
                    + scrollView.adjustedContentInset.bottom)
            let wordY = scrollView.contentOffset.y + visibleTop
            let targetY = min(max(wordY - webView.bounds.height * 0.34, minimumY), maximumY)
            scrollView.setContentOffset(
                CGPoint(x: scrollView.contentOffset.x, y: targetY),
                animated: !UIAccessibility.isReduceMotionEnabled)
        }

        @objc private func scrollGestureChanged(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .changed,
                abs(gesture.translation(in: gesture.view).y) >= 8,
                !UIAccessibility.isVoiceOverRunning,
                spokenLocation?.episodeID == episodeID,
                marker.alpha > 0
            else { return }
            // A deliberate scroll stays detached. Nothing silently starts
            // pulling the page again after an arbitrary timeout.
            followState.userDidScroll(whileReading: true)
            updateFollowControl()
        }

        private func updateFollowControl() {
            guard !followState.isFollowing, pageIsReady,
                spokenLocation?.episodeID == episodeID, speechText != nil
            else {
                ArticleFollowControl.shared.clear(owner: followOwner)
                return
            }
            ArticleFollowControl.shared.offer(owner: followOwner, episodeID: episodeID) { [weak self] in
                self?.resumeFollowing()
            }
        }

        private func resumeFollowing() {
            followState.resume()
            ArticleFollowControl.shared.clear(owner: followOwner)
            show(spokenLocation, forceFollow: true)
        }

        /// Links leave for Safari rather than navigating in place. A web view
        /// with no address bar, no back button and no way out is a trap, and
        /// this one is a reader, not a browser.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard navigationAction.navigationType == .linkActivated,
                let url = navigationAction.request.url
            else {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            if url.scheme == "hearful", url.host() == "feed" {
                openFeed()
            } else {
                UIApplication.shared.open(url)
            }
        }
    }
}
