//
//  SignerMessageHandler.swift
//  dcb-library-ios
//
//  The WebView signer channel (spec 3.4 and 9.5).
//
//  Page side:
//      const reply = await window.webkit.messageHandlers.spSigner.postMessage(
//          JSON.stringify({ id, type: "sign", method, path, body_sha256 }));
//      // reply is a JSON string: { id, ok: true, headers: {...} } or { id, ok: false, error }
//  A page may also post the object itself, and then receives an object.
//

import Foundation
import WebKit

/// Turns one signer message into one reply. It knows nothing about the WebView: the
/// caller has already checked that the message came from the top frame of the bank origin.
enum SignerMessageHandler {
    static let errorBadRequest = "bad_request"
    static let errorUnsupportedType = "unsupported_type"
    static let errorNotEnrolled = "not_enrolled"
    static let errorSignFailed = "sign_failed"

    private static let maxMessageLength = 16 * 1024

    /// - Returns: the reply, or nil when the message cannot be answered at all (not a
    ///   JSON object, or no string `id` to match a reply to).
    static func handle(_ request: [String: Any], signing: DeviceSigning) async -> [String: Any]? {
        guard let id = request["id"] as? String else { return nil }
        func failure(_ reason: String) -> [String: Any] { ["id": id, "ok": false, "error": reason] }

        guard request["type"] as? String == "sign" else { return failure(errorUnsupportedType) }
        guard let method = request["method"] as? String,
              let path = request["path"] as? String,
              let bodyHash = request["body_sha256"] as? String,
              RequestSigning.isAllowedMethod(method),
              RequestSigning.isValidPath(path),
              RequestSigning.isValidBodyHash(bodyHash) else { return failure(errorBadRequest) }

        switch await signing.signatureHeaders(method: method, pathWithQuery: path, bodySha256Hex: bodyHash.lowercased()) {
        case .success(let headers):
            return ["id": id, "ok": true, "headers": headers]
        case .failure(.notEnrolled):
            return failure(errorNotEnrolled)
        case .failure(.signFailed):
            return failure(errorSignFailed)
        }
    }

    /// The same, for a message posted as JSON text; the reply is JSON text too.
    static func handle(json message: String, signing: DeviceSigning) async -> String? {
        guard message.utf8.count <= maxMessageLength,
              let request = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any],
              let reply = await handle(request, signing: signing),
              let data = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// True when a message from this frame may be answered: the top frame of a page
    /// whose origin (scheme, host, port) is exactly the bank origin.
    static func isAllowed(isMainFrame: Bool, scheme: String, host: String, port: Int, allowedOrigin: Origin?) -> Bool {
        guard isMainFrame, let allowedOrigin = allowedOrigin else { return false }
        return Origin.of(scheme: scheme, host: host, port: port) == allowedOrigin
    }
}

/// Registered on the SDK's WebView under the name `spSigner` when request signing is on.
@available(iOS 14.0, *)
final class SignerScriptMessageHandler: NSObject, WKScriptMessageHandlerWithReply {
    static let channelName = "spSigner"

    private let signing: DeviceSigning

    init(signing: DeviceSigning = .shared) {
        self.signing = signing
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        let frame = message.frameInfo
        let origin = frame.securityOrigin
        guard message.name == SignerScriptMessageHandler.channelName,
              SignerMessageHandler.isAllowed(isMainFrame: frame.isMainFrame, scheme: origin.protocol,
                                             host: origin.host, port: origin.port,
                                             allowedOrigin: signing.allowedOrigin) else {
            // Any other frame or origin gets no signature and learns nothing else.
            replyHandler(nil, "unavailable")
            return
        }
        let body = message.body
        let signing = self.signing
        Task {
            var reply: Any?
            if let text = body as? String {
                reply = await SignerMessageHandler.handle(json: text, signing: signing)
            } else if let object = body as? [String: Any] {
                reply = await SignerMessageHandler.handle(object, signing: signing)
            }
            let answer = reply
            DispatchQueue.main.async {
                if let answer = answer {
                    replyHandler(answer, nil)
                } else {
                    replyHandler(nil, "bad_request")
                }
            }
        }
    }
}
