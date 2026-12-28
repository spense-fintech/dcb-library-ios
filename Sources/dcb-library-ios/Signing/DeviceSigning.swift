//
//  DeviceSigning.swift
//  dcb-library-ios
//
//  The one place that knows whether request signing is on, which key is enrolled and
//  for which bank origin. Everything here is fail-soft: when signing is off, the device
//  is not enrolled, or anything goes wrong, callers get "no signature" and carry on
//  exactly as the SDK did before this feature existed.
//

import Foundation

final class DeviceSigning {
    static let shared = DeviceSigning()

    enum SignFailure: Error, Equatable {
        case notEnrolled
        case signFailed
    }

    let clock: SigningClock
    private let service: AppAttestService
    private let store: DeviceKeyStore

    private let lock = NSLock()
    private var enabled = false
    private var origin: Origin?
    private var record: DeviceKeyRecord?
    private var lastError: String?
    private var enrolTask: Task<String?, Never>?
    private var generation = 0

    init(service: AppAttestService = AppAttest.systemService(),
         store: DeviceKeyStore = KeychainDeviceKeyStore(),
         clock: SigningClock = OffsetClock()) {
        self.service = service
        self.store = store
        self.clock = clock
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// Called from SDK initialisation. With `enabled` false nothing else in this class
    /// does anything, and the keychain is not touched.
    func configure(enabled: Bool, hostName: String) {
        let origin = enabled ? Origin.parse(hostName) : nil
        let record = origin.flatMap { store.load(origin: $0.description) }
        locked {
            self.generation += 1
            self.enabled = enabled
            self.origin = origin
            self.record = record
            self.lastError = nil
            self.enrolTask = nil
        }
    }

    var isEnabled: Bool { locked { enabled } }

    /// The only origin whose requests are signed and whose page may use the WebView
    /// signer channel. nil when signing is off or the host is not an `https` address.
    var allowedOrigin: Origin? { locked { enabled ? origin : nil } }

    /// The enrolled `key_id`, without any network call. nil when there is none.
    func deviceKeyId() -> String? { locked { enabled ? record?.keyId : nil } }

    /// Why the last `prepareDevice` returned nil, for the partner's logs.
    func deviceEnrolmentError() -> String? { locked { lastError } }

    /// Set when the last enrolment was refused for good: the journey must not open,
    /// and `message` is what the customer is told. nil in every other case,
    /// including when signing is off.
    func enrolmentRefusal() -> (code: String, message: String)? {
        guard let code = locked({ enabled && record == nil ? lastError : nil }),
              let message = DeviceEnrolment.customerMessage(for: code) else { return nil }
        return (code, message)
    }

    /// Enrols if needed and returns the `key_id`, or nil if the device cannot enrol.
    /// Concurrent callers share one enrolment run.
    func prepareDevice(appId: @escaping () -> String, sdkVersion: String, transport: @escaping DeviceEnrolment.Transport) async -> String? {
        enum Step {
            case done(String?)
            case wait(Task<String?, Never>)
        }
        let step: Step = locked {
            guard enabled, let origin = origin else {
                lastError = DeviceEnrolment.errorDisabled
                return .done(nil)
            }
            if let record = record { return .done(record.keyId) }
            if let task = enrolTask { return .wait(task) }
            let generation = self.generation
            let task = Task<String?, Never> { [service, store] in
                let enrolment = DeviceEnrolment(service: service, transport: transport, origin: origin.description, appId: appId(), sdkVersion: sdkVersion)
                let result = await enrolment.run()
                return self.locked {
                    // The SDK was re-initialised while this ran: the result is for a
                    // configuration that no longer applies.
                    guard self.generation == generation else { return nil }
                    self.enrolTask = nil
                    switch result {
                    case .success(let record):
                        store.save(record)
                        self.record = record
                        self.lastError = nil
                        return record.keyId
                    case .failure(let failure):
                        self.lastError = failure.code
                        return nil
                    }
                }
            }
            enrolTask = task
            return .wait(task)
        }
        switch step {
        case .done(let keyId): return keyId
        case .wait(let task): return await task.value
        }
    }

    /// The four headers for one request, built from its parts (spec 9.2). The signed
    /// text is always assembled here; no caller-supplied string is signed as it is.
    func signatureHeaders(method: String, pathWithQuery: String, bodySha256Hex: String) async -> Result<[String: String], SignFailure> {
        guard let record = locked({ enabled ? self.record : nil }) else { return .failure(.notEnrolled) }
        let signer = AppAttestSigner(keyId: record.keyId, appAttestKeyId: record.appAttestKeyId, service: service)
        do {
            let headers = try await RequestSigning.signHeaders(
                signer: signer, method: method, pathWithQuery: pathWithQuery,
                bodySha256Hex: bodySha256Hex, timestampSeconds: clock.nowSeconds())
            return .success(headers)
        } catch {
            if error as? AppAttestFailure == .invalidKey {
                // The key no longer exists on this phone (reinstall or restore). Forget
                // it, so the next prepareDevice enrols a new one.
                forget(record)
            }
            return .failure(.signFailed)
        }
    }

    private func forget(_ stale: DeviceKeyRecord) {
        let removed: Bool = locked {
            guard record == stale else { return false }
            record = nil
            return true
        }
        if removed { store.delete(origin: stale.origin) }
    }

    /// `request` with the four headers added when it is an `https` call to the bank
    /// origin and a key is enrolled; otherwise `request` unchanged. The body hash is
    /// taken over `httpBody`, the bytes that are sent.
    func signed(_ request: URLRequest) async -> (request: URLRequest, isSigned: Bool) {
        guard let allowed = allowedOrigin,
              let url = request.url, Origin.of(url: url) == allowed,
              request.httpBodyStream == nil,
              let path = RequestSigning.pathWithQuery(of: url) else { return (request, false) }
        let result = await signatureHeaders(
            method: request.httpMethod ?? "GET",
            pathWithQuery: path,
            bodySha256Hex: RequestSigning.bodySha256Hex(request.httpBody))
        guard case .success(let headers) = result else { return (request, false) }
        var signed = request
        for (name, value) in headers { signed.setValue(value, forHTTPHeaderField: name) }
        return (signed, true)
    }

    /// Sends `request` through `send`, signed when possible. On HTTP 401 with code
    /// `SIG_CLOCK_SKEW` it takes `server_time`, corrects the clock and retries once with
    /// a fresh timestamp, nonce and signature (spec 9.4).
    func send(_ request: URLRequest, using send: (URLRequest) async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        let first = await signed(request)
        let answer = try await send(first.request)
        guard first.isSigned, (answer.1 as? HTTPURLResponse)?.statusCode == 401 else { return answer }
        if RequestSigning.isKeyRevoked(in: answer.0) {
            // Forget the key this call was signed with; the next open enrols again.
            if let keyId = first.request.value(forHTTPHeaderField: RequestSigning.headerKey),
               let stale = locked({ record }), stale.keyId == keyId {
                forget(stale)
            }
            return answer
        }
        guard let serverTime = RequestSigning.clockSkewServerTime(in: answer.0) else { return answer }
        clock.onServerTime(serverTime)
        let retry = await signed(request)
        guard retry.isSigned else { return answer }
        return try await send(retry.request)
    }
}
