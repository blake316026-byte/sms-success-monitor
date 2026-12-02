import AppKit

final class AutoLoginSecretField: NSView, NSTextFieldDelegate {
  let secureField: NSSecureTextField
  private let revealedField: NSTextField
  private let visibilityButton: NSButton
  private let fieldLabel: String
  private let displayValue: (String) -> String
  private(set) var editRevision = 0

  init(frame: NSRect, label: String, canEditWhenShown: Bool = false, displayValue: @escaping (String) -> String = { $0 }) {
    let fieldFrame = NSRect(x: 0, y: 0, width: frame.width - 58, height: frame.height)
    secureField = NSSecureTextField(frame: fieldFrame)
    revealedField = NSTextField(frame: fieldFrame)
    visibilityButton = NSButton(frame: NSRect(x: frame.width - 52, y: 0, width: 52, height: frame.height))
    fieldLabel = label
    self.displayValue = displayValue
    super.init(frame: frame)

    secureField.setAccessibilityLabel(label)
    secureField.delegate = self
    revealedField.setAccessibilityLabel(label)
    revealedField.delegate = self
    revealedField.isEditable = canEditWhenShown
    revealedField.isSelectable = true
    revealedField.cell?.isScrollable = true
    revealedField.isHidden = true
    visibilityButton.title = "查看"
    visibilityButton.setAccessibilityLabel("查看\(label)")
    visibilityButton.bezelStyle = .rounded
    visibilityButton.target = self
    visibilityButton.action = #selector(toggleVisibility)
    addSubview(secureField)
    addSubview(revealedField)
    addSubview(visibilityButton)
  }

  required init?(coder: NSCoder) { nil }

  var enteredValue: String {
    let saved = secureField.currentEditor()?.string ?? secureField.stringValue
    guard revealedField.isEditable, !revealedField.isHidden else { return saved }
    let shown = revealedField.currentEditor()?.string ?? revealedField.stringValue
    return shown == displayValue(saved) ? saved : shown
  }

  var isEditing: Bool {
    secureField.currentEditor() != nil || revealedField.currentEditor() != nil
  }

  func controlTextDidChange(_ notification: Notification) {
    editRevision += 1
  }

  func fill(_ value: String) {
    secureField.currentEditor()?.string = value
    secureField.stringValue = value
    if !revealedField.isHidden {
      let shown = displayValue(value)
      revealedField.currentEditor()?.string = shown
      revealedField.stringValue = shown
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let notifications = NotificationCenter.default
    notifications.removeObserver(self)
    hideValue()
    guard let window else { return }
    notifications.addObserver(self, selector: #selector(windowDeactivated(_:)), name: NSWindow.didResignKeyNotification, object: window)
    notifications.addObserver(self, selector: #selector(windowDeactivated(_:)), name: NSApplication.didResignActiveNotification, object: nil)
  }

  func hideValue() {
    guard !revealedField.isHidden else { return }
    let value = enteredValue
    if revealedField.currentEditor() != nil { window?.makeFirstResponder(nil) }
    if revealedField.isEditable { secureField.stringValue = value }
    revealedField.stringValue = ""
    revealedField.isHidden = true
    secureField.isHidden = false
    visibilityButton.title = "查看"
    visibilityButton.setAccessibilityLabel("查看\(fieldLabel)")
  }

  @objc private func windowDeactivated(_ notification: Notification) { hideValue() }

  @objc private func toggleVisibility() {
    guard revealedField.isHidden else { hideValue(); return }
    if secureField.currentEditor() != nil, window?.makeFirstResponder(nil) == false { return }
    guard revealedField.isEditable || !secureField.stringValue.isEmpty else { return }
    revealedField.stringValue = displayValue(secureField.stringValue)
    revealedField.placeholderString = secureField.placeholderString
    revealedField.isHidden = false
    secureField.isHidden = true
    visibilityButton.title = "隐藏"
    visibilityButton.setAccessibilityLabel("隐藏\(fieldLabel)")
    if revealedField.isEditable { window?.makeFirstResponder(revealedField) }
  }
}

final class AutoLoginSettingsSaveAction: NSObject {
  private weak var sheet: NSWindow?
  private let message: NSTextField
  private let save: () -> String?

  init(button: NSButton, sheet: NSWindow, message: NSTextField, save: @escaping () -> String?) {
    self.sheet = sheet
    self.message = message
    self.save = save
    super.init()
    button.target = self
    button.action = #selector(attemptSave(_:))
  }

  @objc private func attemptSave(_ sender: NSButton) {
    guard let sheet, let parent = sheet.sheetParent else { return }
    if let error = save() {
      message.stringValue = error
      return
    }
    parent.endSheet(sheet, returnCode: .alertFirstButtonReturn)
  }
}
