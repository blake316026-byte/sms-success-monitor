import AppKit
import Foundation
import SMSMonitorCore
import WebKit

func isAttachmentResponse(_ navigationResponse: WKNavigationResponse) -> Bool {
  guard let response = navigationResponse.response as? HTTPURLResponse else { return false }
  return response.value(forHTTPHeaderField: "Content-Disposition")?
    .localizedCaseInsensitiveContains("attachment") == true
}

struct MonitoredPlatformPage {
  let configuration: MonitorConfiguration
  let webView: WKWebView
}

struct PlatformPageDescriptor {
  let profileIdentifier: UUID
  let credentialID: String
  let displayName: String
  let startURL: URL
  let webView: WKWebView
}

struct PlatformAutoLoginTarget {
  let credentialID: String
  let displayName: String
  let monitorID: String?
}

@available(macOS 11.3, *)
final class PlatformDownloadCoordinator: NSObject, WKDownloadDelegate {
  static let shared = PlatformDownloadCoordinator()

  private var destinations: [ObjectIdentifier: URL] = [:]

  func attach(_ download: WKDownload) {
    download.delegate = self
  }

  func download(
    _ download: WKDownload,
    decideDestinationUsing response: URLResponse,
    suggestedFilename: String,
    completionHandler: @escaping (URL?) -> Void
  ) {
    let downloadsDirectory = FileManager.default.urls(
      for: .downloadsDirectory,
      in: .userDomainMask
    ).first
    guard let downloadsDirectory else {
      completionHandler(nil)
      return
    }
    let destination = Self.availableDestination(
      directory: downloadsDirectory,
      suggestedFilename: suggestedFilename
    )
    destinations[ObjectIdentifier(download)] = destination
    completionHandler(destination)
  }

  func downloadDidFinish(_ download: WKDownload) {
    guard let destination = destinations.removeValue(forKey: ObjectIdentifier(download)) else {
      return
    }
    NSWorkspace.shared.activateFileViewerSelecting([destination])
  }

  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    destinations.removeValue(forKey: ObjectIdentifier(download))
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "文件下载失败"
    alert.informativeText = error.localizedDescription
    alert.addButton(withTitle: "知道了")
    if let window = NSApp.keyWindow ?? NSApp.mainWindow {
      alert.beginSheetModal(for: window)
    } else {
      alert.runModal()
    }
  }

  private static func availableDestination(directory: URL, suggestedFilename: String) -> URL {
    let rawName = (suggestedFilename as NSString).lastPathComponent
    let filename = rawName.isEmpty ? "download" : rawName
    let candidate = directory.appendingPathComponent(filename, isDirectory: false)
    guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }

    let extensionName = candidate.pathExtension
    let baseName = candidate.deletingPathExtension().lastPathComponent
    for index in 2...9_999 {
      let numberedName = extensionName.isEmpty
        ? "\(baseName) (\(index))"
        : "\(baseName) (\(index)).\(extensionName)"
      let numberedURL = directory.appendingPathComponent(numberedName, isDirectory: false)
      if !FileManager.default.fileExists(atPath: numberedURL.path) { return numberedURL }
    }
    return directory.appendingPathComponent("\(UUID().uuidString)-\(filename)", isDirectory: false)
  }
}

private struct SavedPlatformPage: Codable {
  let id: UUID
  let monitorID: String?
  let name: String
  let startURL: URL
}

private struct SavedWorkspaceLayout: Codable {
  let pages: [SavedPlatformPage]
  let knownBuiltInIDs: [String]
}

private final class PlatformPageViewController: NSViewController, WKNavigationDelegate {
  let id: UUID
  let monitorID: String?
  private(set) var webView: WKWebView
  var pageName: String
  var startURL: URL
  var onNavigationStateChange: (() -> Void)?
  var onNavigationFinished: ((WKNavigation?) -> Void)?
  private var isPerformanceActive = false
  private weak var detachedHost: NSView?
  private var detachedPlaceholder: NSButton?
  var onShowDetached: (() -> Void)?

  var isBuiltIn: Bool { monitorID != nil }
  var credentialID: String {
    monitorID ?? "custom-\(id.uuidString.lowercased())"
  }

  private var observations: [NSKeyValueObservation] = []

  init(
    id: UUID = UUID(),
    monitorID: String? = nil,
    name: String,
    startURL: URL,
    webView: WKWebView
  ) {
    self.id = id
    self.monitorID = monitorID
    self.pageName = name
    self.startURL = startURL
    self.webView = webView
    super.init(nibName: nil, bundle: nil)
    title = name
    if webView.navigationDelegate == nil {
      webView.navigationDelegate = self
    }

    observeWebView()
  }

  private func observeWebView() {
    observations = [
      webView.observe(\.url, options: [.new]) { [weak self] _, _ in
        self?.onNavigationStateChange?()
      },
      webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
        self?.onNavigationStateChange?()
      },
      webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
        self?.onNavigationStateChange?()
      },
      webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
        self?.onNavigationStateChange?()
        if self?.webView.isLoading == false {
          self?.applyPerformanceMode()
        }
      },
    ]
  }

  required init?(coder: NSCoder) {
    nil
  }

  override func loadView() {
    let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1180, height: 720))
    attachWebView(to: contentView)
    view = contentView
  }

  private func attachWebView(to contentView: NSView) {
    webView.translatesAutoresizingMaskIntoConstraints = false
    contentView.addSubview(webView)
    NSLayoutConstraint.activate([
      webView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      webView.topAnchor.constraint(equalTo: contentView.topAnchor),
      webView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
    ])
  }

  func moveWebView(to host: NSView?) {
    _ = view
    (host?.window ?? view.window)?.contentView?.layoutSubtreeIfNeeded()
    webView.removeFromSuperview()
    detachedPlaceholder?.removeFromSuperview()
    detachedPlaceholder = nil
    detachedHost = host
    attachWebView(to: host ?? view)
    (host ?? view).layoutSubtreeIfNeeded()
    if host != nil {
      let button=NSButton(title:"显示 " + pageName + " 独立窗口",target:self,action:#selector(showDetached))
      button.bezelStyle = .rounded
      button.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(button)
      NSLayoutConstraint.activate([button.centerXAnchor.constraint(equalTo:view.centerXAnchor),
        button.centerYAnchor.constraint(equalTo:view.centerYAnchor)])
      detachedPlaceholder = button
    }
  }
  @objc private func showDetached() { onShowDetached?() }

  func replaceWebView(_ replacement: WKWebView) {
    observations.forEach { $0.invalidate() }
    observations = []
    let previous = webView
    webView = replacement
    if isViewLoaded {
      previous.removeFromSuperview()
      attachWebView(to: detachedHost ?? view)
    }
    observeWebView()
    applyPerformanceMode()
  }

  func setPerformanceActive(_ active: Bool) {
    guard isPerformanceActive != active else {
      applyPerformanceMode()
      return
    }
    isPerformanceActive = active
    if !active { NPGAutomaticNotice.stop(in: webView) }
    applyPerformanceMode()
  }

  private func applyPerformanceMode() {
    let active = isPerformanceActive
    if active { NPGAutomaticNotice.start(in: webView, source: startURL) }
    if #available(macOS 11.0, *) {
      webView.setAllMediaPlaybackSuspended(!active, completionHandler: nil)
    }
    webView.callAsyncJavaScript(
      """
      const root = document.documentElement;
      if (!root) return false;
      let style = document.getElementById("sms-monitor-inactive-style");
      if (!style) {
        style = document.createElement("style");
        style.id = "sms-monitor-inactive-style";
        style.textContent = `
          html[data-sms-monitor-inactive="true"] *,
          html[data-sms-monitor-inactive="true"] *::before,
          html[data-sms-monitor-inactive="true"] *::after {
            animation-play-state: paused !important;
            transition: none !important;
            caret-color: transparent !important;
          }
        `;
        (document.head || root).appendChild(style);
      }
      root.dataset.smsMonitorInactive = active ? "false" : "true";
      for (const marquee of document.querySelectorAll("marquee")) {
        try {
          if (active) marquee.start(); else marquee.stop();
        } catch (_) {}
      }
      return true;
      """,
      arguments: ["active": active],
      in: nil,
      in: .page
    ) { _ in }
  }

  func webView(
    _ webView: WKWebView,
    didFinish navigation: WKNavigation!
  ) {
    onNavigationFinished?(navigation)
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if #available(macOS 11.3, *), navigationAction.shouldPerformDownload {
      decisionHandler(.download)
    } else {
      decisionHandler(.allow)
    }
  }

  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
  ) {
    if #available(macOS 11.3, *),
      (!navigationResponse.canShowMIMEType || isAttachmentResponse(navigationResponse))
    {
      decisionHandler(.download)
    } else {
      decisionHandler(.allow)
    }
  }

  @available(macOS 11.3, *)
  func webView(
    _ webView: WKWebView,
    navigationAction: WKNavigationAction,
    didBecome download: WKDownload
  ) {
    PlatformDownloadCoordinator.shared.attach(download)
  }

  @available(macOS 11.3, *)
  func webView(
    _ webView: WKWebView,
    navigationResponse: WKNavigationResponse,
    didBecome download: WKDownload
  ) {
    PlatformDownloadCoordinator.shared.attach(download)
  }
}

@MainActor
private final class PlatformIndependentWindow {
  let credentialID: String
  let number: Int
  let controller: DetachedPlatformWindowController
  let page: PlatformPageViewController
  private var pendingLoad: DispatchWorkItem?
  private var preparing = false

  init(source: PlatformPageViewController, country: String, number: Int, uiDelegate: WKUIDelegate) {
    credentialID = source.credentialID
    self.number = number
    controller = DetachedPlatformWindowController(name: source.pageName, country: country, copyNumber: number)
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = source.webView.configuration.websiteDataStore
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    let view = WKWebView(frame: controller.contentHost.bounds, configuration: configuration)
    view.uiDelegate = uiDelegate
    page = PlatformPageViewController(name: source.pageName, startURL: source.startURL, webView: view)
    page.view.frame = controller.contentHost.bounds
    page.view.autoresizingMask = [.width, .height]
    controller.contentHost.addSubview(page.view)
    page.setPerformanceActive(true)
    controller.webView = { [weak view] in view }
    page.onNavigationStateChange = { [weak self] in
      guard let self else { return }
      self.controller.update(name: self.page.pageName, country: country)
    }
  }

