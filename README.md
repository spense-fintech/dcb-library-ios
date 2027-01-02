# dcb-library-ios

Swift package that opens the DCB Bank journey inside a partner's iOS app.

## Install

In Xcode: **File > Add Package Dependencies…** and enter

```
https://github.com/spense-fintech/dcb-library-ios.git
```

Version rule: **Up to Next Major** from the latest tag.

## Use

Initialise once, at app start:

```swift
import dcb_library_ios

PartnerLibrarySingleton.shared.initialize(
    withHostName: "https://{application_hostname}",
    deviceBindingEnabled: false,
    whitelistedUrls: ["api.razorpay.com"]
)
```

Open the journey with a login token. Get the token from **your server**; do not create
or sign it inside the app.

```swift
let library = PartnerLibrarySingleton.shared.instance

try await library.open(on: viewController, token: token, module: "/banking/{bank}/…") { result in
    switch result {
    case .logout:
        break                       // the customer logged out
    case .redirect(let status):
        break                       // the journey closed; see the status
    }
}
```

If our server does not accept the login token, the journey does not open: your callback
receives `.redirect(status:)` with the server's code, usually `USER_TOKEN_UNAUTHORIZED`
(the token is expired, already used or not valid for this phone), or `USER_LOGIN_FAILED`
if it gave none. Get a new token from your server and call `open` again. A call that gets
no answer at all still makes `open` throw. Earlier versions opened the page after a refused
login too.

`library.isLoggedIn()` returns `true` when the customer still has a session.

### Jailbroken phones

On a real phone the library looks for common signs of a jailbreak and sends what it finds
to our server with the login and device enrolment calls. It does not block anyone by
itself. Include this where you describe the data your app collects.

### What the WebView loads

- Pages of your configured host always load inside the library.
- `whitelistedUrls` is a list of **host names** (for example `api.razorpay.com`). An
  `https` page on a listed host, or on a subdomain of it, also loads inside the library.
  A full address in the list is reduced to its host.
- Everything else is handed to the system (Safari, the dialler, other apps).
- Camera and microphone are available only to your configured host and listed hosts.
- Earlier versions matched an entry anywhere in the address. If you listed a fragment
  that is not a host name (for example a word or a path), replace it with the host.

## Certificate pinning (optional, off by default)

With pinning on, the library connects to your configured host only when the server's
certificate chain carries a public key you listed. It covers the library's own calls and
the pages inside the WebView. Other hosts are not pinned.

```swift
PartnerLibrarySingleton.shared.initialize(
    withHostName: "https://{application_hostname}",
    whitelistedUrls: ["api.razorpay.com"],
    certificatePins: ["{pin of the issuing authority's key}", "{backup pin}"],
    certificatePinningMode: .reportOnly
)

PartnerLibrarySingleton.shared.instance.onCertificatePinMismatch = { host in
    // log to your monitoring
}
```

- **We give you the pins** for each environment. A pin is the base64 SHA-256 of a
  certificate's public key (SubjectPublicKeyInfo). Always pass at least two: the issuing
  authority's key and a backup, so a certificate renewal does not lock customers out.
- `.reportOnly` connects as usual and calls `onCertificatePinMismatch`. `.enforce`
  refuses the connection as well. Start with `.reportOnly`; move to `.enforce` when we
  confirm, and keep the mode in your own remote configuration so you can switch it back
  without a release.
- With no valid pin the mode is treated as `.off`.

## Device binding and request signing (optional, off by default)

This ties a session to the phone it was opened on and protects each sensitive call
against replay. It is **off by default** and must stay off until we confirm it is live
for your tenant on the environment you are using.

### What the library does when it is on

1. **Device key.** The library asks Apple's App Attest service to create an
   elliptic-curve key (P-256) in the phone's Secure Enclave. The private key can never
   leave the phone. Its identifier, the *device key id*, is a hash of the public key.
2. **Enrolment.** The first time, the library asks our server for a challenge, has Apple
   attest the key against it, and sends the attestation to our server. Our server checks
   with Apple's certificate chain that the key is in real hardware and that the app is
   your genuine app before it accepts the key. The library also sends an id for the phone,
   a random value kept in the Keychain, so that the bank can block a lost or stolen phone.
   It survives a reinstall and is not copied to another phone. Name it in your privacy
   notice and in the App Store privacy details.
3. **Signed requests.** Once a key is enrolled, the library adds four headers to each of
   its own calls to the bank host: `x-sp-key`, `x-sp-ts`, `x-sp-nonce` and `x-sp-sig`.
   The bank's pages inside the library's WebView get their calls signed the same way.

If any step fails (simulator, App Attest capability missing, no network, enrolment
refused), the library carries on **unsigned**, exactly as it does with the feature off.
Our server decides whether an unsigned call is acceptable.

### 1. Add the App Attest capability

In Xcode, select your app target > **Signing & Capabilities** > **+ Capability** >
**App Attest**. This adds the entitlement
`com.apple.developer.devicecheck.appattest-environment` to your app.

- Leave the value as `development` for builds you run from Xcode. App Store and
  TestFlight builds always use Apple's production environment, whatever the value.
- Without the capability, enrolment fails and the library works unsigned.

### 2. Turn it on

```swift
PartnerLibrarySingleton.shared.initialize(
    withHostName: "https://{application_hostname}",
    deviceBindingEnabled: false,
    whitelistedUrls: ["api.razorpay.com"],
    requestSigningEnabled: true
)
```

The host must be an `https://` address; signing is never offered to a cleartext host.

### 3. The one change in your app

Before you ask your server for a token, ask the library for the device key id and send
it to your server with your normal request. Your server adds it to the token call as
`device_key_id`.

