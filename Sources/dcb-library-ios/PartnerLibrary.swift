//
//  PartnerLibrary.swift
//  dcb-library-ios
//
//  Created by Rohit on 26/06/26.
//

import UIKit
import SwiftUI
import WebKit

@available(iOS 13.0, *)
public class PartnerLibrary {
    
    private var hostName = EnvManager.hostName
    private var deviceBindingEnabled = EnvManager.deviceBindingEnabled
    var preloadedWebVC: WebViewController?
    
    private weak var parentNavigationController: UINavigationController?
    
    public func setParentNavigationController(_ navController: UINavigationController) {
        self.parentNavigationController = navController
    }
    private var deeplinkScreenMap: [String: String] = [:]

    // What `open` reaches outside this class. Tests replace these: they have no bank
    // to call and no screen to show.
    var signing = DeviceSigning.shared
    var jailbreakSignals: () -> [String]? = { JailbreakCheck.report }
    var send: (_ url: URL, _ method: String, _ body: [String: Any]?) async throws -> [String: Any] = { url, method, body in
        try await NetworkManager.shared.makeRequest(url: url, method: method, jsonPayload: body)
    }
    var makeScreens: @MainActor (UIViewController, PartnerLibrary) -> OpenScreens = { viewController, library in
        ViewTransitionCoordinator(viewController: viewController, library: library)
    }
    
    init(hostName: String, deviceBindingEnabled: Bool, whitelistedUrls: Array<String>, navigationBarDisabled: Bool, requestSigningEnabled: Bool = false,
         certificatePins: [String] = [], certificatePinningMode: CertificatePinningMode = .off
         // , deeplinkScreenMap:[String: String]
    ) {
        self.hostName = hostName
        self.deviceBindingEnabled = deviceBindingEnabled
        //self.deeplinkScreenMap = deeplinkScreenMap
        EnvManager.hostName = hostName
        EnvManager.deviceBindingEnabled = deviceBindingEnabled
        EnvManager.whitelistedUrls = whitelistedUrls
        EnvManager.navigationBarDisabled = navigationBarDisabled
        EnvManager.requestSigningEnabled = requestSigningEnabled
        // An MPIN of an earlier version leaves the preferences, whether or not it is used.
        MPINStore.shared.moveFromPreferences()
        // Before any network call or WebView load.
        CertificatePinning.shared.configure(mode: certificatePinningMode, pins: certificatePins, hostName: hostName)
        // Must run before the WebView is created: the WebView registers the signer
        // channel only when signing is on.
        DeviceSigning.shared.configure(enabled: requestSigningEnabled, hostName: hostName)
        //
        Task {
            await preloadWebView()
        }
    }
    public func getDeeplinkScreenMap() -> [String: String]{ return deeplinkScreenMap}

    /// Called on the main thread with the host name each time the configured host
    /// presents no pinned key (in `.reportOnly` and in `.enforce`). Use it to log the
    /// event to your own monitoring.
    public var onCertificatePinMismatch: ((_ host: String) -> Void)? {
        didSet { CertificatePinning.shared.setMismatchHandler(onCertificatePinMismatch) }
    }

    // MARK: - Device binding and request signing

    /// Enrols this device if needed and returns its device key id, or `nil` if the
    /// device cannot enrol (request signing is off, App Attest is not available, the
    /// network failed, or the server refused). Call it before asking your server for a
    /// login token and send the value to your server; carry on either way.
    ///
    /// It makes network calls only until the device is enrolled; after that it answers
    /// from the phone.
    ///
    /// - Parameter module: the module you will pass to `open`. It decides whether the
    ///   enrolment calls go to `/api` or `/api/payless`.
    public func prepareDevice(module: String? = nil) async -> String? {
        if signing.isEnabled, let module = module {
            EnvManager.apiPath = Self.resolveApiPath(for: module)
        }
        let send = self.send
        return await signing.prepareDevice(
            appId: { AppIdentity.appId() },
            sdkVersion: PackageInfo.version
        ) { path, body in
            guard let url = URL(string: ServiceNames.API_BASE + path) else { throw URLError(.badURL) }
            return try await send(url, "POST", body)
        }
    }

    /// The enrolled device key id, without any network call, or `nil` if there is none.
    public func deviceKeyId() -> String? {
        signing.deviceKeyId()
    }

