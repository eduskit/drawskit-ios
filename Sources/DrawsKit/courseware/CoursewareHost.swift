import UIKit
import WebKit

/// WKWebView layer beneath [DrawsKitView] for H5 courseware (aligned with Web CoursewareHost).
final class CoursewareHost: NSObject {
    private let boardRoot: UIView
    private weak var drawsKitView: DrawsKitView?
    private let send: (String) -> Void
    private let onCoursewareStatus: (String?, String, String) -> Void

    private let transformHost = UIView()
    private let webView: WKWebView
    private let bridgeName = "DrawsKitBridge"

    private var coursewareUrl: String?
    private(set) var coursewareResourceId: String?
    private var navigation: WKNavigation?
    private var retryOnActivation: NSObjectProtocol?
    private(set) var loadingPage = false
    private(set) var pictureSource: WebCoursewareFrames?
    var onPictureSourceChanged: (() -> Void)?

    private func replacePictureSource(_ source: WebCoursewareFrames?) {
        if let retryOnActivation {
            NotificationCenter.default.removeObserver(retryOnActivation)
            self.retryOnActivation = nil
        }
        pictureSource?.stop()
        pictureSource = source
        onPictureSourceChanged?()
    }

    init(
        boardRoot: UIView,
        drawsKitView: DrawsKitView,
        send: @escaping (String) -> Void,
        onCoursewareStatus: @escaping (String?, String, String) -> Void
    ) {
        self.boardRoot = boardRoot
        self.drawsKitView = drawsKitView
        self.send = send
        self.onCoursewareStatus = onCoursewareStatus

        transformHost.translatesAutoresizingMaskIntoConstraints = false
        transformHost.isHidden = true
        transformHost.clipsToBounds = true

        let config = WKWebViewConfiguration()
        let contentController = WKUserContentController()
        config.userContentController = contentController

        webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.isUserInteractionEnabled = false
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        super.init()

        contentController.add(self, name: bridgeName)
        webView.navigationDelegate = self

        boardRoot.clipsToBounds = true
        boardRoot.insertSubview(transformHost, belowSubview: drawsKitView)
        webView.frame = transformHost.bounds
        transformHost.addSubview(webView)

        NSLayoutConstraint.activate([
            transformHost.leadingAnchor.constraint(equalTo: boardRoot.leadingAnchor),
            transformHost.trailingAnchor.constraint(equalTo: boardRoot.trailingAnchor),
            transformHost.topAnchor.constraint(equalTo: boardRoot.topAnchor),
            transformHost.bottomAnchor.constraint(equalTo: boardRoot.bottomAnchor),
        ])
    }

    func sync(_ frame: [String: Any]?) {
        // An ink-only packet has no courseware layer and must not unload H5.
        guard frame?.string("render_message_type") != RenderDefaults.renderMessageTransient else { return }
        let cw = CoursewareRead.getCoursewareLayer(frame)
        let viewport = frame?.dict("viewport")

        if let cw, CoursewareRead.isWebViewRenderMode(cw.string("render_mode")) {
            let url = cw.string("webview_url")
            let resourceId = cw.string("resource_id")
            if !url.isEmpty, !resourceId.isEmpty {
                if url != coursewareUrl || resourceId != coursewareResourceId {
                    coursewareUrl = url
                    coursewareResourceId = resourceId
                    onCoursewareStatus(resourceId, "loading", url)
                    navigation = loadCoursewareUrl(url)
                    loadingPage = navigation != nil
                    replacePictureSource(nil)
                }
                transformHost.isHidden = false
                drawsKitView?.setWebViewCoursewareActive(true)
            } else {
                hideCourseware()
            }
        } else {
            hideCourseware()
        }

        applyViewport(viewport)
    }

    func destroy() {
        navigation = nil
        onPictureSourceChanged = nil
        replacePictureSource(nil)
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: bridgeName)
        transformHost.removeFromSuperview()
        drawsKitView?.setWebViewCoursewareActive(false)
    }

    private func hideCourseware() {
        guard coursewareResourceId != nil else { return }
        navigation = nil
        loadingPage = false
        coursewareUrl = nil
        coursewareResourceId = nil
        transformHost.isHidden = true
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        drawsKitView?.setWebViewCoursewareActive(false)
        replacePictureSource(nil)
    }

    private func loadCoursewareUrl(_ url: String) -> WKNavigation? {
        if url.lowercased().hasPrefix("data:text/html") {
            if let comma = url.firstIndex(of: ",") {
                let header = String(url[..<comma])
                let body = String(url[url.index(after: comma)...])
                let html: String
                if header.lowercased().contains("base64"),
                   let data = Data(base64Encoded: body),
                   let decoded = String(data: data, encoding: .utf8) {
                    html = decoded
                } else {
                    html = body.removingPercentEncoding ?? body
                }
                return webView.loadHTMLString(html, baseURL: nil)
            }
        }
        if let remote = URL(string: url) {
            return webView.load(URLRequest(url: remote))
        }
        return nil
    }

    private func applyViewport(_ viewport: [String: Any]?) {
        guard let viewport else { return }
        let scale = CGFloat(viewport.double("scale", default: 100) / 100)
        let ox = CGFloat(viewport.double("offset_x"))
        let oy = CGFloat(viewport.double("offset_y"))
        transformHost.layer.anchorPoint = .zero
        transformHost.transform = CGAffineTransform(translationX: ox, y: oy).scaledBy(x: scale, y: scale)
    }

    private func forwardH5Message(_ json: String) {
        guard let data = json.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        send(PlatformEvents.h5CoursewareMessage(payload: payload))
    }
}

extension CoursewareHost: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard coursewareResourceId != nil, webView === self.webView, navigation != nil else { return }
        // Also handle navigation initiated by the courseware itself.
        if self.navigation !== navigation, !loadingPage {
            self.navigation = navigation
            loadingPage = true
            replacePictureSource(nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let navigation, navigation === self.navigation,
              let rid = coursewareResourceId, let loadedUrl = coursewareUrl else { return }
        loadingPage = false
        installPictureSource()
        onCoursewareStatus(rid, "ready", loadedUrl)
        send(PlatformEvents.coursewareReady(resourceId: rid))
    }

    private func installPictureSource() {
        guard let board = drawsKitView, let navigation else { return }
        let source = WebCoursewareFrames(webView: webView, container: transformHost, board: board)
        source.onFailure = { [weak self, weak source, weak navigation] in
            guard let self, self.pictureSource === source else { return }
            self.replacePictureSource(nil)
            // Retry a suspended WebKit process only on a later activation,
            // never by reloading the lesson or reopening a dismissed window.
            self.retryOnActivation = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self, weak navigation] _ in
                guard let self, let navigation, self.navigation === navigation else { return }
                self.installPictureSource()
            }
        }
        replacePictureSource(source)
    }

    private func failNavigation(_ navigation: WKNavigation?) {
        guard let navigation, navigation === self.navigation,
              let rid = coursewareResourceId, let loadedUrl = coursewareUrl else { return }
        self.navigation = nil
        loadingPage = false
        replacePictureSource(nil)
        onCoursewareStatus(rid, "error", loadedUrl)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failNavigation(navigation)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failNavigation(navigation)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failNavigation(navigation)
    }
}

extension CoursewareHost: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == bridgeName else { return }
        if let json = message.body as? String {
            forwardH5Message(json)
        } else if let dict = message.body as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: dict),
                  let json = String(data: data, encoding: .utf8) {
            forwardH5Message(json)
        }
    }
}