```swift
let library = PartnerLibrarySingleton.shared.instance

// nil when the device could not enrol. Carry on either way.
let deviceKeyId = await library.prepareDevice(module: module)

let token = try await partnerApi.fetchDcbToken(deviceKeyId: deviceKeyId)
try await library.open(on: viewController, token: token, module: module, callback: callback)
```

- `prepareDevice(module:)` enrols the device if needed and returns the device key id, or
  `nil`. It makes network calls only until the device is enrolled; after that it answers
  from the phone. Pass the same `module` you will pass to `open`.
- `deviceKeyId()` returns the enrolled device key id, or `nil`, without any network call.
- `deviceEnrolmentError()` returns the reason the last `prepareDevice` gave `nil`, for
  your logs. Server reasons:

  | Code | Meaning |
  |------|---------|
  | `ATTEST_CHALLENGE_INVALID` | The challenge expired or was already used. The library retries once by itself |
  | `ATTEST_APP_NOT_REGISTERED` | The app's team id and bundle id are not registered with us for your tenant |
  | `ATTEST_INTEGRITY_FAILED` | Apple's attestation did not verify (re-signed app, tampered device) |
  | `ATTEST_KEY_NOT_HARDWARE` | The key is not hardware-backed |
  | `ATTEST_KEY_REVOKED` | We have revoked this key |

  Reasons that start with `DEVICE_` come from the phone itself:

  | Code | Meaning |
  |------|---------|
  | `DEVICE_SIGNING_DISABLED` | `requestSigningEnabled` is off, or the host is not `https://` |
  | `DEVICE_APP_ATTEST_UNSUPPORTED` | App Attest is not available: simulator, iOS below 14, or the capability is missing |
  | `DEVICE_CHALLENGE_UNAVAILABLE` | Our server did not return a challenge |
  | `DEVICE_KEY_GENERATION_FAILED` | The phone could not create the key |
  | `DEVICE_ATTEST_SERVICE_UNAVAILABLE` | Apple's attestation service could not be reached. The library tries three times over a few seconds, then gives up until the next `prepareDevice` |
  | `DEVICE_ATTESTATION_FAILED` | Apple did not attest the key |
  | `DEVICE_ENROL_FAILED` | The enrolment call failed |
  | `DEVICE_KEY_ID_MISMATCH` | Our server answered for a different key |

- `deviceEnrolmentMessage()` returns the text the library shows the customer when the server
  refused the phone or the app for good (`ATTEST_INTEGRITY_FAILED`,
  `ATTEST_KEY_NOT_HARDWARE`, `ATTEST_APP_NOT_REGISTERED`, `ATTEST_KEY_REVOKED`), or `nil`.
- **After such a refusal `open` does not open the journey.** The library shows the
  customer that text on its own screen and your callback receives
  `.redirect(status:)` with the `ATTEST_*` code. Every other enrolment failure stays
  soft: the journey opens unsigned. This applies only with `requestSigningEnabled: true`.
  The check runs before the login token is used.
- With `requestSigningEnabled: true`, `open` enrols the device by itself when it is not
  enrolled yet, so the refusal does not depend on your `prepareDevice` call. Still call
  `prepareDevice` first: your server needs the device key id for the token call, and
  `open` then has nothing left to do. While a phone is not enrolled, each `open` tries
  again, which can add a few seconds when the network or Apple's service is failing.

### What we need from you

- The **Apple team id** and **bundle id** of every app that will use the feature, and
  whether your test builds use the App Attest `development` environment, so we can
  register them.
- A server change: pass `device_key_id` in the server-to-server token call.

### Requirements and limits

- iOS 14 or later, on a real iPhone or iPad. App Attest does not work in the Simulator;
  there `prepareDevice` returns `nil` and the library works unsigned.
- A reinstall or a new phone creates a new key and enrols again, unless the bank has
  blocked the phone.
- If our server stops accepting a device key, the library forgets it and the next `open`
  enrols a new one.
- Apple's servers must be reachable at enrolment.

## Device binding: how the customer unlocks

Where device binding applies (`deviceBindingEnabled: true` and the customer has finished
onboarding), the library asks the phone to check its owner: Face ID, Touch ID or the phone
passcode. The library sees, stores and sends no PIN, and the lock-out after wrong attempts
is the phone's own.

The 4-digit MPIN of earlier versions is still in the library, **switched off**. The switch
is a setting on our server, per partner; nothing in your app changes. Ask us if you want
it. With it on, the customer sets an MPIN at the end of device binding and enters it at
each visit, in place of the phone's check. The MPIN is checked on the phone, which keeps
only a salted hash of it, in the keychain, on that phone alone. An MPIN stored by an
earlier version is moved there when the library starts, and stays while the switch is off.

- The journey opens only after the check is passed. If the check is refused, the library
  shows the customer why (for example "Set a passcode on this phone in Settings, then
  try again.") with a button to try again. Only when the customer gives up does your
  callback receive `.redirect(status:)` with one of:

  | Status | Meaning |
  |--------|---------|
  | `DEVICE_AUTH_FAILED` | The customer cancelled or did not pass the check |
  | `DEVICE_AUTH_UNAVAILABLE` | The phone has no passcode, or Face ID cannot be used (see below) |
  | `DEVICE_SESSION_FAILED` | The check passed but our server did not accept the device |
  | `DEVICE_BINDING_CANCELLED` | The customer left the device verification screens |
  | `DEVICE_BINDING_CHECK_FAILED` | The library could not find out whether binding applies (for example no network, or our server did not say) and the customer chose not to try again |

**Your `Info.plist` must contain `NSFaceIDUsageDescription`** if you use device binding.
iOS ends an app that uses Face ID without it, so on a Face ID phone the library reports
`DEVICE_AUTH_UNAVAILABLE` instead of asking.