    /// Why the last `prepareDevice` returned `nil`, for your logs: one of the server's
    /// `ATTEST_*` codes or a `DEVICE_*` code from the phone. `nil` if it has not failed.
    public func deviceEnrolmentError() -> String? {
        signing.deviceEnrolmentError()
    }

    /// The text the library shows the customer when the last `prepareDevice` was
    /// refused for a reason they cannot retry past (the phone or the app did not pass
    /// the security check). `open` enrols by itself when needed, and after
    /// such a refusal it shows this text and does not open the journey. `nil` when it has not failed, or failed for a passing reason
    /// such as the network.
    public func deviceEnrolmentMessage() -> String? {
        signing.deviceEnrolmentError().flatMap(DeviceEnrolment.customerMessage(for:))
    }

    // MARK: - MPIN switch

    /// CBP's per-partner switch for the 4-digit MPIN. It is off unless CBP answers
    /// `true`: no row, no answer or any other value leaves the customer with the
    /// phone's own check.
    static let mpinSwitch = "toggle:sdk.device_binding.mpin"

    /// Read after login, so CBP answers for the signed-in partner.
    func isMPINSwitchedOn() async -> Bool {
        guard let url = URL(string: ServiceNames.FRONTEND_CONFIG),
              let config = try? await send(url, "GET", nil) else { return false }
        return config[Self.mpinSwitch] as? Bool == true
    }

    /// What a customer has to do where device binding applies.
    enum UnlockStep: Equatable {
        case bindDevice, ownerCheck, enterMPIN
    }

    /// A phone that is bound but has no MPIN, where one is required, binds again: the
    /// SMS proves the customer before a new MPIN can be set.
    static func unlockStep(isBound: Bool, usesMPIN: Bool, hasMPIN: Bool) -> UnlockStep {
        guard isBound, hasMPIN || !usesMPIN else { return .bindDevice }
        return usesMPIN ? .enterMPIN : .ownerCheck
    }

    /// Forgets the stored MPIN, its age and its lock-out time, when the customer asks
    /// to change it. Nothing else removes them, whether the switch is on or off.
    static func removeStoredMPIN() {
        MPINStore.shared.remove()
    }
    
    private func preloadWebView() async {
        // Create a WebViewController with a dummy preload URL or any required initial state.
        // Optionally, you can load a lightweight webpage or use the final URL later.
        let preloadURL = "\(EnvManager.hostName)/init"
        let tempVC = UIViewController()
        let webVC = await WebViewController(urlString: preloadURL, originalViewController: tempVC) { _ in
            // This callback can be empty since it’s just preloading.
        }
        // Trigger view loading so that the WebView begins loading content.
        await clearWebViewCacheAndCookies()
        //        _ = await webVC.view
        
        
        // Propagate cookies from HTTPCookieStorage to WKWebView's cookie store.
        if let url = URL(string: preloadURL) {
            let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
            // use the new accessor instead of casting
            let store = await webVC.cookieStore
            for cookie in cookies {
                await store.setCookie(cookie, completionHandler: nil)
            }
        }
        
        self.preloadedWebVC = webVC
    }
    
    private func checkLogin() async throws -> [String: Any] {
        return try await NetworkManager.shared.makeRequest(url: URL(string: ServiceNames.LOGGED_IN)!, method: "GET")
    }
    
    /// The server's code for a login that worked.
    private static let loginSucceeded = "USER_LOGIN_SUCCESS"
    /// For the partner app when a refused login carries no code.
    static let statusLoginFailed = "USER_LOGIN_FAILED"

    private func login(token: String) async throws -> [String: Any] {
        var body: [String: Any] = ["token": token]
        body[JailbreakCheck.field] = jailbreakSignals()
        return try await send(URL(string: ServiceNames.LOGIN)!, "POST", body)
    }
    
