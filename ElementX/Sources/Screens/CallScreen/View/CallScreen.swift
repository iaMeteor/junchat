//
// Copyright 2025 Element Creations Ltd.
// Copyright 2022-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import AVKit
import Combine
import EmbeddedElementCall
import SFSafeSymbols
import SwiftUI
import WebKit

struct CallScreen: View {
    @ObservedObject var context: CallScreenViewModel.Context

    static func junchatElementCallBootstrapScript(language: String = Bundle.junchatElementCallLanguage) -> String {
        CallView.Coordinator.junchatLiveKitBootstrapScript(language: language)
    }

    var body: some View {
        ElementNavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.compound.bgCanvasDefault.ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
                .toolbar { toolbar }
        }
        .alert(item: $context.alertInfo)
    }

    @ViewBuilder
    var content: some View {
        if context.viewState.url == nil {
            ProgressView()
        } else {
            CallView(url: context.viewState.url, viewModelContext: context)
                // This URL is stable, forces view reloads if this representable is ever reused for another url
                .id(context.viewState.url)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button { context.send(viewAction: .navigateBack) } label: {
                Image(systemSymbol: .chevronBackward)
                    .fontWeight(.semibold)
            }
        }
    }
}

enum CallWebViewMessageTrustPolicy {
    struct Source {
        struct SecurityOrigin {
            let scheme: String
            let host: String
            let port: Int
        }

        let isMainFrame: Bool
        let frameURL: URL?
        let securityOrigin: SecurityOrigin
    }

    static func isTrusted(_ source: Source, callURL: URL?) -> Bool {
        guard source.isMainFrame,
              let callURL,
              let frameURL = source.frameURL else {
            return false
        }

        if callURL.isFileURL {
            return frameURL.isFileURL &&
                callURL.host == frameURL.host &&
                callURL.standardizedFileURL.path == frameURL.standardizedFileURL.path &&
                source.securityOrigin.scheme.caseInsensitiveCompare("file") == .orderedSame &&
                source.securityOrigin.host.isEmpty &&
                source.securityOrigin.port == 0
        }

        guard let callOrigin = Origin(url: callURL),
              let frameOrigin = Origin(url: frameURL),
              let securityOrigin = Origin(securityOrigin: source.securityOrigin) else {
            return false
        }

        return callOrigin == frameOrigin && callOrigin == securityOrigin
    }

    static func isMediaCaptureTrusted(_ source: Source,
                                      callURL: URL?,
                                      bundledCallURL: URL? = EmbeddedElementCall.appURL) -> Bool {
        guard isTrusted(source, callURL: callURL) else {
            return false
        }

        guard callURL?.isFileURL == true else {
            return true
        }

        guard let callURL, let bundledCallURL else {
            return false
        }

        return callURL.standardizedFileURL.path == bundledCallURL.standardizedFileURL.path
    }

    private struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init?(url: URL) {
            guard let scheme = url.scheme?.lowercased(),
                  let host = url.host?.lowercased(),
                  let port = Self.normalizedPort(url.port, scheme: scheme) else {
                return nil
            }

            self.scheme = scheme
            self.host = host
            self.port = port
        }

        init?(securityOrigin: Source.SecurityOrigin) {
            let scheme = securityOrigin.scheme.lowercased()
            guard !securityOrigin.host.isEmpty,
                  let port = Self.normalizedPort(securityOrigin.port == 0 ? nil : securityOrigin.port,
                                                 scheme: scheme) else {
                return nil
            }

            self.scheme = scheme
            host = securityOrigin.host.lowercased()
            self.port = port
        }

        private static func normalizedPort(_ port: Int?, scheme: String) -> Int? {
            if let port {
                return port
            }

            switch scheme {
            case "http":
                return 80
            case "https":
                return 443
            default:
                return nil
            }
        }
    }
}

enum CallWebViewMicrophoneRecoveryPolicy {
    static func shouldReactivate(isAudioEnabled: Bool,
                                 isPictureInPictureActive: Bool,
                                 captureState: WKMediaCaptureState,
                                 recoveryInFlight: Bool) -> Bool {
        isAudioEnabled &&
            isPictureInPictureActive &&
            captureState == .muted &&
            !recoveryInFlight
    }

    static func shouldConfirmForBackgrounding(isAudioEnabled: Bool,
                                              captureState: WKMediaCaptureState) -> Bool {
        isAudioEnabled && captureState != .none
    }
}

struct CallView: UIViewRepresentable {
    /// The top-level view this representable displays. It wraps the web view when picture in picture isn't running.
    typealias WebViewWrapper = UIView

    let url: URL?
    let viewModelContext: CallScreenViewModel.Context

    func makeUIView(context: Context) -> WebViewWrapper {
        context.coordinator.webViewWrapper
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(viewModelContext: viewModelContext)
    }

    func updateUIView(_ callWebView: WebViewWrapper, context: Context) {
        if let url {
            context.coordinator.load(url)
        }
    }

    static func dismantleUIView(_ uiView: WebViewWrapper, coordinator: Coordinator) {
        coordinator.invalidate()
    }

    @MainActor
    class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, AVPictureInPictureControllerDelegate {
        private enum PictureInPictureDelegateEvent {
            case willStart
            case didStart(isActive: Bool, isSuspended: Bool)
            case failedToStart(errorDescription: String)
            case willStop(isActive: Bool, isSuspended: Bool)
            case didStop
        }

        private weak var viewModelContext: CallScreenViewModel.Context?
        private let certificateValidator: CertificateValidatorHookProtocol
        private let urlLoader: @MainActor (WKWebView, URL) -> Void

        private var webView: WKWebView!
        private var pictureInPictureController: AVPictureInPictureController?
        private var pictureInPicturePossibleObservation: NSKeyValueObservation?
        private var microphoneCaptureStateObservation: NSKeyValueObservation?
        private let pictureInPictureViewController: AVPictureInPictureVideoCallViewController
        private let pictureInPictureRequestTracker = CallPictureInPictureRequestTracker()
        private let pictureInPictureDelegateEventProcessor = CallPictureInPictureDelegateEventProcessor<PictureInPictureDelegateEvent>()
        private var pictureInPictureWebModeTask: Task<Void, Never>?
        private var pictureInPictureValidationTask: Task<Void, Never>?
        private var microphoneCaptureRecoveryTask: Task<Void, Never>?
        private var microphoneCaptureRecoveryInFlight = false
        private var hasFinishedNavigation = false
        private var isInvalidated = false
        private var routePickerView: AVRoutePickerView!

        /// The view to be shown in the app. This will contain the web view when picture in picture isn't running.
        let webViewWrapper = WebViewWrapper(frame: .zero)

        private var url: URL?