  func open(from source: WKWebView, expectedUser: String, origin: URL) {
    let current = source.url
    let start = page.startURL
    let destination = current.flatMap { PlatformWindowSession.canCopy($0, from: start) ? $0 : nil } ?? start
    let view = page.webView
    guard let current, !source.isLoading, PlatformWindowSession.canCopy(current, from: start) else {
      view.load(URLRequest(url: destination))
      return
    }
    preparing = true
    let load = DispatchWorkItem { [weak self] in
      guard let self, self.preparing else { return }
      self.finishPreparing()
      self.page.webView.load(URLRequest(url: destination))
    }
    pendingLoad = load
    DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: load)
    let siteOrigin = origin.absoluteString
    source.callAsyncJavaScript(PlatformWindowSession.capture,
      arguments: ["siteOrigin": siteOrigin, "expectedUser": expectedUser], in: nil, in: .page) { [weak self, weak source] result in
      guard let self, self.preparing else { return }
      guard source?.url == current, source?.isLoading == false,
        let fields = (try? result.get()) as? [String: String], !fields.isEmpty,
        let data = try? JSONEncoder().encode(fields), data.count <= 512_000 else { load.perform(); return }
      // A local blank document sets session storage before the real page starts.
      // The temporary values are arguments to that document, not a persistent user script.
      let bootstrap = view.loadHTMLString("<!doctype html><meta charset=utf-8>", baseURL: origin)
      self.page.onNavigationFinished = { [weak self, weak view] navigation in
        guard let self, self.preparing, let view, navigation === bootstrap, view.url == origin else { return }
        self.page.onNavigationFinished = nil
        view.callAsyncJavaScript(PlatformWindowSession.apply,
          arguments: ["siteOrigin": siteOrigin, "fields": fields], in: nil, in: .page) { _ in load.perform() }
      }
    }
  }

  private func finishPreparing() {
    preparing = false
    pendingLoad?.cancel()
    pendingLoad = nil
    page.onNavigationFinished = nil
  }

  func stop() {
    finishPreparing()
    page.webView.stopLoading()
  }
}

private final class WorkspaceTabViewController: NSTabViewController {
  var onSelectionChange: (() -> Void)?
  var onMoveTab: ((Int, Int) -> Void)?
  private var tabDragRecognizer: NSPanGestureRecognizer?
  private var draggedIndex: Int?

  override func viewDidAppear() {
    super.viewDidAppear()
    guard tabDragRecognizer == nil, let control = findSegmentedControl(in: view) else { return }
    let recognizer = NSPanGestureRecognizer(target: self, action: #selector(handleTabDrag(_:)))
    control.addGestureRecognizer(recognizer)
    tabDragRecognizer = recognizer
  }

  override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
    super.tabView(tabView, didSelect: tabViewItem)
    onSelectionChange?()
  }

  private func findSegmentedControl(in root: NSView) -> NSSegmentedControl? {
    if let control = root as? NSSegmentedControl,
      control.segmentCount == tabViewItems.count
    {
      return control
    }
    for subview in root.subviews {
      if let match = findSegmentedControl(in: subview) { return match }
    }
    return nil
  }

  @objc private func handleTabDrag(_ recognizer: NSPanGestureRecognizer) {
    guard let control = recognizer.view as? NSSegmentedControl,
      control.segmentCount == tabViewItems.count,
      control.segmentCount > 1
    else { return }
    switch recognizer.state {
    case .began:
      draggedIndex = segmentIndex(at: recognizer.location(in: control), control: control)
    case .changed:
      guard let source = draggedIndex,
        let target = segmentIndex(at: recognizer.location(in: control), control: control),
        source != target
      else { return }
      onMoveTab?(source, target)
      draggedIndex = target
    default:
      draggedIndex = nil
    }
  }

  private func segmentIndex(at point: NSPoint, control: NSSegmentedControl) -> Int? {
    guard control.bounds.contains(point) else { return nil }
    let estimatedWidths = (0..<control.segmentCount).map { index -> CGFloat in
      let configuredWidth = control.width(forSegment: index)
      if configuredWidth > 0 { return configuredWidth }
      let label = control.label(forSegment: index) ?? ""
      let labelWidth = (label as NSString).size(
        withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]
      ).width
      return labelWidth + 32
    }
    let totalWidth = estimatedWidths.reduce(0, +)
    let scale = totalWidth > 0 ? control.bounds.width / totalWidth : 1
    var rightEdge: CGFloat = 0
    for (index, width) in estimatedWidths.enumerated() {
      rightEdge += width * scale
      if point.x <= rightEdge { return index }
    }
    return control.segmentCount - 1
  }
}

private final class WrappingTabBarView: NSView, NSMenuDelegate {
  var onSelect: ((Int) -> Void)?
  var onMove: ((Int, Int) -> Void)?
  var onDragEnded: (() -> Void)?
  var onDetach: ((NSTabViewItem, NSPoint) -> Void)?
  var onToggleDetached: ((Int) -> Void)?
  var onOpenIndependent: ((Int) -> Void)?
  var onReceiveDetached: ((NSDraggingInfo) -> Bool)?
  var isDetached: ((NSTabViewItem) -> Bool)?
  var isDragging: Bool { dragStartIndex != nil }
  var items: [NSTabViewItem] = [] {
    didSet {
      if dragStartIndex == nil {
        synchronizeButtons()
      } else {
        refresh()
      }
    }
  }
  var selectedIndex = 0 { didSet { updateSelection() } }
  var onHeightChange: ((CGFloat) -> Void)?

  private var buttons: [NSButton] = []
  private var buttonItems: [NSTabViewItem] = []
  private var dragStartIndex: Int?
  private var draggedIndex: Int?
  private weak var draggedButton: NSButton?
  private var lastHeight: CGFloat = 0
  private let horizontalPadding: CGFloat = 8
  private let verticalPadding: CGFloat = 6
  private let spacing: CGFloat = 4
  private let buttonHeight: CGFloat = 28

