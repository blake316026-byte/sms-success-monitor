import AppKit
import CoreImage
import SMSMonitorCore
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

    let secretControl = AutoLoginSecretField(frame: NSRect(x: 0, y: 0, width: 315, height: 26), label: "Google 密钥")
    let secret = secretControl.secureField
    let name = NSTextField(string: "fixture")
    let pasteboard = NSPasteboard.withUniqueName()
    let panel = GoogleAuthenticatorPanel(secret: secretControl, username: name,
      pasteboard: pasteboard,
      generate: { key, _, completion in completion(.success(key == payload ? "314159" : "271828")) },
      readQR: { completion in completion(payload) })
    panel.start()
    require(secret.stringValue == payload && panel.code.stringValue == "314159" &&
      panel.detail.stringValue.contains("秒后更新") && panel.notice.stringValue.contains("Fixture:test"),
      "an open settings sheet stages the QR and shows a code and countdown")
    require(pasteboard.string(forType: .string) == nil && panel.copyButton.isEnabled,
      "a calculated code is available for explicit copy without writing it automatically")
    panel.copyButton.performClick(nil)
    require(pasteboard.string(forType: .string) == "314159" && panel.copyButton.title == "已复制",
      "copy writes the six-digit verification code")
    pasteboard.clearContents()
    pasteboard.setString("other clipboard contents", forType: .string)
    secret.stringValue = "GEZDGNBVGY3TQOJQ"
    panel.copyButton.performClick(nil)
    require(pasteboard.string(forType: .string) == "other clipboard contents",
      "a code calculated before the secret was edited cannot be copied")
    panel.stop()
    require(panel.code.stringValue == "—" && !panel.copyButton.isEnabled,
      "closing the sheet clears the displayed code and disables copying")
    secret.stringValue = ""
    panel.start(enrollmentPayload: payload)
    require(secret.stringValue == payload && panel.code.stringValue == "314159", "automatic enrollment opens with the QR and code populated")
    panel.stop()
    secret.stringValue = "GEZDGNBVGY3TQOJQ"
    panel.start()
    require(secret.stringValue == "GEZDGNBVGY3TQOJQ" && panel.code.stringValue == "271828",
      "existing secrets display codes without being overwritten")
    panel.stop()

    let passwordControl = AutoLoginSecretField(frame: NSRect(x: 20, y: 60, width: 410, height: 26), label: "密码", canEditWhenShown: true)
    let keyControl = AutoLoginSecretField(frame: NSRect(x: 20, y: 20, width: 315, height: 26), label: "Google 密钥", canEditWhenShown: true) {
      TOTPSecretPolicy.extractedSecret(from: $0) ?? $0
    }
    let host = NSView(frame: view.frame)
    window.contentView = host
    host.addSubview(passwordControl)
    host.addSubview(keyControl)
    func revealControls(_ control: AutoLoginSecretField) -> (NSButton, NSTextField) {
      let button = control.subviews.compactMap { $0 as? NSButton }.first!
      let value = control.subviews.compactMap { $0 as? NSTextField }.first { $0 !== control.secureField }!
      return (button, value)
    }
    let (passwordButton, passwordDisplay) = revealControls(passwordControl)
    let (keyButton, keyDisplay) = revealControls(keyControl)
    passwordControl.secureField.stringValue = "fixture-password"
    require(passwordDisplay.isHidden && keyDisplay.isHidden && passwordButton.title == "查看" && keyButton.title == "查看",
      "both credential rows initially hide their plain text")
    keyButton.performClick(nil)
    require(!keyDisplay.isHidden && keyDisplay.isEditable, "an empty key can be edited in the revealed field")
    keyButton.performClick(nil)
    passwordButton.performClick(nil)
    require(passwordDisplay.stringValue == "fixture-password" && !passwordDisplay.isHidden && keyDisplay.isHidden,
      "showing the password does not show the Google key")
    passwordButton.performClick(nil)
    require(passwordDisplay.stringValue.isEmpty && passwordDisplay.isHidden && !passwordControl.secureField.isHidden,
      "hiding removes the temporary plain-text value and restores the secure editor")
    window.makeFirstResponder(passwordControl.secureField)
    require(passwordControl.secureField.currentEditor() != nil, "the password remains editable after hiding")
    passwordControl.secureField.currentEditor()?.string = "edited-fixture-password"
    passwordButton.performClick(nil)
    require(passwordDisplay.stringValue == "edited-fixture-password", "showing the password reads the current edit")
    require(passwordDisplay.isEditable && passwordDisplay.currentEditor() != nil,
      "the visible password field accepts edits directly")
    passwordDisplay.currentEditor()?.string = "visible-fixture-edit"
    require(passwordControl.enteredValue == "visible-fixture-edit", "save can read an edit while the password is shown")

    var replacementScans = 0
    let wrapped = GoogleAuthenticatorPanel(secret: keyControl, username: name,
      generate: { key, _, completion in completion(.success(key == payload ? "314159" : "271828")) },
      readQR: { completion in replacementScans += 1; completion(payload) })
    wrapped.start(enrollmentPayload: payload)
    keyButton.performClick(nil)
    require(!keyDisplay.isHidden && keyDisplay.stringValue == TOTPSecretPolicy.extractedSecret(from: payload) &&
      keyControl.secureField.stringValue == payload && wrapped.code.stringValue == "314159",
      "QR enrollment displays the underlying key and keeps the full URI for the authenticator")
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    require(passwordDisplay.isHidden && passwordDisplay.stringValue.isEmpty && keyDisplay.isHidden && keyDisplay.stringValue.isEmpty &&
      passwordControl.secureField.stringValue == "visible-fixture-edit" && keyControl.secureField.stringValue == payload,
      "losing window focus hides both rows while preserving the values to save")
    keyButton.performClick(nil)
    require(keyDisplay.currentEditor() != nil && keyControl.enteredValue == payload,
      "opening the imported key preserves the original enrollment URI")
    keyDisplay.currentEditor()?.string = "GEZDGNBVGY3TQOJQ"
    keyControl.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: keyDisplay))
    require(keyControl.enteredValue == "GEZDGNBVGY3TQOJQ", "the revealed key is editable and exposes the new draft to save")
    for _ in 0..<45 {
      if wrapped.code.stringValue == "271828" { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    require(wrapped.code.stringValue == "271828", "the dynamic code uses the edited key before saving")
    keyDisplay.currentEditor()?.string = ""
    keyControl.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: keyDisplay))
    keyButton.performClick(nil)
    for _ in 0..<45 {
      if wrapped.scanButton.isEnabled { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    require(keyControl.enteredValue.isEmpty && wrapped.scanButton.isEnabled && replacementScans == 0,
      "deliberately clearing the key stays empty with a QR available")
    wrapped.scanButton.performClick(nil)
    require(replacementScans == 1 && keyControl.enteredValue == payload, "explicit scan replaces the cleared key on request")
    keyButton.performClick(nil)
    keyControl.removeFromSuperview()
    require(keyDisplay.isHidden && keyDisplay.stringValue.isEmpty, "closing the credential view clears the revealed string")
    wrapped.stop()

    let pendingControl = AutoLoginSecretField(frame: NSRect(x: 0, y: 0, width: 315, height: 26), label: "Google 密钥", canEditWhenShown: true)
    var pendingQR: ((String?) -> Void)?
    let pending = GoogleAuthenticatorPanel(secret: pendingControl, username: name,
      generate: { _, _, completion in completion(.success("314159")) }, readQR: { pendingQR = $0 })
    pending.start()
    require(pendingQR != nil, "a fresh empty key still begins automatic QR recognition")
    pendingControl.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: pendingControl.secureField))
    pendingQR?(payload)
    require(pendingControl.enteredValue.isEmpty, "a pending QR result cannot change the key after manual input")
    pending.stop()

    let settings = NSAlert()
    settings.messageText = "Test automatic login"
    let submit = settings.addButton(withTitle: "保存")
    settings.addButton(withTitle: "取消")
    let validation = NSTextField(labelWithString: "")
    validation.frame = NSRect(x: 0, y: 0, width: 360, height: 20)
    settings.accessoryView = validation
    var account = ""
    var savedTestPassword: String?
    var reply: NSApplication.ModalResponse?
    let saveAction = AutoLoginSettingsSaveAction(button: submit, sheet: settings.window, message: validation) {
      guard !account.isEmpty else { return "请填写后台账号" }
      savedTestPassword = passwordControl.enteredValue
      return nil
    }
    settings.beginSheetModal(for: window) { reply = $0 }
    withExtendedLifetime(saveAction) {
      submit.performClick(nil)
      require(window.attachedSheet === settings.window && validation.stringValue == "请填写后台账号" &&
        savedTestPassword == nil && passwordControl.enteredValue == "visible-fixture-edit",
        "validation shows the missing-account message and preserves the draft in the sheet")
      account = "fixture-user"
      submit.performClick(nil)
    }
    for _ in 0..<30 {
      if reply != nil { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    require(reply == .alertFirstButtonReturn && savedTestPassword == "visible-fixture-edit",
      "after correcting the account, save commits the edited password and closes the sheet")
  }
}
