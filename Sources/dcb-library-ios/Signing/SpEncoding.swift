//
//  SpEncoding.swift
//  dcb-library-ios
//
//  Encodings used by device binding and request signing.
//  base64url = RFC 4648 URL-safe alphabet, no padding. hex = lowercase.
//

import Foundation
import CryptoKit

enum SpEncoding {

    static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func hex(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func base64Url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decodes base64url (padding optional). Returns nil for anything else.
    static func base64UrlDecode(_ text: String) -> Data? {
        let allowed = text.utf8.allSatisfy { c in
            (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || (c >= 0x30 && c <= 0x39)
                || c == 0x2d || c == 0x5f || c == 0x3d
        }
        guard allowed else { return nil }
        var s = text
            .replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard s.count % 4 != 1 else { return nil }
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }
}
