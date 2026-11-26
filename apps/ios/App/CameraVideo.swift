import SwiftUI
import WebKit

enum CameraStream: Equatable {
    case connecting, playing(Int, Int), failed
    var playing: Bool { if case .playing = self { return true }; return false }
}

struct DuckVideo: UIViewRepresentable {
    let host: String
    let changed: (CameraStream) -> Void

    // The official media service listens on the home network.
    static func localHost(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix(".local"), text.range(of: #"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.local$"#,
                                               options: .regularExpression) != nil { return text }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard octets.count == 4, octets.map(String.init).joined(separator: ".") == text,
              octets[0] == 10 || (octets[0] == 192 && octets[1] == 168)
                || (octets[0] == 172 && (16...31).contains(octets[1]))
                || (octets[0] == 169 && octets[1] == 254) else { return nil }
        return text
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var notify: ((CameraStream) -> Void)?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let data = message.body as? [String: Any] else { return }
            if let w = data["width"] as? Int, let h = data["height"] as? Int, w > 0, h > 0 {
                notify?(.playing(w,h))
            } else if data["error"] != nil { notify?(.failed) }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { notify?(.failed) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            notify?(.failed)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "cameraEvent")
        context.coordinator.notify = changed
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.scrollView.isScrollEnabled = false
        view.isUserInteractionEnabled = false
        guard let safe = Self.localHost(host),
              let file = Bundle.main.url(forResource: "player", withExtension: "html", subdirectory: "CameraPlayer")
        else { DispatchQueue.main.async { context.coordinator.notify?(.failed) }; return view }
        config.userContentController.addUserScript(WKUserScript(source: "window.duckCameraHost='\(safe)'",
                    injectionTime: .atDocumentStart, forMainFrameOnly: true))
        view.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.notify = changed }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.notify = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "cameraEvent")
        view.evaluateJavaScript("if(typeof camera!=='undefined')camera.disconnect(false)")
        view.stopLoading()
    }
}

// A BLE-authenticated read grants one JPEG on the device's local Wi-Fi interface.
@MainActor
final class BaseFrames: ObservableObject {
    @Published private(set) var image: UIImage?
    private(set) var received = Date.distantPast
    private var request: Task<Void, Never>?
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2
        return URLSession(configuration: config, delegate: LocalFrameDelegate(), delegateQueue: nil)
    }()

    func fetch(_ ticket: String?) {
        guard request == nil, let ticket, ticket.count == 48, ticket.allSatisfy(\.isHexDigit),
              let url = URL(string: "http://duckbase.local:8421/frame.jpg") else { return }
        var frame = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        frame.setValue("Bearer " + ticket, forHTTPHeaderField: "Authorization")
        request = Task {
            do {
                let (data, response) = try await session.data(for: frame)
                try Task.checkCancellation()
                if (response as? HTTPURLResponse)?.statusCode == 200, response.mimeType == "image/jpeg",
                   data.count <= 2_000_000, let picture = UIImage(data: data) {
                    received = Date()
                    image = picture
                }
            } catch { /* The BLE preview remains available when Wi-Fi is interrupted. */ }
            if !Task.isCancelled { request = nil }
        }
    }

    func reset() {
        request?.cancel()
        request = nil
        image = nil
        received = .distantPast
    }
}

private final class LocalFrameDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