        init(viewModelContext: CallScreenViewModel.Context,
             urlLoader: @escaping @MainActor (WKWebView, URL) -> Void = { webView, url in
                 // The only file URL we allow is the one coming from our own local ElementCall bundle, so it's okay to allow read permission only to our local EC bundle
                 if url.isFileURL {
                     webView.loadFileURL(url, allowingReadAccessTo: EmbeddedElementCall.bundle.bundleURL)
                 } else {
                     let request = URLRequest(url: url)
                     webView.load(request)
                 }
             }) {
            self.viewModelContext = viewModelContext
            certificateValidator = viewModelContext.viewState.certificateValidator
            self.urlLoader = urlLoader
            pictureInPictureViewController = AVPictureInPictureVideoCallViewController()
            pictureInPictureViewController.preferredContentSize = CGSize(width: 1920, height: 1080)

            super.init()

            pictureInPictureDelegateEventProcessor.start { [weak self] event in
                await self?.processPictureInPictureDelegateEvent(event)
            }

            DispatchQueue.main.async { [weak self, weak viewModelContext] in // Avoid `Publishing changes from within view update` warnings
                guard let self, let viewModelContext, !isInvalidated else { return }
                viewModelContext.javaScriptEvaluator = self.evaluateJavaScript
                viewModelContext.requestPictureInPictureHandler = self.requestPictureInPicture
                viewModelContext.send(viewAction: .pictureInPictureReadinessChanged)
                viewModelContext.stopPictureInPictureHandler = self.stopPictureInPicture
            }

            let configuration = WKWebViewConfiguration()

            let userContentController = WKUserContentController()
            CallScreenJavaScriptMessageName.allCases.forEach {
                userContentController.add(WKScriptMessageHandlerWrapper(self), name: $0.rawValue)
            }

            // Required to allow a webview that uses file URL to load its own assets
            configuration.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
            configuration.userContentController = userContentController
            configuration.allowsInlineMediaPlayback = true
            configuration.allowsPictureInPictureMediaPlayback = true

            let liveKitBootstrapScript = WKUserScript(source: Self.junchatLiveKitBootstrapScript(),
                                                      injectionTime: .atDocumentStart,
                                                      forMainFrameOnly: true)
            configuration.userContentController.addUserScript(liveKitBootstrapScript)

            if let script = viewModelContext.viewState.script {
                let userScript = WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
                configuration.userContentController.addUserScript(userScript)
            }

            webView = WKWebView(frame: .zero, configuration: configuration)
            webView.uiDelegate = self
            webView.navigationDelegate = self
            microphoneCaptureStateObservation = webView.observe(\.microphoneCaptureState, options: [.initial, .new]) { [weak self] webView, _ in
                Task { @MainActor [weak self] in
                    guard let self, !isInvalidated else { return }
                    self.microphoneCaptureStateChanged(webView.microphoneCaptureState)
                }
            }
            #if DEBUG
            webView.isInspectable = true
            #else
            webView.isInspectable = false
            #endif

            webView.customUserAgent = UserAgentBuilder.makeASCIIUserAgent()

            // https://stackoverflow.com/a/77963877/730924
            webView.allowsLinkPreview = true

            // Try matching Element Call colors
            webView.isOpaque = false
            webView.backgroundColor = .compound.bgCanvasDefault
            webView.scrollView.backgroundColor = .compound.bgCanvasDefault

            // This button is always hidden and is only used to be programmaticaly tapped
            routePickerView = AVRoutePickerView(frame: .zero)
            routePickerView.isHidden = true
            routePickerView.isUserInteractionEnabled = false
            webView.addSubview(routePickerView)

            webViewWrapper.addMatchedSubview(webView)

            if AVPictureInPictureController.isPictureInPictureSupported() {
                MXLog.info("[JunchatCallPiP] PiP supported, creating controller")
                let pictureInPictureController = AVPictureInPictureController(contentSource: .init(activeVideoCallSourceView: webViewWrapper,
                                                                                                   contentViewController: pictureInPictureViewController))
                pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline = true
                pictureInPictureController.delegate = self
                pictureInPicturePossibleObservation = pictureInPictureController.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        guard let self, !isInvalidated else { return }
                        self.viewModelContext?.send(viewAction: .pictureInPictureReadinessChanged)
                    }
                }
                self.pictureInPictureController = pictureInPictureController
            } else {
                MXLog.warning("[JunchatCallPiP] PiP is not supported on this device")
            }

