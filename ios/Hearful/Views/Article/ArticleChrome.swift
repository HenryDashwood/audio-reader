import Combine
import SwiftUI

/// UIKit supplies both tab measurements and scroll visibility outside the SwiftUI tree.
@MainActor
final class ArticleControlsModel: ObservableObject {
    static let shared = ArticleControlsModel()

    /// True while she is reading down the page, when the controls go the way
    /// of the two system bars.
    @Published var hidden = false
}

/// Turns one finger gesture into at most one visibility change in each
/// direction. Tracking the gesture rather than `contentOffset` matters at the
/// ends of a page: a scroll view's rubber-band rebound changes its offset even
/// though the user has not reversed direction.
nonisolated struct ArticleChromeScrollTracker {
    private static let hideThreshold: CGFloat = 8
    /// Bringing controls back takes a more deliberate reversal than hiding
    /// them. A thumb wobbling during a long upward drag should not flash the
    /// furniture over the page again.
    private static let showThreshold: CGFloat = 24
    private static let topThreshold: CGFloat = 32

    private var directionAnchorY: CGFloat?
    private var hidden = false

    mutating func began(translationY: CGFloat, hidden: Bool) {
        directionAnchorY = translationY
        self.hidden = hidden
    }

    /// Returns a new hidden state only when the gesture actually crosses from
    /// one state to the other. Repeated callbacks in the same direction are
    /// deliberately silent, so SwiftUI does not restart the transition.
    mutating func changed(translationY: CGFloat, contentOffsetY: CGFloat) -> Bool? {
        guard let anchor = directionAnchorY else {
            directionAnchorY = translationY
            return nil
        }

        // Near the top, keep the controls available regardless of gesture
        // direction. Resetting the anchor here means the next downward read
        // is measured from where the article actually left its top.
        if contentOffsetY <= Self.topThreshold {
            directionAnchorY = translationY
            guard hidden else { return nil }
            hidden = false
            return false
        }

        let travelled = translationY - anchor
        if hidden {
            // Continuing to read down moves the anchor with the finger. Only a
            // genuine upward-scroll reversal can accumulate enough distance
            // to restore the controls.
            if travelled < 0 {
                directionAnchorY = translationY
                return nil
            }
            guard travelled >= Self.showThreshold else { return nil }
            hidden = false
            directionAnchorY = translationY
            return false
        }

        // The mirror while controls are visible: a downward finger movement
        // becomes the new high-water mark, so the upward reading distance is
        // measured from there rather than from the gesture's beginning.
        if travelled > 0 {
            directionAnchorY = translationY
            return nil
        }
        guard travelled <= -Self.hideThreshold else { return nil }
        hidden = true
        directionAnchorY = translationY
        return true
    }

    mutating func ended() {
        directionAnchorY = nil
    }
}

/// The shape of the tab bar, for the things that float above it.
///
/// Both the reader's controls and the mini player are capsules sitting over
/// the tab bar, and both want to be exactly as wide as it is. UIKit will not
/// say: `tabBar.frame` is the full width of the screen, and the capsule she
/// can actually see is the platter inside it. So it is measured, once, by
/// whichever screen is up.
@MainActor
final class TabBarMetrics: ObservableObject {
    static let shared = TabBarMetrics()

    /// The visible capsule's width. Nil when it could not be measured, which
    /// callers answer with a width of their own.
    @Published var pillWidth: CGFloat?
    /// Where the top of that capsule is, in the window's own terms.
    ///
    /// An absolute position rather than a gap, because the thing that needs it
    /// sits outside the tab bar's content and there is no reliable telling in
    /// advance where its own bottom edge falls — not the screen's edge, not
    /// the safe area's. Given both this and its own position it can work out
    /// the difference itself, which is the one sum that cannot be wrong.
    @Published var pillTop: CGFloat?

    /// Only used if the tab bar could not be measured, which would mean UIKit
    /// had rearranged itself under us. Furniture of roughly the right size
    /// beats furniture in the wrong place.
    static let fallbackWidth: CGFloat = 274

