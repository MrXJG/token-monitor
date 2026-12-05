import SwiftUI
import WebKit

private typealias ViewState<Value> = SwiftUI.State<Value>

struct WebLoginSheet: View {
    let siteName: String
    let loginURL: URL
    let onCaptured: (String, String?) -> Void
    let onCancel: () -> Void

    @ViewState private var isLoading = true
    @ViewState private var loadError: String?
    @ViewState private var reloadTrigger = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("网页登录 · \(siteName)")
                        .font(.headline)
                    Text("完成账号登录与人机验证后将自动读取会话并关闭")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isLoading {
                    ProgressView().controlSize(.small)
                }
                Button {
                    loadError = nil
                    reloadTrigger += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .help("重新加载登录页")
                Button("取消") { onCancel() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            if let loadError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(loadError).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }
            Sub2APIWebView(
                url: loginURL,
                reloadTrigger: reloadTrigger,
                onLoadingChange: { isLoading = $0 },
                onLoadError: { loadError = $0 },
                onCaptured: onCaptured
            )
        }
        .frame(minWidth: 500, idealWidth: 540, minHeight: 620, idealHeight: 680)
    }
}

private struct Sub2APIWebView: NSViewRepresentable {
    let url: URL
    let reloadTrigger: Int
    let onLoadingChange: (Bool) -> Void
    let onLoadError: (String?) -> Void
    let onCaptured: (String, String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(expectedHost: url.host?.lowercased(),
                    onLoadingChange: onLoadingChange,
                    onLoadError: onLoadError,
                    onCaptured: onCaptured)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.attach(webView)
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            webView.load(URLRequest(url: url))
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        nsView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let expectedHost: String?
        private let onLoadingChange: (Bool) -> Void
        private let onLoadError: (String?) -> Void
        private let onCaptured: (String, String?) -> Void
        private weak var webView: WKWebView?
        private var pollTimer: Timer?
        private var hasCaptured = false
        var lastReloadTrigger = 0

        init(expectedHost: String?,
             onLoadingChange: @escaping (Bool) -> Void,
             onLoadError: @escaping (String?) -> Void,
             onCaptured: @escaping (String, String?) -> Void) {
            self.expectedHost = expectedHost
            self.onLoadingChange = onLoadingChange
            self.onLoadError = onLoadError
            self.onCaptured = onCaptured
        }

        func attach(_ webView: WKWebView) {
            self.webView = webView
            pollTimer?.invalidate()
            pollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.checkTokens()
                }
            }
        }

        func stop() {
            pollTimer?.invalidate()
            pollTimer = nil
        }

        nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in
                onLoadingChange(true)
                onLoadError(nil)
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                onLoadingChange(false)
                checkTokens()
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            let message = error.localizedDescription
            Task { @MainActor in
                onLoadingChange(false)
                onLoadError("页面加载失败：\(message)")
            }
        }

        nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            let message = error.localizedDescription
            Task { @MainActor in
                onLoadingChange(false)
                onLoadError("页面加载失败：\(message)")
            }
        }

        private func checkTokens() {
            guard !hasCaptured, let webView else { return }
            guard let host = webView.url?.host?.lowercased(), host == expectedHost else { return }
            let script = """
            (() => {
              try {
                const accessToken = localStorage.getItem('auth_token') || '';
                const refreshToken = localStorage.getItem('refresh_token') || '';
                if (!accessToken) return null;
                return JSON.stringify({ accessToken, refreshToken });
              } catch (e) {
                return null;
              }
            })()
            """
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let json = result as? String,
                      let data = json.data(using: .utf8),
                      let payload = try? JSONDecoder().decode(CapturedTokens.self, from: data),
                      !payload.accessToken.isEmpty else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.hasCaptured else { return }
                    self.hasCaptured = true
                    self.stop()
                    let refresh = payload.refreshToken.isEmpty ? nil : payload.refreshToken
                    self.onCaptured(payload.accessToken, refresh)
                }
            }
        }
    }

    private struct CapturedTokens: Decodable {
        let accessToken: String
        let refreshToken: String
    }
}
