import AppKit
import CoreImage
import WebKit

@main
@MainActor
enum GoogleAuthenticatorCheck {
  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    Task { @MainActor in
      do { try await run(); exit(0) }
      catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
    }
    NSApplication.shared.run()
  }

  static func require(_ condition: Bool, _ message: String) {
    guard condition else { print("FAIL: " + message); exit(1) }
    print("PASS: " + message)
  }

  static func inspect(_ view: WKWebView, _ base: URL) async -> String? {
    await withCheckedContinuation { completion in
      GoogleSetupQR.read(view: view, configuredURL: base) { completion.resume(returning: $0) }
    }
  }

  static func run() async throws {
    let payload = "otpauth://totp/Fixture:test?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Fixture"
    require(GoogleSetupQR.supportedPayload(payload) == payload, "standard provisioning URI passes validation")
    require(GoogleSetupQR.supportedPayload(payload + "&digits=8") == nil
      && GoogleSetupQR.supportedPayload(payload + "&secret=AAAA") == nil
      && GoogleSetupQR.supportedPayload("https://fixture.invalid/help") == nil
      && GoogleSetupQR.supportedPayload(payload.replacingOccurrences(of: "/totp/", with: "/hotp/")) == nil,
      "other QR links, HOTP and incompatible codes are refused")
    let qr = CIFilter(name: "CIQRCodeGenerator")!
    qr.setValue(Data(payload.utf8), forKey: "inputMessage")
    let output = qr.outputImage!.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
    let rendered = CIContext().createCGImage(output, from: output.extent)!
    require(GoogleSetupQR.decode(rendered) == [payload], "Vision reads a real provisioning QR image")
    let bitmap = NSBitmapImageRep(cgImage: rendered)
    let png = bitmap.representation(using: .png, properties: [:])!.base64EncodedString()
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 680, height: 525), configuration: configuration)
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    let base = URL(string: "https://auth-fixture.invalid/ga-auth")!
    view.loadHTMLString("""
      <!doctype html><meta charset="utf-8">
      <div class="xx-login"><div class="vauth-panel">
      <img style="position:absolute;left:87px;top:62px;width:\(rendered.width)px;height:\(rendered.height)px" src="data:image/png;base64,\(png)">
      </div></div>
      """, baseURL: base)
    for _ in 0..<100 {
      if view.url == base && !view.isLoading,
        (try? await view.evaluateJavaScript("document.images[0]?.complete === true")) as? Bool == true { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let scanned = await inspect(view, base)
    require(scanned == payload, "visible same-origin NPG binding QR is read from its page region")
    let other = await inspect(view, URL(string: "https://other.invalid/ga-auth")!)
    require(other == nil, "a mismatched origin cannot produce an import")
    _ = try await view.evaluateJavaScript("document.querySelector('img').style.visibility='hidden';true;")
    let hidden = await inspect(view, base)
    require(hidden == nil, "a hidden QR cannot produce an import")
    _ = try await view.evaluateJavaScript("""
      document.querySelector('img').style.visibility='visible';
      document.querySelector('.xx-login').className='admin-login';
      document.querySelector('.vauth-panel').className='login-qrcode';
      history.replaceState({}, '', '/login'); true;
      """)
    let tc = await inspect(view, base)
    require(tc == payload, "visible Tiancheng binding QR is also read")

    let probe = GoogleEnrollmentProbe()
    let firstContext = GoogleEnrollmentProbe.Context(credentialID: "fixture", username: "test",
      view: ObjectIdentifier(view), url: view.url!)
    var frontmost = false
    var reads = 0
    var offers = 0
    func offer(_ context: GoogleEnrollmentProbe.Context, _ found: String) {
      if context == firstContext && found == payload { offers += 1 }
    }
    probe.check(firstContext, isForeground: { frontmost }, read: { _ in reads += 1 }, present: offer)
    require(reads == 0, "unselected and background pages do not trigger enrollment scanning")
    frontmost = true
    var lateRead: ((String?) -> Void)?
    probe.check(firstContext, isForeground: { frontmost }, read: { lateRead = $0 }, present: offer)
    probe.check(nil, isForeground: { frontmost }, read: { _ in reads += 1 }, present: offer)
    lateRead?(payload)
    require(offers == 0, "changing platform before decoding discards the previous result")
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      probe.check(firstContext, isForeground: { frontmost }, read: { complete in
        GoogleSetupQR.read(view: view, configuredURL: base) { found in complete(found); done.resume() }
      }, present: offer)
    }
    probe.check(firstContext, isForeground: { frontmost }, read: { _ in reads += 1 }, present: offer)
    require(offers == 1 && reads == 0, "a visible enrollment QR automatically offers the settings once per page")

    _ = try await view.evaluateJavaScript("history.replaceState({}, '', '/admin'); true;")
    let business = await inspect(view, base)
    require(business == nil, "business-page images cannot be imported as enrollment QR codes")

    let secret = NSSecureTextField(frame: .zero)
    let name = NSTextField(string: "fixture")
    let panel = GoogleAuthenticatorPanel(secret: secret, username: name,
      generate: { key, _, completion in completion(.success(key == payload ? "314159" : "271828")) },
      readQR: { completion in completion(payload) })
    panel.start()
    require(secret.stringValue == payload && panel.code.stringValue == "314159" &&
      panel.detail.stringValue.contains("秒后更新") && panel.notice.stringValue.contains("Fixture:test"),
      "an open settings sheet stages the QR and shows a code and countdown")
    panel.stop()
    require(panel.code.stringValue == "—", "closing the sheet clears the displayed code")
    secret.stringValue = ""
    panel.start(enrollmentPayload: payload)
    require(secret.stringValue == payload && panel.code.stringValue == "314159", "automatic enrollment opens with the QR and code populated")
    panel.stop()
    secret.stringValue = "GEZDGNBVGY3TQOJQ"
    panel.start()
    require(secret.stringValue == "GEZDGNBVGY3TQOJQ" && panel.code.stringValue == "271828",
      "existing secrets display codes without being overwritten")
    panel.stop()
  }
}