            NotificationCenter.default.addObserver(self,
                                                   selector: #selector(applicationWillResignActive),
                                                   name: UIApplication.willResignActiveNotification,
                                                   object: nil)
            NotificationCenter.default.addObserver(self,
                                                   selector: #selector(applicationDidEnterBackground),
                                                   name: UIApplication.didEnterBackgroundNotification,
                                                   object: nil)
        }

        deinit {
            let requestTracker = pictureInPictureRequestTracker
            Task { @MainActor in
                requestTracker.invalidate()
            }
        }

        func invalidate() {
            guard !isInvalidated else { return }
            isInvalidated = true
            NotificationCenter.default.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: UIApplication.didEnterBackgroundNotification, object: nil)
            pictureInPicturePossibleObservation?.invalidate()
            pictureInPicturePossibleObservation = nil
            microphoneCaptureStateObservation?.invalidate()
            microphoneCaptureStateObservation = nil
            pictureInPictureController?.delegate = nil
            pictureInPictureDelegateEventProcessor.invalidate()
            pictureInPictureRequestTracker.invalidate()
            pictureInPictureWebModeTask?.cancel()
            pictureInPictureWebModeTask = nil
            pictureInPictureValidationTask?.cancel()
            pictureInPictureValidationTask = nil
            microphoneCaptureRecoveryTask?.cancel()
            microphoneCaptureRecoveryTask = nil
            pictureInPictureController?.stopPictureInPicture()
            viewModelContext?.javaScriptEvaluator = nil
            viewModelContext?.requestPictureInPictureHandler = nil
            viewModelContext?.stopPictureInPictureHandler = nil
        }

        func load(_ url: URL) {
            guard self.url != url else { return }
            self.url = url
            pictureInPictureRequestTracker.reset()
            urlLoader(webView, url)
        }

        func evaluateJavaScript(_ script: String) async throws -> Any? {
            // After testing different scenarios it seems that when using async/await version of these
            // methods wkwebView expects JavaScript to return with a value (something other than Void),
            // if there is no value returning from the JavaScript that you evaluate you will have a crash.
            try await withCheckedThrowingContinuation { [weak self] continuaton in
                self?.webView.evaluateJavaScript(script) { result, error in
                    if let error {
                        continuaton.resume(throwing: error)
                    } else {
                        continuaton.resume(returning: result)
                    }
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let handlerID = CallScreenJavaScriptMessageName(rawValue: message.name) else {
                return
            }

            let source = CallWebViewMessageTrustPolicy.Source(isMainFrame: message.frameInfo.isMainFrame,
                                                              frameURL: message.frameInfo.request.url,
                                                              securityOrigin: .init(scheme: message.frameInfo.securityOrigin.protocol,
                                                                                    host: message.frameInfo.securityOrigin.host,
                                                                                    port: message.frameInfo.securityOrigin.port))
            guard CallWebViewMessageTrustPolicy.isTrusted(source, callURL: url) else {
                MXLog.warning("[JunchatCallWebView] rejected \(handlerID.rawValue) from untrusted frame main=\(message.frameInfo.isMainFrame)")
                return
            }

            switch handlerID {
            case .widgetAction:
                guard let message = message.body as? String else { return }
                viewModelContext?.send(viewAction: .widgetAction(message: message))
            case .showNativeOutputDevicePicker:
                DispatchQueue.main.async {
                    self.tapRoutePickerView()
                }
            case .onOutputDeviceSelect:
                guard let deviceID = message.body as? String else { return }
                viewModelContext?.send(viewAction: .outputDeviceSelected(deviceID: deviceID))
            case .onBackButtonPressed:
                viewModelContext?.send(viewAction: .navigateBack)
            case .forwardLogs:
                guard let body = message.body as? [String: String],
                      let level = body["level"],
                      let logMessage = body["message"] else { return }
                if logMessage.hasPrefix(CallDiagnosticEvent.consolePrefix) {
                    viewModelContext?.viewState.diagnostics?.consumeConsole(logMessage, level: level)
                    return
                }
                let summary = CallDiagnostics.textSummary(logMessage)

                switch level {
                case "log", "debug":
                    MXLog.debug("[ElementCall] \(summary)")
                case "info":
                    MXLog.info("[ElementCall] \(summary)")
                case "warn":
                    MXLog.warning("[ElementCall] \(summary)")
                case "error":
                    MXLog.error("[ElementCall] \(summary)")
                default:
                    break
                }
            }
        }

        /// This function is called by the webview output routing button
        /// it allows to open the OS output selector using the hidden button.
        private func tapRoutePickerView() {
            guard let button = routePickerView.subviews.first(where: { $0 is UIButton }) as? UIButton else {
                return
            }

            button.sendActions(for: .touchUpInside)
        }

        // MARK: - WKUIDelegate

        func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
            let source = CallWebViewMessageTrustPolicy.Source(isMainFrame: frame.isMainFrame,
                                                              frameURL: frame.request.url,
                                                              securityOrigin: .init(scheme: origin.protocol,
                                                                                    host: origin.host,
                                                                                    port: origin.port))
            guard CallWebViewMessageTrustPolicy.isMediaCaptureTrusted(source, callURL: url) else {
                recordCapturePermission(type, granted: false)
                MXLog.warning("[JunchatCallWebView] deny media capture type=\(String(describing: type)) main=\(frame.isMainFrame)")
                return .deny
            }

            MXLog.info("[JunchatCallWebView] grant media capture type=\(String(describing: type)) main=true")
            recordCapturePermission(type, granted: true)
            viewModelContext?.send(viewAction: .mediaCapturePermissionGranted)
            return .grant
        }

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            await certificateValidator.respondTo(challenge)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            if let navigationURL = navigationAction.request.url, let url {
                // Do not allow navigation to a different URL scheme.
                if navigationURL.scheme != url.scheme {
                    return .cancel
                }

                // Allow any content from the main URL.
                if navigationURL.host == url.host {
                    return .allow
                }
            }

            // Additionally allow any embedded content such as captchas.
            if let targetFrame = navigationAction.targetFrame, !targetFrame.isMainFrame {
                return .allow
            }

            // Otherwise the request is invalid.
            return .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            hasFinishedNavigation = true
            MXLog.info("[JunchatCallWebView] didFinish \(CallDiagnostics.urlSummary(webView.url))")
            viewModelContext?.send(viewAction: .urlChanged(webView.url))
            viewModelContext?.send(viewAction: .pictureInPictureReadinessChanged)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            recordNavigationFailure(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            recordNavigationFailure(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !isInvalidated else { return }
            MXLog.error("[JunchatCallWebView] WebKit content process terminated; ending call cleanly")
            viewModelContext?.viewState.diagnostics?.record(stage: .lifecycle, status: .failed, code: .unknown, state: .ended)
            viewModelContext?.viewState.diagnostics?.flush()
            pictureInPictureWebModeTask?.cancel()
            pictureInPictureWebModeTask = nil
            pictureInPictureValidationTask?.cancel()
            pictureInPictureValidationTask = nil
            microphoneCaptureRecoveryTask?.cancel()
            microphoneCaptureRecoveryTask = nil
            stopPictureInPicture()
            viewModelContext?.send(viewAction: .webContentProcessTerminated)
        }

        // MARK: - Picture in Picture

        @objc private func applicationWillResignActive() {
            viewModelContext?.viewState.diagnostics?.record(stage: .lifecycle, status: .stateChanged, state: .inactive)
            MXLog.info("[JunchatCallMicrophone] application will resign active state=\(microphoneCaptureStateDescription(webView.microphoneCaptureState)) audioEnabled=\(viewModelContext?.isAudioEnabled?() ?? false)")
            confirmMicrophoneCaptureForBackgrounding(reason: "application will resign active")

            guard !isInvalidated,
                  hasFinishedNavigation,
                  let pictureInPictureController,
                  pictureInPictureController.isPictureInPicturePossible,
                  !pictureInPictureController.isPictureInPictureActive else {
                return
            }

            // Starting synchronously is important. Awaiting JavaScript here lets iOS suspend the
            // WebKit process before AVKit has begun PiP, which fails with AVKit error -1001.
            MXLog.info("[JunchatCallPiP] synchronous start before application resigns active")
            pictureInPictureController.startPictureInPicture()
        }

        @objc private func applicationDidEnterBackground() {
            viewModelContext?.viewState.diagnostics?.record(stage: .lifecycle, status: .stateChanged, state: .background)
            viewModelContext?.viewState.diagnostics?.flush()
            confirmMicrophoneCaptureForBackgrounding(reason: "application did enter background")
        }

        func requestPictureInPicture() async -> Result<Void, CallScreenError> {
            guard pictureInPictureController?.isPictureInPictureActive != true else {
                return .success(())
            }

            return await pictureInPictureRequestTracker.request { [weak self] in
                guard let self, let pictureInPictureController else {
                    return .unavailable
                }

                MXLog.info("[JunchatCallPiP] request begin \(pictureInPictureStateDescription())")
                guard !pictureInPictureController.isPictureInPictureActive else {
                    return .awaitingDelegate
                }
                guard pictureInPictureController.isPictureInPicturePossible else {
                    MXLog.info("[JunchatCallPiP] waiting for controller readiness")
                    return .notReady
                }
                guard case .success(true) = await webViewCanEnterPictureInPicture() else {
                    MXLog.info("[JunchatCallPiP] waiting for web readiness")
                    return .notReady
                }
                guard !Task.isCancelled else {
                    return .unavailable
                }
                guard !pictureInPictureController.isPictureInPictureActive else {
                    return .awaitingDelegate
                }

                pictureInPictureController.startPictureInPicture()
                MXLog.info("[JunchatCallPiP] start invoked \(pictureInPictureStateDescription(for: pictureInPictureController))")
                return .awaitingDelegate
            }
        }

        func stopPictureInPicture() {
            MXLog.info("[JunchatCallPiP] stop requested \(pictureInPictureStateDescription())")
            pictureInPictureRequestTracker.stopRequested()
            pictureInPictureController?.stopPictureInPicture()
        }

        private func pictureInPictureStateDescription(for controller: AVPictureInPictureController? = nil) -> String {
            let controller = controller ?? pictureInPictureController
            return [
                "hasController=\(controller != nil)",
                "possible=\(controller?.isPictureInPicturePossible ?? false)",
                "active=\(controller?.isPictureInPictureActive ?? false)",
                "suspended=\(controller?.isPictureInPictureSuspended ?? false)"
            ].joined(separator: " ")
        }

        nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            pictureInPictureDelegateEventProcessor.send(.willStart)
        }

        nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            pictureInPictureDelegateEventProcessor.send(.didStart(isActive: pictureInPictureController.isPictureInPictureActive,
                                                                  isSuspended: pictureInPictureController.isPictureInPictureSuspended))
        }

        nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                    failedToStartPictureInPictureWithError error: Error) {
            pictureInPictureDelegateEventProcessor.send(.failedToStart(errorDescription: CallDiagnostics.errorSummary(error)))
        }

        nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            pictureInPictureDelegateEventProcessor.send(.willStop(isActive: pictureInPictureController.isPictureInPictureActive,
                                                                  isSuspended: pictureInPictureController.isPictureInPictureSuspended))
        }

        nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            pictureInPictureDelegateEventProcessor.send(.didStop)
        }

        private func processPictureInPictureDelegateEvent(_ event: PictureInPictureDelegateEvent) async {
            guard !isInvalidated else { return }

            switch event {
            case .willStart:
                MXLog.info("[JunchatCallPiP] will start")
                pictureInPictureRequestTracker.willStart()
                // We move the view via the delegate so it works when you background the app without calling requestPictureInPicture.
                pictureInPictureViewController.view.addMatchedSubview(webView)
                setWebPictureInPictureEnabled(true)
            case .didStart(let isActive, let isSuspended):
                MXLog.info("[JunchatCallPiP] did start active=\(isActive) suspended=\(isSuspended)")
                scheduleMicrophoneCaptureRecovery(reason: "picture in picture started")
                switch pictureInPictureRequestTracker.didStart() {
                case .started:
                    viewModelContext?.send(viewAction: .pictureInPictureStarted)
                    validateStartedPictureInPicture()
                case .stopRequested:
                    MXLog.info("[JunchatCallPiP] fulfilling stop requested before activation")
                    pictureInPictureValidationTask?.cancel()
                    pictureInPictureValidationTask = nil
                    restoreWebViewAfterPictureInPicture()
                    pictureInPictureController?.stopPictureInPicture()
                case .ignored:
                    break
                }
            case .failedToStart(let errorDescription):
                MXLog.warning("[JunchatCallPiP] failed to start error=\(errorDescription)")
                pictureInPictureValidationTask?.cancel()
                pictureInPictureValidationTask = nil
                pictureInPictureRequestTracker.didFailToStart()
                restoreWebViewAfterPictureInPicture()
            case .willStop(let isActive, let isSuspended):
                MXLog.info("[JunchatCallPiP] will stop active=\(isActive) suspended=\(isSuspended)")
                microphoneCaptureRecoveryTask?.cancel()
                microphoneCaptureRecoveryTask = nil
                pictureInPictureValidationTask?.cancel()
                pictureInPictureValidationTask = nil
                if pictureInPictureRequestTracker.willStop() {
                    viewModelContext?.send(viewAction: .pictureInPictureWillStop)
                }
            case .didStop:
                MXLog.info("[JunchatCallPiP] did stop")
                pictureInPictureValidationTask?.cancel()
                pictureInPictureValidationTask = nil
                pictureInPictureRequestTracker.didStop()
                restoreWebViewAfterPictureInPicture()
            }
        }

        private func validateStartedPictureInPicture() {
            pictureInPictureValidationTask?.cancel()
            pictureInPictureValidationTask = Task { @MainActor [weak self] in
                guard let self, !isInvalidated else { return }
                // This is necessary as the page isn't checked when backgrounding the app or tapping a notification.
                guard case .success(true) = await webViewCanEnterPictureInPicture() else {
                    guard !Task.isCancelled,
                          !isInvalidated,
                          pictureInPictureController?.isPictureInPictureActive == true else {
                        return
                    }
                    MXLog.error("Picture in picture started on a webpage that doesn't support it. Ending the call.")
                    viewModelContext?.send(viewAction: .endCall)
                    return
                }
            }
        }

        private func restoreWebViewAfterPictureInPicture() {
            guard !isInvalidated else { return }
            webViewWrapper.addMatchedSubview(webView)
            setWebPictureInPictureEnabled(false)
        }

        private func microphoneCaptureStateChanged(_ captureState: WKMediaCaptureState) {
            let state: CallDiagnosticEvent.State = switch captureState {
            case .none: .inactive
            case .active: .active
            case .muted: .muted
            @unknown default: .unknown
            }
            viewModelContext?.viewState.diagnostics?.record(stage: .capture, status: .stateChanged, source: .microphone, state: state)
            MXLog.info("[JunchatCallMicrophone] capture state changed state=\(microphoneCaptureStateDescription(captureState)) audioEnabled=\(viewModelContext?.isAudioEnabled?() ?? false) \(pictureInPictureStateDescription())")

            guard captureState == .muted else { return }
            scheduleMicrophoneCaptureRecovery(reason: "capture state changed to muted")
        }

        private func confirmMicrophoneCaptureForBackgrounding(reason: String) {
            guard !isInvalidated else { return }

            let captureState = webView.microphoneCaptureState
            let isAudioEnabled = viewModelContext?.isAudioEnabled?() ?? false
            guard CallWebViewMicrophoneRecoveryPolicy.shouldConfirmForBackgrounding(isAudioEnabled: isAudioEnabled,
                                                                                    captureState: captureState) else {
                MXLog.info("[JunchatCallMicrophone] background confirmation skipped reason=\(reason) state=\(microphoneCaptureStateDescription(captureState)) audioEnabled=\(isAudioEnabled)")
                return
            }

            // WKWebView can report capture as active while its WebContent process stops delivering
            // microphone samples during the background transition. Reassert the desired state before
            // the app is suspended instead of relying solely on the KVO value.
            MXLog.info("[JunchatCallMicrophone] confirming active capture reason=\(reason) reportedState=\(microphoneCaptureStateDescription(captureState))")
            webView.setMicrophoneCaptureState(.active) { [weak self, weak webView] in
                guard let self, let webView, !isInvalidated else { return }
                MXLog.info("[JunchatCallMicrophone] background confirmation completed reason=\(reason) state=\(microphoneCaptureStateDescription(webView.microphoneCaptureState))")
            }
        }

        private func scheduleMicrophoneCaptureRecovery(reason: String) {
            microphoneCaptureRecoveryTask?.cancel()
            microphoneCaptureRecoveryTask = Task { @MainActor [weak self] in
                guard let self else { return }

                for attempt in 1...3 {
                    if attempt > 1 {
                        try? await Task.sleep(for: .milliseconds(attempt == 2 ? 250 : 750))
                    }
                    guard !Task.isCancelled, !isInvalidated else { return }

                    let captureState = webView.microphoneCaptureState
                    guard CallWebViewMicrophoneRecoveryPolicy.shouldReactivate(isAudioEnabled: viewModelContext?.isAudioEnabled?() ?? false,
                                                                               isPictureInPictureActive: pictureInPictureController?.isPictureInPictureActive == true,
                                                                               captureState: captureState,
                                                                               recoveryInFlight: microphoneCaptureRecoveryInFlight) else {
                        let details = "reason=\(reason) attempt=\(attempt) " +
                            "state=\(microphoneCaptureStateDescription(captureState)) " +
                            "audioEnabled=\(viewModelContext?.isAudioEnabled?() ?? false) " +
                            pictureInPictureStateDescription()
                        MXLog.info("[JunchatCallMicrophone] recovery skipped \(details)")
                        return
                    }

                    microphoneCaptureRecoveryInFlight = true
                    viewModelContext?.viewState.diagnostics?.record(stage: .capture, status: .retrying, code: .unknown, source: .microphone, attempt: attempt)
                    MXLog.info("[JunchatCallMicrophone] reactivating capture reason=\(reason) attempt=\(attempt)")
                    await webView.setMicrophoneCaptureState(.active)
                    microphoneCaptureRecoveryInFlight = false
                    let recovered = webView.microphoneCaptureState == .active
                    viewModelContext?.viewState.diagnostics?.record(stage: .capture,
                                                                    status: recovered ? .succeeded : .failed,
                                                                    code: recovered ? .none : .captureFailed,
                                                                    source: .microphone,
                                                                    attempt: attempt)
                    MXLog.info("[JunchatCallMicrophone] reactivation completed state=\(microphoneCaptureStateDescription(webView.microphoneCaptureState))")

                    guard webView.microphoneCaptureState != .active else { return }
                }
            }
        }

        private func microphoneCaptureStateDescription(_ state: WKMediaCaptureState) -> String {
            switch state {
            case .none:
                "none"
            case .active:
                "active"
            case .muted:
                "muted"
            @unknown default:
                "unknown(\(state.rawValue))"
            }
        }

        private func setWebPictureInPictureEnabled(_ enabled: Bool) {
            pictureInPictureWebModeTask?.cancel()
            pictureInPictureWebModeTask = Task { @MainActor [weak self] in
                guard let self, !isInvalidated else { return }
                let function = enabled ? "enablePip" : "disablePip"
                _ = try? await evaluateJavaScript("controls.\(function)()")
            }
        }

        /// Whether the web view can do picture in picture or not (e.g. it is showing an error or the page didn't load).
        private func webViewCanEnterPictureInPicture() async -> Result<Bool, CallScreenError> {
            do {
                guard let canEnterPictureInPicture = try await evaluateJavaScript("controls.canEnterPip()") as? Bool else {
                    MXLog.error("canEnterPip returned an unexpected value, skipping picture in picture.")
                    return .failure(.pictureInPictureNotReady)
                }
                MXLog.info("canEnterPip returned \(canEnterPictureInPicture)")
                return .success(canEnterPictureInPicture)
            } catch {
                MXLog.error("Error checking canEnterPip: \(CallDiagnostics.errorSummary(error))")
                return .failure(.pictureInPictureNotReady)
            }
        }
    }

    /// Avoids retain loops between the configuration and webView coordinator
    private class WKScriptMessageHandlerWrapper: NSObject, WKScriptMessageHandler {
        private weak var coordinator: Coordinator?

        init(_ coordinator: Coordinator) {
            self.coordinator = coordinator
        }

        // MARK: - WKScriptMessageHandler

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            coordinator?.userContentController(userContentController, didReceive: message)
        }
    }
}