    /// Removes the WebView data of the bank host only. The host app's other web data
    /// is left alone.
    private func clearWebViewCacheAndCookies() async {
        let hostName = EnvManager.hostName
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            let bankRecords = records.filter {
                WebNavigationPolicy.dataRecordBelongsToBank(displayName: $0.displayName, hostName: hostName)
            }
            guard !bankRecords.isEmpty else { return }
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: bankRecords, completionHandler: {})
        }
    }

    /// Deletes the bank's cookies from the native client, so a new login never rides
    /// on the previous customer's session.
    static func clearBankSessionCookies() {
        let storage = HTTPCookieStorage.shared
        for cookie in storage.cookies ?? []
        where WebNavigationPolicy.cookieBelongsToBank(domain: cookie.domain, hostName: EnvManager.hostName) {
            storage.deleteCookie(cookie)
        }
    }
    
    public func publicApi(
        url: String,
        method: String ,
        headers: [String: String]? = nil,
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        try await NetworkManager.shared.makeRequest(
            url: URL(string: url)!,
            method: method,
            headers: headers,
            jsonPayload: body
        )
    }

    /// Checks if the user is logged in by calling GET /api/user/session.
    /// Returns `true` if the response contains a valid user_id (non-zero) and tenant_id (non-zero).
    public func isLoggedIn() async -> Bool {
        do {
            let response = try await NetworkManager.shared.makeRequest(
                url: URL(string: ServiceNames.USER_SESSION)!,
                method: "GET"
            )

            // Check user.user_id exists and is not 0
            guard let user = response["user"] as? [String: Any],
                  let userId = user["user_id"] as? Int,
                  userId != 0 else {
                return false
            }

            // Check role.tenant_id exists and is not 0
            guard let role = response["role"] as? [String: Any],
                  let tenantId = role["tenant_id"] as? Int,
                  tenantId != 0 else {
                return false
            }

            return true
        } catch {
            sdkLog("isLoggedIn check failed: \(error)")
            return false
        }
    }
    
    public typealias JSON = [String: Any]

    
    public func sdkLogin(token: String, partner: String) async throws -> JSON {
        // 1) Login
        PartnerLibrary.clearBankSessionCookies()
        var loginResponse = try await login(token: token)

        let loginCode = loginResponse["code"] as? String
        guard loginCode == Self.loginSucceeded else {
            // Not a successful login → return login response as-is
            return loginResponse
        }

        // 2) Device session (UI-less). On any error, we keep shape stable and
        //    attach an error stub at "device" instead of throwing.
        do {
            let parameters: JSON = [
                "device_uuid": UIDevice.current.identifierForVendor?.uuidString as Any,
                "manufacturer": "Apple",
                "model": UIDevice.modelName,
                "os": "iOS",
                "os_version": UIDevice.current.systemVersion,
                "app_version": PackageInfo.version
            ]

            guard let url = URL(string: ServiceNames.DEVICE_SESSION.dynamicParams(with: ["partner": partner])) else {
                throw NSError(domain: "SDK", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid device-session URL"])
            }

            let sessionResp = try await NetworkManager.shared.makeRequest(
                url: url,
                method: "POST",
                jsonPayload: parameters
            )

            // Nest device-session result into login JSON
            loginResponse["device"] = sessionResp
            return loginResponse
        } catch {
            // Keep return shape stable even if device session fails
            loginResponse["device"] = [
                "success": false,
                "message": error.localizedDescription
            ]
            return loginResponse
        }
    }

    

    
    
    /// Determines the API base path from the module's last path segment.
    /// Returns "/api/payless" if the last segment is "PAYLESS" (case-insensitive), otherwise "/api".
    static func resolveApiPath(for module: String) -> String {
        let lastSegment = module
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        return lastSegment.uppercased() == "PAYLESS" ? "/api/payless" : "/api"
    }

    public func open(on viewController: UIViewController, token: String, module: String, callback: @escaping (WebViewCallback) -> Void) async throws {
        // Resolve the API base path for this session based on the module's last path segment.
        // A PAYLESS module (case-insensitive) uses "/api/payless"; everything else falls back to "/api".
        // Reset on every open() call so state doesn't leak between sessions.
        EnvManager.apiPath = Self.resolveApiPath(for: module)

        //        let checkLoginResponse = try await checkLogin()
        //        print("checkLoginResponse: \(checkLoginResponse)")
        //
        //        if checkLoginResponse["type"] as! String == "success" {
        //            if checkLoginResponse["is_loggedin"] as! Int == 1 {
        //                DispatchQueue.main.async {
        //                    // Pass the original view controller directly
        //                    let viewTransitionCoordinator = ViewTransitionCoordinator(viewController: viewController)
        //                    viewTransitionCoordinator.startProcess(module: module, completion: callback)
        //                }
        //            } else {
        // Before any call for this customer: the previous customer's session must not
        // travel on the enrolment or login calls.
        PartnerLibrary.clearBankSessionCookies()

        // Enrolment can take several seconds, so the loader is up before the first call.
        let screens = await makeScreens(viewController, self)
        await screens.showLoader()

        let entry: Entry
        do {
            entry = try await enrolThenLogin(token: token, module: module)
        } catch {
            await screens.hideLoader()
            throw error
        }

        switch entry {
        case .signedIn:
            break
        case .deviceRefused(let code, let message):
            // The server refused to enrol this phone or app for good: say so and stop.
            await screens.hideLoader()
            await screens.showRefusal(code: code, message: message) { outcome in
                if case .denied(let status) = outcome { callback(.redirect(status: status)) }
            }
            return
        case .loginRefused(let status):
            // No session, so no journey. The partner app can get a new token and try again.
            await screens.hideLoader()
            await MainActor.run { callback(.redirect(status: status)) }
            return
        }

        // The journey takes the loader over and removes it after the device check.
        await screens.startJourney(module: module, completion: callback)
        //            }
        //        } else {
        //            _ = try await login(token: token)
        //            DispatchQueue.main.async {
        //                // Pass the original view controller directly
        //                let viewTransitionCoordinator = ViewTransitionCoordinator(viewController: viewController)
        //                viewTransitionCoordinator.startProcess(module: module, completion: callback)
        //            }
        //        }
    }
    
    /// How far `open` got before the journey.
    private enum Entry {
        case signedIn
        /// The server will not enrol this phone or app. The login token is unused.
        case deviceRefused(code: String, message: String)
        /// The server did not sign the customer in; `status` is its code.
        case loginRefused(status: String)
    }

    /// Enrols if needed, then logs in.
    private func enrolThenLogin(token: String, module: String) async throws -> Entry {
        // With request signing on, a phone that is not enrolled yet is enrolled here,
        // before the login token is used, so the refusal does not depend on the partner
        // app having called prepareDevice. Any failure other than a final refusal is
        // soft.
        if signing.isEnabled {
            _ = await prepareDevice(module: module)
        }
        if let refusal = signing.enrolmentRefusal() {
            return .deviceRefused(code: refusal.code, message: refusal.message)
        }
        let answer = try await login(token: token)
        let code = answer["code"] as? String ?? ""
        if code == Self.loginSucceeded { return .signedIn }
        return .loginRefused(status: code.isEmpty ? Self.statusLoginFailed : code)
    }

    private func findTopMostViewController() -> UIViewController {
        guard let window = UIApplication.shared.connectedScenes
            .filter({ $0.activationState == .foregroundActive })
            .compactMap({ $0 as? UIWindowScene })
            .first?.windows
            .first(where: { $0.isKeyWindow }) else {
            fatalError("No active window found")
        }
        
        var topMostViewController = window.rootViewController
        while let presentedViewController = topMostViewController?.presentedViewController {
            topMostViewController = presentedViewController
        }
        return topMostViewController!
    }
    
    /// The one answer with no next page that is normal: the customer has not chosen an
    /// account type yet, so onboarding is not finished and binding does not apply.
    private static let accountTypeNotSet = "BANK_ONBOARDING_ACCOUNT_TYPE_SET"

    /// The server named no next page and gave no reason the library knows.
    struct NoNextPage: Error {
        let code: String?
    }

    /// Whether device binding applies. Throws when the answer does not say.
    func checkDeviceBinding(bank: String) async throws -> Bool {
        if !deviceBindingEnabled {
            return false
        }
        
        let next = try await send(URL(string: ServiceNames.BANKING_ONBOARDING_NEXT.dynamicParams(with: ["bank": bank]))!, "GET", nil)

        guard let path = next["path"] as? String, !path.isEmpty else {
            let code = next["code"] as? String
            if code == Self.accountTypeNotSet { return false }
            throw NoNextPage(code: code)
        }
        return path.contains("/onboarding/success") || path.contains("/onboarding/complete")
    }
    
    /// Decides whether the bank journey may open.
    ///
    /// Where device binding applies, the customer must pass the phone's own check
    /// (Face ID, Touch ID or the phone passcode). The SDK holds no PIN of its own.
    func bindDevice(on viewController: UIViewController, bank: String, partner: String, completion: @escaping (DeviceBindingOutcome) -> Void) {
        Task {
            // Whether binding applies must be known before the journey opens. If the
            // call fails, the customer can try again; the journey does not open
            // without the answer.
            let toBindDevice: Bool
            do {
                toBindDevice = try await self.checkDeviceBinding(bank: bank)
            } catch {
                sdkLog("Device binding check failed: \(error)")
                await MainActor.run {
                    self.presentBindingCheckFailed(on: viewController, bank: bank, partner: partner, completion: completion)
                }
                return
            }
            do {
                if (toBindDevice) {
                    let stored = SharedPreferenceManager.shared
                    let usesMPIN = await self.isMPINSwitchedOn()
                    // In case the move at start did not work.
                    MPINStore.shared.moveFromPreferences()
                    let step = PartnerLibrary.unlockStep(
                        isBound: !(stored.getValue(forKey: "device_binding_id") ?? "").isEmpty,
                        usesMPIN: usesMPIN,
                        hasMPIN: MPINStore.shared.record() != nil)
                    switch step {
                    case .ownerCheck:
                        let outcome = await DeviceOwnerGate.unlock(partner: partner)
                        if case .denied(let status) = outcome {
                            // Tell the customer why, and let them try again, before
                            // the partner app gets the refusal.
                            await MainActor.run {
                                self.presentOwnerCheck(on: viewController, partner: partner, refusedWith: status, completion: completion)
                            }
                        } else {
                            completion(outcome)
                        }
                    case .enterMPIN:
                        await MainActor.run {
                            self.presentMPINEntry(on: viewController, bank: bank, partner: partner, completion: completion)
                        }
                    case .bindDevice:
                        await MainActor.run {
                            self.presentDeviceBinding(on: viewController, bank: bank, partner: partner, usesMPIN: usesMPIN, completion: completion)
                        }
                    }
                } else {
                    let parameters = await ["device_uuid": UIDevice.current.identifierForVendor?.uuidString, "manufacturer": "Apple", "model": UIDevice.modelName, "os": "iOS", "os_version": UIDevice.current.systemVersion, "app_version": PackageInfo.version] as [String : Any]
                    _ = try await NetworkManager.shared.makeRequest(url: URL(string: ServiceNames.DEVICE_SESSION.dynamicParams(with: ["partner": partner]))!, method: "POST", jsonPayload: parameters)
                    completion(.proceed)
                }
            } catch {
                sdkLog("Device binding check failed: \(error)")
                completion(.proceed)
            }
        }
    }

    /// Posts the device details for this session. Returns false when the call fails or
    /// the server refuses the device.
    static func openDeviceSession(partner: String) async -> Bool {
        let parameters = await ["device_uuid": UIDevice.current.identifierForVendor?.uuidString, "manufacturer": "Apple", "model": UIDevice.modelName, "os": "iOS", "os_version": UIDevice.current.systemVersion, "app_version": PackageInfo.version] as [String : Any]
        guard let url = URL(string: ServiceNames.DEVICE_SESSION.dynamicParams(with: ["partner": partner])),
              let response = try? await NetworkManager.shared.makeRequest(url: url, method: "POST", jsonPayload: parameters) else {
            return false
        }
        return response["code"] as? String != "DEVICE_BINDED_SESSION_FAILURE"
    }

    private func presentDeviceBinding(on viewController: UIViewController, bank: String, partner: String, usesMPIN: Bool, completion: @escaping (DeviceBindingOutcome) -> Void) {
        presentBindingScreen(on: viewController, completion: completion) { finish in
            let viewModel = DeviceBindingViewModel(bank: bank, partner: partner, usesMPIN: usesMPIN, onSuccess: {
                finish(.proceed)
            }, onCancel: {
                finish(.denied(status: DeviceOwnerGate.statusBindingCancelled))
            })
            return AnyView(DeviceBindingWaitingView(viewModel: viewModel))
        }
    }

    /// The MPIN screen for a phone that is bound and has one. "Change Mpin" forgets
    /// it and runs `bindDevice` again, which binds the phone and sets a new one.
    private func presentMPINEntry(on viewController: UIViewController, bank: String, partner: String, completion: @escaping (DeviceBindingOutcome) -> Void) {
        var isChanging = false
        presentBindingScreen(on: viewController, completion: { outcome in
            if isChanging {
                self.bindDevice(on: viewController, bank: bank, partner: partner, completion: completion)
            } else {
                completion(outcome)
            }
        }) { finish in
            AnyView(MPINSetupViewWrapper(isMPINSet: true, partner: partner, onSuccess: {
                finish(.proceed)
            }, onReset: {
                isChanging = true
                finish(.proceed)
            }, onCancel: { lastStatus in
                finish(.denied(status: lastStatus ?? DeviceOwnerGate.statusAuthFailed))
            }))
        }
    }

    /// The owner-check screen for a phone that is already bound, opened after the
    /// check was refused: it shows why and offers another try.
    private func presentOwnerCheck(on viewController: UIViewController, partner: String, refusedWith status: String, completion: @escaping (DeviceBindingOutcome) -> Void) {
        presentBindingScreen(on: viewController, completion: completion) { finish in
            AnyView(DeviceOwnerCheckView(partner: partner, onSuccess: {
                finish(.proceed)
            }, onCancel: { lastStatus in
                finish(.denied(status: lastStatus ?? status))
            }, initialStatus: status))
        }
    }

    /// The binding check could not be completed: offer another try. "Try again" runs
    /// `bindDevice` from the start; "Cancel" reports the refusal.
    private func presentBindingCheckFailed(on viewController: UIViewController, bank: String, partner: String, completion: @escaping (DeviceBindingOutcome) -> Void) {
        presentBindingScreen(on: viewController, completion: { outcome in
            if outcome == .proceed {
                self.bindDevice(on: viewController, bank: bank, partner: partner, completion: completion)
            } else {
                completion(outcome)
            }
        }) { finish in
            AnyView(DeviceRetryView(
                title: "We could not verify this device",
                message: "Check your internet connection and try again.",
                onRetry: { finish(.proceed) },
                onCancel: { finish(.denied(status: DeviceOwnerGate.statusBindingCheckFailed)) }))
        }
    }

    /// Tells the customer that this phone or app was refused, then reports it.
    func presentEnrolmentRefusal(on viewController: UIViewController, code: String, message: String, completion: @escaping (DeviceBindingOutcome) -> Void) {
        presentBindingScreen(on: viewController, completion: completion) { finish in
            AnyView(DeviceRefusedView(message: message, onClose: { finish(.denied(status: code)) }))
        }
    }

    /// Presents a full-screen binding screen. `finish` runs once: it closes the
    /// screen, then reports the outcome.
    private func presentBindingScreen(on viewController: UIViewController, completion: @escaping (DeviceBindingOutcome) -> Void, content: (@escaping (DeviceBindingOutcome) -> Void) -> AnyView) {
        weak var presented: UIViewController?
        var finished = false
        let finish: (DeviceBindingOutcome) -> Void = { outcome in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true
                if let presented = presented, presented.presentingViewController != nil {
                    presented.dismiss(animated: true) { completion(outcome) }
                } else {
                    completion(outcome)
                }
            }
        }
        let hostingController = UIHostingController(rootView: content(finish))
        hostingController.modalPresentationStyle = .fullScreen
        presented = hostingController
        // The loader may already be on screen; present over whatever is on top.
        var presenter = viewController
        while let top = presenter.presentedViewController { presenter = top }
        presenter.present(hostingController, animated: true)
    }
}