    /// A measurement that fails leaves the last good one standing.
    ///
    /// Nothing here is ever better off with no answer than with a slightly
    /// stale one: the tab bar does not move except on rotation, and a nil
    /// drops the mini player onto it. This used to happen on the way out of an
    /// article, when a last layout pass measured a tab bar the screen had
    /// already let go of and wrote the emptiness down.
    func measure(from tabBar: UITabBar?) {
        guard let tabBar, let platter = tabBar.subviews.first, tabBar.window != nil else {
            return
        }
        // A sanity check on a view we did not put there: anything that is not
        // plausibly the capsule is ignored, rather than moving the furniture
        // somewhere absurd.
        let frame = platter.frame
        guard frame.width > 120, frame.width <= tabBar.bounds.width, frame.height > 20 else {
            return
        }
        // Publishing an unchanged measurement invalidates ContentView and
        // lays out the probe again. Keep that cycle from feeding itself.
        let top = tabBar.convert(frame, to: nil).minY
        if pillWidth != frame.width { pillWidth = frame.width }
        if pillTop != top { pillTop = top }
    }
}

/// The bits of this screen's furniture that SwiftUI has no word for.
///
/// **All the furniture gets out of the way when she reads, together.** The
/// system will do a version of this on its own — `hidesBarsOnSwipe` for the
/// navigation bar, `tabBarMinimizeBehavior` for the tab bar — but each keeps
/// its own count of the scroll, and the capsule below keeps a third, so they
/// came and went at different moments: the controls back while the tab bar
/// was still a pill sitting over the words. So none of the system's versions
/// are used, and one reading of the scroll moves all three.
///
/// **The bars need telling what to watch.** UIKit hunts for a scroll view to
/// track when it is not told which one, and the one here is inside a web view
/// inside a representable, far enough off the path that the hunt comes back
/// empty — which is why the bars used to sit still through a whole article.
/// Naming it also hands UIKit the job of insetting the page clear of the bars
/// it now sits behind.
///
/// **And the controls need to know where the tab bar is.** Listen and Original
/// used to hang off the tab bar as a `UITabAccessory`, which meant the bar
/// grew wider on this screen than on every other — the system's own layout for
/// a bar carrying an accessory, and not ours to overrule. So they are drawn as
/// a capsule of our own instead, and this measures the bar underneath so the
/// two line up. `tabBar.frame` is the full width of the screen and would put
/// them off both ends; the visible capsule is the platter inside it.
struct ArticleChrome: UIViewControllerRepresentable {
    /// The article's scrolling. Arrives a moment after the screen does, since
    /// the web view has to exist first.
    let tracking: UIScrollView?

    func makeUIViewController(context: Context) -> ArticleChromeController {
        ArticleChromeController()
    }

    func updateUIViewController(_ chrome: ArticleChromeController, context: Context) {
        chrome.track(tracking)
    }
}

final class ArticleChromeController: UIViewController {
    private weak var tabs: UITabBarController?
    private weak var navigation: UINavigationController?
    private weak var tracked: UIScrollView?
    private var named = false
    private weak var panGesture: UIPanGestureRecognizer?
    private var scrollTracker = ArticleChromeScrollTracker()

