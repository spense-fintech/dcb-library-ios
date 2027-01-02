//
//  JailbreakCheck.swift
//  dcb-library-ios
//
//  A basic look for common signs of a jailbroken phone, which App Attest does not
//  detect. The library only reports what it finds (`jailbreak_signals` on the enrolment
//  and login calls); the server decides what to do about it.
//

import Foundation
import MachO

struct JailbreakCheck {
    static let field = "jailbreak_signals"

    /// A file that only a jailbreak puts on a phone is there.
    static let signalFiles = "files"
    /// Code that only a jailbreak loads into apps is in this process.
    static let signalLibraries = "libraries"

    static let files = [
        "/Applications/Cydia.app",
        "/Applications/Sileo.app",
        "/Applications/Zebra.app",
        "/Library/MobileSubstrate/MobileSubstrate.dylib",
        "/usr/libexec/cydia",
        "/usr/sbin/sshd",
        "/usr/bin/ssh",
        "/bin/bash",
        "/etc/apt",
        "/private/var/lib/apt",
        // Jailbreaks that leave the system volume alone keep their files here.
        "/var/jb/usr/bin",
        "/var/jb/Library/MobileSubstrate",
        "/var/jb/Applications/Sileo.app",
    ]

    /// File names, lower case, of the libraries.
    static let libraries: Set<String> = [
        "mobilesubstrate.dylib",
        "cydiasubstrate",
        "substrateloader.dylib",
        "substrateinserter.dylib",
        "libsubstitute.dylib",
        "libhooker.dylib",
        "libellekit.dylib",
        "tweakinject.dylib",
        "fridagadget.dylib",
        "frida-agent.dylib",
    ]

    var fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    var loadedLibraries: () -> [String] = {
        (0..<_dyld_image_count()).compactMap { index in _dyld_get_image_name(index).map { String(cString: $0) } }
    }

    /// The kinds of sign found, empty when there is none.
    func signals() -> [String] {
        var found = [String]()
        if JailbreakCheck.files.contains(where: fileExists) {
            found.append(JailbreakCheck.signalFiles)
        }
        if loadedLibraries().contains(where: { JailbreakCheck.libraries.contains(($0 as NSString).lastPathComponent.lowercased()) }) {
            found.append(JailbreakCheck.signalLibraries)
        }
        return found
    }

    /// What to send, or nil where there is nothing to say: the Simulator sees the
    /// Mac's files.
    static var report: [String]? {
        #if targetEnvironment(simulator)
        return nil
        #else
        return JailbreakCheck().signals()
        #endif
    }
}
