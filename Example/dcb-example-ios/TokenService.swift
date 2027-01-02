//
//  TokenService.swift
//  dcb-example-ios
//
//  Gets the login token from a server, the way a partner app must. The server holds
//  the client secret, creates the token and signs it; the app only receives it.
//
//  Request:  POST <DCB_TOKEN_URL>  {"prospect_id": "...", "module": "...", "device_key_id": "..."}
//  Answer:   {"token": "..."}
//

import Foundation

enum TokenService {
    enum Failure: Error {
        case badAnswer
    }

    /// The token server's address, from the `DCB_TOKEN_URL` environment variable of the
    /// run scheme. nil when it is not set or is not an `https` address.
    static var configuredUrl: URL? {
        guard let text = ProcessInfo.processInfo.environment["DCB_TOKEN_URL"],
              let url = URL(string: text), url.scheme == "https" else { return nil }
        return url
    }

    static func fetchToken(from url: URL, prospectId: String, module: String, deviceKeyId: String?) async throws -> String {
        var body: [String: Any] = ["prospect_id": prospectId, "module": module]
        if let deviceKeyId = deviceKeyId { body["device_key_id"] = deviceKeyId }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty else { throw Failure.badAnswer }
        return token
    }
}