private extension CallView.Coordinator {
    // The embedded Element Call bootstrap is kept as one auditable JavaScript template.
    // swiftformat:disable indent
    // swiftlint:disable:next function_body_length
    static func junchatLiveKitBootstrapScript(language: String = Bundle.junchatElementCallLanguage) -> String {
        """
        (() => {
            const junchatLanguage = "\(language)";
            const junchatCallIntent = new URL(window.location.href).searchParams.get("junchat_call_intent");
            const junchatTranslations = {
                "zh-Hans": {
                    common: {
                        back: "返回",
                        next: "下一步",
                        preferences: "偏好",
                        reaction: "回应",
                        reactions: "回应",
                        reconnecting: "正在重新连接……"
                    },
                    handset: {
                        overlay_back_button: "返回扬声器模式",
                        overlay_description: "仅在使用 App 时生效",
                        overlay_title: "听筒模式"
                    },
                    settings: {
                        audio_tab: {
                            effect_volume_description: "调整回应和举手效果的播放音量。",
                            effect_volume_label: "音效音量"
                        },
                        background_blur_header: "背景",
                        background_blur_label: "模糊视频背景",
                        blur_not_supported_by_browser: "（此设备不支持背景模糊。）",
                        devices: {
                            camera: "摄像头",
                            camera_numbered: "摄像头 {{n}}",
                            change_device_button: "切换音频设备",
                            default: "默认",
                            default_named: "默认 <2>({{name}})</2>",
                            handset: "听筒",
                            loudspeaker: "扬声器",
                            microphone: "麦克风",
                            microphone_numbered: "麦克风 {{n}}",
                            speaker: "扬声器",
                            speaker_numbered: "扬声器 {{n}}"
                        },
                        preferences_tab: {
                            developer_mode_label: "开发者模式",
                            developer_mode_label_description: "启用开发者模式并显示开发者设置标签。",
                            introduction: "你可以在这里配置更多选项，改善通话体验。",
                            reactions_play_sound_description: "通话中有人发送回应时播放音效。",
                            reactions_play_sound_label: "播放回应音效",
                            reactions_show_description: "通话中有人发送回应时显示动画。",
                            reactions_show_label: "显示回应",
                            show_hand_raised_timer_description: "参与者举手时显示计时器。",
                            show_hand_raised_timer_label: "显示举手时长"
                        }
                    },
                    video_tile: {
                        always_show: "始终显示",
                        call_ended: "通话已结束",
                        calling: "正在呼叫……",
                        camera_starting: "视频加载中……",
                        collapse: "收起",
                        expand: "展开",
                        muted_for_me: "已为我静音",
                        screen_share_volume: "屏幕共享音量",
                        waiting_for_media: "正在等待媒体……"
                    }
                },
                "zh-Hant": {
                    common: {
                        analytics: "分析",
                        back: "返回",
                        next: "下一步",
                        options: "選項",
                        preferences: "偏好",
                        reaction: "回應",
                        reactions: "回應",
                        reconnecting: "正在重新連線…"
                    },
                    handset: {
                        overlay_back_button: "返回揚聲器模式",
                        overlay_description: "僅在使用 App 時生效",
                        overlay_title: "聽筒模式"
                    },
                    settings: {
                        audio_tab: {
                            effect_volume_description: "調整回應和舉手效果的播放音量。",
                            effect_volume_label: "音效音量"
                        },
                        background_blur_header: "背景",
                        background_blur_label: "模糊視訊背景",
                        blur_not_supported_by_browser: "（此裝置不支援背景模糊。）",
                        devices: {
                            camera: "相機",
                            camera_numbered: "相機 {{n}}",
                            change_device_button: "切換語音裝置",
                            default: "預設",
                            default_named: "預設 <2>({{name}})</2>",
                            handset: "聽筒",
                            loudspeaker: "揚聲器",
                            microphone: "麥克風",
                            microphone_numbered: "麥克風 {{n}}",
                            speaker: "揚聲器",
                            speaker_numbered: "揚聲器 {{n}}"
                        },
                        preferences_tab: {
                            developer_mode_label: "開發者模式",
                            developer_mode_label_description: "啟用開發者模式並顯示開發者設定分頁。",
                            introduction: "你可以在這裡設定更多選項，改善通話體驗。",
                            reactions_play_sound_description: "通話中有人傳送回應時播放音效。",
                            reactions_play_sound_label: "播放回應音效",
                            reactions_show_description: "通話中有人傳送回應時顯示動畫。",
                            reactions_show_label: "顯示回應",
                            show_hand_raised_timer_description: "參與者舉手時顯示計時器。",
                            show_hand_raised_timer_label: "顯示舉手時長"
                        }
                    },
                    video_tile: {
                        always_show: "一律顯示",
                        call_ended: "通話已結束",
                        calling: "正在呼叫…",
                        camera_starting: "視訊載入中…",
                        collapse: "收起",
                        expand: "展開",
                        mute_for_me: "為我靜音",
                        muted_for_me: "已為我靜音",
                        screen_share_volume: "螢幕分享音量",
                        volume: "音量",
                        waiting_for_media: "正在等待媒體…"
                    }
                }
            };
            const junchatTextReplacements = {
                "zh-Hans": {
                    "Calling...": "正在呼叫...",
                    "Calling…": "正在呼叫…",
                    "Handset Mode": "听筒模式",
                    "Only works while using app": "仅在使用 App 时生效",
                    "Back to Speaker Mode": "返回扬声器模式",
                    "Audio": "音频",
                    "Video": "视频",
                    "Feedback": "反馈",
                    "Change audio device": "切换音频设备",
                    "Speaker": "扬声器",
                    "Loudspeaker": "扬声器",
                    "Handset": "听筒",
                    "Microphone": "麦克风",
                    "Camera": "摄像头",
                    "Sound effect volume": "音效音量",
                    "Adjust the volume at which reactions and hand raised effects play.": "调整回应和举手效果的播放音量。",
                    "Preferences": "偏好"
                },
                "zh-Hant": {
                    "Calling...": "正在呼叫...",
                    "Calling…": "正在呼叫…",
                    "Handset Mode": "聽筒模式",
                    "Only works while using app": "僅在使用 App 時生效",
                    "Back to Speaker Mode": "返回揚聲器模式",
                    "Audio": "語音",
                    "Video": "視訊",
                    "Feedback": "回饋",
                    "Change audio device": "切換語音裝置",
                    "Speaker": "揚聲器",
                    "Loudspeaker": "揚聲器",
                    "Handset": "聽筒",
                    "Microphone": "麥克風",
                    "Camera": "相機",
                    "Sound effect volume": "音效音量",
                    "Adjust the volume at which reactions and hand raised effects play.": "調整回應和舉手效果的播放音量。",
                    "Preferences": "偏好"
                }
            };

            const deepMerge = (target, source) => {
                Object.entries(source).forEach(([key, value]) => {
                    if (value && typeof value === "object" && !Array.isArray(value)) {
                        target[key] = deepMerge(target[key] && typeof target[key] === "object" ? target[key] : {}, value);
                    } else {
                        target[key] = value;
                    }
                });
                return target;
            };

            const installJunchatSdpDiagnostics = () => {
                if (window.__junchatSdpDiagnosticsPatched) {
                    return;
                }
                if (typeof RTCPeerConnection === "undefined") {
                    window.setTimeout(installJunchatSdpDiagnostics, 250);
                    return;
                }

                window.__junchatSdpDiagnosticsPatched = true;
                const summarizeSdp = (description) => {
                    const sdp = typeof description === "string" ? description : description && description.sdp;
                    if (!sdp) {
                        return "no-sdp";
                    }

                    const lines = sdp.split(/\\r?\\n/);
                    const media = [];
                    const payloadMap = new Map();
                    let currentMid = "unknown";
                    for (const line of lines) {
                        if (line.startsWith("a=mid:")) {
                            currentMid = line.slice(6);
                        } else if (line.startsWith("m=")) {
                            media.push(line);
                        } else if (line.startsWith("a=rtpmap:") || line.startsWith("a=fmtp:")) {
                            const payload = line.slice(line.indexOf(":") + 1).split(/[ \\t]/)[0];
                            if (!payloadMap.has(payload)) {
                                payloadMap.set(payload, []);
                            }
                            payloadMap.get(payload).push(currentMid + " " + line);
                        }
                    }

                    const duplicatePayloads = Array.from(payloadMap.entries())
                        .filter(([, values]) => values.length > 1)
                        .map(([payload, values]) => payload + " => " + values.join(" || "));

                    return JSON.stringify({
                        type: description && description.type,
                        media,
                        duplicatePayloads
                    });
                };

                const originalSetRemoteDescription = RTCPeerConnection.prototype.setRemoteDescription;
                if (typeof originalSetRemoteDescription === "function") {
                    RTCPeerConnection.prototype.setRemoteDescription = function(description) {
                        console.log("[JunchatSDP] setRemoteDescription " + summarizeSdp(description));
                        return originalSetRemoteDescription.call(this, description).catch((error) => {
                            console.error("[JunchatSDP] setRemoteDescription failed " + summarizeSdp(description), error);
                            throw error;
                        });
                    };
                }
            };

            const installJunchatAudioOnlyCapture = () => {
                if (junchatCallIntent !== "audio" || window.__junchatAudioOnlyCapturePatched) {
                    return;
                }

                if (!navigator.mediaDevices || typeof navigator.mediaDevices.getUserMedia !== "function") {
                    window.setTimeout(installJunchatAudioOnlyCapture, 50);
                    return;
                }

                window.__junchatAudioOnlyCapturePatched = true;
                const originalGetUserMedia = navigator.mediaDevices.getUserMedia;
                let initialVideoRequestPending = true;
                navigator.mediaDevices.getUserMedia = function(requestedConstraints) {
                    const constraints = { ...(requestedConstraints || {}) };
                    if (initialVideoRequestPending && constraints.audio) {
                        initialVideoRequestPending = false;
                        if (constraints.video) {
                            constraints.video = false;
                        }
                    }
                    return originalGetUserMedia.call(this, constraints);
                };
            };

            const mergeJunchatConfig = (config) => {
                const sanitizedConfig = { ...(config || {}) };
                delete sanitizedConfig.livekit;
                return sanitizedConfig;
            };

            const replaceJunchatTextNode = (node, replacements) => {
                const value = node && node.nodeValue;
                if (!value) {
                    return;
                }

                const trimmed = value.trim();
                const replacement = replacements[trimmed] || replacements[trimmed.replace(/\\s+/g, " ")];
                if (!replacement || replacement === trimmed) {
                    return;
                }

                node.nodeValue = value.replace(trimmed, replacement);
            };

            const replaceJunchatElementAttributes = (element, replacements) => {
                if (!element || typeof element.getAttribute !== "function") {
                    return;
                }

                ["aria-label", "title"].forEach((attribute) => {
                    const value = element.getAttribute(attribute);
                    if (!value) {
                        return;
                    }
                    const trimmed = value.trim();
                    const replacement = replacements[trimmed] || replacements[trimmed.replace(/\\s+/g, " ")];
                    if (replacement && replacement !== value) {
                        element.setAttribute(attribute, replacement);
                    }
                });
            };

            const replaceJunchatVisibleTextInSubtree = (root, replacements) => {
                if (!root) {
                    return;
                }

                if (root.nodeType === 3) {
                    replaceJunchatTextNode(root, replacements);
                    return;
                }

                replaceJunchatElementAttributes(root, replacements);
                if (typeof root.querySelectorAll === "function") {
                    root.querySelectorAll("[aria-label], [title]").forEach((element) => {
                        replaceJunchatElementAttributes(element, replacements);
                    });
                }

                if (!window.NodeFilter || typeof document.createTreeWalker !== "function") {
                    return;
                }

                const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
                const nodes = [];
                while (walker.nextNode()) {
                    nodes.push(walker.currentNode);
                }
                nodes.forEach((node) => replaceJunchatTextNode(node, replacements));
            };

            const replaceJunchatVisibleText = () => {
                const root = document.body || document.documentElement;
                const replacements = junchatTextReplacements[junchatLanguage] || junchatTextReplacements["zh-Hans"];
                replaceJunchatVisibleTextInSubtree(root, replacements);
            };

            const startJunchatTextObserver = () => {
                const replacements = junchatTextReplacements[junchatLanguage] || junchatTextReplacements["zh-Hans"];
                replaceJunchatVisibleText();
                const root = document.body || document.documentElement;
                if (!root || typeof MutationObserver === "undefined") {
                    return;
                }

                new MutationObserver((mutations) => {
                    if (!Array.isArray(mutations)) {
                        return;
                    }
                    mutations.forEach((mutation) => {
                        if (mutation.type === "characterData") {
                            replaceJunchatTextNode(mutation.target, replacements);
                        } else if (mutation.type === "attributes") {
                            replaceJunchatElementAttributes(mutation.target, replacements);
                        } else if (mutation.type === "childList" && mutation.addedNodes) {
                            Array.from(mutation.addedNodes).forEach((node) => {
                                replaceJunchatVisibleTextInSubtree(node, replacements);
                            });
                        }
                    });
                }).observe(root, {
                    childList: true,
                    subtree: true,
                    characterData: true,
                    attributes: true,
                    attributeFilter: ["aria-label", "title"]
                });
            };

            const installJunchatCallConnectedToneBridge = () => {
                if (window.__junchatCallConnectedTonePatched) {
                    return;
                }
                if (typeof RTCPeerConnection === "undefined") {
                    window.setTimeout(installJunchatCallConnectedToneBridge, 250);
                    return;
                }

                window.__junchatCallConnectedTonePatched = true;
                let hasReportedConnected = false;
                const reportCallConnected = () => {
                    if (hasReportedConnected) {
                        return;
                    }

                    hasReportedConnected = true;
                    try {
                        window.webkit.messageHandlers.widgetAction.postMessage(JSON.stringify({
                            api: "junchat",
                            action: "call_connected",
                            version: 1
                        }));
                    } catch (error) {
                        console.warn("Failed to report Junchat call connected event", error);
                    }
                };

                const originalAddEventListener = RTCPeerConnection.prototype.addEventListener;
                const originalRemoveEventListener = RTCPeerConnection.prototype.removeEventListener;
                const wrappedTrackListeners = typeof WeakMap === "function" ? new WeakMap() : null;
                if (typeof originalAddEventListener === "function") {
                    RTCPeerConnection.prototype.addEventListener = function(type, listener, options) {
                        if (type !== "track" || typeof listener !== "function") {
                            return originalAddEventListener.call(this, type, listener, options);
                        }

                        let wrappedListener = wrappedTrackListeners ? wrappedTrackListeners.get(listener) : null;
                        if (!wrappedListener) {
                            wrappedListener = function(event) {
                                reportCallConnected();
                                return listener.apply(this, arguments);
                            };
                            if (wrappedTrackListeners) {
                                wrappedTrackListeners.set(listener, wrappedListener);
                            }
                        }
                        return originalAddEventListener.call(this, type, wrappedListener, options);
                    };
                }
                if (typeof originalRemoveEventListener === "function" && wrappedTrackListeners) {
                    RTCPeerConnection.prototype.removeEventListener = function(type, listener, options) {
                        if (type === "track" && typeof listener === "function") {
                            const wrappedListener = wrappedTrackListeners.get(listener);
                            if (wrappedListener) {
                                return originalRemoveEventListener.call(this, type, wrappedListener, options);
                            }
                        }
                        return originalRemoveEventListener.call(this, type, listener, options);
                    };
                }

                const onTrackDescriptor = Object.getOwnPropertyDescriptor(RTCPeerConnection.prototype, "ontrack");
                if (onTrackDescriptor && onTrackDescriptor.configurable) {
                    Object.defineProperty(RTCPeerConnection.prototype, "ontrack", {
                        configurable: true,
                        enumerable: onTrackDescriptor.enumerable,
                        get: function() {
                            return onTrackDescriptor.get ? onTrackDescriptor.get.call(this) : this.__junchatOnTrack;
                        },
                        set: function(listener) {
                            const wrappedListener = typeof listener === "function" ? function(event) {
                                reportCallConnected();
                                return listener.apply(this, arguments);
                            } : listener;

                            if (onTrackDescriptor.set) {
                                onTrackDescriptor.set.call(this, wrappedListener);
                            } else {
                                this.__junchatOnTrack = wrappedListener;
                            }
                        }
                    });
                }
            };

            try {
                localStorage.removeItem("matrix-setting-custom-livekit-url");
                localStorage.setItem("i18nextLng", junchatLanguage);
            } catch (error) {
                console.warn("Failed to clear Junchat LiveKit transport override", error);
            }

            try {
                Object.defineProperty(window.navigator, "language", { get: () => junchatLanguage, configurable: true });
                Object.defineProperty(window.navigator, "languages", { get: () => [junchatLanguage], configurable: true });
                Object.defineProperty(Navigator.prototype, "language", { get: () => junchatLanguage, configurable: true });
                Object.defineProperty(Navigator.prototype, "languages", { get: () => [junchatLanguage], configurable: true });
                document.documentElement.lang = junchatLanguage;
            } catch (error) {
                console.warn("Failed to set Junchat Element Call language", error);
            }

            if (document.readyState === "loading") {
                document.addEventListener("DOMContentLoaded", startJunchatTextObserver, { once: true });
            } else {
                startJunchatTextObserver();
            }
            installJunchatAudioOnlyCapture();
            installJunchatSdpDiagnostics();
            installJunchatCallConnectedToneBridge();

            if (!window.__junchatConfigPatched && typeof window.fetch === "function") {
                window.__junchatConfigPatched = true;
                const originalFetch = window.fetch.bind(window);
                window.fetch = async (input, init) => {
                    const response = await originalFetch(input, init);

                    try {
                        const requestURL = typeof input === "string" ? input : input && input.url;
                        const resolvedURL = new URL(requestURL || response.url || "", window.location.href);
                        const isConfigRequest = resolvedURL.pathname.endsWith("/config.json") || requestURL === "config.json";
                        const translationLocale = resolvedURL.pathname.includes("/zh-Hant-app-") ? "zh-Hant" :
                            resolvedURL.pathname.includes("/zh-Hans-app-") ? "zh-Hans" :
                            resolvedURL.pathname.includes("/en-app-") ? junchatLanguage : null;

                        if (!isConfigRequest && !translationLocale) {
                            return response;
                        }

                        const config = await response.clone().json();
                        const headers = new Headers(response.headers);
                        headers.set("content-type", "application/json");

                        const body = isConfigRequest ? mergeJunchatConfig(config) : deepMerge(config, junchatTranslations[translationLocale]);

                        return new Response(JSON.stringify(body), {
                            status: response.status,
                            statusText: response.statusText,
                            headers
                        });
                    } catch (error) {
                        console.warn("Failed to prepare Junchat Element Call config", error);
                        return response;
                    }
                };
            }
        })();
    """
    }

