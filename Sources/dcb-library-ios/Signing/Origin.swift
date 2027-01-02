//
//  Origin.swift
//  dcb-library-ios
//
//  A web origin: scheme, host and port. Decides which native requests are signed and
//  which page may use the WebView signer channel. Only `https` origins are accepted,
//  so signing is never offered to a cleartext page.
//

import Foundation

struct Origin: Equatable {
    let host: String
    let port: Int

    private static let defaultHttpsPort = 443

    /// `https://host` or `https://host:port`; used as the storage key for enrolment.
    var description: String {
        port == Origin.defaultHttpsPort ? "https://\(host)" : "https://\(host):\(port)"
    }

    /// Origin of a URL such as the host the SDK was initialised with; nil if unusable.
    static func parse(_ urlString: String?) -> Origin? {
        guard let text = urlString?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let components = URLComponents(string: text),
              components.user == nil, components.password == nil else { return nil }
        return of(scheme: components.scheme, host: components.host, port: components.port)
    }

    static func of(url: URL) -> Origin? {
        parse(url.absoluteString)
    }

    /// Builds an origin from parts. A nil, zero or negative port means the default port.
    static func of(scheme: String?, host: String?, port: Int?) -> Origin? {
        guard let scheme = scheme, scheme.lowercased() == "https",
              let host = host, !host.isEmpty else { return nil }
        let resolved = (port ?? 0) < 1 ? defaultHttpsPort : port!
        return Origin(host: host.lowercased(), port: resolved)
    }
}
