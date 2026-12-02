// Appended to the workspace source so the test exercises the real move/return paths.
private final class DetachedTabsFixture: NSObject, WKURLSchemeHandler {
  func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
    let html = """
    <html><body style="margin:24px;font:16px system-ui;background:white;color:#222;height:2400px">
    <h2>Configuration fixture</h2><input id="draft" value="Unsaved text"><textarea id="notes">Unsaved notes</textarea>
    <div style="position:absolute;top:500px;border-top:2px solid #198052;width:85%;padding:20px">Retained page content at scroll position 420</div>
    <script>window.fixtureHeap={kept:123}; sessionStorage.setItem('fixtureSession','kept');</script>
    </body></html>
    """
    let data=Data(html.utf8)
    task.didReceive(URLResponse(url:task.request.url!,mimeType:"text/html",expectedContentLength:data.count,textEncodingName:"utf-8"))
    task.didReceive(data); task.didFinish()
  }
  func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

private final class FixtureTabPan: NSPanGestureRecognizer {
  var phase:NSGestureRecognizer.State = .possible
  var point=NSPoint.zero
  override var state:NSGestureRecognizer.State { get { phase } set { phase=newValue } }
  override func location(in view:NSView?) -> NSPoint { point }
}

extension WrappingTabBarView {
  fileprivate func simulateDragOut() {
    layoutSubtreeIfNeeded()
    let pan=FixtureTabPan()
    pan.point=NSPoint(x:buttons[0].frame.midX,y:buttons[0].frame.midY)
    pan.phase = .began; handleTabDrag(pan)
    if buttons.count > 1 {
      pan.point=NSPoint(x:buttons[1].frame.midX,y:buttons[1].frame.midY)
      pan.phase = .changed; handleTabDrag(pan)
    }
    pan.point=NSPoint(x:bounds.maxX+100,y:bounds.maxY+100)
    pan.phase = .ended; handleTabDrag(pan)
  }

  fileprivate func selectFirstTab() { buttons[0].performClick(nil) }
}