/// The screens `open` puts up.
@available(iOS 13.0, *)
@MainActor
protocol OpenScreens: AnyObject {
    func showLoader() async
    /// Returns once the loader is gone.
    func hideLoader() async
    func showRefusal(code: String, message: String, completion: @escaping (DeviceBindingOutcome) -> Void)
    /// Runs the device check, then opens the journey. Takes over a loader already up.
    func startJourney(module: String, completion: @escaping (WebViewCallback) -> Void)
}

@available(iOS 13.0, *)
@MainActor
class ViewTransitionCoordinator: OpenScreens {
    public var viewController: UIViewController
    public var loaderViewController: LoaderViewController?
    private let library: PartnerLibrary
    
    init(viewController: UIViewController, library: PartnerLibrary) {
        self.viewController = viewController
        self.library = library
    }

    func showRefusal(code: String, message: String, completion: @escaping (DeviceBindingOutcome) -> Void) {
        library.presentEnrolmentRefusal(on: viewController, code: code, message: message, completion: completion)
    }
    
    func startJourney(module: String, completion: @escaping (WebViewCallback) -> Void) {
        Task { @MainActor in
            await self.showLoader()

            // The bank journey opens only after the device check has been passed
            // (where device binding applies).
            let outcome = await self.bindDevice(module: module)

            await self.hideLoader()

            switch outcome {
            case .proceed:
                self.openLibrary(module: module) { callback in
                    completion(callback)
                }
            case .denied(let status):
                completion(.redirect(status: status))
            }
        }
    }