  override var isFlipped: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(handleTabDrag(_:))))
    registerForDraggedTypes([DetachedPlatformTitleButton.pasteboardType])
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    addGestureRecognizer(NSPanGestureRecognizer(target: self, action: #selector(handleTabDrag(_:))))
    registerForDraggedTypes([DetachedPlatformTitleButton.pasteboardType])
  }

  private func makeButton(for item: NSTabViewItem) -> NSButton {
    let button = NSButton(title: item.label, target: self, action: #selector(selectTab(_:)))
    button.image = item.image
    button.imagePosition = .imageLeading
    button.bezelStyle = .rounded
    button.font = .systemFont(ofSize: 12)
    button.toolTip = item.toolTip
    button.lineBreakMode = .byClipping
    let menu=NSMenu()
    menu.delegate=self
    let action=NSMenuItem(title:"移出 / 放回主窗口",action:#selector(toggleDetached(_:)),keyEquivalent:"")
    action.target=self; action.representedObject=item; menu.addItem(action)
    let open = NSMenuItem(title: "在独立窗口打开", action: #selector(openIndependent(_:)), keyEquivalent: "")
    open.target = self
    open.representedObject = item
    menu.addItem(open)
    button.menu=menu
    addSubview(button)
    return button
  }

  private func synchronizeButtons() {
    let existing = Dictionary(
      uniqueKeysWithValues: zip(buttonItems, buttons).map {
        (ObjectIdentifier($0.0), $0.1)
      }
    )
    let nextItemIDs = Set(items.map(ObjectIdentifier.init))
    for (item, button) in zip(buttonItems, buttons)
    where !nextItemIDs.contains(ObjectIdentifier(item)) {
      button.removeFromSuperview()
    }

    buttonItems = items
    buttons = items.map { item in
      existing[ObjectIdentifier(item)] ?? makeButton(for: item)
    }
    refresh()
  }

  private func refreshButtonContents() {
    for (index, button) in buttons.enumerated() where buttonItems.indices.contains(index) {
      let item = buttonItems[index]
      button.tag = index
      button.title = item.label
      button.image = item.image
      button.toolTip = item.toolTip
    }
  }

  private func previewMove(from source: Int, to target: Int) {
    guard buttons.indices.contains(source), buttons.indices.contains(target), source != target else {
      return
    }
    let button = buttons.remove(at: source)
    buttons.insert(button, at: target)
    let item = buttonItems.remove(at: source)
    buttonItems.insert(item, at: target)
    refreshButtonContents()
    updateSelection()
    needsLayout = true
    layoutSubtreeIfNeeded()
  }

  func refresh() {
    refreshButtonContents()
    updateSelection()
    needsLayout = true
  }

  override func layout() {
    super.layout()
    let usableWidth = max(1, bounds.width - horizontalPadding * 2)
    var x = horizontalPadding
    var y = verticalPadding
    for button in buttons {
      let titleWidth = (button.title as NSString).size(
        withAttributes: [.font: button.font ?? NSFont.systemFont(ofSize: 12)]
      ).width
      let imageWidth: CGFloat = button.image == nil ? 0 : 18
      let width = min(usableWidth, max(72, ceil(titleWidth + imageWidth + 24)))
      if x > horizontalPadding, x + width > bounds.width - horizontalPadding {
        x = horizontalPadding
        y += buttonHeight + spacing
      }
      button.frame = NSRect(x: x, y: y, width: width, height: buttonHeight)
      x += width + spacing
    }
    let height = y + buttonHeight + verticalPadding
    if abs(height - lastHeight) > 0.5 {
      lastHeight = height
      onHeightChange?(height)
    }
  }

  @objc private func selectTab(_ sender: NSButton) {
    onSelect?(sender.tag)
  }

  @objc private func toggleDetached(_ sender:NSMenuItem) {
    guard let item=sender.representedObject as? NSTabViewItem,
      let index=items.firstIndex(where: { $0 === item }) else { return }
    onToggleDetached?(index)
  }
  @objc private func openIndependent(_ sender: NSMenuItem) {
    guard let item = sender.representedObject as? NSTabViewItem,
      let index = items.firstIndex(where: { $0 === item }) else { return }
    onOpenIndependent?(index)
  }
  func menuWillOpen(_ menu:NSMenu) {
    guard let action=menu.items.first, let item=action.representedObject as? NSTabViewItem else { return }
    action.title = isDetached?(item) == true ? "放回主窗口" : "移动原页到独立窗口"
  }
  override func draggingEntered(_ sender:NSDraggingInfo) -> NSDragOperation {
    sender.draggingSource is DetachedPlatformTitleButton ? .move : []
  }
  override func performDragOperation(_ sender:NSDraggingInfo) -> Bool {
    onReceiveDetached?(sender) ?? false
  }

  @objc private func handleTabDrag(_ recognizer: NSPanGestureRecognizer) {
    guard !buttons.isEmpty else { return }
    switch recognizer.state {
    case .began:
      guard let source = buttonIndex(at: recognizer.location(in: self), nearest: false) else {
        return
      }
      dragStartIndex = source
      draggedIndex = source
      draggedButton = buttons[source]
      draggedButton?.alphaValue = 0.68
    case .changed:
      guard bounds.contains(recognizer.location(in:self)) else { return }
      guard let source = draggedIndex,
        let target = buttonIndex(at: recognizer.location(in: self), nearest: true),
        source != target
      else { return }
      previewMove(from: source, to: target)
      draggedIndex = target
    case .ended:
      if !bounds.insetBy(dx:-20,dy:-20).contains(recognizer.location(in:self)),
        let source=dragStartIndex, items.indices.contains(source) {
        let item=items[source]
        let point=NSEvent.mouseLocation
        finishTabDrag(commit:false)
        onDetach?(item,point)
        return
      }
      finishTabDrag(commit: true)
    case .cancelled, .failed:
      finishTabDrag(commit: false)
    default:
      break
    }
  }

  private func finishTabDrag(commit: Bool) {
    let source = dragStartIndex
    let target = draggedIndex
    draggedButton?.alphaValue = 1
    dragStartIndex = nil
    draggedIndex = nil
    draggedButton = nil

    if commit, let source, let target, source != target {
      onMove?(source, target)
    } else {
      synchronizeButtons()
    }
    onDragEnded?()
  }

  private func buttonIndex(at point: NSPoint, nearest: Bool) -> Int? {
    if let index = buttons.firstIndex(where: { $0.frame.contains(point) }) {
      return index
    }
    guard nearest, bounds.insetBy(dx: -80, dy: -60).contains(point) else { return nil }
    return buttons.indices.min { lhs, rhs in
      let left = buttons[lhs].frame
      let right = buttons[rhs].frame
      return hypot(point.x - left.midX, point.y - left.midY)
        < hypot(point.x - right.midX, point.y - right.midY)
    }
  }

  private func updateSelection() {
    let selectedItem = items.indices.contains(selectedIndex) ? items[selectedIndex] : nil
    for (index, button) in buttons.enumerated() {
      let selected = selectedItem != nil && buttonItems.indices.contains(index)
        && buttonItems[index] === selectedItem
      button.state = selected ? .on : .off
      button.contentTintColor = selected ? .controlAccentColor : .labelColor
    }
  }
}

private final class WorkspaceContainerController: NSViewController {
  let tabs: WorkspaceTabViewController
  let tabBar = WrappingTabBarView()
  private var tabBarHeight: NSLayoutConstraint?

  init(tabs: WorkspaceTabViewController) {
    self.tabs = tabs
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func loadView() {
    let root = NSView()
    tabBar.translatesAutoresizingMaskIntoConstraints = false
    tabs.view.translatesAutoresizingMaskIntoConstraints = false
    addChild(tabs)
    root.addSubview(tabBar)
    root.addSubview(tabs.view)
    let height = tabBar.heightAnchor.constraint(equalToConstant: 40)
    tabBarHeight = height
    NSLayoutConstraint.activate([
      tabBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      tabBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      tabBar.topAnchor.constraint(equalTo: root.topAnchor),
      height,
      tabs.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      tabs.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      tabs.view.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
      tabs.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
    ])
    tabBar.onHeightChange = { [weak self] value in
      self?.tabBarHeight?.constant = value
    }
    view = root
  }
}

private final class PersistentHighlightReadyHandler: NSObject, WKScriptMessageHandler {
  weak var owner: PlatformWorkspaceController?

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    guard message.frameInfo.isMainFrame, let webView = message.webView else { return }
    owner?.applyPersistentHighlights(to: webView)
  }
}

final class PlatformWorkspaceController: NSObject, NSToolbarDelegate, WKUIDelegate,
  NSSearchFieldDelegate
{
  let window: NSWindow
  var onAutoLoginSettings: ((PlatformAutoLoginTarget) -> Void)?
  var onSampleLimitSettings: (() -> Void)?
  var onPageAdded: ((PlatformPageDescriptor) -> Void)?
  var onPageUpdated: ((PlatformPageDescriptor) -> Void)?
  var onPageRemoved: ((String) -> Void)?
  var onPageOrderChanged: (([String]) -> Void)?
  var onSelectedPageChanged: ((String?) -> Void)?
  private var detachedWindows: [String:DetachedPlatformWindowController] = [:]
  private var independentWindows: [UUID: PlatformIndependentWindow] = [:]
  private let isLayoutTest: Bool

  private enum ToolbarIdentifier {
    static let pendingOrders = NSToolbarItem.Identifier("SMSMonitorPendingOrders")
    static let withdrawalReviewers = NSToolbarItem.Identifier("SMSMonitorWithdrawalReviewers")
    static let toolbar = NSToolbar.Identifier("SMSMonitorPlatformToolbar")
    static let back = NSToolbarItem.Identifier("SMSMonitorPlatformBack")
    static let forward = NSToolbarItem.Identifier("SMSMonitorPlatformForward")
    static let reload = NSToolbarItem.Identifier("SMSMonitorPlatformReload")
    static let clearCache = NSToolbarItem.Identifier("SMSMonitorPlatformClearCache")
    static let address = NSToolbarItem.Identifier("SMSMonitorPlatformAddress")
    static let find = NSToolbarItem.Identifier("SMSMonitorPlatformFind")
    static let persistentHighlight = NSToolbarItem.Identifier("SMSMonitorPersistentHighlight")
    static let autoLogin = NSToolbarItem.Identifier("SMSMonitorPlatformAutoLogin")
    static let sampleLimit = NSToolbarItem.Identifier("SMSMonitorPlatformSampleLimit")
    static let addPage = NSToolbarItem.Identifier("SMSMonitorPlatformAddPage")
    static let closePage = NSToolbarItem.Identifier("SMSMonitorPlatformClosePage")
    static let renamePage = NSToolbarItem.Identifier("SMSMonitorPlatformRenamePage")
  }

  private static let savedPagesKey = "SMSMonitorPlatformPages.v1"
  private static let savedLayoutKey = "SMSMonitorPlatformLayout.v2"
  private static let persistentHighlightKey = "SMSMonitorPersistentHighlight.v1"

  private let defaultInitialURL: URL
  private let orderCredentialStore: LocalCredentialStore
  private lazy var ordersController: PendingOrdersWindowController = {
    let controller = PendingOrdersWindowController()
    controller.sources = { [weak self] in self?.pageDescriptors() ?? [] }
    controller.expectedUsername = { [weak self] id in self?.orderCredentialStore.profile(for: id)?.username ?? "" }
    controller.allowsNPG = { page in
      page.displayName.lowercased() != "okbet" && PlatformRoutingPolicy.shouldUseNPGMonitoring(configurationID: page.credentialID, targetURL: page.startURL)
    }
    controller.openOrder = { [weak self] row in self?.openPendingOrder(row) }
    return controller
  }()
  private var orderNavigationID = UUID()
  private lazy var reviewersController: WithdrawalReviewersWindowController = {
    let controller = WithdrawalReviewersWindowController()
    controller.sources = { [weak self] in self?.pageDescriptors() ?? [] }
    controller.expectedUsername = { [weak self] id in self?.orderCredentialStore.profile(for: id)?.username ?? "" }
    controller.allowsNPG = { page in
      page.displayName.lowercased() != "okbet" && PlatformRoutingPolicy.shouldUseNPGMonitoring(configurationID: page.credentialID, targetURL: page.startURL)
    }
    controller.openReviewer = { [weak self] row in self?.openPendingOrder(row) }
    return controller
  }()
  private var sampleLimit: Int
  private let tabController = WorkspaceTabViewController()
  private lazy var workspaceContainer = WorkspaceContainerController(tabs: tabController)
  private var pages: [PlatformPageViewController] = []
  private var knownBuiltInIDs: Set<String> = []
  private var addressField: NSTextField?
  private var findField: NSSearchField?
  private var findResultLabel: NSTextField?
  private var findNavigationControl: NSSegmentedControl?
  private var findRequestGeneration = 0
  private let persistentHighlightHandler = PersistentHighlightReadyHandler()
  private var persistentHighlightSettings = PersistentHighlightSettings.defaults
  private var highlightConfiguredWebViews: Set<ObjectIdentifier> = []
  private var backItem: NSToolbarItem?
  private var forwardItem: NSToolbarItem?
  private var reloadItem: NSToolbarItem?
  private var sampleLimitItem: NSToolbarItem?
  private var autoLoginItem: NSToolbarItem?
  private var persistentHighlightItem: NSToolbarItem?
  private var closePageItem: NSToolbarItem?
  private var renamePageItem: NSToolbarItem?

  init(
    sampleLimit: Int,
    monitoredPages: [MonitoredPlatformPage],
    credentialStore: LocalCredentialStore,
    isLayoutTest: Bool = false
  ) {
    self.defaultInitialURL = monitoredPages.first?.configuration.targetURL
      ?? URL(string: "https://example.invalid/login")!
    self.orderCredentialStore = credentialStore
    self.isLayoutTest = isLayoutTest
    self.sampleLimit = SampleLimitPolicy.normalize(sampleLimit)
    self.window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1260, height: 800),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )

    super.init()

    persistentHighlightHandler.owner = self
    persistentHighlightSettings = Self.loadPersistentHighlightSettings()
    configureWindow()
    for (index, descriptor) in monitoredPages.enumerated() {
      let page = PlatformPageViewController(
        monitorID: descriptor.configuration.id,
        name: descriptor.configuration.displayName,
        startURL: descriptor.configuration.targetURL,
        webView: descriptor.webView
      )
      descriptor.webView.uiDelegate = self
      addPage(page, select: index == 0)
    }
    knownBuiltInIDs = Set(monitoredPages.map(\.configuration.id))
    if !isLayoutTest { restoreWorkspaceLayout() }
    updateWindowSubtitle()
    updateToolbar()
    applySelectedPagePerformanceMode()
  }

  func show(moduleID: String? = nil) {
    if let moduleID, let detached=detachedWindows[moduleID] {
      detached.window?.deminiaturize(nil)
      detached.window?.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps:true)
      applySelectedPagePerformanceMode()
      return
    }

    if let moduleID,
      let index = pages.firstIndex(where: { $0.credentialID == moduleID })
    {
      tabController.selectedTabViewItemIndex = index
    }
    if !window.isVisible {
      window.center()
    }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    updateToolbar()
  }

  func updateMonitorState(moduleID: String, state: AppMonitorState) {
    guard let page = pages.first(where: { $0.credentialID == moduleID }) else { return }
    guard let item = tabController.tabViewItems.first(where: { $0.viewController === page }) else {
      return
    }
    item.toolTip = "\(page.pageName) · \(Self.stateDescription(state))"
    item.image = NSImage(
      systemSymbolName: Self.stateSymbol(state),
      accessibilityDescription: Self.stateDescription(state)
    )
    syncWrappingTabBar()
  }

  func updateSampleLimit(_ value: Int) {
    sampleLimit = SampleLimitPolicy.normalize(value)
    sampleLimitItem?.toolTip = "设置全部后台的监控样本条数（当前 \(sampleLimit) 条）"
    updateWindowSubtitle()
  }

  func focusFind() {
    show(moduleID: nil)
    guard let findField else { return }
    window.makeFirstResponder(findField)
    findField.selectText(nil)
    findInSelectedPage(backwards: false, advance: false)
  }

  func stopAll() {
    ordersController.close()
    for page in pages {
      page.webView.stopLoading()
    }
    for copy in independentWindows.values { copy.stop() }
  }

  func pageDescriptors() -> [PlatformPageDescriptor] {
    pages.map(Self.descriptor)
  }

  func replaceWebView(
    credentialID: String,
    previous: WKWebView,
    replacement: WKWebView
  ) {
    guard let page = pages.first(where: { $0.credentialID == credentialID }),
      page.webView === previous
    else { return }
    replacement.uiDelegate = self
    highlightConfiguredWebViews.remove(ObjectIdentifier(previous))
    highlightConfiguredWebViews.insert(ObjectIdentifier(replacement))
    page.replaceWebView(replacement)
    if page === selectedPage {
      updateToolbar()
      findInSelectedPage(backwards: false, advance: false)
    }
  }

  func refreshMonitorCount() {
    updateWindowSubtitle()
  }

  private func configureWindow() {
    tabController.tabStyle = .unspecified
    tabController.canPropagateSelectedChildViewControllerTitle = false
    tabController.onSelectionChange = { [weak self] in
      self?.syncWrappingTabBar()
      self?.updateToolbar()
      self?.findInSelectedPage(backwards: false, advance: false)
      self?.applySelectedPagePerformanceMode()
    }
    tabController.onMoveTab = { [weak self] source, target in
      self?.movePage(from: source, to: target)
    }

    workspaceContainer.tabBar.onSelect = { [weak self] index in
      guard let self, self.pages.indices.contains(index) else { return }
      let id=self.pages[index].credentialID
      if self.detachedWindows[id] != nil { self.show(moduleID:id); return }
      self.tabController.selectedTabViewItemIndex=index
    }
    workspaceContainer.tabBar.onDetach = { [weak self] item,point in
      guard let self, let page=item.viewController as? PlatformPageViewController else { return }
      self.openIndependentWindow(for: page, at: point)
    }
    workspaceContainer.tabBar.onOpenIndependent = { [weak self] index in
      guard let self, self.visiblePageIndices.indices.contains(index) else { return }
      self.openIndependentWindow(for: self.pages[self.visiblePageIndices[index]])
    }
    workspaceContainer.tabBar.onToggleDetached = { [weak self] index in
      guard let self, self.pages.indices.contains(index) else { return }
      let page=self.pages[index]
      if self.detachedWindows[page.credentialID] != nil { _ = self.returnDetachedPage(page.credentialID) }
      else { _ = self.detachPage(page) }
    }
    workspaceContainer.tabBar.onReceiveDetached = { [weak self] info in
      guard let self, let source=info.draggingSource as? DetachedPlatformTitleButton,
        let value=info.draggingPasteboard.string(forType:DetachedPlatformTitleButton.pasteboardType) else { return false }
      return self.receiveDetachedDrop(source:source,value:value)
    }
    workspaceContainer.tabBar.isDetached = { [weak self] item in
      guard let page=item.viewController as? PlatformPageViewController else { return false }
      return self?.detachedWindows[page.credentialID] != nil
    }

    workspaceContainer.tabBar.onMove = { [weak self] source, target in
      self?.movePage(from: source, to: target)
    }
    workspaceContainer.tabBar.onDragEnded = { [weak self] in self?.syncWrappingTabBar() }
    window.contentViewController = workspaceContainer
    window.title = "后台工作台"
    updateWindowSubtitle()
    window.minSize = NSSize(width: 620, height: 520)
    window.isReleasedWhenClosed = false
    window.tabbingMode = .disallowed
    window.toolbarStyle = .unified
    window.setFrameAutosaveName("SMSMonitorPlatformWindow")

    let toolbar = NSToolbar(identifier: ToolbarIdentifier.toolbar)
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    toolbar.allowsUserCustomization = false
    toolbar.autosavesConfiguration = false
    window.toolbar = toolbar
  }

  private func syncWrappingTabBar() {
    guard !workspaceContainer.tabBar.isDragging else { return }
    for item in tabController.tabViewItems {
      if let page=item.viewController as? PlatformPageViewController {
        item.label=page.pageName + (detachedWindows[page.credentialID] == nil ? "" : " ↗")
      }
    }
    workspaceContainer.tabBar.items = tabController.tabViewItems
    workspaceContainer.tabBar.selectedIndex = max(0, tabController.selectedTabViewItemIndex)
    workspaceContainer.tabBar.refresh()
  }

  private func updateWindowSubtitle() {
    window.subtitle =
      "\(pages.count) 个后台 · 独立登录会话"
  }

  private static func loadPersistentHighlightSettings() -> PersistentHighlightSettings {
    guard let data = UserDefaults.standard.data(forKey: persistentHighlightKey),
      let value = try? JSONDecoder().decode(PersistentHighlightSettings.self, from: data)
    else { return .defaults }
    return value.normalized()
  }

  private func savePersistentHighlightSettings() {
    persistentHighlightSettings = persistentHighlightSettings.normalized()
    if let data = try? JSONEncoder().encode(persistentHighlightSettings) {
      UserDefaults.standard.set(data, forKey: Self.persistentHighlightKey)
    }
  }

  private func installPersistentHighlights(in webView: WKWebView) {
    let identifier = ObjectIdentifier(webView)
    guard highlightConfiguredWebViews.insert(identifier).inserted else { return }
    let content = webView.configuration.userContentController
    content.add(persistentHighlightHandler, name: "smsPersistentHighlightReady")
    if !PersistentHighlightScript.body.isEmpty {
      content.addUserScript(
        WKUserScript(
          source: PersistentHighlightScript.body,
          injectionTime: .atDocumentEnd,
          forMainFrameOnly: true
        )
      )
    }
    if webView.url != nil {
      applyPersistentHighlights(to: webView, installRuntime: true)
    }
  }

  fileprivate func applyPersistentHighlights(to webView: WKWebView) {
    applyPersistentHighlights(to: webView, installRuntime: false)
  }

  private func applyPersistentHighlights(to webView: WKWebView, installRuntime: Bool) {
    let runtime = installRuntime ? PersistentHighlightScript.body : ""
    webView.callAsyncJavaScript(
      "\(runtime)\nreturn globalThis.smsPersistentHighlighter?.configure(settings) ?? { supported: false, count: 0 };",
      arguments: ["settings": persistentHighlightSettings.javascriptValue],
      in: nil,
      in: .page
    ) { _ in }
  }

  private func applyPersistentHighlightsToAllPages() {
    for page in pages where page.webView.url != nil {
      applyPersistentHighlights(to: page.webView, installRuntime: true)
    }
  }

  private func restoreWorkspaceLayout() {
    if let data = UserDefaults.standard.data(forKey: Self.savedLayoutKey),
      let layout = try? JSONDecoder().decode(SavedWorkspaceLayout.self, from: data)
    {
      let fixedPages = Dictionary(
        uniqueKeysWithValues: pages.compactMap { page in
          page.monitorID.map { ($0, page) }
        }
      )
      var orderedPages: [PlatformPageViewController] = []
      for savedPage in layout.pages {
        if let monitorID = savedPage.monitorID, let page = fixedPages[monitorID] {
          page.pageName = savedPage.name
          page.title = savedPage.name
          orderedPages.append(page)
        } else if savedPage.monitorID == nil {
          let page = makeAdditionalPage(
            id: savedPage.id,
            name: savedPage.name,
            startURL: savedPage.startURL
          )
          orderedPages.append(page)
        }
      }
      let known = Set(layout.knownBuiltInIDs)
      knownBuiltInIDs.formUnion(known)
      orderedPages.append(
        contentsOf: pages.filter {
          guard let monitorID = $0.monitorID else { return false }
          return !known.contains(monitorID)
        }
      )
      pages = orderedPages
      rebuildTabs()
      saveWorkspaceLayout()
      return
    }

    restoreLegacyAdditionalPages()
    saveWorkspaceLayout()
  }

  private func restoreLegacyAdditionalPages() {
    guard
      let data = UserDefaults.standard.data(forKey: Self.savedPagesKey),
      let savedPages = try? JSONDecoder().decode([SavedPlatformPage].self, from: data)
    else {
      return
    }

    for savedPage in savedPages.prefix(12) {
      createAdditionalPage(
        id: savedPage.id,
        name: savedPage.name,
        startURL: savedPage.startURL,
        select: false,
        persist: false
      )
    }
  }

  private func addPage(_ page: PlatformPageViewController, select: Bool) {
    installPersistentHighlights(in: page.webView)
    page.onNavigationStateChange = { [weak self, weak page] in
      self?.updateToolbar()
      if let page { self?.updateDetachedPage(page) }
    }
    pages.append(page)

    let tabItem = NSTabViewItem(identifier: page.monitorID ?? page.id.uuidString)
    tabItem.viewController = page
    tabItem.label = page.pageName
    tabItem.toolTip = "\(page.pageName) · 等待连接"
    tabController.addTabViewItem(tabItem)

    if select {
      tabController.selectedTabViewItemIndex = pages.count - 1
    }
    syncWrappingTabBar()
  }

  private func rebuildTabs() {
    while let item = tabController.tabViewItems.last {
      tabController.removeTabViewItem(item)
    }
    for page in pages {
      attachTab(for: page)
    }
    if !pages.isEmpty {
      tabController.selectedTabViewItemIndex = 0
    }
    syncWrappingTabBar()
  }

  private func attachTab(for page: PlatformPageViewController) {
    installPersistentHighlights(in: page.webView)
    page.onNavigationStateChange = { [weak self, weak page] in
      self?.updateToolbar()
      if let page { self?.updateDetachedPage(page) }
    }
    let item = NSTabViewItem(identifier: page.monitorID ?? page.id.uuidString)
    item.viewController = page
    item.label = page.pageName
    item.toolTip = "\(page.pageName) · 等待连接"
    tabController.addTabViewItem(item)
  }

  private func makeAdditionalPage(id: UUID, name: String, startURL: URL)
    -> PlatformPageViewController
  {
    let configuration = WKWebViewConfiguration()
    if #available(macOS 14.0, *) {
      configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: id)
    } else {
      configuration.websiteDataStore = .nonPersistent()
    }
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    let webView = WKWebView(
      frame: NSRect(x: 0, y: 0, width: 1180, height: 720),
      configuration: configuration
    )
    webView.uiDelegate = self
    return PlatformPageViewController(id: id, name: name, startURL: startURL, webView: webView)
  }

  private func createAdditionalPage(
    id: UUID = UUID(),
    name: String,
    startURL: URL,
    select: Bool,
    persist: Bool = true
  ) {
    let page = makeAdditionalPage(id: id, name: name, startURL: startURL)
    addPage(page, select: select)
    if select { ensureSelectedPageLoaded() }
    onPageAdded?(Self.descriptor(page))

    if persist {
      saveWorkspaceLayout()
    }
    updateWindowSubtitle()
  }

  private var selectedPage: PlatformPageViewController? {
    let index = tabController.selectedTabViewItemIndex
    guard pages.indices.contains(index) else { return nil }
    return pages[index]
  }

  var selectedCredentialID: String? {
    selectedPage?.credentialID
  }

  var selectedPageDescriptor: PlatformPageDescriptor? {
    selectedPage.map(Self.descriptor)
  }

  private var movingPlatformIDs = Set<String>()

  var activeCredentialIDs: Set<String> {
    var ids=Set(detachedWindows.keys).union(movingPlatformIDs)
    if let page=selectedPage {
      ids.insert(page.credentialID)
    }
    return ids
  }

  private func isPagePresented(_ id:String) -> Bool { activeCredentialIDs.contains(id) }

  private func updateDetachedPage(_ page:PlatformPageViewController) {
    detachedWindows[page.credentialID]?.update(name:page.pageName,country:"")
  }

  private func receiveDetachedDrop(source:DetachedPlatformTitleButton,value:String) -> Bool {
    guard value == source.dragID,
      let id=detachedWindows.first(where:{ $0.value.titleButton === source })?.key else { return false }
    return returnDetachedPage(id)
  }

  private func openIndependentWindow(for page: PlatformPageViewController, at point: NSPoint? = nil) {
    guard let origin = PlatformWindowSession.origin(page.startURL) else { NSSound.beep(); return }
    let existing = independentWindows.values.filter { $0.credentialID == page.credentialID }
    let number = (existing.map(\.number).max() ?? 1) + 1
    let copy = PlatformIndependentWindow(source: page, country: country(for: page), number: number, uiDelegate: self)
    let id = copy.controller.controlID
    independentWindows[id] = copy
    copy.controller.onReturn = { [weak self] in self?.closeIndependentWindow(id) ?? false }
    let account = orderCredentialStore.profile(for: page.credentialID)?.username ?? ""
    copy.open(from: page.webView, expectedUser: account, origin: origin)
    if let panel = copy.controller.window { placeDetachedWindow(panel, at: point, activate: true) }
  }

  private func closeIndependentWindow(_ id: UUID) -> Bool {
    guard let copy = independentWindows[id], let panel = copy.controller.window,
      panel.attachedSheet == nil, !PlatformPageOperationActivity.isInUse(copy.page.webView) else {
      NSSound.beep()
      return false
    }
    independentWindows[id] = nil
    copy.stop()
    copy.controller.onReturn = nil
    panel.delegate = nil
    panel.close()
    return true
  }

  private func movePageSafely(_ page:PlatformPageViewController, perform:@escaping ()->Void) -> Bool {
    let id=page.credentialID, view=page.webView, token=UUID().uuidString
    guard !movingPlatformIDs.contains(id), !PlatformPageOperationActivity.isInUse(view),
      view.window?.attachedSheet == nil else { NSSound.beep(); return false }
    movingPlatformIDs.insert(id)
    applySelectedPagePerformanceMode()
    var finished=false
    var released=false
    let finish = { [weak self] in
      guard let self, !released else { return }
      released=true
      self.movingPlatformIDs.remove(id)
      self.applySelectedPagePerformanceMode()
    }
    DispatchQueue.main.asyncAfter(deadline:.now()+5) {
      guard !finished else { return }
      finished=true; finish()
    }
    view.callAsyncJavaScript(PlatformPagePresentationScript.capture,arguments:["token":token],in:nil,in:.page) { [weak self,weak page] _ in
      guard !finished else { return }
      finished=true
      guard let self, let page, self.pages.contains(where:{$0 === page}), page.webView === view,
        !PlatformPageOperationActivity.isInUse(view), view.window?.attachedSheet == nil else {
        view.callAsyncJavaScript(PlatformPagePresentationScript.discard,arguments:["token":token],in:nil,in:.page,completionHandler:nil)
        finish(); return
      }
      perform()
      view.callAsyncJavaScript(PlatformPagePresentationScript.restore,arguments:["token":token],in:nil,in:.page) { _ in finish() }
      // A terminated web process must not leave the tab permanently locked.
      DispatchQueue.main.asyncAfter(deadline:.now()+4) { finish() }
    }
    return true
  }

  @discardableResult private func detachPage(_ page:PlatformPageViewController,at point:NSPoint?=nil) -> Bool {
    guard pages.contains(where:{ $0 === page }) else { return false }
    if detachedWindows[page.credentialID] != nil { show(moduleID:page.credentialID); return true }
    guard !PlatformPageOperationActivity.isInUse(page.webView), page.webView.window?.attachedSheet == nil else {
      NSSound.beep(); return false
    }
    guard detachedWindows.count + movingPlatformIDs.filter({detachedWindows[$0] == nil}).count < 3 else {
      let alert=NSAlert(); alert.messageText="最多同时打开 3 个独立平台窗口"
      alert.informativeText="请先将一个平台放回主窗口。"
      alert.beginSheetModal(for:window)
      return false
    }
    return movePageSafely(page) { [weak self,weak page] in
      guard let self, let page else { return }
      self.performDetachPage(page,at:point)
    }
  }

  private func performDetachPage(_ page:PlatformPageViewController,at point:NSPoint?) {
    let detached=DetachedPlatformWindowController(name:page.pageName,country:"")
    let id=page.credentialID
    detached.webView = { [weak page] in page?.webView }
    detached.onReturn = { [weak self] in self?.returnDetachedPage(id) ?? false }
    detachedWindows[id]=detached
    page.onShowDetached = { [weak self] in self?.show(moduleID:id) }
    // Keep the same WKWebView, its JavaScript heap, form values, history and data store.
    page.moveWebView(to:detached.contentHost)
    if selectedPage === page,
      let next=pages.indices.first(where:{ detachedWindows[pages[$0].credentialID] == nil }) {
      tabController.selectedTabViewItemIndex=next
    }
    applySelectedPagePerformanceMode()
    if !isLayoutTest, page.webView.url == nil, !page.webView.isLoading { page.webView.load(URLRequest(url:page.startURL)) }
    updateDetachedPage(page)
    syncWrappingTabBar(); updateToolbar()
    if let panel = detached.window { placeDetachedWindow(panel, at: point, activate: true) }
  }

  private func placeDetachedWindow(_ panel: NSWindow, at point: NSPoint?, activate: Bool) {
    if let point, let screen=NSScreen.screens.first(where:{ $0.frame.contains(point) }) {
      var frame=panel.frame; let visible=screen.visibleFrame
      frame.size.width=min(frame.width,visible.width); frame.size.height=min(frame.height,visible.height)
      frame.origin.x=max(visible.minX,min(point.x-180,visible.maxX-frame.width))
      frame.origin.y=max(visible.minY,min(point.y-frame.height+24,visible.maxY-frame.height))
      panel.setFrame(frame,display:false)
    } else { panel.center() }
    if !isCountryTest {
      if activate { panel.makeKeyAndOrderFront(nil) }
      else { panel.order(.below, relativeTo:window.windowNumber) }
    }
  }


  @discardableResult private func returnDetachedPage(_ id:String) -> Bool {
    guard let detached=detachedWindows[id], let page=pages.first(where:{ $0.credentialID == id }) else { return false }
    guard !PlatformPageOperationActivity.isInUse(page.webView), detached.window?.attachedSheet == nil else {
      NSSound.beep(); return false
    }
    return movePageSafely(page) { [weak self,weak page] in
      guard let self, let page else { return }
      self.performReturnPage(page,detached:detached,id:id)
    }
  }

  private func performReturnPage(_ page:PlatformPageViewController,detached:DetachedPlatformWindowController,id:String) {
    guard let index=pages.firstIndex(where:{$0 === page}) else { return }
    // Lay out the destination before moving WebKit; a zero-size hidden tab can reset scroll.
    tabController.selectedTabViewItemIndex=index
    syncWrappingTabBar()
    window.contentView?.layoutSubtreeIfNeeded()
    page.moveWebView(to:nil)
    page.onShowDetached=nil
    detached.onReturn=nil
    detached.window?.delegate=nil
    detached.window?.close()
    detachedWindows[id]=nil
    syncWrappingTabBar(); updateToolbar(); applySelectedPagePerformanceMode()
    if !isLayoutTest { window.makeKeyAndOrderFront(nil) }
  }

  private func applySelectedPagePerformanceMode() {
    guard !isLayoutTest else { return }
    ensureSelectedPageLoaded()
    let activeID = selectedPage?.credentialID
    for page in pages {
      page.setPerformanceActive(page.credentialID == activeID)
    }
    onSelectedPageChanged?(activeID)
  }

  private func ensureSelectedPageLoaded() {
    guard let page = selectedPage, page.webView.url == nil, !page.webView.isLoading else {
      return
    }
    page.webView.load(URLRequest(url: page.startURL))
  }

  private func updateToolbar() {
    guard let page = selectedPage else {
      closePageItem?.isEnabled = false
      renamePageItem?.isEnabled = false
      autoLoginItem?.isEnabled = false
      return
    }
    addressField?.stringValue = page.webView.url?.absoluteString ?? page.startURL.absoluteString
    backItem?.isEnabled = page.webView.canGoBack
    forwardItem?.isEnabled = page.webView.canGoForward
    closePageItem?.isEnabled = true
    renamePageItem?.isEnabled = true
    autoLoginItem?.isEnabled = true

    let isLoading = page.webView.isLoading
    reloadItem?.image = NSImage(
      systemSymbolName: isLoading ? "xmark" : "arrow.clockwise",
      accessibilityDescription: isLoading ? "停止加载" : "刷新"
    )
    reloadItem?.toolTip = isLoading ? "停止加载" : "刷新当前页面"
  }

  private func saveWorkspaceLayout() {
    let savedPages = pages.map {
      SavedPlatformPage(
        id: $0.id,
        monitorID: $0.monitorID,
        name: $0.pageName,
        startURL: $0.startURL
      )
    }
    let layout = SavedWorkspaceLayout(
      pages: savedPages,
      knownBuiltInIDs: knownBuiltInIDs.sorted()
    )
    guard let data = try? JSONEncoder().encode(layout) else { return }
    UserDefaults.standard.set(data, forKey: Self.savedLayoutKey)
  }

  private static func normalizedURL(from value: String) -> URL? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
    guard
      let components = URLComponents(string: candidate),
      let scheme = components.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      let host = components.host,
      !host.isEmpty
    else {
      return nil
    }
    return components.url
  }

  private static func stateDescription(_ state: AppMonitorState) -> String {
    switch state {
    case .browserOnly:
      return "已登录，仅浏览"
    case .disabled:
      return "后台页面"
    case .starting:
      return "等待连接"
    case .scanning:
      return "正在连接"
    case .healthy:
      return "已连接"
    case .alert:
      return "已连接"
    case .authenticationRequired:
      return "需要登录"
    case .error:
      return "连接异常"
    }
  }

  private static func stateSymbol(_ state: AppMonitorState) -> String {
    switch state {
    case .browserOnly:
      return "globe"
    case .disabled:
      return "pause.circle"
    case .starting:
      return "clock"
    case .scanning:
      return "arrow.triangle.2.circlepath"
    case .healthy:
      return "checkmark.circle"
    case .alert:
      return "exclamationmark.triangle"
    case .authenticationRequired:
      return "lock"
    case .error:
      return "wifi.exclamationmark"
    }
  }

  @objc private func goBack() {
    selectedPage?.webView.goBack()
  }

  @objc private func showPendingOrders() { ordersController.present() }
  @objc private func showWithdrawalReviewers() { reviewersController.present() }

  private func finishOrderNavigation(_ row: PendingOrderRow, message: String) {
    if row.isReviewQuery { reviewersController.finishNavigation(message: message) }
    else { ordersController.finishNavigation(message: message) }
  }

  private func openPendingOrder(_ row: PendingOrderRow) {
    if row.isReviewQuery && row.contextID.isEmpty {
      let navigationID = UUID(); orderNavigationID = navigationID
      show(moduleID: row.platformID)
      preparePlatformReviews(row, navigationID: navigationID, deadline: Date().addingTimeInterval(90),
        expectedAccount: orderCredentialStore.profile(for: row.platformID)?.username ?? "")
      return
    }
    guard let page = pages.first(where: { $0.credentialID == row.platformID }),
      let currentURL = page.webView.url, currentURL.host == page.startURL.host,
      currentURL.scheme == page.startURL.scheme else {
      finishOrderNavigation(row, message: "原平台页面已变化，请重新获取")
      return
    }
    let view = page.webView
    let expected = orderCredentialStore.profile(for: row.platformID)?.username ?? ""
    let args: [String: Any] = ["expectedUsername": expected, "allowNPG": row.family == "NPG", "contextID": row.contextID,
      "reviewerQuery": row.isReviewQuery, "requiredNPGPermission": row.usesNPGAudit ? "WITHDRAW_AUDIT_RECORD_LIST" : "WITHDRAW_RECORD_LIST"]
    let navigationID = UUID(); orderNavigationID = navigationID
    view.callAsyncJavaScript(PendingOrdersScript.validate, arguments: args, in: nil, in: .page) { [weak self, weak page] result in
      DispatchQueue.main.async {
        guard let self, let page, self.orderNavigationID == navigationID, page.webView === view else { return }
        let payload = (try? result.get()) as? [String: Any]
        guard let context = payload, context["kind"] as? String == "ok" else {
          self.finishOrderNavigation(row, message: payload?["message"] as? String ?? "会话已变化，请重新获取")
          return
        }
        var components = URLComponents(url: currentURL, resolvingAgainstBaseURL: false)!
        components.path = row.family == "TC" ? "/20008" : row.usesNPGAudit ? "/withdraw-audit-record-list" : "/withdraw-record-list"
        components.query = nil
        guard let destination = components.url else { return }
        self.show(moduleID: row.platformID)
        self.routePendingOrder(row, context: context, view: view, destination: destination,
          navigationID: navigationID, deadline: Date().addingTimeInterval(35))
      }
    }
  }

  private func preparePlatformReviews(_ row: PendingOrderRow, navigationID: UUID, deadline: Date, expectedAccount: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      guard let self, self.orderNavigationID == navigationID else { return }
      guard let page = self.pages.first(where: { $0.credentialID == row.platformID }),
        self.selectedCredentialID == row.platformID, Date() < deadline,
        (self.orderCredentialStore.profile(for: row.platformID)?.username ?? "") == expectedAccount else {
        self.finishOrderNavigation(row, message: "平台加载中断或超时，请打开对应平台后重试"); return
      }
      let view = page.webView
      if view.isLoading || view.url == nil {
        self.preparePlatformReviews(row, navigationID: navigationID, deadline: deadline, expectedAccount: expectedAccount); return
      }
      guard view.url?.host == page.startURL.host, view.url?.scheme == page.startURL.scheme else {
        self.finishOrderNavigation(row, message: "平台地址已变化，未自动搜索"); return
      }
      let args: [String: Any] = ["expectedUsername": self.orderCredentialStore.profile(for: row.platformID)?.username ?? "",
        "allowNPG": page.pageName.lowercased() != "okbet" && PlatformRoutingPolicy.shouldUseNPGMonitoring(configurationID: row.platformID, targetURL: page.startURL),
        "requiredNPGPermission": "WITHDRAW_AUDIT_RECORD_LIST", "requestID": navigationID.uuidString,
        "startDate": row.startDate, "endDate": row.endDate]
      view.callAsyncJavaScript(WithdrawalReviewersScript.navigationContext, arguments: args, in: nil, in: .page) { [weak self, weak page] result in
        DispatchQueue.main.async {
          guard let self, let page, self.orderNavigationID == navigationID else { return }
          guard self.selectedCredentialID == row.platformID else {
            self.finishOrderNavigation(row, message: "平台已切换，停止搜索"); return
          }
          if page.webView !== view || view.isLoading {
            self.preparePlatformReviews(row, navigationID: navigationID, deadline: deadline, expectedAccount: expectedAccount); return
          }
          let payload = (try? result.get()) as? [String: Any]
          guard payload?["kind"] as? String == "ok", let family = payload?["family"] as? String else {
            let message = payload?["message"] as? String ?? "页面尚未加载"
            if ["页面尚未加载", "页面验证", "未就绪"].contains(where: { message.contains($0) }) {
              self.preparePlatformReviews(row, navigationID: navigationID, deadline: deadline, expectedAccount: expectedAccount); return
            }
            self.finishOrderNavigation(row, message: payload?["message"] as? String ?? "平台尚未就绪，请完成登录后重试"); return
          }
          self.openPendingOrder(PendingOrderRow(platformID: row.platformID, platform: row.platform, orderID: row.orderID, status: "",
            contextID: navigationID.uuidString, family: family, startDate: row.startDate, endDate: row.endDate,
            reviewerName: row.reviewerName, allReviewers: row.allReviewers))
        }
      }
    }
  }

  private func pendingOrderArguments(_ row: PendingOrderRow, context: [String: Any]) -> [String: Any] {
    ["expectedUsername": orderCredentialStore.profile(for: row.platformID)?.username ?? "",
      "allowNPG": row.family == "NPG", "family": row.family, "username": context["username"] ?? "",
      "country": context["country"] ?? "", "merchant": context["merchant"] ?? "", "orderID": row.orderID, "contextID": row.contextID,
      "reviewerQuery": row.isReviewQuery, "allReviewers": row.allReviewers,
      "requiredNPGPermission": row.usesNPGAudit ? "WITHDRAW_AUDIT_RECORD_LIST" : "WITHDRAW_RECORD_LIST",
      "startDate": row.startDate, "endDate": row.endDate, "orderStatus": row.status, "origin": context["origin"] ?? ""]
  }

  private func routePendingOrder(_ row: PendingOrderRow, context: [String: Any], view: WKWebView,
    destination: URL, navigationID: UUID, deadline: Date, routeIssued: Bool = false, fallbackUsed: Bool = false)
  {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak view] in
      guard let self, let view, self.orderNavigationID == navigationID else { return }
      guard self.selectedCredentialID == row.platformID,
        self.pages.contains(where: { $0.credentialID == row.platformID && $0.webView === view }), Date() < deadline else {
        self.finishOrderNavigation(row, message: "跳转中断或超时，请检查原平台后重试")
        return
      }
      if view.isLoading {
        self.routePendingOrder(row, context: context, view: view, destination: destination,
          navigationID: navigationID, deadline: deadline, routeIssued: routeIssued, fallbackUsed: fallbackUsed)
        return
      }
      var args = self.pendingOrderArguments(row, context: context); args["routeIssued"] = routeIssued
      view.callAsyncJavaScript(PendingOrderNavigationScript.route, arguments: args, in: nil, in: .page) { [weak self] result in
        DispatchQueue.main.async {
          guard let self, self.orderNavigationID == navigationID else { return }
          let payload = (try? result.get()) as? [String: Any]
          switch payload?["kind"] as? String {
          case "ready":
            self.searchPendingOrder(row, context: context, view: view, navigationID: navigationID, deadline: deadline)
          case "routed", "waiting":
            self.routePendingOrder(row, context: context, view: view, destination: destination,
              navigationID: navigationID, deadline: deadline, routeIssued: true, fallbackUsed: fallbackUsed)
          case "reload" where !fallbackUsed:
            view.load(URLRequest(url: destination))
            self.routePendingOrder(row, context: context, view: view, destination: destination,
              navigationID: navigationID, deadline: deadline, routeIssued: true, fallbackUsed: true)
          default:
            self.finishOrderNavigation(row, message: payload?["message"] as? String ?? "页面尚未就绪，请稍后重试")
          }
        }
      }
    }
  }

  private func searchPendingOrder(_ row: PendingOrderRow, context: [String: Any], view: WKWebView,
    navigationID: UUID, deadline: Date)
  {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak view] in
      guard let self, let view, self.orderNavigationID == navigationID else { return }
      guard self.selectedCredentialID == row.platformID,
        self.pages.contains(where: { $0.credentialID == row.platformID && $0.webView === view }), Date() < deadline else {
        self.finishOrderNavigation(row, message: "跳转中断或超时，请检查原平台后重试")
        return
      }
      if view.isLoading {
        self.searchPendingOrder(row, context: context, view: view, navigationID: navigationID, deadline: deadline)
        return
      }
      let args = self.pendingOrderArguments(row, context: context)
      view.callAsyncJavaScript(PendingOrderNavigationScript.body, arguments: args, in: nil, in: .page) { [weak self] result in
        DispatchQueue.main.async {
          guard let self, self.orderNavigationID == navigationID else { return }
          let payload = (try? result.get()) as? [String: Any]
          if payload?["kind"] as? String == "waiting" {
            self.searchPendingOrder(row, context: context, view: view, navigationID: navigationID, deadline: deadline)
          } else {
            if row.isReviewQuery, payload?["kind"] as? String == "ok", let count = payload?["total"] as? Int,
              let page = self.pages.first(where: { $0.credentialID == row.platformID && $0.webView === view }),
              self.selectedCredentialID == row.platformID {
              self.reviewersController.applyNavigationTotal(row, count: count, account: args["expectedUsername"] as? String ?? "", sourceURL: page.startURL)
            }
            self.finishOrderNavigation(row, message: payload?["kind"] as? String == "ok"
              ? row.allReviewers ? "已在 \(row.platform) 查询今天的记录（不限审核人员）"
                : row.reviewerName.map { "已在 \(row.platform) 查询 \($0) 的提现订单" } ?? "已在 \(row.platform) 搜索订单 \(row.orderID)"
              : payload?["message"] as? String ?? "未能自动搜索，请在原平台检查")
          }
        }
      }
    }
  }

  @objc private func goForward() {
    selectedPage?.webView.goForward()
  }

  @objc private func reloadOrStop() {
    guard let webView = selectedPage?.webView else { return }
    if webView.isLoading {
      webView.stopLoading()
    } else {
      webView.reload()
    }
    updateToolbar()
  }

  @objc private func clearBrowserCache() {
    let cacheTypes: Set<String> = [
      WKWebsiteDataTypeDiskCache,
      WKWebsiteDataTypeMemoryCache,
      WKWebsiteDataTypeOfflineWebApplicationCache,
      WKWebsiteDataTypeServiceWorkerRegistrations,
    ]
    var storesByIdentifier: [ObjectIdentifier: WKWebsiteDataStore] = [:]
    for page in pages {
      let store = page.webView.configuration.websiteDataStore
      storesByIdentifier[ObjectIdentifier(store)] = store
    }
    let group = DispatchGroup()
    for store in storesByIdentifier.values {
      group.enter()
      store.removeData(ofTypes: cacheTypes, modifiedSince: .distantPast) {
        group.leave()
      }
    }
    window.subtitle = "正在清除网页缓存..."
    group.notify(queue: .main) { [weak self] in
      guard let self else { return }
      for page in self.pages {
        page.webView.reloadFromOrigin()
      }
      self.window.subtitle = "网页缓存已清除，正在从源站重新加载"
      DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
        self?.updateWindowSubtitle()
      }
    }
  }

  @objc private func configureAutoLogin() {
    guard let page = selectedPage else { return }
    onAutoLoginSettings?(
      PlatformAutoLoginTarget(
        credentialID: page.credentialID,
        displayName: page.pageName,
        monitorID: page.monitorID
      )
    )
  }

  @objc private func configurePersistentHighlights() {
    let settings = persistentHighlightSettings.normalized()
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "自动高亮关键词"
    alert.informativeText = "保存后会应用到全部后台页面，网页刷新和内容更新后仍会自动高亮。"
    alert.addButton(withTitle: "保存")
    alert.addButton(withTitle: "取消")

    let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 272))
    let enabled = NSButton(checkboxWithTitle: "启用自动高亮", target: nil, action: nil)
    enabled.frame = NSRect(x: 0, y: 242, width: 180, height: 22)
    enabled.state = settings.enabled ? .on : .off

    let wordsLabel = NSTextField(labelWithString: "关键词（每行一个，最多 200 个）")
    wordsLabel.frame = NSRect(x: 0, y: 212, width: 300, height: 20)

    let scrollView = NSScrollView(frame: NSRect(x: 0, y: 62, width: 440, height: 146))
    scrollView.hasVerticalScroller = true
    scrollView.borderType = .bezelBorder
    let words = NSTextView(frame: scrollView.contentView.bounds)
    words.font = .systemFont(ofSize: 13)
    words.isRichText = false
    words.isAutomaticQuoteSubstitutionEnabled = false
    words.isAutomaticDashSubstitutionEnabled = false
    words.string = settings.terms.joined(separator: "\n")
    words.setAccessibilityLabel("自动高亮关键词，每行一个")
    scrollView.documentView = words

    let wholeWords = NSButton(checkboxWithTitle: "仅匹配完整单词或词组", target: nil, action: nil)
    wholeWords.frame = NSRect(x: 0, y: 29, width: 220, height: 22)
    wholeWords.state = settings.wholeWords ? .on : .off

    let colorLabel = NSTextField(labelWithString: "高亮颜色")
    colorLabel.frame = NSRect(x: 278, y: 29, width: 72, height: 20)
    colorLabel.alignment = .right
    let colorWell = NSColorWell(frame: NSRect(x: 360, y: 25, width: 80, height: 28))
    colorWell.color = Self.color(fromHex: settings.color)
    colorWell.setAccessibilityLabel("高亮颜色")

    let notice = NSTextField(labelWithString: "不区分大小写；输入框、脚本和隐藏内容不会被高亮。")
    notice.frame = NSRect(x: 0, y: 0, width: 440, height: 18)
    notice.font = .systemFont(ofSize: 11.5)
    notice.textColor = .secondaryLabelColor

    for view in [enabled, wordsLabel, scrollView, wholeWords, colorLabel, colorWell, notice] {
      accessory.addSubview(view)
    }
    alert.accessoryView = accessory

    alert.beginSheetModal(for: window) { [weak self] response in
      guard response == .alertFirstButtonReturn, let self else { return }
      self.persistentHighlightSettings = PersistentHighlightSettings(
        enabled: enabled.state == .on,
        terms: words.string.components(separatedBy: .newlines),
        color: Self.hexString(from: colorWell.color),
        wholeWords: wholeWords.state == .on
      ).normalized()
      self.savePersistentHighlightSettings()
      self.applyPersistentHighlightsToAllPages()
      self.updatePersistentHighlightToolTip()
    }
  }

  private func updatePersistentHighlightToolTip() {
    let settings = persistentHighlightSettings.normalized()
    persistentHighlightItem?.toolTip = settings.enabled && !settings.terms.isEmpty
      ? "自动高亮已开启（\(settings.terms.count) 个关键词）"
      : "设置网页自动高亮关键词"
  }

  private static func color(fromHex value: String) -> NSColor {
    let text = value.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    guard text.count == 6, let number = Int(text, radix: 16) else {
      return NSColor(red: 1, green: 241 / 255, blue: 118 / 255, alpha: 1)
    }
    return NSColor(
      red: CGFloat((number >> 16) & 255) / 255,
      green: CGFloat((number >> 8) & 255) / 255,
      blue: CGFloat(number & 255) / 255,
      alpha: 1
    )
  }

  private static func hexString(from color: NSColor) -> String {
    guard let rgb = color.usingColorSpace(.sRGB) else {
      return PersistentHighlightSettings.defaultColor
    }
    return String(
      format: "#%02x%02x%02x",
      Int(round(rgb.redComponent * 255)),
      Int(round(rgb.greenComponent * 255)),
      Int(round(rgb.blueComponent * 255))
    )
  }

  @objc private func configureSampleLimit() {
    onSampleLimitSettings?()
  }

  @objc private func navigateFindResult(_ sender: NSSegmentedControl) {
    findInSelectedPage(backwards: sender.selectedSegment == 0, advance: true)
  }

  private func findInSelectedPage(backwards: Bool, advance: Bool) {
    guard let webView = selectedPage?.webView, let findField else { return }
    let query = findField.stringValue
    findRequestGeneration += 1
    let generation = findRequestGeneration
    findNavigationControl?.isEnabled = !query.isEmpty
    guard !query.isEmpty else {
      findField.textColor = .labelColor
      findField.toolTip = "查找当前后台网页内容"
      findResultLabel?.stringValue = ""
      webView.callAsyncJavaScript(
        PageFindScript.body,
        arguments: ["query": "", "backwards": false, "advance": false],
        in: nil,
        in: .page
      ) { _ in }
      webView.find("", configuration: WKFindConfiguration()) { _ in }
      return
    }

    webView.callAsyncJavaScript(
      PageFindScript.body,
      arguments: ["query": query, "backwards": backwards, "advance": advance],
      in: nil,
      in: .page
    ) { [weak self, weak webView] result in
      guard let self, let webView, webView === self.selectedPage?.webView else { return }
      guard generation == self.findRequestGeneration, query == self.findField?.stringValue else {
        return
      }
      guard case .success(let value) = result,
        let payload = value as? [String: Any], payload["supported"] as? Bool == true
      else {
        self.findUsingWebKit(query, backwards: backwards, in: webView)
        return
      }
      let count = (payload["count"] as? NSNumber)?.intValue ?? 0
      let active = (payload["active"] as? NSNumber)?.intValue ?? 0
      self.updateFindStatus(active: active, count: count)
    }
  }

  private func findUsingWebKit(_ query: String, backwards: Bool, in webView: WKWebView) {
    let configuration = WKFindConfiguration()
    configuration.backwards = backwards
    configuration.caseSensitive = false
    configuration.wraps = true
    webView.find(query, configuration: configuration) { [weak self, weak webView] result in
      guard let self, let webView, webView === self.selectedPage?.webView else { return }
      guard query == self.findField?.stringValue else { return }
      self.findResultLabel?.stringValue = result.matchFound ? "1/?" : "0/0"
      self.findField?.textColor = result.matchFound ? .labelColor : .systemRed
      self.findField?.toolTip = result.matchFound ? "已找到匹配项" : "当前网页中未找到"
      self.findNavigationControl?.isEnabled = result.matchFound
    }
  }

  private func updateFindStatus(active: Int, count: Int) {
    let found = count > 0
    findResultLabel?.stringValue = "\(active)/\(count)"
    findField?.textColor = found ? .labelColor : .systemRed
    findField?.toolTip = found ? "已高亮全部 \(count) 个匹配项" : "当前网页中未找到"
    findNavigationControl?.isEnabled = found
  }

  func controlTextDidChange(_ notification: Notification) {
    guard let field = notification.object as? NSSearchField, field === findField else { return }
    findInSelectedPage(backwards: false, advance: false)
  }

  func control(
    _ control: NSControl,
    textView: NSTextView,
    doCommandBy commandSelector: Selector
  ) -> Bool {
    guard control === findField else { return false }
    if commandSelector == #selector(NSResponder.insertNewline(_:)) {
      let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
      findInSelectedPage(backwards: backwards, advance: true)
      return true
    }
    if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
      findField?.stringValue = ""
      findInSelectedPage(backwards: false, advance: false)
      selectedPage?.webView.window?.makeFirstResponder(selectedPage?.webView)
      return true
    }
    return false
  }

  @objc private func navigateFromAddressField(_ sender: NSTextField) {
    guard let page = selectedPage else { return }
    guard let url = Self.normalizedURL(from: sender.stringValue) else {
      sender.stringValue = page.webView.url?.absoluteString ?? page.startURL.absoluteString
      showInvalidAddressAlert()
      return
    }

    if !page.isBuiltIn {
      page.startURL = url
      saveWorkspaceLayout()
      onPageUpdated?(Self.descriptor(page))
    }
    page.webView.load(URLRequest(url: url))
  }

  @objc private func addNewPage() {
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "新增后台页面"
    alert.informativeText = "新页面使用独立登录会话。"
    alert.addButton(withTitle: "创建页面")
    alert.addButton(withTitle: "取消")

    let accessoryView = NSView(frame: NSRect(x: 0, y: 0, width: 430, height: 82))
    let nameLabel = NSTextField(labelWithString: "页面名称")
    nameLabel.frame = NSRect(x: 0, y: 53, width: 76, height: 20)
    nameLabel.alignment = .right

    let customPageCount = pages.count(where: { !$0.isBuiltIn })
    let nameField = NSTextField(frame: NSRect(x: 88, y: 49, width: 342, height: 26))
    nameField.stringValue = "后台账号 \(customPageCount + 1)"
    nameField.placeholderString = "例如：代理 A"
    nameField.setAccessibilityLabel("页面名称")

    let addressLabel = NSTextField(labelWithString: "后台地址")
    addressLabel.frame = NSRect(x: 0, y: 13, width: 76, height: 20)
    addressLabel.alignment = .right

    let addressField = NSTextField(frame: NSRect(x: 88, y: 9, width: 342, height: 26))
    addressField.stringValue = defaultInitialURL.absoluteString
    addressField.placeholderString = "https://example.com/login"
    addressField.setAccessibilityLabel("后台地址")

    accessoryView.addSubview(nameLabel)
    accessoryView.addSubview(nameField)
    accessoryView.addSubview(addressLabel)
    accessoryView.addSubview(addressField)
    alert.accessoryView = accessoryView

    alert.beginSheetModal(for: window) { [weak self] response in
      guard response == .alertFirstButtonReturn, let self else { return }
      guard let url = Self.normalizedURL(from: addressField.stringValue) else {
        self.showInvalidAddressAlert()
        return
      }
      let trimmedName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      let name = trimmedName.isEmpty ? "后台账号 \(customPageCount + 1)" : trimmedName
      self.createAdditionalPage(name: name, startURL: url, select: true)
    }
  }

  @objc private func closeCurrentPage() {
    guard let page = selectedPage else { return }
    guard let item = tabController.tabViewItems.first(where: { $0.viewController === page }) else {
      return
    }

    let credentialID = page.credentialID
    if detachedWindows[credentialID] != nil { _ = returnDetachedPage(credentialID); return }
    onPageRemoved?(credentialID)
    page.webView.stopLoading()
    page.webView.configuration.userContentController.removeScriptMessageHandler(
      forName: "smsPersistentHighlightReady"
    )
    highlightConfiguredWebViews.remove(ObjectIdentifier(page.webView))
    tabController.removeTabViewItem(item)
    pages.removeAll { $0 === page }
    saveWorkspaceLayout()
    onPageOrderChanged?(pages.map(\.credentialID))
    updateToolbar()
    updateWindowSubtitle()
    syncWrappingTabBar()
  }

  @objc private func renameCurrentPage() {
    guard let page = selectedPage else { return }
    let alert = NSAlert()
    alert.messageText = "修改页面名称"
    alert.addButton(withTitle: "保存")
    alert.addButton(withTitle: "取消")
    let field = NSTextField(string: page.pageName)
    field.frame = NSRect(x: 0, y: 0, width: 320, height: 26)
    alert.accessoryView = field
    alert.beginSheetModal(for: window) { [weak self] response in
      guard response == .alertFirstButtonReturn, let self else { return }
      let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !name.isEmpty else { return }
      page.pageName = name
      self.updateDetachedPage(page)
      if let item = self.tabController.tabViewItems.first(where: { $0.viewController === page }) {
        item.label = name
        item.toolTip = name
      }
      self.saveWorkspaceLayout()
      self.onPageUpdated?(Self.descriptor(page))
      self.updateToolbar()
      self.syncWrappingTabBar()
    }
  }

  private func showInvalidAddressAlert() {
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = "后台地址无效"
    alert.informativeText = "请输入完整的 http 或 https 地址。"
    alert.addButton(withTitle: "知道了")
    alert.beginSheetModal(for: window)
  }

  private func toolbarButton(
    identifier: NSToolbarItem.Identifier,
    label: String,
    symbol: String,
    toolTip: String,
    action: Selector
  ) -> NSToolbarItem {
    let item = NSToolbarItem(itemIdentifier: identifier)
    item.label = label
    item.paletteLabel = label
    item.toolTip = toolTip
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    item.target = self
    item.action = action
    return item
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [
      ToolbarIdentifier.pendingOrders,
      ToolbarIdentifier.withdrawalReviewers,
      ToolbarIdentifier.back,
      ToolbarIdentifier.forward,
      ToolbarIdentifier.reload,
      ToolbarIdentifier.clearCache,
      .flexibleSpace,
      ToolbarIdentifier.address,
      ToolbarIdentifier.find,
      ToolbarIdentifier.persistentHighlight,
      ToolbarIdentifier.autoLogin,
      ToolbarIdentifier.addPage,
      ToolbarIdentifier.closePage,
      ToolbarIdentifier.renamePage,
    ]
  }

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [
      ToolbarIdentifier.pendingOrders,
      ToolbarIdentifier.withdrawalReviewers,
      ToolbarIdentifier.back,
      ToolbarIdentifier.forward,
      ToolbarIdentifier.reload,
      ToolbarIdentifier.clearCache,
      ToolbarIdentifier.address,
      .flexibleSpace,
      ToolbarIdentifier.find,
      ToolbarIdentifier.persistentHighlight,
      ToolbarIdentifier.autoLogin,
      ToolbarIdentifier.addPage,
      ToolbarIdentifier.closePage,
      ToolbarIdentifier.renamePage,
    ]
  }

  func toolbar(
    _ toolbar: NSToolbar,
    itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    switch itemIdentifier {
    case ToolbarIdentifier.withdrawalReviewers:
      let item = NSToolbarItem(itemIdentifier: itemIdentifier)
      item.label = "提现审核人员查询"
      let button = NSButton(title: "提现审核人员查询", target: self, action: #selector(showWithdrawalReviewers))
      button.image = NSImage(systemSymbolName: "person.text.rectangle", accessibilityDescription: "提现审核人员查询")
      button.imagePosition = .imageLeading; button.bezelStyle = .texturedRounded
      item.view = button; item.visibilityPriority = .high
      return item
    case ToolbarIdentifier.pendingOrders:
      let item = NSToolbarItem(itemIdentifier: itemIdentifier)
      item.label = "全平台待处理订单"
      let button = NSButton(title: "全平台待处理订单", target: self, action: #selector(showPendingOrders))
      button.image = NSImage(systemSymbolName: "list.bullet.rectangle", accessibilityDescription: "全平台待处理订单")
      button.imagePosition = .imageLeading; button.bezelStyle = .texturedRounded
      item.view = button; item.visibilityPriority = .high
      return item
    case ToolbarIdentifier.back:
      let item = toolbarButton(
        identifier: itemIdentifier,
        label: "后退",
        symbol: "chevron.left",
        toolTip: "返回上一页",
        action: #selector(goBack)
      )
      backItem = item
      return item

    case ToolbarIdentifier.forward:
      let item = toolbarButton(
        identifier: itemIdentifier,
        label: "前进",
        symbol: "chevron.right",
        toolTip: "前往下一页",
        action: #selector(goForward)
      )
      forwardItem = item
      return item

    case ToolbarIdentifier.reload:
      let item = toolbarButton(
        identifier: itemIdentifier,
        label: "刷新",
        symbol: "arrow.clockwise",
        toolTip: "刷新当前页面",
        action: #selector(reloadOrStop)
      )
      reloadItem = item
      return item

    case ToolbarIdentifier.clearCache:
      return toolbarButton(
        identifier: itemIdentifier,
        label: "清除缓存",
        symbol: "eraser",
        toolTip: "清除全部后台网页缓存并从源站重新加载（保留登录状态）",
        action: #selector(clearBrowserCache)
      )

    case ToolbarIdentifier.address:
      let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 470, height: 28))
      field.placeholderString = "输入后台地址"
      field.font = .systemFont(ofSize: 13)
      field.lineBreakMode = .byTruncatingMiddle
      field.target = self
      field.action = #selector(navigateFromAddressField(_:))
      field.setAccessibilityLabel("后台地址")
      addressField = field

      let item = NSToolbarItem(itemIdentifier: itemIdentifier)
      item.label = "后台地址"
      item.paletteLabel = "后台地址"
      item.view = field
      return item

    case ToolbarIdentifier.autoLogin:
      let item = toolbarButton(
        identifier: itemIdentifier,
        label: "自动登录",
        symbol: "key.fill",
        toolTip: "设置当前后台的本地自动登录",
        action: #selector(configureAutoLogin)
      )
      autoLoginItem = item
      return item

    case ToolbarIdentifier.find:
      let field = NSSearchField(frame: NSRect(x: 0, y: 0, width: 164, height: 28))
      field.placeholderString = "查找网页内容"
      field.font = .systemFont(ofSize: 12.5)
      field.delegate = self
      field.setAccessibilityLabel("查找当前后台网页内容")
      findField = field

      let resultLabel = NSTextField(labelWithString: "")
      resultLabel.alignment = .center
      resultLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
      resultLabel.textColor = .secondaryLabelColor
      resultLabel.setContentHuggingPriority(.required, for: .horizontal)
      resultLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true
      resultLabel.setAccessibilityLabel("查找结果数量")
      findResultLabel = resultLabel

      let navigation = NSSegmentedControl(
        images: [
          NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "上一个匹配项")
            ?? NSImage(),
          NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "下一个匹配项")
            ?? NSImage(),
        ],
        trackingMode: .momentary,
        target: self,
        action: #selector(navigateFindResult(_:))
      )
      navigation.setWidth(27, forSegment: 0)
      navigation.setWidth(27, forSegment: 1)
      navigation.setToolTip("上一个匹配项", forSegment: 0)
      navigation.setToolTip("下一个匹配项", forSegment: 1)
      navigation.isEnabled = false
      findNavigationControl = navigation

      let stack = NSStackView(views: [field, resultLabel, navigation])
      stack.orientation = .horizontal
      stack.alignment = .centerY
      stack.spacing = 4
      stack.frame = NSRect(x: 0, y: 0, width: 270, height: 28)

      let item = NSToolbarItem(itemIdentifier: itemIdentifier)
      item.label = "查找"
      item.paletteLabel = "查找"
      item.toolTip = "查找当前后台网页内容（Command-F）"
      item.view = stack
      return item

    case ToolbarIdentifier.persistentHighlight:
      let item = toolbarButton(
        identifier: itemIdentifier,
        label: "自动高亮",
        symbol: "highlighter",
        toolTip: "设置网页自动高亮关键词",
        action: #selector(configurePersistentHighlights)
      )
      persistentHighlightItem = item
      updatePersistentHighlightToolTip()
      return item

    case ToolbarIdentifier.addPage:
      return toolbarButton(
        identifier: itemIdentifier,
        label: "新增页面",
        symbol: "plus",
        toolTip: "新增后台页面",
        action: #selector(addNewPage)
      )

    case ToolbarIdentifier.closePage:
      let item = toolbarButton(
        identifier: itemIdentifier,
        label: "关闭页面",
        symbol: "xmark.circle",
        toolTip: "删除当前后台入口（保留本机登录资料）",
        action: #selector(closeCurrentPage)
      )
      item.isEnabled = selectedPage != nil
      closePageItem = item
      return item

    case ToolbarIdentifier.renamePage:
      let item = toolbarButton(
        identifier: itemIdentifier,
        label: "重命名",
        symbol: "pencil",
        toolTip: "修改当前后台名称",
        action: #selector(renameCurrentPage)
      )
      item.isEnabled = selectedPage != nil
      renamePageItem = item
      return item

    default:
      return nil
    }
  }

  func webView(
    _ webView: WKWebView,
    runOpenPanelWith parameters: WKOpenPanelParameters,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping ([URL]?) -> Void
  ) {
    PlatformFileUploadPanel.present(
      for: webView, parameters: parameters, completionHandler: completionHandler
    )
  }

  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if navigationAction.targetFrame == nil {
      webView.load(navigationAction.request)
    }
    return nil
  }

  private func movePage(from source: Int, to target: Int) {
    guard pages.indices.contains(source), pages.indices.contains(target), source != target else {
      return
    }
    let page = pages.remove(at: source)
    pages.insert(page, at: target)
    let item = tabController.tabViewItems[source]
    tabController.removeTabViewItem(item)
    tabController.insertTabViewItem(item, at: target)
    tabController.selectedTabViewItemIndex = target
    syncWrappingTabBar()
    saveWorkspaceLayout()
    onPageOrderChanged?(pages.map(\.credentialID))
  }

  private static func descriptor(_ page: PlatformPageViewController) -> PlatformPageDescriptor {
    PlatformPageDescriptor(
      profileIdentifier: page.id,
      credentialID: page.credentialID,
      displayName: page.pageName,
      startURL: page.startURL,
      webView: page.webView
    )
  }
}
