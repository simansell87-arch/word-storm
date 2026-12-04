import SwiftUI
import WebKit

/// Shows the host screen of the game. The page is served by `GameServer` running inside this app.
struct HostView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []      // music can start without a tap
        #if DEBUG
        // Surface page errors in the Xcode console while developing.
        config.userContentController.add(context.coordinator, name: "log")
        config.userContentController.addUserScript(WKUserScript(source: "window.addEventListener('error', e => webkit.messageHandlers.log.postMessage(String(e.message) + ' @ ' + e.filename + ':' + e.lineno));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        #endif
        let web = WKWebView(frame: .zero, configuration: config)
        #if DEBUG
        if #available(iOS 16.4, *) { web.isInspectable = true }
        #endif
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.106, green: 0.090, blue: 0.251, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        context.coordinator.load(web)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
        /// The host screen's web view, so the app can silence it when it leaves the screen.
        static weak var web: WKWebView?

        /// Pauses or resumes the game's sound. Called when the app goes to the background or returns.
        static func setAudio(playing: Bool) {
            web?.evaluateJavaScript("typeof Sound !== 'undefined' && Sound.ctx && Sound.ctx.\(playing ? "resume" : "suspend")(); 0")
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            NSLog("WordStorm page: %@", String(describing: message.body))
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { NSLog("WordStorm page loaded") }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { NSLog("WordStorm page failed: %@", error.localizedDescription) }

        func load(_ web: WKWebView) {
            Coordinator.web = web
            web.load(URLRequest(url: URL(string: "http://127.0.0.1:\(GameServer.httpPort)/?host")!))
            // Safety net: if the game has not drawn itself a few seconds later, load it again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak web] in
                web?.evaluateJavaScript("(document.getElementById('app') || {}).childElementCount || 0") { result, _ in
                    if (result as? Int ?? 0) == 0, let web { self?.load(web) }
                }
            }
        }

        // The server may still be starting when the app launches: try again shortly.
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            NSLog("WordStorm page could not load yet: %@", error.localizedDescription)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak webView] in
                if let webView { self?.load(webView) }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { load(webView) }

        // The game uses confirm() before removing a player or deleting records.
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard var top = webView.window?.rootViewController else { completionHandler(false); return }
            while let next = top.presentedViewController { top = next }
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
            top.present(alert, animated: true)
        }
    }
}