extension PlatformWorkspaceController {
  @MainActor fileprivate static func checkDetachedTabs() async throws {
    func require(_ ok:Bool,_ message:String) {
      guard ok else { print("FAIL: " + message); exit(1) }
      print("PASS: " + message)
    }
    func wait(_ check:()->Bool) async throws {
      for _ in 0..<200 {
        if check() { return }
        try await Task.sleep(nanoseconds:50_000_000)
      }
      require(false,"fixture timed out")
    }
    let suite="SMSMonitor.DetachedTests." + UUID().uuidString
    let defaults=UserDefaults(suiteName:suite)!
    defer { defaults.removePersistentDomain(forName:suite) }
    if let rawURL = ProcessInfo.processInfo.environment["SMS_MONITOR_COPY_FIXTURE_URL"], let url = URL(string: rawURL) {
      let descriptors = ["Billis", "Other"].map { name in
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        return MonitoredPlatformPage(configuration: MonitorConfiguration(id: name, displayName: name, targetURL: url,
          sampleLimit: 300, scanInterval: 60, alertThreshold: 0.5), webView: WKWebView(frame: .zero, configuration: config))
      }
      let entries = Dictionary(uniqueKeysWithValues: descriptors.map {
        ($0.configuration.id, WorkspaceCountryEntry(source: WorkspaceCountry.source(url), country: "PH"))
      })
      defaults.set(try JSONEncoder().encode(entries), forKey: WorkspaceCountry.cacheKey)
      let workspace = PlatformWorkspaceController(sampleLimit: 300, monitoredPages: descriptors,
        credentialStore: LocalCredentialStore(), countryDefaults: defaults, isCountryTest: true)
      workspace.window.orderFront(nil)
      defer { workspace.window.orderOut(nil) }
      let source = workspace.pages[0], original = source.webView
      original.load(URLRequest(url: url))
      try await wait { original.url == url && !original.isLoading }
      _ = try await original.evaluateJavaScript("""
        sessionStorage.setItem('lt-user', JSON.stringify({username:'fixture',token:'fixture-token'}));
        sessionStorage.setItem('draft-only', 'keep in original');
        localStorage.setItem('fixture-shared','same platform');
        document.getElementById('draft').value='workbench edit'; true;
        """)
      workspace.workspaceContainer.tabBar.simulateDragOut()
      workspace.workspaceContainer.tabBar.simulateDragOut()
      let copies = workspace.independentWindows.values.sorted { $0.number < $1.number }
      require(copies.count == 2 && workspace.selectedPage === source && original.window === workspace.window,
        "two gestures open independent copies and keep the original workbench tab selected")
      require(Set(copies.map { ObjectIdentifier($0.page.webView) } + [ObjectIdentifier(original)]).count == 3,
        "the platform has three distinct WebViews")
      try await wait { copies.allSatisfy { $0.page.webView.url == url && !$0.page.webView.isLoading } }
      for copy in copies {
        let hasSession = try await copy.page.webView.evaluateJavaScript("""
          JSON.parse(window.seedAtStart.npg).username === 'fixture' && window.seedAtStart.other === null &&
            localStorage.getItem('fixture-shared') === 'same platform' && document.getElementById('draft').value === 'clean'
          """) as? Bool
        require(hasSession == true && copy.page.webView.configuration.websiteDataStore === original.configuration.websiteDataStore,
          "same-platform login is ready at load, with its own editable page state")
      }
      _ = try await copies[0].page.webView.evaluateJavaScript("""
        document.getElementById('draft').value='independent edit';
        history.pushState({},'', '/copy-path');
        sessionStorage.setItem('copy-only','one window'); true;
        """)
      let mainDraft = try await original.evaluateJavaScript("document.getElementById('draft').value") as? String
      let otherDraft = try await copies[1].page.webView.evaluateJavaScript("document.getElementById('draft').value") as? String
      let untouched = try await copies[1].page.webView.evaluateJavaScript("sessionStorage.getItem('copy-only') === null") as? Bool
      require(mainDraft == "workbench edit" && otherDraft == "clean" && untouched == true &&
        original.url == url && copies[1].page.webView.url == url && copies[0].page.webView.url?.path == "/copy-path",
        "navigation, draft and session writes stay in the matching window")
      workspace.workspaceContainer.tabBar.selectFirstTab()
      require(workspace.selectedPage === source && workspace.detachedWindows.isEmpty,
        "clicking the original tab stays in the workbench")
      copies[0].controller.window?.performClose(nil)
      require(workspace.independentWindows.count == 1 && workspace.independentWindows.values.first === copies[1],
        "closing one copy leaves the other and the original open")
      _ = try await original.evaluateJavaScript("""
        sessionStorage.clear(); sessionStorage.setItem('isLogin','1');
        sessionStorage.setItem('user', JSON.stringify({operatorName:'fixture'}));
        sessionStorage.setItem('token','fixture-tc'); localStorage.setItem('TOKEN','fixture-tc');
        localStorage.setItem('OPERATOR_NAME','fixture'); true;
        """)
      workspace.openIndependentWindow(for: source)
      let tc = workspace.independentWindows.values.max { $0.number < $1.number }!
      try await wait { tc.page.webView.url == url && !tc.page.webView.isLoading }
      let tcSession = try await tc.page.webView.evaluateJavaScript("window.seedAtStart.tc === '1'") as? Bool
      require(tcSession == true, "Tiancheng session is also available on first load")
      workspace.openIndependentWindow(for: source)
      workspace.openIndependentWindow(for: source)
      require(workspace.independentWindows.count == 4 && workspace.pages.count == 2,
        "four copies can coexist without adding monitored platforms")
      let ids = Array(workspace.independentWindows.keys)
      for id in ids { _ = workspace.closeIndependentWindow(id) }
      require(workspace.independentWindows.isEmpty && original.window === workspace.window, "closing all copies leaves the workbench intact")
      return
    }
    let fixture=DetachedTabsFixture()
    let descriptors:[MonitoredPlatformPage]=(0..<3).map { index in
      let config=WKWebViewConfiguration()
      config.websiteDataStore = .nonPersistent()
      config.setURLSchemeHandler(fixture,forURLScheme:"sms-tab-fixture")
      return MonitoredPlatformPage(configuration:MonitorConfiguration(id:"tab-fixture-\(index)",
        displayName:index == 0 ? "cg09" : index == 1 ? "cg14" : "Mexico",targetURL:URL(string:"sms-tab-fixture://platform-\(index)/index")!,
        sampleLimit:300,scanInterval:60,alertThreshold:0.5),
        webView:WKWebView(frame:NSRect(x:0,y:0,width:900,height:650),configuration:config))
    }
    let workspace=PlatformWorkspaceController(sampleLimit:300,monitoredPages:descriptors,
      credentialStore:LocalCredentialStore(),isLayoutTest:true)
    workspace.window.orderFront(nil)
    defer { workspace.window.orderOut(nil) }
    let page=workspace.pages[0], other=workspace.pages[1], original=page.webView
    original.load(URLRequest(url:page.startURL))
    try await wait { original.url == page.startURL && !original.isLoading }
    _ = try await original.evaluateJavaScript("document.getElementById('draft').value='draft cg09'; history.pushState({fixture:1},'', '#draft'); window.scrollTo(0,420); true;")
    let stateScript="JSON.stringify({value:document.getElementById('draft').value,notes:document.getElementById('notes').value,session:sessionStorage.getItem('fixtureSession'),heap:fixtureHeap.kept,url:location.href,history:history.length,scroll:scrollY})"
    let before=try await original.evaluateJavaScript(stateScript) as! String
    let dataStore=original.configuration.websiteDataStore
    PlatformPageOperationActivity.begin(original)
    require(!workspace.detachPage(page),"busy payment/query page cannot be moved")
    PlatformPageOperationActivity.end(original)
    require(workspace.detachPage(page), "explicitly moving the original platform remains available")
    try await wait { workspace.detachedWindows[page.credentialID] != nil }
    require(workspace.detachedWindows[page.credentialID] != nil,"explicit move keeps a single original platform page")
    let detached=workspace.detachedWindows[page.credentialID]!
    detached.window?.orderFront(nil)
    try await wait { workspace.movingPlatformIDs.isEmpty }
    detached.window?.contentView?.layoutSubtreeIfNeeded()
    try await Task.sleep(nanoseconds:300_000_000)
    require(page.webView === original && original.superview === detached.contentHost
      && original.configuration.websiteDataStore === dataStore,"same WebView and login store reparented; no second session")
    require(workspace.selectedPage === other && workspace.activeCredentialIDs == Set([page.credentialID,other.credentialID]),
      "main and detached pages both remain protected from memory compaction")
    let afterDetach=try await original.evaluateJavaScript(stateScript) as! String
    if afterDetach != before { print("Before: " + before + "\nDetached: " + afterDetach) }
    require(afterDetach == before,
      "form, JS heap, session storage, history, URL and scroll retained on detach")
    workspace.tabController.selectedTabViewItemIndex=2
    require(workspace.activeCredentialIDs.contains(page.credentialID),"country filtering does not deactivate detached platform")
    require(!workspace.receiveDetachedDrop(source:DetachedPlatformTitleButton(),value:detached.titleButton.dragID),
      "unowned drag source rejected")
    require(!workspace.receiveDetachedDrop(source:detached.titleButton,value:"wrong"),"invalid drag payload rejected")
    for width in [620.0,1000.0] {
      detached.window?.setContentSize(NSSize(width:width,height:650))
      let root=detached.window!.contentView!
      root.layoutSubtreeIfNeeded()
      require(detached.contentHost.frame.width == width && detached.contentHost.frame.height > 500,
        "detached page framed at width \(Int(width))")
      let buttons=root.subviews.first!.subviews.compactMap { $0 as? NSButton }
      require(buttons.count == 5 && buttons.allSatisfy { $0.frame.width >= 30 && $0.frame.maxX <= width },
        "toolbar remains within window at width \(Int(width))")
      if let bitmap=root.bitmapImageRepForCachingDisplay(in:root.bounds) {
        root.cacheDisplay(in:root.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"/tmp/sms-detached-\(Int(width)).png"))
      }
    }
    PlatformPageOperationActivity.begin(original)
    detached.window?.performClose(nil)
    require(workspace.detachedWindows[page.credentialID] != nil,"close during payment/query does not move the page")
    PlatformPageOperationActivity.end(original)
    let beforeReturn=try await original.evaluateJavaScript(stateScript) as! String
    if beforeReturn != before { print("After resize: " + beforeReturn) }
    require(workspace.receiveDetachedDrop(source:detached.titleButton,value:detached.titleButton.dragID),"owned header drag returns to main tabs")
    try await wait { workspace.movingPlatformIDs.isEmpty }
    require(page.webView === original && original.superview === page.view
      && workspace.selectedPage === page,"return selects original platform and country")
    let returned=try await original.evaluateJavaScript(stateScript) as! String
    if returned != before { print("Before: " + before + "\nReturned: " + returned) }
    require(returned == before,"all page state retained after return")
    require(workspace.detachPage(page),"platform can detach again")
    try await wait { workspace.movingPlatformIDs.isEmpty }
    workspace.detachedWindows[page.credentialID]?.window?.performClose(nil)
    try await wait { workspace.movingPlatformIDs.isEmpty }
    require(workspace.detachedWindows.isEmpty && workspace.pages.count == 3 && page.webView === original,
      "closing detached window returns tab without deleting platform or session")
    require(workspace.detachPage(page) && workspace.detachPage(other),"multiple independent platforms supported")
    try await wait { workspace.movingPlatformIDs.isEmpty }
    require(workspace.activeCredentialIDs.isSuperset(of:[page.credentialID,other.credentialID]),"both detached pages stay active")
    require(workspace.returnDetachedPage(page.credentialID) && workspace.returnDetachedPage(other.credentialID),
      "multiple windows return cleanly")
    try await wait { workspace.movingPlatformIDs.isEmpty }
    require((try await original.evaluateJavaScript(stateScript) as? String) == before,"repeated moves preserve unsaved state")
  }
}

private final class DetachedTabsApplicationDelegate:NSObject,NSApplicationDelegate {
  func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool { false }
  func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply { .terminateCancel }
}

@main struct DetachedTabsWebKitCheck {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let delegate=DetachedTabsApplicationDelegate()
    NSApplication.shared.delegate=delegate
    Task { @MainActor in
      do {
        try await PlatformWorkspaceController.checkDetachedTabs()
        print("PASS: detachable tabs complete")
        exit(0)
      } catch { print("FAIL: " + error.localizedDescription); exit(1) }
    }
    NSApplication.shared.run()
    withExtendedLifetime(delegate) {}
  }
}
