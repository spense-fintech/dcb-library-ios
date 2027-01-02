//
//  WebNavigationPolicy.swift
//  dcb-library-ios
//
//  Decides what the bank WebView may do with a URL. Every decision is taken on the
//  URL's scheme, host and port, never on a text search of the whole URL, so an address
//  such as https://other.example/?https://bank.example is not mistaken for the bank.
//

import Foundation

enum WebNavigationPolicy {

    enum Decision: Equatable {
        /// Load inside the WebView.
        case allow
        /// Fetch as a file and show it (statements, PDFs).
        case download
        /// Close the journey. `status` goes to the partner app when it is not nil.
        case close(status: String?)
        /// Not the bank and not on the allow-list: hand over to the system.
        case openExternally
    }

    static let statusUserClosed = "USER_CLOSED"

    private static func defaultPort(_ scheme: String) -> Int? {
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    private static func origin(of url: URL) -> (scheme: String, host: String, port: Int)? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty,
              let port = url.port ?? defaultPort(scheme) else { return nil }
        return (scheme, host, port)
    }

    /// True when `url` has the same scheme, host and port as the configured host.
    static func isBankOrigin(_ url: URL, hostName: String) -> Bool {
        guard let bank = URL(string: hostName).flatMap(origin(of:)), let other = origin(of: url) else { return false }
        return bank == other
    }

    /// The host an allow-list entry stands for. Entries are host names
    /// ("api.razorpay.com"); a full address is reduced to its host.
    static func host(ofEntry entry: String) -> String? {
        let text = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        let withScheme = text.contains("://") ? text : "https://" + text
        guard let host = URL(string: withScheme)?.host, !host.isEmpty else { return nil }
        return host
    }

    /// True for the bank origin, and for `https` addresses whose host is an allow-list
    /// entry or a subdomain of one.
    static func isAllowed(_ url: URL, hostName: String, whitelistedUrls: [String]) -> Bool {
        if isBankOrigin(url, hostName: hostName) { return true }
        guard let other = origin(of: url), other.scheme == "https" else { return false }
        return whitelistedUrls.compactMap(host(ofEntry:)).contains { entry in
            other.host == entry || other.host.hasSuffix("." + entry)
        }
    }

    /// The same test for a page origin given in parts (media capture requests).
    static func isAllowedOrigin(scheme: String, host: String, port: Int, hostName: String, whitelistedUrls: [String]) -> Bool {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if port != 0 { components.port = port }
        guard let url = components.url else { return false }
        return isAllowed(url, hostName: hostName, whitelistedUrls: whitelistedUrls)
    }

    /// True when a cookie for `domain` belongs to the configured host.
    static func cookieBelongsToBank(domain: String, hostName: String) -> Bool {
        guard let bankHost = URL(string: hostName)?.host?.lowercased() else { return false }
        var cookieDomain = domain.lowercased()
        if cookieDomain.hasPrefix(".") { cookieDomain.removeFirst() }
        guard !cookieDomain.isEmpty else { return false }
        return bankHost == cookieDomain || bankHost.hasSuffix("." + cookieDomain)
    }

    /// True when a website data record (named by its registrable domain, for example
    /// "bank.example") holds data of the configured host.
    static func dataRecordBelongsToBank(displayName: String, hostName: String) -> Bool {
        cookieBelongsToBank(domain: displayName, hostName: hostName)
    }

    private static func isDownload(_ url: URL) -> Bool {
        let text = url.absoluteString
        return text.contains(".pdf") || text.lowercased().contains("/pdf")
            || text.contains("/download") || text.contains("/statements")
    }

    static func decide(url: URL, hostName: String, whitelistedUrls: [String]) -> Decision {
        // A blob made by a page has that page's origin: blob:https://bank.example/<id>.
        if url.scheme?.lowercased() == "blob" {
            let inner = URL(string: String(url.absoluteString.dropFirst("blob:".count)))
            let allowed = inner.map { isAllowed($0, hostName: hostName, whitelistedUrls: whitelistedUrls) } ?? false
            return allowed ? .allow : .openExternally
        }

        // Only the bank's own pages can close the journey and set its status.
        if isBankOrigin(url, hostName: hostName) {
            let path = url.path
            let query = url.query ?? ""
            if query.hasPrefix("status="),
               path.hasSuffix("api/user/redirect") || path.hasSuffix("api/user/session-expired") {
                return .close(status: query.components(separatedBy: "=").last)
            }
            if path.contains("api/user/redirect") {
                return .close(status: statusUserClosed)
            }
        }

        guard isAllowed(url, hostName: hostName, whitelistedUrls: whitelistedUrls) else { return .openExternally }
        return isDownload(url) ? .download : .allow
    }
}

/// Diagnostic output. Compiled out of release builds, so nothing the SDK handles
/// reaches the device log of a shipped app.
@inline(__always)
func sdkLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    print("[dcb-library-ios] \(message())")
    #endif
}