    // swiftformat:enable indent

    func recordCapturePermission(_ type: WKMediaCaptureType, granted: Bool) {
        let sources: [(CallDiagnosticEvent.Source, AVMediaType)]
        switch type {
        case .microphone: sources = [(.microphone, .audio)]
        case .camera: sources = [(.camera, .video)]
        case .cameraAndMicrophone: sources = [(.microphone, .audio), (.camera, .video)]
        @unknown default: sources = []
        }
        for (source, mediaType) in sources {
            let permission = AVCaptureDevice.authorizationStatus(for: mediaType)
            let denied = !granted || permission == .denied || permission == .restricted
            viewModelContext?.viewState.diagnostics?.record(stage: .permission,
                                                            status: denied ? .failed : permission == .authorized ? .succeeded : .started,
                                                            code: denied ? .permissionDenied : .none,
                                                            source: source)
        }
    }

    func recordNavigationFailure(_ error: Error) {
        guard !isInvalidated else { return }
        let cancelled = (error as? URLError)?.code == .cancelled
        viewModelContext?.viewState.diagnostics?.record(stage: .signaling,
                                                        status: cancelled ? .ended : .failed,
                                                        code: cancelled ? .cancelled : .signalingFailed)
        viewModelContext?.viewState.diagnostics?.flush()
    }
}