    /// Does nothing if the loader is already up.
    func showLoader() async {
        // A screen that is not in a window cannot present.
        guard loaderViewController == nil, viewController.view.window != nil else { return }
        var presenter = viewController
        while let top = presenter.presentedViewController, !top.isBeingDismissed { presenter = top }

        let loader = LoaderViewController()
        loader.modalPresentationStyle = .overFullScreen
        await waitForTransition { done in
            presenter.present(loader, animated: false, completion: done)
            // UIKit drops a presentation it cannot make, and never calls back.
            if loader.presentingViewController == nil {
                done()
            } else {
                self.loaderViewController = loader
            }
        }
    }

    func hideLoader() async {
        guard let loader = loaderViewController else { return }
        loaderViewController = nil
        // Dismissing from the presenter removes the loader even if something else has
        // since been presented over it.
        guard let presenter = loader.presentingViewController, !loader.isBeingDismissed else { return }
        await waitForTransition { done in
            presenter.dismiss(animated: false, completion: done)
        }
    }

    /// Waits for UIKit to report a presentation or dismissal, but never for more than
    /// a second: a callback that does not come must not hold the customer's login up.
    private func waitForTransition(_ start: (_ done: @escaping () -> Void) -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var waiting: CheckedContinuation<Void, Never>? = continuation
            let done = {
                waiting?.resume()
                waiting = nil
            }
            start(done)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: done)
        }
    }
    
    private func bindDevice(module: String) async -> DeviceBindingOutcome {
        var partner = ""
        var bank = ""
        if module.contains("banking") {
            if let bankingRange = module.range(of: "banking/") {
                let startIndex = bankingRange.upperBound
                if let endIndex = module[startIndex...].range(of: "/")?.lowerBound {
                    bank = String(module[startIndex..<endIndex])
                    partner = bank
                }
            }
        }
        return await withCheckedContinuation { continuation in
            library.bindDevice(on: viewController, bank: bank, partner: partner) { outcome in
                continuation.resume(returning: outcome)
            }
        }
    }

    private func openLibrary(module: String, completion: @escaping (WebViewCallback) -> Void) {
        DispatchQueue.main.async {
            let webVC: WebViewController
            let newUrl = "\(EnvManager.hostName)\(module)"
            let screenMap = self.library.getDeeplinkScreenMap()
            
            if let preloaded = self.library.preloadedWebVC {
                preloaded.originalViewController = self.viewController
                
                webVC = preloaded
                webVC.setCallback { result in
                    completion(result)
                }
                // webVC.setDeeplinkScreenMap(screenMap)
                webVC.updateAndReload(with: newUrl)
            } else {
                webVC = WebViewController(
                    urlString: "\(EnvManager.hostName)\(module)",
                    originalViewController: self.viewController,
                    completion: { result in
                        completion(result)
                    })
            }
            
            if let navController = self.viewController.navigationController {
                sdkLog("Using the view controller's navigation controller")
                navController.pushViewController(webVC, animated: false)
                navController.setNavigationBarHidden(EnvManager.navigationBarDisabled, animated: false)
            } else {
                sdkLog("No navigation controller found, falling back to modal presentation")
                let navVC = UINavigationController(rootViewController: webVC)
                navVC.modalPresentationStyle = .fullScreen
                navVC.setNavigationBarHidden(EnvManager.navigationBarDisabled, animated: false)
                self.viewController.present(navVC, animated: false)
            }
        }
    }
}

public enum LibraryError: Error {
    case hostnameNotSet
}
