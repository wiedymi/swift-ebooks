#if canImport(WebKit) && (os(iOS) || os(tvOS))
import SwiftUI
import WebKit
struct BookWebViewContainer: UIViewRepresentable {
    let bridge: WebViewReflowBridge
    let selectionMenu: @MainActor () -> ReaderSelectionMenu?
    let allowsPageZoom: Bool
    #if os(iOS)
    let pagingReader: BookReader?
    #endif
    func makeUIView(context: Context) -> PageTurnWebView { PageTurnWebView(bridge: bridge) }
    func updateUIView(_ view: PageTurnWebView, context: Context) {
        guard bridge.webView.superview === view else { return }
        #if !os(tvOS)
        (bridge.webView as? ReaderSelectionWebView)?.selectionMenu = selectionMenu
        bridge.webView.scrollView.pinchGestureRecognizer?.isEnabled = allowsPageZoom
        view.setPagingReader(pagingReader)
        #endif
    }
    static func dismantleUIView(_ view: PageTurnWebView, coordinator: ()) { view.detach() }
}

final class PageTurnWebView: UIView {
    private let bridge: WebViewReflowBridge
    private let pageSurface = PageTurnSurface()
    #if os(iOS)
    private weak var pagingReader: BookReader?
    private var startOffset: CGFloat?

    func setPagingReader(_ reader: BookReader?) {
        guard pagingReader !== reader else { return }
        pagingReader = reader
        startOffset = nil
        let scroll = bridge.webView.scrollView
        scroll.panGestureRecognizer.removeTarget(self, action: #selector(pagePan))
        if reader != nil { scroll.panGestureRecognizer.addTarget(self, action: #selector(pagePan)) }
        scroll.isPagingEnabled = reader != nil
        scroll.alwaysBounceHorizontal = reader != nil
        scroll.alwaysBounceVertical = false
        // Keep edge swipes available on single-page chapters.
        if #available(iOS 17.4, *) {
            scroll.bouncesHorizontally = reader != nil
            scroll.bouncesVertically = false
        } else {
            scroll.bounces = reader != nil
        }
        scroll.showsHorizontalScrollIndicator = false
        scroll.isScrollEnabled = reader != nil || bridge.readingMode == .scroll
    }

    // UIKit moves between pages of one document. Only an outward swipe that
    // started at its edge needs a reader command to load another document.
    @objc private func pagePan(_ pan: UIPanGestureRecognizer) {
        guard bridge.webView.superview === self else { return }
        let scroll = bridge.webView.scrollView
        switch pan.state {
        case .began:
            startOffset = scroll.contentOffset.x
        case .ended:
            defer { startOffset = nil }
            let movement = pan.translation(in: scroll)
            guard let reader = pagingReader, let startOffset, scroll.zoomScale == 1,
                  abs(movement.x) >= 24, abs(movement.x) > abs(movement.y) else { return }
            let end = scroll.contentSize.width - scroll.bounds.width
            if movement.x < 0, startOffset >= end - 1 {
                reader.perform { try await $0.next() }
            } else if movement.x > 0, startOffset <= 1 {
                reader.perform { try await $0.previous() }
            }
        case .cancelled, .failed: startOffset = nil
        default: break
        }
    }
    #endif

    init(bridge: WebViewReflowBridge) {
        self.bridge = bridge
        super.init(frame: .zero)
        clipsToBounds = true
        addSubview(bridge.webView)
        addSubview(pageSurface)
        bridge.pageTurn.surface = pageSurface
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bridge.webView.superview === self else { return }
        // WebKit lays out columns in whole CSS pixels. A fractional page width
        // would accumulate an offset at every native paging stop on a split display.
        var viewport = bounds
        viewport.size.width = viewport.width.rounded(.down)
        if bridge.webView.bounds.size != viewport.size { bridge.cancelPageTurn() }
        bridge.webView.frame = viewport
        pageSurface.frame = viewport
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil && bridge.webView.superview === self { bridge.cancelPageTurn() }
    }

    func detach() {
        #if os(iOS)
        bridge.webView.scrollView.panGestureRecognizer.removeTarget(self, action: #selector(pagePan))
        #endif
        if bridge.pageTurn.surface === pageSurface {
            #if os(iOS)
            setPagingReader(nil)
            (bridge.webView as? ReaderSelectionWebView)?.selectionMenu = nil
            #endif
            bridge.cancelPageTurn()
            bridge.pageTurn.surface = nil
        }
    }
}
#endif