// MARK: - Previews

struct CallScreen_Previews: PreviewProvider {
    static let viewModel = {
        let clientProxy = ClientProxyMock()
        clientProxy.deviceID = "call-device-id"

        let roomProxy = JoinedRoomProxyMock()

        let widgetDriver = ElementCallWidgetDriverMock()
        widgetDriver.underlyingMessagePublisher = .init()
        widgetDriver.underlyingActions = PassthroughSubject<ElementCallWidgetDriverAction, Never>().eraseToAnyPublisher()
        widgetDriver.startBaseURLClientIDColorSchemeVoiceOnlyRageshakeURLAnalyticsConfigurationReturnValue = .success(URL.userDirectory)

        roomProxy.elementCallWidgetDriverDeviceIDReturnValue = widgetDriver

        return CallScreenViewModel(elementCallService: ElementCallServiceMock(.init()),
                                   configuration: .init(roomProxy: roomProxy,
                                                        clientProxy: clientProxy,
                                                        clientID: "io.element.elementx",
                                                        elementCallBaseURL: "https://call.element.io",
                                                        elementCallBaseURLOverride: nil,
                                                        voiceOnly: false,
                                                        colorScheme: .light),
                                   allowPictureInPicture: false,
                                   appHooks: AppHooks(),
                                   appSettings: ServiceLocator.shared.settings,
                                   analyticsService: ServiceLocator.shared.analytics)
    }()

    static var previews: some View {
        CallScreen(context: viewModel.context)
    }
}