    /// Name the article's scroll view to the bars at both ends of it, and
    /// watch it ourselves for the one thing UIKit will not do for us: taking
    /// our own capsule away while she is reading down the page.
    ///
    /// Called both when the scroll view turns up and when this screen does,
    /// since either can be second, and said once rather than on every redraw.
    func track(_ scrollView: UIScrollView?) {
        if let scrollView, scrollView !== tracked {
            stopWatching()
            tracked = scrollView
            named = false
            watch(scrollView)
        }
        guard !named, let tracked, let parent else { return }
        parent.setContentScrollView(tracked, for: .all)
        named = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tabs = tabBarController ?? Self.findTabBarController(near: view)
        navigation = navigationController ?? Self.findNavigationController(containing: view)
        // Nothing of UIKit's own: neither the tab bar shrinking to a pill on
        // its reckoning of the scroll, nor `hidesBarsOnSwipe` on the
        // navigation bar. Both are good behaviour on their own and wrong
        // together, because each keeps its own time — so all three pieces of
        // furniture move on the one signal from `watch` below instead.
        tabs?.tabBarMinimizeBehavior = .never
        named = false
        track(nil)
        ArticleControlsModel.shared.hidden = false
        setBarsHidden(false, animated: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // All of it undone: every other screen in the app wants its navigation
        // bar where it left it, and none of them want these two buttons.
        setBarsHidden(false, animated: false)
        parent?.setContentScrollView(nil, for: .all)
        stopWatching()
        tracked = nil
        named = false
        tabs?.tabBarMinimizeBehavior = .never
        tabs = nil
        navigation = nil
        ArticleControlsModel.shared.hidden = false
    }

    /// The one signal the whole screen's furniture moves on: away while she
    /// reads down the page, back when she scrolls up. The navigation bar is
    /// told here, the tab bar and the capsule read it from the model, and so
    /// all three leave and return in the same moment.
    ///
    /// Nothing hides under VoiceOver. The gesture that brings the bars back is
    /// a scroll she has no reason to make when she is moving by element, and a
    /// back button that has gone with no obvious way to return it is worse
    /// than a screen with less room on it.
    private func watch(_ scrollView: UIScrollView) {
        guard !UIAccessibility.isVoiceOverRunning else { return }
        let gesture = scrollView.panGestureRecognizer
        gesture.addTarget(self, action: #selector(scrollGestureChanged(_:)))
        panGesture = gesture
    }

    private func stopWatching() {
        panGesture?.removeTarget(self, action: #selector(scrollGestureChanged(_:)))
        panGesture = nil
        scrollTracker.ended()
    }

    @objc private func scrollGestureChanged(_ gesture: UIPanGestureRecognizer) {
        guard let scrollView = tracked else { return }
        // The scroll view's bounds move under the finger, so measuring in its
        // coordinate space makes a steady drag look stationary or reversed.
        // The window does not move and gives the gesture a stable direction.
        let translationY = gesture.translation(in: scrollView.window).y
        switch gesture.state {
        case .began:
            scrollTracker.began(
                translationY: translationY,
                hidden: ArticleControlsModel.shared.hidden
            )
        case .changed:
            guard
                let hidden = scrollTracker.changed(
                    translationY: translationY,
                    contentOffsetY: scrollView.contentOffset.y
                )
            else { return }
            setBarsHidden(hidden, animated: true)
            withAnimation(.easeOut(duration: 0.25)) {
                ArticleControlsModel.shared.hidden = hidden
            }
        default:
            // Deceleration and the rubber-band rebound happen after the pan
            // ends. Neither is a new request to replay the chrome animation.
            scrollTracker.ended()
        }
    }

    /// Fade the system bars without removing them from the hierarchy. Their
    /// safe-area contribution and the web view's adjusted content inset stay
    /// constant, so the words remain under the finger throughout the drag.
    func setBarsHidden(_ hidden: Bool, animated: Bool) {
        let bars: [UIView] = [navigation?.navigationBar, tabs?.tabBar].compactMap { $0 }
        for bar in bars {
            // Do not carry a second, independent hidden state in hit testing.
            // UIKit already excludes a view once its alpha is effectively
            // zero. Leaving interaction enabled means a control remains
            // tappable for as long as it remains visible during the fade —
            // and, crucially, cannot be redrawn visible while still disabled.
            bar.accessibilityElementsHidden = hidden
        }
        let changes = {
            for bar in bars { bar.alpha = hidden ? 0 : 1 }
        }
        guard animated else {
            changes()
            return
        }
        UIView.animate(
            withDuration: 0.25,
            delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut],
            animations: changes)
    }

    /// Background representables are not always parented directly inside the
    /// tab/navigation controller, so the convenience properties can be nil.
    /// Resolve the visible containers through the window as a fallback.
    private static func findTabBarController(near view: UIView) -> UITabBarController? {
        guard let root = view.window?.rootViewController else { return nil }
        return findTabBarController(in: root)
    }

    private static func findTabBarController(
        in controller: UIViewController
    ) -> UITabBarController? {
        if let tabs = controller as? UITabBarController { return tabs }
        for child in controller.children {
            if let found = findTabBarController(in: child) { return found }
        }
        if let presented = controller.presentedViewController {
            return findTabBarController(in: presented)
        }
        return nil
    }

    private static func findNavigationController(
        containing view: UIView
    ) -> UINavigationController? {
        guard let root = view.window?.rootViewController else { return nil }
        return findNavigationController(in: root, containing: view)
    }

    private static func findNavigationController(
        in controller: UIViewController, containing view: UIView
    ) -> UINavigationController? {
        if let navigation = controller as? UINavigationController,
            view.isDescendant(of: navigation.view)
        {
            return navigation
        }
        for child in controller.children {
            if let found = findNavigationController(in: child, containing: view) { return found }
        }
        if let presented = controller.presentedViewController {
            return findNavigationController(in: presented, containing: view)
        }
        return nil
    }
}
