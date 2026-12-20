#if os(iOS)
import WebKit

/// A tap or chapter change keeps the visible layers in place while WebKit
/// navigates. The incoming page stays live, so it needs no second snapshot.
@MainActor
final class PageSlide {
    private let webView: WKWebView
    private let previous: UIView
    private let alpha: CGFloat
    private let animator = UIViewPropertyAnimator(duration: 0.23, curve: .easeOut)

    init?(_ view: WKWebView) {
        guard let container = view.superview,
              let snapshot = view.snapshotView(afterScreenUpdates: false) else { return nil }
        webView = view
        previous = snapshot
        alpha = view.alpha
        snapshot.frame = view.frame
        snapshot.accessibilityElementsHidden = true
        container.insertSubview(snapshot, aboveSubview: view)
        // The exposed margin of a drag can be transparent during the chapter load.
        view.alpha = 0
    }

    func animate(forward: Bool, completion: @escaping @MainActor () -> Void) {
        let distance = forward ? webView.bounds.width : -webView.bounds.width
        webView.transform = CGAffineTransform(translationX: distance, y: 0)
        webView.alpha = alpha
        animator.addAnimations { [webView, previous] in
            webView.transform = .identity
            previous.transform = CGAffineTransform(translationX: -distance, y: 0)
        }
        animator.addCompletion { [previous] _ in
            previous.removeFromSuperview()
            completion()
        }
        animator.startAnimation()
    }

    func cancel() {
        if animator.state == .active { animator.stopAnimation(true) }
        previous.removeFromSuperview()
        webView.transform = .identity
        webView.alpha = alpha
    }
}
#endif
