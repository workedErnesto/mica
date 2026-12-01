import AppKit
import SwiftUI
import WebKit
import AVFoundation
import Combine
import MicaCore
import CryptoKit
import Security

@MainActor
final class Tab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate, WKWebExtensionTab {
    let id: UUID
    weak var owner: BrowserModel?
    @Published var url: URL?
    @Published var title: String
    @Published var pinned: Bool
    @Published var phase: TabPhase
    @Published var loading = false
    @Published var progress = 0.0
    @Published var canBack = false
    @Published var canForward = false
    @Published var secure = false
    @Published var error: String?
    @Published var capturing = false
    /// The icon the current page declared on its latest load (Favicons.refresh); until then the tab shows the stored
    /// icon of the page's origin. Cleared when the tab moves to another origin.
    @Published var favicon: NSImage?
    private var faviconKey: String?
    private var faviconBridge: FaviconBridge?
    private var faviconRefresh: Task<Void, Never>?
    var webView: WKWebView?
    /// Holds the page in its card; WebKit docks the Web Inspector beside the page inside it (see PageBox).
    var box: PageBox?
    /// The start page of this tab already played its entrance; going back to the tab shows it at rest.
    var introduced = false
    var navigationFailure: NSError?
    struct CertificateWarning {
        let address: URL
        let origin: String
        let fingerprint: String
    }
    private(set) var certificateWarning: CertificateWarning?
    private var certificateRetry: CertificateWarning?
    private var provisionalAddress: URL?
    private var provisionalNavigation: WKNavigation?
    private var challengedCertificate: CertificateWarning?
    private(set) var certificateExceptionInUse = false
    var certificateFailure: Bool {
        navigationFailure?.domain == NSURLErrorDomain && (-1206 ... -1200).contains(navigationFailure?.code ?? 0)
    }
    private var observations: [NSKeyValueObservation] = []
    private var passwordBridge: PasswordBridge?
    private(set) var notifications: NotificationBridge?
    /// Bookmark of the local file this tab shows, kept for a restored tab that has not loaded yet (see LocalFiles).
    private var fileAccess: Data?
    /// The file load this tab itself started; the navigation policy lets exactly that one through.
    private var pendingFile: URL?
    var saved: SavedTab {
        let access = url.flatMap { $0.isFileURL ? LocalFiles.shared.granted($0)?.bookmark ?? fileAccess : nil }
        return SavedTab(id: id, url: url, title: title, pinned: pinned, access: access, frozen: phase == .frozen ? true : nil)
    }
    init(saved: SavedTab, owner: BrowserModel, restored: Bool) {
        id = saved.id; url = saved.url; title = saved.title; pinned = saved.pinned; fileAccess = saved.access
        if saved.url != nil && saved.frozen == true { phase = .frozen }
        else { phase = restored && saved.url != nil ? .restored : .fresh }
        self.owner = owner; super.init()
    }
    func makeWebView(configuration: WKWebViewConfiguration? = nil) {
        guard webView == nil, let owner else { return }
        let config = configuration ?? WKWebViewConfiguration()
        config.websiteDataStore = owner.dataStore
        if !owner.privateMode { config.webExtensionController = owner.store.extensions.controller }
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.isElementFullscreenEnabled = true
        config.applicationNameForUserAgent = Tab.userAgentSuffix
        Inspector.enable(config)
        if configuration == nil && !owner.privateMode { passwordBridge = PasswordBridge(tab: self, controller: config.userContentController) }
        if configuration == nil { notifications = NotificationBridge(tab: self, controller: config.userContentController, privateMode: owner.privateMode, permissions: owner.store.permissions) }
        // A popup shares the opener's content controller, which already carries the context script and its handler.
        if configuration == nil { owner.store.ublock.addScripts(to: config.userContentController) }
        if configuration == nil {
            ContextTargets.shared.install(in: config.userContentController)
            faviconBridge = FaviconBridge(tab: self, controller: config.userContentController)
        }
        let page = PageView(frame: .zero, configuration: config)
        page.tab = self
        let view: WKWebView = page
        view.navigationDelegate = self; view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsLinkPreview = true
        view.isInspectable = !Inspector.available || ProcessInfo.processInfo.arguments.contains("--diagnostics")
        owner.store.blocker.apply(view)
        webView = view
        box = PageBox(page: view)
        func observe<T>(_ key: KeyPath<WKWebView, T>, _ update: @escaping (Tab, WKWebView) -> Void) {
            observations.append(view.observe(key, options: [.new]) { [weak self] web, _ in
                MainActor.assumeIsolated { if let self { update(self, web) } }
            })
        }
        observe(\.title) { tab, view in tab.title = view.title ?? tab.title }
        observe(\.url) { tab, view in
            if tab.certificateWarning == nil, let url = view.url { tab.url = url }
            tab.owner?.store.scheduleSession()
        }
        observe(\.isLoading) { tab, view in tab.loading = view.isLoading }
        observe(\.estimatedProgress) { tab, view in tab.progress = view.estimatedProgress }
        observe(\.canGoBack) { tab, view in tab.canBack = view.canGoBack }
        observe(\.canGoForward) { tab, view in tab.canForward = view.canGoForward }
        observe(\.hasOnlySecureContent) { tab, view in tab.updateSecurity(view) }
        observe(\.cameraCaptureState) { tab, view in tab.capturing = view.cameraCaptureState != .none || view.microphoneCaptureState != .none }
        observe(\.microphoneCaptureState) { tab, view in tab.capturing = view.cameraCaptureState != .none || view.microphoneCaptureState != .none }
    }
    /// WKWebView omits the `Version/... Safari/...` token by default and some sites then treat it as an unknown bot.
    /// mica uses the engine it runs on, so it reports the installed Safari version of the same system WebKit.
    static let userAgentSuffix: String = {
        let plist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        let version = (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "18.0"
        return "Version/\(version) Safari/605.1.15"
    }()
    /// uBlock Origin's rules or scripts changed: rules apply at once, scripts from the next load. WebKit removes user
    /// scripts only all together, so the tab's other scripts are put back as they were.
    func refreshFilters() {
        guard let view = webView, let owner else { return }
        owner.store.blocker.apply(view)
        let controller = view.configuration.userContentController
        let others = controller.userScripts.filter { !UBlockEngine.owns($0) }
        controller.removeAllUserScripts()
        for script in others { controller.addUserScript(script) }
        owner.store.ublock.addScripts(to: controller)
    }
    /// WebKit prints only through runModal: a plain run() keeps paginating and never finishes the job.
    func printPage() {
        guard let web = webView, let window = web.window else { return }
        let operation = web.printOperation(with: NSPrintInfo.shared); operation.showsPrintPanel = true; operation.view?.frame = web.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
    func ensureLoaded() {
        guard phase == .fresh || phase == .restored, let url else { return }
        load(url)
    }
    func freeze() {
        dispose()
        loading = false; progress = 0; canBack = false; canForward = false; secure = false; capturing = false
        error = nil; navigationFailure = nil
        phase = .frozen
        if let owner, !owner.privateMode { owner.store.extensions.controller.didChangeTabProperties(.loading, for: self) }
    }
    private var filterNavigation: Task<Void, Never>?
    func load(_ url: URL, certificateException: CertificateWarning? = nil) {
        guard AddressParser.openableFile(url) || AddressParser.navigable(url) || owner?.store.extensions.controller.extensionContext(for: url) != nil else { return }
        certificateRetry = certificateException
        if phase == .frozen { phase = .restored; owner?.store.scheduleSession() }
        filterNavigation?.cancel()
        if let owner, owner.store.preferences.blocking, !owner.store.ublock.prepared {
            self.url = url
            filterNavigation = Task { [weak self, weak owner] in
                while let owner, !owner.store.ublock.prepared {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                guard !Task.isCancelled, let self, self.url == url else { return }
                self.load(url, certificateException: certificateException)
            }
            return
        }
        if url.isFileURL { openFile(url); return }
        makeWebView(); clearFailure(); secure = false; phase = .live
        self.url = url
        webView?.load(URLRequest(url: url))
        owner?.objectWillChange.send()
        owner?.store.scheduleSession()
    }
    /// Shows a local file the system opened in mica. Only files in LocalFiles load; for anything else, such as a
    /// restored tab whose file was moved or deleted, the tab says so and how to reopen it.
    private func openFile(_ url: URL) {
        guard AddressParser.openableFile(url) else { return }
        clearFailure(); secure = false; phase = .live
        self.url = url
        if let grant = LocalFiles.shared.grant(for: url, bookmark: fileAccess) {
            makeWebView(); error = nil
            fileAccess = grant.bookmark
            pendingFile = grant.url
            webView?.loadFileURL(url, allowingReadAccessTo: grant.url)
            // WebKit refuses a file it cannot pass to the page process, without any delegate call: that happens to
            // files mica reads without a user grant, in temporary or system folders. The tab would spin forever, so
            // a load that never reached the navigation policy is reported instead.
            let started = grant.url
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak webView] in
                guard let self, let webView, self.webView === webView,
                      let pending = self.pendingFile, LocalFiles.key(pending) == LocalFiles.key(started) else { return }
                self.pendingFile = nil; self.webView?.stopLoading(); self.loading = false
                self.error = self.owner?.text("mica не может показать файл из этой папки: macOS не даёт передать его странице. переместите файл, например, в «документы» и откройте снова.", "mica не может показать файл из этой папки: macOS не даёт передать его странице. Переместите файл, например, в «Документы» и откройте снова.")
            }
        } else {
            loading = false
            error = owner?.text("файл не найден или mica больше не может его прочитать. откройте его снова из Finder.", "Файл не найден или mica больше не может его прочитать. Откройте его снова из Finder.")
        }
        owner?.objectWillChange.send()
        owner?.store.scheduleSession()
    }
    /// A file navigation passes only for a granted file and only when this tab started it, reloads it, steps back
    /// or forward to it, or the same local page moves within itself (anchors). A web page can never open a file.
    private func allowsFile(_ action: WKNavigationAction, to url: URL, in webView: WKWebView) -> Bool {
        guard action.targetFrame?.isMainFrame == true, let grant = LocalFiles.shared.granted(url) else { return false }
        if let pending = pendingFile, LocalFiles.key(pending) == LocalFiles.key(grant.url) { pendingFile = nil; return true }
        if action.navigationType == .backForward || action.navigationType == .reload { return true }
        guard let current = webView.url, current.isFileURL else { return false }
        return LocalFiles.key(current) == LocalFiles.key(url)
    }
    private func clearFailure() {
        certificateWarning = nil
        navigationFailure = nil
        error = nil
    }
    func reload() {
        if navigationFailure != nil, let url { load(url); return }
        if phase == .terminated || webView == nil || webView?.backForwardList.currentItem == nil { if let url { load(url) } }
        else { error = nil; webView?.reload() }
    }
    /// ⌘⇧R: the page and its resources again from the network, skipping the cache.
    func reloadFromOrigin() {
        guard let webView, navigationFailure == nil, phase != .terminated, webView.backForwardList.currentItem != nil else { reload(); return }
        error = nil; webView.reloadFromOrigin()
    }
    func dispose() {
        filterNavigation?.cancel(); filterNavigation = nil
        pendingFile = nil
        provisionalNavigation = nil; provisionalAddress = nil
        certificateRetry = nil; certificateWarning = nil; challengedCertificate = nil; certificateExceptionInUse = false
        observations.removeAll()
        faviconRefresh?.cancel(); faviconRefresh = nil
        if let faviconBridge, let controller = webView?.configuration.userContentController { faviconBridge.detach(from: controller); self.faviconBridge = nil }
        if let notifications, let controller = webView?.configuration.userContentController { notifications.detach(from: controller); self.notifications = nil }
        if let passwordBridge {
            passwordBridge.leave()
            webView?.configuration.userContentController.removeScriptMessageHandler(forName: "micaPasswords", contentWorld: .world(name: "mica.passwords"))
            self.passwordBridge = nil
        }
        webView?.stopLoading(); webView?.setCameraCaptureState(.none, completionHandler: nil); webView?.setMicrophoneCaptureState(.none, completionHandler: nil)
        if let webView { Inspector.close(webView) }
        webView?.navigationDelegate = nil; webView?.uiDelegate = nil; webView?.removeFromSuperview(); webView = nil
        box?.removeFromSuperview(); box = nil
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        provisionalNavigation = navigation
        provisionalAddress = url ?? webView.url
        challengedCertificate = nil; certificateExceptionInUse = false
        secure = false; clearFailure()
        if owner?.privateMode == false { owner?.store.extensions.controller.didChangeTabProperties([.loading, .URL], for: self) }
    }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard provisionalNavigation === navigation else { return }
        provisionalAddress = webView.url
        challengedCertificate = nil; certificateExceptionInUse = false
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        provisionalAddress = nil; challengedCertificate = nil; certificateRetry = nil
        if let origin = Origin.string(webView.url), let used = owner?.store.usedCertificateExceptions[origin],
           let trust = webView.serverTrust, Self.fingerprint(trust) == used {
            certificateExceptionInUse = true
        }
        passwordBridge?.leave()
        if favicon != nil, Favicons.key(webView.url) != faviconKey { favicon = nil; faviconKey = nil }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateSecurity(webView)
        owner?.store.record(self); owner?.store.scheduleSession()
        refreshFavicon()
        if owner?.privateMode == false { owner?.store.extensions.controller.didChangeTabProperties([.title, .URL, .loading], for: self) }
    }
    private func updateSecurity(_ webView: WKWebView) {
        secure = !certificateExceptionInUse && webView.url?.scheme == "https" && webView.hasOnlySecureContent && webView.serverTrust != nil
    }
    func refreshFavicon() {
        guard let webView, let page = webView.url, let favicons = owner?.favicons else { return }
        faviconRefresh?.cancel()
        faviconRefresh = Task { [weak self, weak webView] in
            guard let webView else { return }
            let icon = await favicons.refresh(from: webView, page: page)
            guard !Task.isCancelled, let self, self.webView === webView, webView.url == page else { return }
            self.favicon = icon; self.faviconKey = Favicons.key(page)
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard provisionalNavigation === navigation else { return }
        failed(error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func failed(_ error: Error) {
        let ns = error as NSError
        let challenged = challengedCertificate
        provisionalAddress = nil; challengedCertificate = nil; certificateRetry = nil
        guard ns.code != NSURLErrorCancelled && ns.code != 102 else { return }
        let failedURL = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        if let failedURL, AddressParser.navigable(failedURL) { url = failedURL }
        navigationFailure = ns
        certificateWarning = nil
        if let failedURL, let origin = Origin.string(failedURL), Origin.secure(origin),
           ns.domain == NSURLErrorDomain, (-1204 ... -1201).contains(ns.code),
           let challenged, challenged.origin == origin {
            certificateWarning = CertificateWarning(address: failedURL, origin: origin, fingerprint: challenged.fingerprint)
        }
        self.error = error.localizedDescription; secure = false; loading = false
    }
    func confirmCertificateException() {
        guard let owner, owner.selected === self, let failure = navigationFailure, let warning = certificateWarning,
              owner.alerts.isEmpty else { return }
        let title = owner.text("открыть сайт с ошибкой сертификата?", "Открыть сайт с ошибкой сертификата?")
        let risk = owner.text("подлинность сайта не подтверждена. пароли и другие данные могут быть перехвачены.", "Подлинность сайта не подтверждена. Пароли и другие данные могут быть перехвачены.")
        let buttons = [owner.text("отменить", "Отменить"),
                       owner.text("разрешить всегда для этого сайта", "Разрешить всегда для этого сайта"),
                       owner.text("разрешить один раз", "Разрешить один раз")]
        owner.alerts.append(AlertRequest(title: title, detail: warning.origin + "\n\n" + risk, buttons: buttons,
                                         defaultToCancel: true) { [weak self] index, _ in
            guard index == 1 || index == 2, let self, let owner = self.owner, owner.selected === self,
                  self.navigationFailure === failure, self.url == warning.address else { return }
            if index == 1 {
                if owner.privateMode { owner.privateCertificateExceptions[warning.origin] = warning.fingerprint }
                else { owner.store.certificateExceptions[warning.origin] = warning.fingerprint }
            }
            self.load(warning.address, certificateException: warning)
        })
    }
    private func savedCertificate(for origin: String) -> String? {
        guard let owner else { return nil }
        return owner.privateMode ? owner.privateCertificateExceptions[origin] : owner.store.certificateExceptions[origin]
    }
    private func blockCachedCertificate(at address: URL) -> Bool {
        guard let origin = Origin.string(address), let fingerprint = owner?.store.usedCertificateExceptions[origin],
              savedCertificate(for: origin) != fingerprint,
              !(certificateRetry?.address == address && certificateRetry?.fingerprint == fingerprint) else { return false }
        let message = owner?.text("подлинность сайта не подтверждена. пароли и другие данные могут быть перехвачены.", "Подлинность сайта не подтверждена. Пароли и другие данные могут быть перехвачены.") ?? ""
        url = address
        navigationFailure = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        certificateWarning = CertificateWarning(address: address, origin: origin, fingerprint: fingerprint)
        secure = false; error = message; loading = false
        owner?.store.scheduleSession()
        return true
    }
    private static func fingerprint(_ trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let certificate = chain.first else { return nil }
        return Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data)).base64EncodedString()
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        phase = .terminated; loading = false
        error = owner?.text("процесс страницы завершён системой. восстановите страницу; несохранённые формы могут быть потеряны.", "Процесс страницы завершён системой. Восстановите страницу; несохранённые формы могут быть потеряны.")
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if url.isFileURL {
            if allowsFile(navigationAction, to: url, in: webView) { self.url = url; decisionHandler(.allow); return }
            decisionHandler(.cancel)
            if navigationAction.navigationType == .linkActivated { owner?.message = owner?.text("ссылки со страниц на локальные файлы не открываются", "Ссылки со страниц на локальные файлы не открываются") }
            return
        }
        if navigationAction.shouldPerformDownload { decisionHandler(.download); return }
        if AddressParser.navigable(url, mainFrame: navigationAction.targetFrame?.isMainFrame != false) || owner?.store.extensions.controller.extensionContext(for: url) != nil {
            if navigationAction.modifierFlags.contains(.command), navigationAction.navigationType == .linkActivated {
                owner?.open(url, background: !navigationAction.modifierFlags.contains(.shift)); decisionHandler(.cancel); return
            }
            if navigationAction.targetFrame?.isMainFrame == true {
                if let certificateRetry, certificateRetry.address != url { self.certificateRetry = nil }
                if blockCachedCertificate(at: url) { decisionHandler(.cancel); return }
                self.url = url
            }
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
            if navigationAction.navigationType == .linkActivated {
                let source: WKFrameInfo? = navigationAction.sourceFrame
                let origin = Origin.string(source?.request.url ?? self.url)
                Task { await owner?.external(url, from: origin) }
            }
        }
    }
    nonisolated static func shouldDownload(response: URLResponse, canShowMIMEType: Bool) -> Bool {
        let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let kind = disposition?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return kind?.caseInsensitiveCompare("attachment") == .orderedSame || !canShowMIMEType
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(Self.shouldDownload(response: navigationResponse.response, canShowMIMEType: navigationResponse.canShowMIMEType) ? .download : .allow)
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { owner?.downloads.add(download, tab: self) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { owner?.downloads.add(download, tab: self) }
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            var endpoint = URLComponents()
            endpoint.scheme = "https"; endpoint.host = space.host
            if space.port > 0 { endpoint.port = space.port }
            if let owner, webView === self.webView, let address = provisionalAddress,
               let origin = Origin.string(address), origin == Origin.string(endpoint.url),
               let trust = space.serverTrust, let fingerprint = Self.fingerprint(trust) {
                challengedCertificate = CertificateWarning(address: address, origin: origin, fingerprint: fingerprint)
                if (certificateRetry?.address == address && certificateRetry?.fingerprint == fingerprint) || savedCertificate(for: origin) == fingerprint {
                    var failure: CFError?
                    if !SecTrustEvaluateWithError(trust, &failure), failure.map(CFErrorGetCode) != Int(errSecCertificateRevoked) {
                        owner.store.usedCertificateExceptions[origin] = fingerprint
                        certificateExceptionInUse = true
                        completionHandler(.useCredential, URLCredential(trust: trust))
                        return
                    }
                }
            }
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard challenge.previousFailureCount < 2 else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        let alert = NSAlert(); alert.messageText = owner?.text("вход на сайт", "Вход на сайт") ?? "mica"; alert.informativeText = challenge.protectionSpace.host
        let fields = NSStackView(frame: NSRect(x: 0, y: 0, width: 280, height: 60)); fields.orientation = .vertical; fields.spacing = 8
        let username = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24)); username.placeholderString = owner?.text("имя пользователя", "Имя пользователя")
        let password = NSSecureTextField(frame: username.frame); password.placeholderString = owner?.text("пароль", "Пароль")
        fields.addArrangedSubview(username); fields.addArrangedSubview(password); alert.accessoryView = fields
        alert.addButton(withTitle: owner?.text("войти", "Войти") ?? "OK"); alert.addButton(withTitle: owner?.text("отмена", "Отмена") ?? "Cancel")
        let finish: (NSApplication.ModalResponse) -> Void = { result in completionHandler(result == .alertFirstButtonReturn ? .useCredential : .cancelAuthenticationChallenge, result == .alertFirstButtonReturn ? URLCredential(user: username.stringValue, password: password.stringValue, persistence: .none) : nil) }
        if let window = owner?.controller?.window { alert.beginSheetModal(for: window, completionHandler: finish) } else { finish(alert.runModal()) }
    }
    /// WebKit answers `window.outerWidth`, `outerHeight`, `screenX` and `screenY` from this private delegate method, and
    /// a web view whose delegate lacks it reports an empty rectangle: every outer size is 0. Google Sheets and other
    /// canvas apps read the browser's zoom as outerWidth / innerWidth, so with 0 they drew their grid at a wrong scale
    /// and it came out blurry. The page's own box in screen coordinates makes that ratio exactly the page zoom (1 at
    /// 100%), as in Safari, where the window is the page.
    @objc(_webView:getWindowFrameWithCompletionHandler:)
    func micaWindowFrame(_ webView: WKWebView, completionHandler: @escaping (CGRect) -> Void) {
        guard let window = webView.window else { completionHandler(.zero); return }
        completionHandler(window.convertToScreen(webView.convert(webView.bounds, to: nil)))
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.request.url?.isFileURL != true else { return nil }
        guard let owner else { return nil }
        let tab = owner.add(activate: true, configuration: configuration)
        tab.phase = .live; tab.url = navigationAction.request.url
        return tab.webView
    }
    func webViewDidClose(_ webView: WKWebView) { owner?.close(self) }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        Task { _ = await ask(title: Origin.string(frame.request.url) ?? "mica", detail: message, buttons: [owner?.text("понятно", "Понятно") ?? "OK"], window: owner?.controller?.window, site: frame.request.url); completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        Task { let result = await ask(title: Origin.string(frame.request.url) ?? "mica", detail: message, buttons: [owner?.text("отмена", "Отмена") ?? "Cancel", owner?.text("ок", "ОК") ?? "OK"], window: owner?.controller?.window, site: frame.request.url); completionHandler(result == 1) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = NSAlert(); alert.messageText = Origin.string(frame.request.url) ?? "mica"; alert.informativeText = prompt
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24)); field.stringValue = defaultText ?? ""; alert.accessoryView = field
        alert.addButton(withTitle: owner?.text("ок", "ОК") ?? "OK"); alert.addButton(withTitle: owner?.text("отмена", "Отмена") ?? "Cancel")
        if let window = owner?.controller?.window { alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil) } }
        else { completionHandler(alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil) }
    }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = parameters.allowsMultipleSelection; panel.canChooseDirectories = parameters.allowsDirectories; panel.canChooseFiles = true
        panel.message = Origin.string(frame.request.url) ?? "mica"
        if let window = owner?.controller?.window { panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) } }
        else { completionHandler(panel.runModal() == .OK ? panel.urls : nil) }
    }
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        Task {
            if ProcessInfo.processInfo.arguments.contains("--diagnostics"), owner?.privateMode == false { FileHandle.standardError.write(Data("media-request origin=\(origin.protocol)://\(origin.host):\(origin.port), frame=\(frame.securityOrigin.protocol)://\(frame.securityOrigin.host):\(frame.securityOrigin.port)\n".utf8)) }
            guard let owner else { decisionHandler(.deny); return }
            guard let key = origin.key, Origin.secure(key), frame.securityOrigin.key == key else { decisionHandler(.deny); return }
            let capabilities: [SiteCapability] = type == .camera ? [.camera] : type == .microphone ? [.microphone] : [.camera, .microphone]
            for capability in capabilities {
                let records = owner.privateMode ? owner.transientPermissions : owner.store.permissions
                let decision = records.first { $0.origin == key && $0.capability == capability }?.decision ?? .ask
                if decision == .deny { decisionHandler(.deny); return }
                if decision == .ask {
                    guard owner.selectedID == id else { decisionHandler(.deny); return }
                    let label = capability == .camera ? owner.text("камера", "Камера") : owner.text("микрофон", "Микрофон")
                    let answer = await ask(title: key + ": " + label, detail: owner.text("сайт запрашивает доступ для записи или звонка. macOS отдельно проверит системное разрешение.", "Сайт запрашивает доступ для записи или звонка. macOS отдельно проверит системное разрешение.") + (frame.isMainFrame ? "" : "\n" + owner.text("запрос из встроенного фрейма на ", "Запрос из встроенного фрейма на ") + (Origin.string(webView.url) ?? "")), buttons: [owner.text("запретить", "Запретить"), owner.text("разрешить один раз", "Разрешить один раз"), owner.text("разрешить для сайта", "Разрешить для сайта")], window: owner.controller?.window, site: URL(string: key))
                    if answer != 1 {
                        let choice: Decision = answer == 2 ? .allow : .deny
                        if owner.privateMode { owner.transientPermissions.removeAll { $0.origin == key && $0.capability == capability }; owner.transientPermissions.append(SitePermission(origin: key, capability: capability, decision: choice)) }
                        else { owner.store.setPermission(origin: key, capability: capability, decision: choice) }
                    }
                    if answer == 0 { decisionHandler(.deny); return }
                }
                let media: AVMediaType = capability == .camera ? .video : .audio
                let status = AVCaptureDevice.authorizationStatus(for: media)
                var allowed = status == .authorized
                if status == .notDetermined { allowed = await AVCaptureDevice.requestAccess(for: media) }
                guard allowed else { owner.message = owner.text("доступ запрещён macOS. разрешения можно изменить в системных настройках конфиденциальности.", "Доступ запрещён macOS. Разрешения можно изменить в системных настройках конфиденциальности."); decisionHandler(.deny); return }
            }
            decisionHandler(.grant)
        }
    }
    // Public WebExtensions bridge. Private data is never attached to a controller.
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { owner }
    func indexInWindow(for context: WKWebExtensionContext) -> Int { owner?.tabs.firstIndex { $0.id == id } ?? 0 }
    func webView(for context: WKWebExtensionContext) -> WKWebView? { webView }
    func title(for context: WKWebExtensionContext) -> String? { title }
    func url(for context: WKWebExtensionContext) -> URL? { url }
    func isPinned(for context: WKWebExtensionContext) -> Bool { pinned }
    func isSelected(for context: WKWebExtensionContext) -> Bool { owner?.selectedID == id }
    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool { !loading }
    func size(for context: WKWebExtensionContext) -> CGSize { webView?.bounds.size ?? .zero }
    func zoomFactor(for context: WKWebExtensionContext) -> Double { Double(webView?.pageZoom ?? 1) }
    func setZoomFactor(_ factor: Double, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) { webView?.pageZoom = CGFloat(min(3, max(0.5, factor))); completionHandler(nil) }
    func activate(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) { owner?.select(self); completionHandler(nil) }
    func close(for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) { owner?.close(self); completionHandler(nil) }
    func setPinned(_ value: Bool, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) { if pinned != value { owner?.pin(self) }; completionHandler(nil) }
    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        guard AddressParser.navigable(url) || owner?.store.extensions.controller.extensionContext(for: url) != nil else { completionHandler(MicaError.message("unsupported navigation scheme")); return }
        load(url); completionHandler(nil)
    }
    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping (Error?) -> Void) {
        if fromOrigin, let webView, webView.backForwardList.currentItem != nil { error = nil; webView.reloadFromOrigin() }
        else { reload() }
        completionHandler(nil)
    }
    func duplicate(using configuration: WKWebExtension.TabConfiguration, for context: WKWebExtensionContext, completionHandler: @escaping ((any WKWebExtensionTab)?, Error?) -> Void) {
        guard let owner, !owner.privateMode else { completionHandler(nil, MicaError.message("private data unavailable")); return }
        let copy = owner.add(saved: SavedTab(url: configuration.url ?? url, title: title, pinned: configuration.shouldBePinned), activate: configuration.shouldBeActive)
        completionHandler(copy, nil)
    }
    func shouldGrantPermissionsOnUserGesture(for context: WKWebExtensionContext) -> Bool { owner?.privateMode == false }
    func shouldBypassPermissions(for context: WKWebExtensionContext) -> Bool { false }
}
