import AppKit
import Foundation
import SMSMonitorCore
import Vision
import WebKit

enum GoogleSetupQR {
  static func supportedPayload(_ payload: String) -> String? {
    guard payload.utf8.count <= 2_048, let uri = URLComponents(string: payload),
      uri.scheme?.lowercased() == "otpauth", uri.host?.lowercased() == "totp",
      uri.user == nil, uri.password == nil, uri.port == nil, uri.fragment == nil,
      uri.path.count > 1, let items = uri.queryItems else { return nil }
    let secrets = items.filter { $0.name == "secret" }
    guard secrets.count == 1, let secret = secrets[0].value,
      secret.uppercased().range(of: #"^[A-Z2-7]+={0,6}$"#, options: .regularExpression) != nil,
      TOTPSecretPolicy.isValid(secret) else { return nil }
    let settings = ["algorithm": "SHA1", "digits": "6", "period": "30"]
    guard settings.allSatisfy({ name, expected in
      let values = items.filter { $0.name.lowercased() == name }
      return values.isEmpty || (values.count == 1 && values[0].value?.uppercased() == expected)
    }) else { return nil }
    return payload
  }

  private static let candidateRects = #"""
    const selector = location.pathname === '/ga-auth'
      ? '.xx-login .vauth-panel canvas,.xx-login .vauth-panel img,.xx-login .vauth-panel svg'
      : '.admin-login .login-qrcode canvas,.admin-login .login-qrcode img,.admin-login .login-qrcode svg,img.login-qrcode';
    return [...document.querySelectorAll(selector)].flatMap(element => {
      const r = element.getBoundingClientRect();
      if (getComputedStyle(element).visibility === 'hidden' || r.width < 64 || r.height < 64 ||
          r.width > 480 || r.height > 480 || r.width / r.height < 0.8 || r.width / r.height > 1.25 ||
          r.left < 0 || r.top < 0 || r.right > innerWidth || r.bottom > innerHeight) return [];
      return [{x:r.x,y:r.y,width:r.width,height:r.height,viewportWidth:innerWidth}];
    }).slice(0, 5);
    """#

  static func decode(_ image: CGImage) -> [String] {
    let request = VNDetectBarcodesRequest()
    request.symbologies = [.qr]
    do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return [] }
    return (request.results ?? []).compactMap { $0.payloadStringValue }.compactMap(supportedPayload)
  }

  static func read(view: WKWebView, configuredURL: URL, completion: @escaping (String?) -> Void) {
    guard let current = enrollmentURL(in: view, configuredURL: configuredURL) else { completion(nil); return }
    view.callAsyncJavaScript(candidateRects, arguments: [:], in: nil, in: .defaultClient) { result in
      guard view.url == current, let boxes = (try? result.get()) as? [[String: Double]],
        !boxes.isEmpty, boxes.count < 5 else { completion(nil); return }
      let group = DispatchGroup()
      var codes: Set<String> = []
      for box in boxes {
        guard let x = box["x"], let y = box["y"], let width = box["width"], let height = box["height"],
          let viewport = box["viewportWidth"], viewport > 0 else { continue }
        let ratio = view.bounds.width / viewport
        let rect = CGRect(x: x * ratio, y: y * ratio, width: width * ratio, height: height * ratio)
        let snapshot = WKSnapshotConfiguration()
        snapshot.rect = rect.insetBy(dx: -8, dy: -8).intersection(view.bounds)
        guard snapshot.rect.width >= 64, snapshot.rect.height >= 64 else { continue }
        group.enter()
        view.takeSnapshot(with: snapshot) { image, _ in
          defer { group.leave() }
          if let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            codes.formUnion(decode(cgImage))
          }
        }
      }
      group.notify(queue: .main) {
        completion(view.url == current && codes.count == 1 ? codes.first : nil)
      }
    }
  }

  static func enrollmentURL(in view: WKWebView, configuredURL: URL) -> URL? {
    guard let current = view.url, let origin = PlatformWindowSession.origin(configuredURL),
      PlatformWindowSession.origin(current) == origin, ["/ga-auth", "/login", "/"].contains(current.path),
      view.window != nil, !view.isLoading, !view.isHiddenOrHasHiddenAncestor else { return nil }
    return current
  }
}

final class GoogleEnrollmentProbe {
  struct Context: Equatable {
    let credentialID: String
    let username: String?
    let view: ObjectIdentifier
    let url: URL
  }

  private var context: Context?
  private var offered = false
  private var pending: UUID?

  func check(
    _ next: Context?,
    isForeground: @escaping () -> Bool,
    read: GoogleAuthenticatorPanel.ReadQR,
    present: @escaping (Context, String) -> Void
  ) {
    if context != next {
      context = next
      offered = false
      pending = nil
    }
    guard let next, !offered, pending == nil, isForeground() else { return }
    let request = UUID()
    pending = request
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      if self?.pending == request { self?.pending = nil }
    }
    read { [weak self] payload in
      guard let self, self.pending == request else { return }
      self.pending = nil
      guard let payload, isForeground() else { return }
      self.offered = true
      present(next, payload)
    }
  }
}

final class GoogleAuthenticatorPanel: NSObject {
  typealias Generate = (String, Date, @escaping (Result<String, Error>) -> Void) -> Void
  typealias ReadQR = (@escaping (String?) -> Void) -> Void

  let code = NSTextField(labelWithString: "—")
  let detail = NSTextField(labelWithString: "")
  let notice = NSTextField(labelWithString: "")
  let scanButton = NSButton(title: "读取二维码", target: nil, action: nil)
  let copyButton = NSButton(title: "复制验证码", target: nil, action: nil)

  private let secret: AutoLoginSecretField
  private let username: NSTextField
  private let generate: Generate
  private let readQR: ReadQR
  private let pasteboard: NSPasteboard
  private var timer: Timer?
  private var refreshKey = ""
  private var qrRequest: UUID?
  private var nextScan = Date.distantPast
  private var allowsAutomaticScan = false

  init(secret: AutoLoginSecretField, username: NSTextField, pasteboard: NSPasteboard = .general,
    generate: @escaping Generate, readQR: @escaping ReadQR) {
    self.secret = secret
    self.username = username
    self.generate = generate
    self.readQR = readQR
    self.pasteboard = pasteboard
    super.init()
    code.font = .monospacedDigitSystemFont(ofSize: 24, weight: .semibold)
    code.textColor = .controlAccentColor
    code.setAccessibilityLabel("当前 Google 验证码")
    for label in [detail, notice] {
      label.font = .systemFont(ofSize: 11)
      label.textColor = .secondaryLabelColor
    }
    scanButton.target = self
    scanButton.action = #selector(scanManually)
    scanButton.bezelStyle = .rounded
    copyButton.target = self
    copyButton.action = #selector(copyCurrentCode)
    copyButton.bezelStyle = .rounded
    copyButton.isEnabled = false
  }

  func start(enrollmentPayload: String? = nil) {
    if let enrollmentPayload, key.isEmpty { fill(enrollmentPayload) }
    allowsAutomaticScan = key.isEmpty
    let tick = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in self?.update() }
    timer = tick
    RunLoop.main.add(tick, forMode: .common)
    update()
  }

  func stop() {
    timer?.invalidate()
    timer = nil
    qrRequest = nil
    refreshKey = ""
    code.stringValue = "—"
    copyButton.isEnabled = false
    copyButton.title = "复制验证码"
  }

  private func text(_ field: NSTextField) -> String {
    (field.currentEditor()?.string ?? field.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var key: String { secret.enteredValue.trimmingCharacters(in: .whitespacesAndNewlines) }

  private func update() {
    let key = self.key
    scanButton.isEnabled = key.isEmpty && qrRequest == nil
    guard TOTPSecretPolicy.isValid(key) else {
      code.stringValue = "—"
      copyButton.isEnabled = false
      copyButton.title = "复制验证码"
      detail.stringValue = key.isEmpty ? "输入或读取密钥后显示" : "密钥格式无效"
      refreshKey = ""
      if key.isEmpty, Date() >= nextScan, qrRequest == nil { scan(manual: false) }
      return
    }
    let now = Date()
    let seconds = Int(now.timeIntervalSince1970)
    let cycle = seconds / 30
    detail.stringValue = "\(30 - seconds % 30) 秒后更新"
    let request = "\(cycle)\u{0}\(key)"
    guard request != refreshKey else { return }
    refreshKey = request
    code.stringValue = "—"
    copyButton.isEnabled = false
    copyButton.title = "复制验证码"
    generate(key, now) { [weak self] result in
      guard let self, self.timer != nil, self.refreshKey == request, self.key == key,
        Int(Date().timeIntervalSince1970) / 30 == cycle else { return }
      guard let value = try? result.get(), value.range(of: #"^\d{6}$"#, options: .regularExpression) != nil else {
        self.detail.stringValue = "验证码暂不可用"
        return
      }
      self.code.stringValue = value
      self.copyButton.isEnabled = true
    }
  }

  @objc private func copyCurrentCode() {
    let now = Date().timeIntervalSince1970
    let cycle = Int(now) / 30
    let value = code.stringValue
    guard timer != nil, copyButton.isEnabled, refreshKey == "\(cycle)\u{0}\(key)",
      value.range(of: #"^\d{6}$"#, options: .regularExpression) != nil else { return }
    pasteboard.clearContents()
    guard pasteboard.setString(value, forType: .string) else { return }
    copyButton.title = "已复制"
    let changeCount = pasteboard.changeCount
    let secondsUntilRefresh = Double((cycle + 1) * 30) - now
    DispatchQueue.main.asyncAfter(deadline: .now() + secondsUntilRefresh) { [pasteboard] in
      if pasteboard.changeCount == changeCount { pasteboard.clearContents() }
    }
  }

  @objc private func scanManually() { scan(manual: true) }

  private func scan(manual: Bool) {
    guard timer != nil, key.isEmpty, qrRequest == nil else { return }
    guard manual || (allowsAutomaticScan && secret.editRevision == 0 && !secret.isEditing) else { return }
    let request = UUID()
    let account = text(username)
    let editRevision = secret.editRevision
    qrRequest = request
    nextScan = Date().addingTimeInterval(2)
    if manual { notice.stringValue = "正在读取绑定二维码…" }
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard let self, self.qrRequest == request else { return }
      self.qrRequest = nil
      if manual { self.notice.stringValue = "读取超时，请确认绑定二维码仍在当前页" }
    }
    readQR { [weak self] payload in
      guard let self, self.qrRequest == request else { return }
      self.qrRequest = nil
      guard self.timer != nil, self.key.isEmpty, self.text(self.username) == account,
        self.secret.editRevision == editRevision, manual || !self.secret.isEditing else { return }
      guard let payload else {
        if manual { self.notice.stringValue = "请在当前平台打开 Google 绑定二维码" }
        return
      }
      self.fill(payload)
      self.update()
    }
  }

  private func fill(_ payload: String) {
    secret.fill(payload)
    let path = URLComponents(string: payload)?.path ?? ""
    let label = String(path.dropFirst()).components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ").prefix(56)
    notice.stringValue = label.isEmpty ? "二维码已填入，请核对账号后保存" : "已读取 \(label)，请核对后保存"
  }
}
