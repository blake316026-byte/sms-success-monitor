import AppKit
import Foundation
import OSLog
import SMSMonitorCore
import WebKit

private final class SessionLifecycleHandler: NSObject, WKScriptMessageHandler {
  weak var owner: ModuleMonitorController?
  func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
    owner?.handleSessionLifecycle(message)
  }
}

private final class ModuleMonitorController: NSObject, WKNavigationDelegate {
  private(set) var configuration: MonitorConfiguration
  private(set) var webView: WKWebView
  var onStateChange: ((AppMonitorState, Date?) -> Void)?
  var onWebViewReplacement: ((WKWebView, WKWebView) -> Void)?

  private static let autoLoginCooldown: TimeInterval = 5 * 60
  private static let maximumScanDuration: TimeInterval = 3 * 60
  private static let financialRefreshInterval: TimeInterval = 20
  private static let memoryLogger = Logger(
    subsystem: "com.local.sms-success-monitor.public",
    category: "Memory"
  )
  private static let authenticationLogger = Logger(
    subsystem: "com.local.sms-success-monitor.public",
    category: "Authentication"
  )

  private let credentialStore: LocalCredentialStore
  private let automationRuntime: LocalAutomationRuntime
  private let loginAutomation: LoginPageAutomation
  private var platformIdentified = false
  private var platformDetectionInProgress = false
  private var browserOnlyPage = false
  private var tianchengLogin: TianchengLoginController?
  private var tianchengAuthenticated = false
  private var authenticationDetectionWorkItem: DispatchWorkItem?
  private var nextScanWorkItem: DispatchWorkItem?
  private var startupWorkItem: DispatchWorkItem?
  private var startupID: UUID?
  private var connectionKickoffWorkItem: DispatchWorkItem?
  private var connectionKickoffDeadline: Date?
  private var scanTimeoutWorkItem: DispatchWorkItem?
  private var financialRefreshWorkItem: DispatchWorkItem?
  private var financialRequestID = UUID()
  private var nextScanAt: Date?
  private var isScanning = false
  private var isRefreshingFinancial = false
  private var smsPermissionBlocked = false
  private var financePermissionBlocked = false
  private var activeScanID: UUID?
  private var scanStartedAt: Date?
  private var sampleLimit: Int
  private var lastMetrics: ScanMetrics?
  private var lastMetricsScannedAt: Date?
  private(set) var latestDailyFinancialMetrics: DailyFinancialMetrics?
  private var latestEmittedState: AppMonitorState?
  private var needsImmediateScan = true
  private var apiAuthenticationValidationAttempted = false
  private var consecutiveScanFailures = 0
  private var captchaAutoLoginAttempts = 0
  private var totpAutoLoginAttempts = 0
  private var autoLoginInProgress = false
  private var autoLoginStage = ""
  private var autoLoginCooldownUntil: Date?
  private var autoLoginOutcomeWorkItem: DispatchWorkItem?
  private var loginCompletionDeadline: Date?
  private var manualAuthenticationRequired = false
  private var credentialLoginPending = false
  private var accountIdentityRecoveryPending = false
  private var accountIdentityConflict = false
  private var accountIdentityCheckInProgress = false
  private var accountIdentityCheckAttempts = 0
  private var authenticatedPageRecoveryID: UUID?
  private var pageObservations: [NSKeyValueObservation] = []
  private var authenticationEpoch = UUID()
  private let sessionLifecycleHandler = SessionLifecycleHandler()
  private var mockScenario: String?
  private var isStarted = false
  private var monitoringEnabled = false
  private var smsMonitoringEnabled = false
  private var financialMonitoringEnabled = false
  private var isPageActive = false
  private var inactiveSince: Date?
  private var isMemoryCompacted = false
  private var isMemoryCompactionInProgress = false
  private var memoryCompactionID: UUID?
  private var isRestoringCompactedPage = false
  private var lastFinancialQueryAuditKey: String?
  private var compactedPageURL: URL?
  private var compactedAt: Date?
  private var memoryCompactionWorkItem: DispatchWorkItem?
  private var compactedTianchengSession = false
  private var compactedSessionCheckID: UUID?
  private var lastCompactedSessionCheckAt: Date?
  private var memoryCompactionCooldownUntil: Date?
  private var successfulSessionReadAt: Date?
  private var successfulSessionReadEpoch: UUID?
  private var lastMemorySkipReason: String?

  init(
    configuration: MonitorConfiguration,
    sampleLimit: Int,
    credentialStore: LocalCredentialStore,
    automationRuntime: LocalAutomationRuntime,
    loginAutomation: LoginPageAutomation,
    webView existingWebView: WKWebView? = nil
  ) {
    self.configuration = configuration
    self.sampleLimit = SampleLimitPolicy.normalize(sampleLimit)
    self.credentialStore = credentialStore
    self.automationRuntime = automationRuntime
    self.loginAutomation = loginAutomation

    if let existingWebView {
      self.webView = existingWebView
    } else {
      let webConfiguration = WKWebViewConfiguration()
      if let profileIdentifier = configuration.profileIdentifier {
        if #available(macOS 14.0, *) {
          webConfiguration.websiteDataStore = WKWebsiteDataStore(
            forIdentifier: profileIdentifier
          )
        } else {
          webConfiguration.websiteDataStore = .nonPersistent()
        }
      } else {
        webConfiguration.websiteDataStore = .default()
      }
      webConfiguration.preferences.javaScriptCanOpenWindowsAutomatically = false

      self.webView = WKWebView(
        frame: NSRect(x: 0, y: 0, width: 1120, height: 720),
        configuration: webConfiguration
      )
    }

    super.init()
    webView.navigationDelegate = self
    sessionLifecycleHandler.owner = self
    let content = webView.configuration.userContentController
    content.add(sessionLifecycleHandler, name: "smsSessionLifecycle")
    content.addUserScript(WKUserScript(source: SessionLifecycleScript.body, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    webView.evaluateJavaScript(SessionLifecycleScript.body, completionHandler: nil)
    content.addUserScript(WKUserScript(source: TianchengMemoryScript.activityObserver, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    webView.evaluateJavaScript(TianchengMemoryScript.activityObserver, completionHandler: nil)
    observePageNavigation()
  }

  private func observePageNavigation() {
    pageObservations.removeAll()
    pageObservations = [
      webView.observe(\.url, options: [.new]) { [weak self] _, _ in
        DispatchQueue.main.async { [weak self] in self?.reconcileAuthenticatedBusinessPageIfNeeded() }
      },
      webView.observe(\.isLoading, options: [.new]) { [weak self] _, change in
        guard change.newValue == false else { return }
        DispatchQueue.main.async { [weak self] in self?.reconcileAuthenticatedBusinessPageIfNeeded() }
      },
    ]
  }

  deinit {
    authenticationDetectionWorkItem?.cancel()
    nextScanWorkItem?.cancel()
    startupWorkItem?.cancel()
    connectionKickoffWorkItem?.cancel()
    scanTimeoutWorkItem?.cancel()
    financialRefreshWorkItem?.cancel()
    autoLoginOutcomeWorkItem?.cancel()
    memoryCompactionWorkItem?.cancel()
    tianchengLogin?.stop()
  }

  // The lite edition maintains authentication only, never SMS or finance polling.
  func start(after delay: TimeInterval = 0, smsEnabled: Bool = true, financeEnabled: Bool = true) {
    startAuthenticationOnly(after: delay)
  }

  func updateMonitoringModes(smsEnabled: Bool, financeEnabled: Bool) {
    startAuthenticationOnly()
  }

  private func expediteStartupIfNeeded() {
    guard isStarted, monitoringEnabled, startupID != nil else { return }
    startupID = nil
    startupWorkItem?.cancel()
    startupWorkItem = nil
    NSLog("[SMSMonitor] %@ startup expedited for active page", configuration.id)
    beginConnection()
  }

  private func beginConnection() {
    // Time in the fleet startup queue is not idle time for the newly loading page.
    if !isPageActive { inactiveSince = Date() }
    scheduleAuthenticationMaintenance()
    emit(.starting("正在连接平台"), nextScanAt: nil)
    if financialMonitoringEnabled { scheduleFinancialRefresh(after: Self.financialRefreshInterval) }
    guard webView.url != nil else {
      webView.load(URLRequest(url: configuration.targetURL))
      scheduleConnectionKickoff()
      return
    }
    scheduleConnectionKickoff(after: 0)
  }

  func startAuthenticationOnly(after delay: TimeInterval = 0) {
    guard !monitoringEnabled, !isStarted else { return }
    isStarted = true
    mockScenario = nil
    if !isPageActive {
      if inactiveSince == nil { inactiveSince = Date() }
      scheduleInactivePageCompactionIfNeeded()
    }
    NSLog(
      "[SMSMonitor] %@ starting authentication-only mode at %@",
      configuration.id, webView.url?.path ?? "<unloaded>"
    )
    scheduleAuthenticationMaintenance(after: max(1, delay))
  }

  private func connectAuthenticationOnlyPage() {
    guard isStarted, !monitoringEnabled else { return }
    if webView.url == nil {
      webView.load(URLRequest(url: configuration.targetURL))
      return
    }
    if let url = webView.url, requiresAuthentication(url) {
      resumeAuthenticationOnlyIfNeeded()
      return
    }
    identifyPlatform { [weak self] in self?.resumeAuthenticationOnlyIfNeeded() }
  }

  func stopAuthenticationOnly() {
    guard isStarted, !monitoringEnabled else { return }
    stop()
  }

  func setPageActive(_ active: Bool) {
    let stateChanged = isPageActive != active
    isPageActive = active
    if active {
      inactiveSince = nil
      expediteStartupIfNeeded()
      memoryCompactionWorkItem?.cancel()
      memoryCompactionWorkItem = nil
      restoreCompactedPageIfNeeded()
      reconcileAuthenticatedBusinessPageIfNeeded()
    } else if stateChanged {
      inactiveSince = Date()
      scheduleInactivePageCompactionIfNeeded()
    }
    guard stateChanged else { return }
    if active {
      guard isStarted, monitoringEnabled, platformIdentified, !browserOnlyPage,
        tianchengLogin == nil,
        let currentURL = webView.url, requiresAuthentication(currentURL)
      else { return }
      if manualAuthenticationRequired && !accountIdentityConflict {
        accountIdentityRecoveryPending = true
        accountIdentityCheckAttempts = 0
      }
      handleAuthenticationRequired("平台需要重新登录。")
    }
  }

  func scanNow() {
    if mockScenario != nil {
      emitMockState()
      return
    }
    guard isStarted, monitoringEnabled else { return }
    if browserOnlyPage {
      identifyPlatform {}
      return
    }
    if !smsMonitoringEnabled {
      if let url = webView.url, requiresAuthentication(url) {
        handleAuthenticationRequired("平台需要重新登录。")
      } else {
        reconcileAuthenticatedBusinessPageIfNeeded()
        ensureFinancialRefreshScheduled()
      }
      return
    }
    guard !isScanning,
      !smsPermissionBlocked,
      !autoLoginInProgress
    else { return }
    if !platformIdentified || tianchengLogin != nil {
      identifyPlatform { [weak self] in self?.scanNow() }
      return
    }
    guard !manualAuthenticationRequired else {
      attemptAuthenticatedPageRecovery()
      return
    }
    guard let currentURL = webView.url else {
      emit(.starting("平台页面尚未加载"), nextScanAt: nextScanAt)
      scheduleNextScan(after: 5)
      return
    }

    if requiresInteractiveAuthentication(currentURL) {
      handleAuthenticationRequired("平台登录已失效。")
      return
    }

    guard isMonitorOrigin(currentURL) else {
      emit(.starting("正在返回后台入口"), nextScanAt: nextScanAt)
      webView.load(URLRequest(url: configuration.targetURL))
      scheduleNextScan(after: 10)
      return
    }

    if credentialLoginPending {
      confirmAutoLoginCompletion()
      return
    }
    if webView.isLoading || currentURL.path.isEmpty || currentURL.path == "/" {
      scheduleNextScan(after: 2)
      return
    }

    cancelNextScan()
    isScanning = true
    let scanID = UUID()
    activeScanID = scanID
    scanStartedAt = Date()
    let activeSampleLimit = sampleLimit
    scheduleScanTimeout(for: scanID)
    emit(.scanning(lastMetrics, lastMetricsScannedAt), nextScanAt: nil)
    NSLog("[SMSMonitor] %@ scan started at %@", configuration.id, currentURL.absoluteString)

    webView.callAsyncJavaScript(
      ScanScript.body,
      arguments: [
        "sampleLimit": activeSampleLimit,
        "fallbackToken": credentialStore.profile(for: configuration.id)?.token ?? "",
      ],
      in: nil,
      in: .page
    ) { [weak self] result in
      DispatchQueue.main.async {
        self?.finishScan(result, sampleLimit: activeSampleLimit, scanID: scanID)
      }
    }
  }

  func updateSampleLimit(_ value: Int) {
    let normalized = SampleLimitPolicy.normalize(value)
    guard normalized != sampleLimit else { return }
    sampleLimit = normalized
    lastMetrics = nil
    lastMetricsScannedAt = nil
    guard !browserOnlyPage else {
      emitBrowserOnlyState()
      return
    }
    needsImmediateScan = true
    emit(.starting("样本已改为 \(normalized) 条，正在重新扫描"), nextScanAt: nil)
    if !isScanning {
      scanNow()
    }
  }

  func updateConfiguration(_ updatedConfiguration: MonitorConfiguration) {
    guard updatedConfiguration.id == configuration.id else { return }
    let targetChanged = updatedConfiguration.targetURL != configuration.targetURL
    configuration = updatedConfiguration
    guard targetChanged else { return }

    tianchengLogin?.stop()
    tianchengLogin = nil
    tianchengAuthenticated = false
    financialRequestID = UUID()
    isRefreshingFinancial = false
    platformIdentified = false
    platformDetectionInProgress = false
    browserOnlyPage = false

    lastMetrics = nil
    lastMetricsScannedAt = nil
    latestDailyFinancialMetrics = nil
    consecutiveScanFailures = 0
    needsImmediateScan = true
    emit(.starting("后台地址已更新，正在重新连接"), nextScanAt: nil)
  }

  func stop() {
    isStarted = false
    compactedSessionCheckID = nil
    memoryCompactionID = nil
    isMemoryCompactionInProgress = false
    monitoringEnabled = false
    smsMonitoringEnabled = false
    financialMonitoringEnabled = false
    authenticationEpoch = UUID()
    autoLoginOutcomeWorkItem?.cancel()
    autoLoginOutcomeWorkItem = nil
    autoLoginInProgress = false
    autoLoginStage = ""
    platformDetectionInProgress = false
    financialRequestID = UUID()
    tianchengLogin?.stop()
    authenticationDetectionWorkItem?.cancel()
    authenticationDetectionWorkItem = nil
    startupWorkItem?.cancel()
    startupWorkItem = nil
    startupID = nil
    nextScanWorkItem?.cancel()
    nextScanWorkItem = nil
    connectionKickoffWorkItem?.cancel()
    connectionKickoffWorkItem = nil
    connectionKickoffDeadline = nil
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    financialRefreshWorkItem?.cancel()
    financialRefreshWorkItem = nil
    isRefreshingFinancial = false
    authenticatedPageRecoveryID = nil
    nextScanAt = nil
    activeScanID = nil
    scanStartedAt = nil
    isScanning = false
    lastMetrics = nil
    lastMetricsScannedAt = nil
    latestDailyFinancialMetrics = nil
    memoryCompactionWorkItem?.cancel()
    memoryCompactionWorkItem = nil
    webView.stopLoading()
  }

  private func scheduleConnectionKickoff(after delay: TimeInterval = 1) {
    connectionKickoffWorkItem?.cancel()
    if connectionKickoffDeadline == nil {
      connectionKickoffDeadline = Date().addingTimeInterval(10)
    }
    let workItem = DispatchWorkItem { [weak self] in
      guard let self, self.isStarted else { return }
      guard !self.browserOnlyPage else {
        self.connectionKickoffWorkItem = nil
        self.connectionKickoffDeadline = nil
        self.emitBrowserOnlyState()
        return
      }
      if self.webView.isLoading,
        let deadline = self.connectionKickoffDeadline,
        Date() < deadline
      {
        self.scheduleConnectionKickoff()
        return
      }
      if self.webView.isLoading {
        if !self.platformIdentified || self.tianchengLogin != nil {
          self.identifyPlatform { [weak self] in self?.scheduleConnectionKickoff(after: 0) }
          return
        }
        NSLog(
          "[SMSMonitor] %@ stopping a stalled page load before API scan",
          self.configuration.id
        )
        self.webView.stopLoading()
      }
      self.connectionKickoffWorkItem = nil
      self.connectionKickoffDeadline = nil
      self.needsImmediateScan = false
      self.scanNow()
    }
    connectionKickoffWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
  }

  private func finishScan(
    _ result: Result<Any, Error>,
    sampleLimit activeSampleLimit: Int,
    scanID: UUID
  ) {
    guard activeScanID == scanID else { return }
    NSLog("[SMSMonitor] %@ scan callback received", configuration.id)
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    activeScanID = nil
    isScanning = false

    guard activeSampleLimit == sampleLimit else {
      scanStartedAt = nil
      scanNow()
      return
    }

    switch result {
    case .failure(let error):
      handleScanFailure("扫描脚本执行失败：\(error.localizedDescription)")

    case .success(let rawValue):
      guard let payload = rawValue as? [String: Any], let kind = payload["kind"] as? String else {
        handleScanFailure("短信记录接口返回了无法识别的数据。")
        return
      }

      switch kind {
      case "ok":
        let statuses = payload["statuses"] as? [String] ?? []
        let metrics = MetricsCalculator.calculate(
          statuses: statuses,
          sampleLimit: activeSampleLimit
        )
        consecutiveScanFailures = 0
        lastMetrics = metrics
        let scannedAt = Date()
        lastMetricsScannedAt = scannedAt

        if webView.url?.path == "/login" {
          handleAuthenticationRequired(
            "页面登录态已失效。",
            progressMessage: "页面会话已失效，正在自动登录"
          )
          return
        }

        Self.authenticationLogger.notice("Scan accepted for \(self.configuration.id, privacy: .public); compacted=\(self.isMemoryCompacted)")
        recordSuccessfulSessionRead(at: scannedAt)
        scheduleNextScanAfterCurrentRun()
        ensureFinancialRefreshScheduled()
        if metrics.shouldAlert(threshold: configuration.alertThreshold) {
          emit(.alert(metrics, scannedAt), nextScanAt: nextScanAt)
        } else {
          emit(.healthy(metrics, scannedAt), nextScanAt: nextScanAt)
        }
        compactInactivePageIfNeeded(now: scannedAt)

      case "auth":
        let message = payload["message"] as? String ?? "平台登录已失效。"
        handleAPIAuthenticationRequired(payload: payload, message: message)

      case "permission":
        smsPermissionBlocked = true
        lastMetrics = nil
        lastMetricsScannedAt = nil
        cancelNextScan()
        let message = payload["message"] as? String ?? "当前账号无短信记录查看权限，已停止短信查询。"
        emit(.error(message, Date()), nextScanAt: nil)

      case "sessionChanged":
        lastMetrics = nil
        lastMetricsScannedAt = nil
        latestDailyFinancialMetrics = nil
        emit(.starting("账号会话已变化，已丢弃旧数据"), nextScanAt: nil)
        scheduleNextScan(after: 5)

      default:
        let message = payload["message"] as? String ?? "短信记录接口扫描失败。"
        handleScanFailure(message)
      }
    }
  }

  private func handleScanFailure(_ message: String) {
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    activeScanID = nil
    isScanning = false
    scheduleNextScanAfterCurrentRun()
    consecutiveScanFailures += 1
    let shouldReload = ScanRecoveryPolicy.shouldReload(
      consecutiveFailures: consecutiveScanFailures
    )
    NSLog(
      "[SMSMonitor] %@ scan failure %ld/%ld: %@",
      configuration.id,
      consecutiveScanFailures,
      ScanRecoveryPolicy.defaultFailureThreshold,
      message
    )

    guard shouldReload else {
      emit(.error(message, Date()), nextScanAt: nextScanAt)
      return
    }

    consecutiveScanFailures = 0
    needsImmediateScan = true
    emit(
      .error("\(message)；正在自动重载后台连接。", Date()),
      nextScanAt: nextScanAt
    )
    reloadPlatformPage()
  }

  private static func dailyFinancialMetrics(from payload: [String: Any]) -> DailyFinancialMetrics? {
    guard let financial = payload["dailyFinancial"] as? [String: Any],
      let countryID = financial["countryId"] as? String,
      !countryID.isEmpty,
      let rechargeAmount = number(financial["rechargeAmount"]),
      let withdrawAmount = number(financial["withdrawAmount"]),
      rechargeAmount.isFinite,
      withdrawAmount.isFinite
    else { return nil }
    return DailyFinancialMetrics(
      countryID: countryID,
      rechargeAmount: rechargeAmount,
      withdrawAmount: withdrawAmount
    )
  }

  private static func number(_ value: Any?) -> Double? {
    if let value = value as? NSNumber { return value.doubleValue }
    if let value = value as? String { return Double(value) }
    return nil
  }

  private func scheduleFinancialRefresh(after delay: TimeInterval) {
    guard isStarted, monitoringEnabled, financialMonitoringEnabled, !browserOnlyPage,
      mockScenario == nil else { return }
    financialRefreshWorkItem?.cancel()
    let safeDelay = max(0, delay)
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.isStarted else { return }
      self.financialRefreshWorkItem = nil
      self.refreshFinancialMetricsNow()
    }
    financialRefreshWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + safeDelay, execute: item)
  }

  private func ensureFinancialRefreshScheduled() {
    guard isStarted, monitoringEnabled, financialMonitoringEnabled, !browserOnlyPage,
      !financePermissionBlocked,
      !isRefreshingFinancial,
      financialRefreshWorkItem == nil || financialRefreshWorkItem?.isCancelled == true
    else { return }
    scheduleFinancialRefresh(after: 1)
  }

  private func refreshFinancialMetricsNow() {
    guard monitoringEnabled, financialMonitoringEnabled, !browserOnlyPage else { return }
    if tianchengLogin != nil {
      refreshTianchengFinancialMetrics()
      return
    }
    if !platformIdentified || tianchengLogin != nil {
      identifyPlatform { [weak self] in self?.refreshFinancialMetricsNow() }
      return
    }
    if needsAuthenticatedPageRecovery {
      attemptAuthenticatedPageRecovery()
      scheduleFinancialRefresh(after: Self.financialRefreshInterval)
      return
    }
    guard isStarted, !financePermissionBlocked, !manualAuthenticationRequired, !autoLoginInProgress, !credentialLoginPending else {
      if isStarted { scheduleFinancialRefresh(after: Self.financialRefreshInterval) }
      return
    }
    guard !isRefreshingFinancial else {
      scheduleFinancialRefresh(after: Self.financialRefreshInterval)
      return
    }
    guard let currentURL = webView.url, isMonitorOrigin(currentURL),
      !requiresInteractiveAuthentication(currentURL), !webView.isLoading,
      !currentURL.path.isEmpty, currentURL.path != "/"
    else {
      scheduleFinancialRefresh(after: Self.financialRefreshInterval)
      return
    }

    isRefreshingFinancial = true
    let epoch = authenticationEpoch
    let requestID = UUID()
    financialRequestID = requestID
    webView.callAsyncJavaScript(
      FinanceScript.body,
      arguments: [
        "fallbackToken": credentialStore.profile(for: configuration.id)?.token ?? "",
        "platformID": configuration.id,
        "platformName": configuration.displayName,
      ],
      in: nil,
      in: .page
    ) { [weak self] result in
      DispatchQueue.main.async {
        guard let self else { return }
        guard self.isStarted, self.financialMonitoringEnabled,
          self.authenticationEpoch == epoch, self.financialRequestID == requestID else { return }
        self.isRefreshingFinancial = false
        self.finishFinancialRefresh(result)
        self.recordFinancialQueryContext(result)
        self.compactInactivePageIfNeeded(now: Date())
        self.scheduleFinancialRefresh(after: Self.financialRefreshInterval)
      }
    }
  }

  private func handleTianchengState(_ state: AppMonitorState) {
    if case .browserOnly = state {
      let newlyAuthenticated = !tianchengAuthenticated
      tianchengAuthenticated = true
      if newlyAuthenticated {
        financePermissionBlocked = false
        if financialMonitoringEnabled { emit(.starting("天成已登录，正在获取今日平台损益"), nextScanAt: nil) }
      }
      if financialMonitoringEnabled {
        ensureFinancialRefreshScheduled()
      } else {
        emit(.browserOnly("天成已登录；数据开关关闭，短信接口尚未接入"), nextScanAt: nil)
      }
      return
    }
    if tianchengAuthenticated {
      tianchengAuthenticated = false
      financialRequestID = UUID()
      isRefreshingFinancial = false
      latestDailyFinancialMetrics = nil
    }
    emit(state, nextScanAt: nil)
  }

  private func refreshTianchengFinancialMetrics() {
    guard isStarted, financialMonitoringEnabled, tianchengLogin != nil else { return }
    guard tianchengAuthenticated, !isRefreshingFinancial, !webView.isLoading,
      !isMemoryCompactionInProgress, !isRestoringCompactedPage,
      let url = webView.url, isMonitorOrigin(url), !isMemoryCompacted || compactedTianchengSession
    else {
      scheduleFinancialRefresh(after: Self.financialRefreshInterval)
      return
    }
    isRefreshingFinancial = true
    let requestID = UUID()
    financialRequestID = requestID
    let requestWebView = webView
    requestWebView.callAsyncJavaScript(TianchengFinanceScript.body,
      arguments: ["expectedUsername": credentialStore.profile(for: configuration.id)?.username ?? ""],
      in: nil, in: .page
    ) { [weak self] result in
      DispatchQueue.main.async {
        guard let self, self.isStarted, self.financialMonitoringEnabled,
          self.financialRequestID == requestID, self.webView === requestWebView,
          self.tianchengAuthenticated else { return }
        self.isRefreshingFinancial = false
        self.latestDailyFinancialMetrics = nil
        if case .success(let raw) = result, let payload = raw as? [String: Any] {
          let kind = payload["kind"] as? String ?? "error"
          if kind != "ok" {
            let message = payload["message"] as? String ?? kind
            let key = "tiancheng-error|\(kind)|\(message)"
            if self.lastFinancialQueryAuditKey != key {
              self.lastFinancialQueryAuditKey = key
              let logger = Logger(subsystem: "com.local.sms-success-monitor.public", category: "Finance")
              logger.notice("Tiancheng finance unavailable for \(self.configuration.id, privacy: .public): \(message, privacy: .public)")
            }
          }
          if kind == "ok", let metrics = Self.dailyFinancialMetrics(from: payload) {
            self.latestDailyFinancialMetrics = metrics
            self.emit(.browserOnly("天成平台损益：今日充值、提现及充提差；短信接口尚未接入"), nextScanAt: nil)
            if let context = payload["queryContext"] as? [String: Any],
              let date = context["date"] as? String, let zone = context["timeZone"] as? String {
              let key = "tiancheng|\(metrics.countryID)|\(zone)|\(date)"
              if self.lastFinancialQueryAuditKey != key {
                self.lastFinancialQueryAuditKey = key
                let logger = Logger(subsystem: "com.local.sms-success-monitor.public", category: "Finance")
                logger.notice("Tiancheng profitloss for \(self.configuration.id, privacy: .public): country=\(metrics.countryID, privacy: .public) timezone=\(zone, privacy: .public) date=\(date, privacy: .public) recharge=\(metrics.rechargeAmount) withdraw=\(metrics.withdrawAmount)")
              }
            }
          } else if kind == "auth" {
            self.emit(.authenticationRequired(payload["message"] as? String ?? "天成需要完成页面登录验证"), nextScanAt: nil)
          } else {
            self.emit(.error(payload["message"] as? String ?? "天成会话已变化，等待下次数据查询", Date()), nextScanAt: nil)
          }
        } else {
          self.emit(.error("天成平台损益暂时无法读取", Date()), nextScanAt: nil)
        }
        self.compactInactivePageIfNeeded(now: Date())
        self.scheduleFinancialRefresh(after: Self.financialRefreshInterval)
      }
    }
  }

  private func recordFinancialQueryContext(_ result: Result<Any, Error>) {
    guard case .success(let raw) = result, let payload = raw as? [String: Any],
      payload["kind"] as? String == "ok", let context = payload["queryContext"] as? [String: Any],
      let zone = context["timeZone"] as? String, let date = context["date"] as? String,
      let start = context["start"] as? Double, let finish = context["finish"] as? Double,
      let metrics = latestDailyFinancialMetrics
    else { return }
    let key = "\(metrics.countryID)|\(zone)|\(date)|\(start)|\(finish)"
    guard key != lastFinancialQueryAuditKey else { return }
    lastFinancialQueryAuditKey = key
    let logger = Logger(subsystem: "com.local.sms-success-monitor.public", category: "Finance")
    logger.notice("Paid-record total for \(self.configuration.id, privacy: .public): country=\(metrics.countryID, privacy: .public) timezone=\(zone, privacy: .public) date=\(date, privacy: .public) start=\(start) finish=\(finish) recharge=\(metrics.rechargeAmount) withdraw=\(metrics.withdrawAmount)")
  }

  private func finishFinancialRefresh(_ result: Result<Any, Error>) {
    switch result {
    case .failure(let error):
      latestDailyFinancialMetrics = nil
      NSLog("[SMSMonitor] %@ financial refresh script failed: %@", configuration.id, error.localizedDescription)

    case .success(let rawValue):
      guard let payload = rawValue as? [String: Any],
        let kind = payload["kind"] as? String
      else {
        latestDailyFinancialMetrics = nil
        NSLog("[SMSMonitor] %@ financial refresh returned unrecognized data", configuration.id)
        break
      }

      if kind == "ok" {
        latestDailyFinancialMetrics = Self.dailyFinancialMetrics(from: payload)
        if latestDailyFinancialMetrics != nil { recordSuccessfulSessionRead(at: Date()) }
        if latestDailyFinancialMetrics == nil {
          NSLog("[SMSMonitor] %@ financial refresh missing amount fields", configuration.id)
        } else if !smsMonitoringEnabled, !manualAuthenticationRequired,
          !credentialLoginPending, !autoLoginInProgress,
          let url = webView.url, isMonitorOrigin(url), !requiresInteractiveAuthentication(url)
        {
          // Data-only monitors have no successful SMS scan to replace stale UI state.
          if latestEmittedState?.isDisabled != true {
            Self.authenticationLogger.notice("Data-only status recovered after financial success for \(self.configuration.id, privacy: .public)")
          }
          emit(.disabled, nextScanAt: nil)
          return
        }
      } else if kind == "permission" {
        latestDailyFinancialMetrics = nil
        financePermissionBlocked = true
        let message = payload["message"] as? String ?? "当前账号无财务数据查看权限，已停止财务查询。"
        NSLog("[SMSMonitor] %@ financial refresh permission blocked: %@", configuration.id, message)
      } else {
        latestDailyFinancialMetrics = nil
        if kind == "sessionChanged" {
          lastMetrics = nil
          lastMetricsScannedAt = nil
          emit(.starting("账号会话已变化，已丢弃旧数据"), nextScanAt: nil)
          scheduleNextScan(after: 5)
        }
        if kind == "auth" {
          let message = payload["message"] as? String ?? "今日统计登录态已失效，请重新登录。"
          NSLog("[SMSMonitor] %@ financial refresh requires authentication", configuration.id)
          handleAPIAuthenticationRequired(payload: payload, message: message)
          return
        }
        let message = payload["message"] as? String ?? "今日统计接口读取失败。"
        NSLog("[SMSMonitor] %@ financial refresh failed: %@", configuration.id, message)
      }
    }

    if let latestEmittedState {
      emit(latestEmittedState, nextScanAt: nextScanAt)
    }
  }

  private func recordSuccessfulSessionRead(at date: Date) {
    successfulSessionReadAt = date
    successfulSessionReadEpoch = authenticationEpoch
  }

  private func hasFreshSessionRead(now: Date) -> Bool {
    guard successfulSessionReadEpoch == authenticationEpoch,
      let date = successfulSessionReadAt else { return false }
    let age = now.timeIntervalSince(date)
    return age >= 0 && age <= max(2 * configuration.scanInterval, 60)
  }

  private func compactInactivePageIfNeeded(now: Date, requiresFreshScan: Bool = true) {
    let authenticationPaused: Bool
    if case .authenticationRequired = latestEmittedState {
      authenticationPaused = true
    } else {
      authenticationPaused = false
    }
    let sessionOnlyPage = browserOnlyPage || !monitoringEnabled
      || manualAuthenticationRequired || authenticationPaused
    let freshEnough = !requiresFreshScan || sessionOnlyPage || tianchengAuthenticated || hasFreshSessionRead(now: now)
      || InactivePageMaintenancePolicy.shouldCompact(
      isActive: isPageActive,
      inactiveSince: inactiveSince,
      lastSuccessfulScanAt: lastMetricsScannedAt,
      now: now,
      scanInterval: configuration.scanInterval
    )
    let inactiveLongEnough = !isPageActive
      && inactiveSince.map {
        now.timeIntervalSince($0) >= InactivePageMaintenancePolicy.compactAfter
      } == true
    guard freshEnough, inactiveLongEnough, !isMemoryCompacted,
      memoryCompactionCooldownUntil.map({ $0 <= now }) ?? true,
      !isRestoringCompactedPage, !webView.isLoading,
      !isMemoryCompactionInProgress, !isScanning, !isRefreshingFinancial,
      !PlatformPageOperationActivity.isInUse(webView),
      !autoLoginInProgress, !credentialLoginPending,
      tianchengLogin?.isAuthenticationInProgress != true,
      (!manualAuthenticationRequired || sessionOnlyPage),
      (tianchengLogin == nil || (tianchengAuthenticated && tianchengLogin?.canSuspendForMemory == true)),
      let currentURL = webView.url,
      isMonitorOrigin(currentURL),
      (!requiresInteractiveAuthentication(currentURL) || sessionOnlyPage),
      onWebViewReplacement != nil
    else { return }

    isMemoryCompactionInProgress = true
    let compactionID = UUID()
    memoryCompactionID = compactionID
    let previous = webView
    let epoch = authenticationEpoch
    let capturedInactiveSince = inactiveSince
    let suspendedTianchengLogin = tianchengLogin
    suspendedTianchengLogin?.stop()
    DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak previous] in
      guard let self, self.memoryCompactionID == compactionID, self.webView === previous else { return }
      self.memoryCompactionID = nil
      self.isMemoryCompactionInProgress = false
      if self.isStarted { suspendedTianchengLogin?.start() }
    }
    previous.callAsyncJavaScript(
      "const snapshot = await (async () => {" + TianchengMemoryScript.snapshotGuard + """
      const entries = [];
      for (let index = 0; index < window.sessionStorage.length; index += 1) {
        const key = window.sessionStorage.key(index);
        if (key != null) entries.push([key, window.sessionStorage.getItem(key)]);
      }
      return JSON.stringify(entries);
      })();
      return snapshot === null ? { skip: window.__smsMemorySkipReason || 'guard' } : snapshot;
      """,
      arguments: ["tiancheng": tianchengLogin != nil,
        "expectedUsername": credentialStore.profile(for: configuration.id)?.username ?? ""],
      in: nil,
      in: .page
    ) { [weak self, weak previous] result in
      DispatchQueue.main.async {
        guard let self, let previous, self.webView === previous, self.memoryCompactionID == compactionID else { return }
        self.memoryCompactionID = nil
        self.isMemoryCompactionInProgress = false
        if case .success(let raw) = result, let payload = raw as? [String: String],
          let reason = payload["skip"], ["observer", "edited", "dialog", "operation", "session", "merchant", "verification", "guard"].contains(reason),
          self.lastMemorySkipReason != reason {
          self.lastMemorySkipReason = reason
          Self.memoryLogger.notice("Keeping inactive page for \(self.configuration.id, privacy: .public): \(reason, privacy: .public)")
        }
        guard !self.isPageActive, !self.isMemoryCompacted,
          !self.isRestoringCompactedPage, !previous.isLoading,
          previous.url == currentURL, self.authenticationEpoch == epoch,
          self.inactiveSince == capturedInactiveSince,
          !self.isScanning, !self.isRefreshingFinancial,
          !PlatformPageOperationActivity.isInUse(previous),
          !self.autoLoginInProgress, !self.credentialLoginPending,
          case .success(let rawSnapshot) = result,
          let sessionStorageJSON = rawSnapshot as? String
        else {
          suspendedTianchengLogin?.start()
          return
        }
        self.replaceWithCompactedWebView(
          previous: previous,
          currentURL: currentURL,
          sessionStorageJSON: sessionStorageJSON
        )
      }
    }
  }

  private func replaceWithCompactedWebView(
    previous: WKWebView,
    currentURL: URL,
    sessionStorageJSON: String
  ) {
    guard webView === previous, let onWebViewReplacement else { return }
    let webConfiguration = previous.configuration.copy() as! WKWebViewConfiguration
    webConfiguration.userContentController = previous.configuration.userContentController
    let replacement = WKWebView(frame: previous.frame, configuration: webConfiguration)
    replacement.customUserAgent = previous.customUserAgent
    replacement.allowsBackForwardNavigationGestures = previous.allowsBackForwardNavigationGestures
    replacement.allowsMagnification = previous.allowsMagnification
    replacement.magnification = previous.magnification
    replacement.navigationDelegate = self
    replacement.uiDelegate = previous.uiDelegate

    compactedPageURL = currentURL
    lastMemorySkipReason = nil
    compactedAt = Date()
    compactedTianchengSession = tianchengLogin != nil && tianchengAuthenticated
    lastCompactedSessionCheckAt = nil
    isMemoryCompacted = true
    webView = replacement
    observePageNavigation()
    onWebViewReplacement(previous, replacement)
    previous.stopLoading()
    previous.navigationDelegate = nil
    previous.uiDelegate = nil

    let snapshot = Data(sessionStorageJSON.utf8).base64EncodedString()
    let shellBaseURL = Self.compactedPageBaseURL(for: currentURL)
    replacement.loadHTMLString(
      Self.compactedPageHTML(sessionStorageBase64: snapshot),
      baseURL: shellBaseURL
    )
    Self.memoryLogger.notice(
      "Released inactive WebKit page memory for \(self.configuration.id, privacy: .public)"
    )
  }

  private static func compactedPageBaseURL(for currentURL: URL) -> URL {
    guard var components = URLComponents(url: currentURL, resolvingAgainstBaseURL: false) else {
      return currentURL
    }
    components.path = "/.sms-monitor-memory-shell"
    components.query = nil
    return components.url ?? currentURL
  }

  private static func compactedPageHTML(sessionStorageBase64: String) -> String {
    """
    <!doctype html><html><head><meta charset="utf-8"><title>SMS Monitor</title>
    <script>
    (() => {
      try {
        const bytes = Uint8Array.from(atob("\(sessionStorageBase64)"), c => c.charCodeAt(0));
        for (const [key, value] of JSON.parse(new TextDecoder().decode(bytes))) {
          if (key != null && value != null) sessionStorage.setItem(key, value);
        }
      } catch (_) {}
      window.__smsMonitorMemoryCompacted = true;
    })();
    </script></head><body></body></html>
    """
  }

  private func restoreCompactedPageIfNeeded() {
    guard isMemoryCompacted, !PlatformPageOperationActivity.isInUse(webView) else { return }
    let restoreURL = compactedPageURL ?? configuration.targetURL
    isRestoringCompactedPage = true
    isMemoryCompacted = false
    compactedPageURL = nil
    compactedAt = nil
    compactedTianchengSession = false
    compactedSessionCheckID = nil
    if !isPageActive { inactiveSince = Date() }
    tianchengLogin?.attach(to: webView)
    tianchengLogin?.start()
    Self.memoryLogger.notice(
      "Restoring platform page for \(self.configuration.id, privacy: .public); active=\(self.isPageActive)"
    )
    webView.load(URLRequest(url: restoreURL))
    scheduleInactivePageCompactionIfNeeded()
  }

  private func reloadPlatformPage() {
    if isMemoryCompacted {
      restoreCompactedPageIfNeeded()
    } else {
      webView.reload()
    }
  }

  private func scheduleInactivePageCompactionIfNeeded() {
    memoryCompactionWorkItem?.cancel()
    guard !isPageActive, !isMemoryCompacted else { return }
    let elapsed = inactiveSince.map { max(0, Date().timeIntervalSince($0)) } ?? 0
    let delay = max(0, InactivePageMaintenancePolicy.compactAfter - elapsed)
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.memoryCompactionWorkItem = nil
      self.compactInactivePageIfNeeded(now: Date())
    }
    memoryCompactionWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  func credentialsDidChange() {
    authenticationEpoch = UUID()
    autoLoginOutcomeWorkItem?.cancel()
    autoLoginOutcomeWorkItem = nil
    autoLoginInProgress = false
    autoLoginStage = ""
    if let tianchengLogin {
      if isMemoryCompacted { restoreCompactedPageIfNeeded() }
      if isStarted { tianchengLogin.credentialsDidChange() }
      return
    }
    guard monitoringEnabled else {
      if isStarted {
        platformIdentified = false
        platformDetectionInProgress = false
        identifyPlatform { [weak self] in self?.resumeAuthenticationOnlyIfNeeded() }
      }
      return
    }
    expediteStartupIfNeeded()
    guard !browserOnlyPage else {
      emitBrowserOnlyState()
      return
    }
    authenticationEpoch = UUID()
    authenticatedPageRecoveryID = nil
    activeScanID = nil
    isScanning = false
    isRefreshingFinancial = false
    scanTimeoutWorkItem?.cancel()
    lastMetrics = nil
    lastMetricsScannedAt = nil
    latestDailyFinancialMetrics = nil
    manualAuthenticationRequired = false
    apiAuthenticationValidationAttempted = false
    resetAccountIdentityRecovery()
    smsPermissionBlocked = false
    financePermissionBlocked = false
    captchaAutoLoginAttempts = 0
    totpAutoLoginAttempts = 0
    autoLoginCooldownUntil = nil
    autoLoginInProgress = false
    autoLoginStage = ""
    autoLoginOutcomeWorkItem?.cancel()
    guard let currentURL = webView.url, requiresAuthentication(currentURL) else { return }
    credentialLoginPending = true
    credentialStore.clearToken(for: configuration.id)
    handleAuthenticationRequired("自动登录配置已更新。")
  }

  fileprivate func handleSessionLifecycle(_ message: WKScriptMessage) {
    guard isStarted, !browserOnlyPage, !isMemoryCompacted,
      message.webView === webView, message.frameInfo.isMainFrame,
      message.frameInfo.securityOrigin.host == configuration.targetURL.host
    else { return }
    let payload = message.body as? [String: Any]
    let event = payload?["event"] as? String ?? message.body as? String ?? ""
    let signedOutUsername = payload?["username"] as? String ?? ""
    if event == "ended" || event == "authenticated" {
      Self.authenticationLogger.notice("Session \(event, privacy: .public) for \(self.configuration.id, privacy: .public) at \(self.webView.url?.path ?? "", privacy: .public)")
    }
    NSLog(
      "[SMSMonitor] %@ session lifecycle %@ at %@",
      configuration.id,
      event,
      webView.url?.path ?? "(unknown)"
    )
    if event == "ended" {
      authenticationEpoch = UUID()
      authenticatedPageRecoveryID = nil
      let epoch = authenticationEpoch
      credentialStore.clearToken(for: configuration.id)
      manualAuthenticationRequired = true
      credentialLoginPending = false
      accountIdentityRecoveryPending = signedOutUsername.isEmpty
      accountIdentityConflict = !signedOutUsername.isEmpty
      accountIdentityCheckInProgress = false
      accountIdentityCheckAttempts = 0
      autoLoginInProgress = false
      autoLoginStage = ""
      autoLoginOutcomeWorkItem?.cancel()
      connectionKickoffWorkItem?.cancel()
      scanTimeoutWorkItem?.cancel()
      cancelNextScan()
      financialRefreshWorkItem?.cancel()
      financialRefreshWorkItem = nil
      activeScanID = nil
      isScanning = false
      isRefreshingFinancial = false
      lastMetrics = nil
      lastMetricsScannedAt = nil
      latestDailyFinancialMetrics = nil
      let host = message.frameInfo.securityOrigin.host
      let store = webView.configuration.websiteDataStore.httpCookieStore
      store.getAllCookies { [weak self] cookies in
        guard let self, self.authenticationEpoch == epoch, self.manualAuthenticationRequired else { return }
        let deletion = DispatchGroup()
        for cookie in cookies {
          let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
          if cookie.name.lowercased() == "token", host == domain || host.hasSuffix(".\(domain)") {
            deletion.enter()
            store.delete(cookie) { deletion.leave() }
          }
        }
        deletion.notify(queue: .main) { [weak self] in
          guard let self, self.authenticationEpoch == epoch, self.manualAuthenticationRequired,
            let profile = self.credentialStore.profile(for: self.configuration.id),
            PostLogoutLoginPolicy.shouldResume(
              signedOutUsername: signedOutUsername,
              configuredUsername: profile.username,
              canAutoLogin: profile.canAutoLogin
            )
          else { return }
          self.manualAuthenticationRequired = false
          self.credentialLoginPending = true
          self.resetAccountIdentityRecovery()
          self.captchaAutoLoginAttempts = 0
          self.totpAutoLoginAttempts = 0
          self.autoLoginCooldownUntil = nil
          self.handleAuthenticationRequired("旧 Token 已清除。", progressMessage: "正在使用已保存的同一账号重新登录")
        }
      }
      emit(.authenticationRequired("已退出账号，旧 Token 已作废；如需自动登录，请重新保存自动登录配置。"), nextScanAt: nil)
    } else if event == "authenticated" {
      guard let currentURL = webView.url, !requiresAuthentication(currentURL) else { return }
      authenticatedPageRecoveryID = nil
      manualAuthenticationRequired = false
      apiAuthenticationValidationAttempted = false
      credentialLoginPending = false
      resetAccountIdentityRecovery()
      smsPermissionBlocked = false
      financePermissionBlocked = false
      lastMetrics = nil
      lastMetricsScannedAt = nil
      latestDailyFinancialMetrics = nil
      persistCurrentToken()
      if isStarted {
        ensureFinancialRefreshScheduled()
        if !autoLoginInProgress { scheduleNextScan(after: 0) }
      }
    }
  }

  private func prepareAuthenticationRecovery(from payload: [String: Any]) {
    authenticatedPageRecoveryID = nil
    credentialStore.clearToken(for: configuration.id)
    credentialLoginPending = true
    let manualOnly = payload["manualOnly"] as? Bool == true
    guard manualOnly else {
      manualAuthenticationRequired = false
      resetAccountIdentityRecovery()
      return
    }

    let observedUsername = payload["sessionUsername"] as? String ?? ""
    if let profile = credentialStore.profile(for: configuration.id),
      PostLogoutLoginPolicy.shouldResume(
        signedOutUsername: observedUsername,
        configuredUsername: profile.username,
        canAutoLogin: profile.canAutoLogin
      )
    {
      manualAuthenticationRequired = false
      resetAccountIdentityRecovery()
      captchaAutoLoginAttempts = 0
      totpAutoLoginAttempts = 0
      autoLoginCooldownUntil = nil
      return
    }

    manualAuthenticationRequired = true
    credentialLoginPending = false
    accountIdentityRecoveryPending = observedUsername.isEmpty
    accountIdentityConflict = !observedUsername.isEmpty
    accountIdentityCheckInProgress = false
    accountIdentityCheckAttempts = 0
  }

  private func handleAPIAuthenticationRequired(payload: [String: Any], message: String) {
    latestDailyFinancialMetrics = nil
    let httpStatus = payload["httpStatus"] as? Int ?? 0
    let authCode = payload["authCode"] as? Int ?? 0
    Self.authenticationLogger.notice("API authentication for \(self.configuration.id, privacy: .public): http=\(httpStatus) code=\(authCode) compacted=\(self.isMemoryCompacted) at \(self.webView.url?.path ?? "", privacy: .public)")

    if payload["manualOnly"] as? Bool == true {
      prepareAuthenticationRecovery(from: payload)
      handleAuthenticationRequired(message)
      return
    }

    guard let currentURL = webView.url, !requiresInteractiveAuthentication(currentURL) else {
      prepareAuthenticationRecovery(from: payload)
      handleAuthenticationRequired(message)
      return
    }

    // IP approval and additional verification are not an expired login session.
    // Only an explicit session rejection may validate the page by reloading once.
    let sessionRejected = httpStatus == 401 || authCode == 1012
    if sessionRejected && !apiAuthenticationValidationAttempted {
      apiAuthenticationValidationAttempted = true
      needsImmediateScan = true
      cancelNextScan()
      NSLog(
        "[SMSMonitor] %@ API authentication failed on an authenticated page; reloading once to validate the browser session",
        configuration.id
      )
      emit(.starting("接口登录态异常，正在刷新当前页面确认"), nextScanAt: nil)
      reloadPlatformPage()
      return
    }

    NSLog(
      "[SMSMonitor] %@ API authentication is still failing while the page remains authenticated; automatic login suppressed",
      configuration.id
    )
    scheduleNextScanAfterCurrentRun()
    emit(
      .error("\(message) 已保留当前网页会话，请检查对应页面的验证提示。", Date()),
      nextScanAt: nextScanAt
    )
  }

  private func resetAccountIdentityRecovery() {
    accountIdentityRecoveryPending = false
    accountIdentityConflict = false
    accountIdentityCheckInProgress = false
    accountIdentityCheckAttempts = 0
  }

  private func attemptLoginPageIdentityRecovery() {
    guard manualAuthenticationRequired, accountIdentityRecoveryPending,
      !accountIdentityConflict, !accountIdentityCheckInProgress,
      let currentURL = webView.url, currentURL.path == "/login",
      let profile = credentialStore.profile(for: configuration.id), profile.canAutoLogin
    else { return }

    accountIdentityCheckInProgress = true
    let epoch = authenticationEpoch
    loginAutomation.identity(in: webView) { [weak self] result in
      guard let self, self.authenticationEpoch == epoch else { return }
      self.accountIdentityCheckInProgress = false
      guard self.manualAuthenticationRequired, self.accountIdentityRecoveryPending else { return }

      guard case .success(let identity) = result, !identity.manual else {
        self.accountIdentityRecoveryPending = false
        return
      }
      if identity.username.isEmpty, self.accountIdentityCheckAttempts < 5 {
        self.accountIdentityCheckAttempts += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
          self?.attemptLoginPageIdentityRecovery()
        }
        return
      }
      guard PostLogoutLoginPolicy.shouldResume(
        signedOutUsername: "",
        loginPageUsername: identity.username,
        configuredUsername: profile.username,
        canAutoLogin: profile.canAutoLogin
      ) else {
        self.accountIdentityRecoveryPending = false
        self.accountIdentityConflict = !identity.username.isEmpty
        return
      }

      self.manualAuthenticationRequired = false
      self.credentialLoginPending = true
      self.resetAccountIdentityRecovery()
      self.captchaAutoLoginAttempts = 0
      self.totpAutoLoginAttempts = 0
      self.autoLoginCooldownUntil = nil
      self.handleAuthenticationRequired(
        "登录页账号已确认。",
        progressMessage: "正在使用已保存的同一账号重新登录"
      )
    }
  }

  private func handleAuthenticationRequired(
    _ message: String,
    progressMessage: String = "Token 已失效，正在自动登录"
  ) {
    successfulSessionReadAt = nil
    if isMemoryCompacted {
      restoreCompactedPageIfNeeded()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        self?.handleAuthenticationRequired(message, progressMessage: progressMessage)
      }
      return
    }
    lastMetrics = nil
    lastMetricsScannedAt = nil
    latestDailyFinancialMetrics = nil
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    activeScanID = nil
    scanStartedAt = nil
    isScanning = false
    consecutiveScanFailures = 0
    needsImmediateScan = true
    scheduleNextScan(after: configuration.scanInterval)
    if !isPageActive { scheduleInactivePageCompactionIfNeeded() }

    guard !manualAuthenticationRequired else {
      autoLoginInProgress = false
      autoLoginStage = ""
      autoLoginOutcomeWorkItem?.cancel()
      if accountIdentityRecoveryPending && !accountIdentityConflict {
        if webView.url?.path == "/login" {
          emit(.starting("正在确认登录页账号"), nextScanAt: nextScanAt)
          attemptLoginPageIdentityRecovery()
        } else {
          emit(.starting("正在打开登录页确认账号"), nextScanAt: nextScanAt)
          webView.load(URLRequest(url: loginURL))
        }
        return
      }
      emit(.authenticationRequired("当前账号会话失效，请人工确认登录账号；不会改用旧账号。"), nextScanAt: nextScanAt)
      return
    }
    guard let profile = credentialStore.profile(for: configuration.id), profile.canAutoLogin else {
      NSLog("[SMSMonitor] %@ automatic login skipped: no enabled profile", configuration.id)
      emit(.authenticationRequired("\(message) 请打开对应后台标签完成登录。"), nextScanAt: nextScanAt)
      return
    }
    if let cooldown = autoLoginCooldownUntil {
      if cooldown > Date() {
        emit(
          .authenticationRequired("自动登录连续失败，已暂停至 \(Self.timeText(cooldown))，可检查本地账号配置后重试。"),
          nextScanAt: nextScanAt
        )
        return
      }
      captchaAutoLoginAttempts = 0
      totpAutoLoginAttempts = 0
      autoLoginCooldownUntil = nil
    }

    emit(.starting(progressMessage), nextScanAt: nextScanAt)
    if let currentURL = webView.url, requiresAuthentication(currentURL) {
      attemptAutoLogin(profile: profile, url: currentURL)
    } else {
      webView.load(URLRequest(url: loginURL))
    }
  }

  private func attemptAutoLogin(profile: LocalLoginProfile, url: URL) {
    guard !manualAuthenticationRequired else { return }
    guard !autoLoginInProgress else { return }
    guard profile.canAutoLogin else {
      emit(.authenticationRequired("请先配置本后台的自动登录账号。"), nextScanAt: nextScanAt)
      return
    }
    if url.path == "/unlock-ip" {
      emit(.authenticationRequired("平台要求人工完成 IP 解锁，自动登录已暂停。"), nextScanAt: nextScanAt)
      return
    }
    let isTOTP = url.path == "/ga-auth"
    let attempts = isTOTP ? totpAutoLoginAttempts : captchaAutoLoginAttempts
    let maximumAttempts = isTOTP
      ? AutoLoginAttemptPolicy.maximumTOTPAttempts
      : AutoLoginAttemptPolicy.maximumCaptchaAttempts
    guard attempts < maximumAttempts else {
      pauseAutoLogin(
        phaseName: isTOTP ? "Google 验证码" : "图片验证码",
        maximumAttempts: maximumAttempts
      )
      return
    }

    autoLoginInProgress = true
    loginCompletionDeadline = nil
    emit(
      .starting(
        "正在自动登录（\(isTOTP ? "Google 验证码" : "图片验证码") \(attempts + 1)/\(maximumAttempts)）"
      ),
      nextScanAt: nextScanAt
    )
    let epoch = authenticationEpoch
    loginAutomation.snapshot(in: webView) { [weak self] result in
      guard let self, self.authenticationEpoch == epoch, !self.manualAuthenticationRequired else { return }
      switch result {
      case .failure(let error):
        NSLog("[SMSMonitor] %@ login snapshot failed: %@", self.configuration.id, error.localizedDescription)
        self.retryAutoLogin("无法读取登录页面：\(error.localizedDescription)", reason: "snapshot")
      case .success(let snapshot):
        NSLog("[SMSMonitor] %@ login snapshot kind: %@", self.configuration.id, snapshot.kind)
        switch snapshot.kind {
        case "login":
          self.solveCaptchaAndSubmit(profile: profile, dataURL: snapshot.captchaDataURL)
        case "totp":
          self.generateAndSubmitTOTP(
            profile: profile,
            clockOffsetMilliseconds: snapshot.clockOffsetMilliseconds
          )
        case "manual":
          self.pauseForManualLogin()
        case "authenticated":
          self.confirmAutoLoginCompletion()
        case "unlock-ip":
          self.autoLoginInProgress = false
          self.emit(
            .authenticationRequired("平台要求人工完成 IP 解锁，自动登录已暂停。"),
            nextScanAt: self.nextScanAt
          )
        default:
          self.retryAutoLogin("登录页面状态无法识别")
        }
      }
    }
  }

  private func solveCaptchaAndSubmit(profile: LocalLoginProfile, dataURL: String) {
    guard !dataURL.isEmpty else {
      retryAutoLogin("验证码图片尚未加载", reason: "captcha-not-ready")
      return
    }
    let epoch = authenticationEpoch
    automationRuntime.recognize(dataURL: dataURL) { [weak self] result in
      guard let self, self.authenticationEpoch == epoch, !self.manualAuthenticationRequired else { return }
      switch result {
      case .failure(let error):
        self.retryAutoLogin("本地验证码识别失败：\(error.localizedDescription)", reason: "ocr-error")
      case .success(let captcha):
        guard captcha.range(of: #"^[0-9A-Za-z]{4}$"#, options: .regularExpression) != nil else {
          self.loginAutomation.refreshCaptcha(in: self.webView)
          self.retryAutoLogin("本地验证码识别结果无效", reason: "ocr-invalid")
          return
        }
        self.loginAutomation.submitLogin(
          in: self.webView,
          profile: profile,
          captcha: captcha
        ) { [weak self] submitResult in
          guard let self, self.authenticationEpoch == epoch else { return }
          switch submitResult {
          case .failure(let error):
            self.retryAutoLogin("登录表单提交失败：\(error.localizedDescription)", reason: "password-form")
          case .success(let submission):
            if submission.manual {
              self.pauseForManualLogin()
              return
            }
            guard submission.submitted else {
              self.retryAutoLogin(
                submission.message.isEmpty ? "登录表单尚未准备完成" : submission.message, reason: "password-not-ready"
              )
              return
            }
            self.autoLoginStage = "login"
            self.scheduleAutoLoginOutcomeCheck()
          }
        }
      }
    }
  }

  private func generateAndSubmitTOTP(
    profile: LocalLoginProfile,
    clockOffsetMilliseconds: Double
  ) {
    let epoch = authenticationEpoch
    let secret = profile.totpSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !secret.isEmpty else {
      autoLoginInProgress = false
      emit(
        .authenticationRequired("账号密码已通过，但本地未配置 Google 密钥，请人工完成二次验证。"),
        nextScanAt: nextScanAt
      )
      return
    }
    guard TOTPSecretPolicy.isValid(secret) else {
      autoLoginInProgress = false
      credentialStore.clearToken(for: configuration.id)
      emit(
        .authenticationRequired(
          "Google 密钥格式无效，请重新保存原始 Base32 密钥或完整 otpauth:// 链接。"
        ),
        nextScanAt: nextScanAt
      )
      return
    }
    let serverOffset = clockOffsetMilliseconds.isFinite
      && abs(clockOffsetMilliseconds) <= 43_200_000
      ? clockOffsetMilliseconds / 1_000
      : 0
    let retryOffsets = [0, -30, 30, -60, 60]
    let offset = serverOffset
      + Double(retryOffsets[min(totpAutoLoginAttempts, retryOffsets.count - 1)])
    NSLog(
      "[SMSMonitor] %@ TOTP attempt %d using server offset %.1f seconds and retry offset %d seconds",
      configuration.id,
      totpAutoLoginAttempts + 1,
      serverOffset,
      retryOffsets[min(totpAutoLoginAttempts, retryOffsets.count - 1)]
    )
    let adjustedNow = Date().addingTimeInterval(TimeInterval(offset))
    let cyclePosition = adjustedNow.timeIntervalSince1970.truncatingRemainder(dividingBy: 30)
    let delay = cyclePosition > 24 ? 6.5 : 0
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      guard let self, self.authenticationEpoch == epoch else { return }
      guard self.autoLoginInProgress else { return }
      self.automationRuntime.generateCurrentTOTP(secret: secret, clockOffset: offset) { [weak self] result in
        guard let self, self.authenticationEpoch == epoch, !self.manualAuthenticationRequired else { return }
        switch result {
        case .failure(let error):
          NSLog("[SMSMonitor] %@ TOTP generation failed: %@", self.configuration.id, error.localizedDescription)
          self.retryAutoLogin("Google 动态码生成失败：\(error.localizedDescription)", reason: "totp-runtime")
        case .success(let code):
          self.loginAutomation.submitTOTP(in: self.webView, code: code) { [weak self] submitResult in
            guard let self, self.authenticationEpoch == epoch else { return }
            guard (try? submitResult.get()) == true else {
              NSLog("[SMSMonitor] %@ TOTP form submission was not accepted", self.configuration.id)
              self.retryAutoLogin("Google 验证页面尚未准备完成", reason: "totp-form")
              return
            }
            NSLog("[SMSMonitor] %@ TOTP form submitted", self.configuration.id)
            self.autoLoginStage = "totp"
            self.scheduleAutoLoginOutcomeCheck()
          }
        }
      }
    }
  }

  private func scheduleAutoLoginOutcomeCheck(after delay: TimeInterval = 7) {
    autoLoginOutcomeWorkItem?.cancel()
    let epoch = authenticationEpoch
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.authenticationEpoch == epoch, !self.manualAuthenticationRequired else { return }
      self.autoLoginInProgress = false
      guard let currentURL = self.webView.url else {
        self.retryAutoLogin("登录后页面没有返回有效地址")
        return
      }
      if self.requiresAuthentication(currentURL) {
        if currentURL.path == "/ga-auth", self.autoLoginStage != "totp",
          let profile = self.credentialStore.profile(for: self.configuration.id)
        {
          self.autoLoginStage = ""
          self.attemptAutoLogin(profile: profile, url: currentURL)
        } else if currentURL.path == "/ga-auth" {
          self.retryAutoLogin("Google 验证未通过，正在尝试备用时间窗口", reason: "totp-not-confirmed")
        } else {
          self.loginAutomation.refreshCaptcha(in: self.webView)
          self.retryAutoLogin("登录尚未通过，正在更换验证码重试", reason: "password-not-confirmed")
        }
        return
      }
      self.confirmAutoLoginCompletion()
    }
    autoLoginOutcomeWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  private func confirmAutoLoginCompletion() {
    guard !manualAuthenticationRequired,
      let url = webView.url, isMonitorOrigin(url), !requiresAuthentication(url),
      let profile = credentialStore.profile(for: configuration.id)
    else { return }
    if let cooldown = autoLoginCooldownUntil, cooldown > Date() { return }
    if loginCompletionDeadline == nil {
      loginCompletionDeadline = Date().addingTimeInterval(30)
    }
    guard Date() < loginCompletionDeadline! else {
      autoLoginInProgress = false
      autoLoginCooldownUntil = Date().addingTimeInterval(Self.autoLoginCooldown)
      autoLoginOutcomeWorkItem?.cancel()
      emit(.authenticationRequired("登录后页面或会话未就绪，已暂停自动重试；不会重新提交账号密码。"), nextScanAt: nextScanAt)
      return
    }
    autoLoginInProgress = true
    // NPG visits / between password login, Google verification and the app
    // route. A completed document navigation is not completed authentication.
    guard !webView.isLoading, !url.path.isEmpty, url.path != "/" else {
      scheduleAutoLoginOutcomeCheck(after: 1)
      return
    }
    let epoch = authenticationEpoch
    loginAutomation.extractToken(in: webView, expectedUsername: profile.username) { [weak self] token in
      guard let self, self.authenticationEpoch == epoch, !self.manualAuthenticationRequired else { return }
      guard self.webView.url == url, !self.webView.isLoading, !token.isEmpty else {
        self.scheduleAutoLoginOutcomeCheck(after: 1)
        return
      }
      self.completeAutoLogin(token: token)
    }
  }

  private func retryAutoLogin(_ message: String, reason: String = "page-state") {
    guard !manualAuthenticationRequired else { return }
    NSLog("[SMSMonitor] %@ automatic login retry: %@", configuration.id, message)
    let epoch = authenticationEpoch
    autoLoginInProgress = false
    autoLoginStage = ""
    let isTOTP = webView.url?.path == "/ga-auth"
    let phaseName = isTOTP ? "Google 验证码" : "图片验证码"
    let maximumAttempts = isTOTP
      ? AutoLoginAttemptPolicy.maximumTOTPAttempts
      : AutoLoginAttemptPolicy.maximumCaptchaAttempts
    if isTOTP {
      totpAutoLoginAttempts += 1
    } else {
      captchaAutoLoginAttempts += 1
    }
    let attempts = isTOTP ? totpAutoLoginAttempts : captchaAutoLoginAttempts
    Self.authenticationLogger.notice("NPG login retry for \(self.configuration.id, privacy: .public); reason=\(reason, privacy: .public); attempt=\(attempts)")
    guard attempts < maximumAttempts else {
      pauseAutoLogin(
        phaseName: phaseName,
        maximumAttempts: maximumAttempts,
        detail: message
      )
      return
    }
    emit(
      .starting("\(message)，将继续尝试\(phaseName)（\(attempts + 1)/\(maximumAttempts)）"),
      nextScanAt: nextScanAt
    )
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self, let currentURL = self.webView.url,
        self.authenticationEpoch == epoch,
        let profile = self.credentialStore.profile(for: self.configuration.id)
      else { return }
      self.attemptAutoLogin(profile: profile, url: currentURL)
    }
  }

  private func pauseAutoLogin(
    phaseName: String,
    maximumAttempts: Int,
    detail: String = ""
  ) {
    autoLoginInProgress = false
    autoLoginStage = ""
    let cooldown = Date().addingTimeInterval(Self.autoLoginCooldown)
    autoLoginCooldownUntil = cooldown
    Self.authenticationLogger.notice("NPG login cooldown for \(self.configuration.id, privacy: .public); phase=\(phaseName, privacy: .public); attempts=\(maximumAttempts)")
    let suffix = detail.isEmpty ? "" : "（\(detail)）"
    emit(
      .authenticationRequired(
        "\(phaseName)已连续失败 \(maximumAttempts) 次\(suffix)，请人工处理；自动登录暂停至 \(Self.timeText(cooldown))。"
      ),
      nextScanAt: nextScanAt
    )
  }

  private func pauseForManualLogin() {
    autoLoginInProgress = false
    autoLoginStage = ""
    autoLoginOutcomeWorkItem?.cancel()
    Self.authenticationLogger.notice("NPG login paused for trusted user input: \(self.configuration.id, privacy: .public)")
    emit(
      .authenticationRequired("检测到人工输入，自动登录已暂停，请完成验证码登录。"),
      nextScanAt: nextScanAt
    )
  }

  private func completeAutoLogin(token: String) {
    authenticationEpoch = UUID()
    authenticatedPageRecoveryID = nil
    activeScanID = nil
    isScanning = false
    isRefreshingFinancial = false
    scanTimeoutWorkItem?.cancel()
    loginCompletionDeadline = nil
    credentialLoginPending = false
    apiAuthenticationValidationAttempted = false
    manualAuthenticationRequired = false
    resetAccountIdentityRecovery()
    autoLoginInProgress = false
    autoLoginStage = ""
    captchaAutoLoginAttempts = 0
    totpAutoLoginAttempts = 0
    autoLoginCooldownUntil = nil
    autoLoginOutcomeWorkItem?.cancel()
    NSLog("[SMSMonitor] %@ login confirmed at %@; recovery flag cleared", configuration.id, webView.url?.path ?? "")
    Self.authenticationLogger.notice("Login confirmed for \(self.configuration.id, privacy: .public) at \(self.webView.url?.path ?? "", privacy: .public); active=\(self.isPageActive)")
    needsImmediateScan = true
    if !token.isEmpty {
      credentialStore.updateToken(token, for: configuration.id)
    }
    persistCurrentToken()
    ensureFinancialRefreshScheduled()
    emit(.starting("自动登录成功，正在恢复监控"), nextScanAt: nextScanAt)
    guard let currentURL = webView.url, isMonitorOrigin(currentURL) else {
      webView.load(URLRequest(url: configuration.targetURL))
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
      self?.scanNow()
    }
  }

  private var needsAuthenticatedPageRecovery: Bool {
    guard !autoLoginInProgress else { return false }
    if manualAuthenticationRequired || credentialLoginPending { return true }
    if case .authenticationRequired = latestEmittedState { return true }
    return false
  }

  private func attemptAuthenticatedPageRecovery() {
    guard isStarted, monitoringEnabled, !browserOnlyPage, !isMemoryCompacted,
      needsAuthenticatedPageRecovery, !isScanning, !isRefreshingFinancial,
      authenticatedPageRecoveryID == nil,
      let currentURL = webView.url, isMonitorOrigin(currentURL),
      !currentURL.path.isEmpty, currentURL.path != "/",
      currentURL.path != "/.sms-monitor-memory-shell",
      !requiresInteractiveAuthentication(currentURL), !webView.isLoading
    else { return }

    let recoveryID = UUID()
    let epoch = authenticationEpoch
    let expectedUsername = credentialStore.profile(for: configuration.id)?.username ?? ""
    authenticatedPageRecoveryID = recoveryID
    webView.callAsyncJavaScript(
      AuthenticatedPageSessionScript.body,
      arguments: ["expectedUsername": expectedUsername],
      in: nil,
      in: .page
    ) { [weak self] result in
      DispatchQueue.main.async {
        guard let self, self.authenticatedPageRecoveryID == recoveryID else { return }
        self.authenticatedPageRecoveryID = nil
        guard self.isStarted, self.monitoringEnabled, self.authenticationEpoch == epoch,
          self.needsAuthenticatedPageRecovery,
          self.webView.url == currentURL, !self.webView.isLoading,
          case .success(let rawValue) = result,
          let payload = rawValue as? [String: Any]
        else { return }
        let kind = payload["kind"] as? String ?? "invalid"
        guard kind == "authenticated",
          let token = payload["token"] as? String, !token.isEmpty
        else {
          NSLog(
            "[SMSMonitor] %@ authenticated page recovery rejected: %@",
            self.configuration.id,
            kind
          )
          return
        }

        self.authenticationEpoch = UUID()
        self.manualAuthenticationRequired = false
        self.credentialLoginPending = false
        self.loginCompletionDeadline = nil
        self.autoLoginInProgress = false
        self.autoLoginStage = ""
        self.autoLoginCooldownUntil = nil
        self.autoLoginOutcomeWorkItem?.cancel()
        self.captchaAutoLoginAttempts = 0
        self.totpAutoLoginAttempts = 0
        self.resetAccountIdentityRecovery()
        self.apiAuthenticationValidationAttempted = false
        self.smsPermissionBlocked = false
        self.financePermissionBlocked = false
        self.lastMetrics = nil
        self.lastMetricsScannedAt = nil
        self.latestDailyFinancialMetrics = nil
        self.needsImmediateScan = true
        if !expectedUsername.isEmpty {
          self.credentialStore.updateToken(token, for: self.configuration.id)
        }
        NSLog(
          "[SMSMonitor] %@ recovered an authenticated page after stale native login state",
          self.configuration.id
        )
        Self.authenticationLogger.notice("Authenticated page recovery for \(self.configuration.id, privacy: .public); pending login cleared without resubmitting credentials")
        self.emit(.starting("已确认当前页面登录账号，正在恢复监控"), nextScanAt: nil)
        self.ensureFinancialRefreshScheduled()
        self.scheduleNextScan(after: 0)
      }
    }
  }

  private func reconcileAuthenticatedBusinessPageIfNeeded() {
    guard isStarted, monitoringEnabled, !browserOnlyPage, !isMemoryCompacted, tianchengLogin == nil,
      let currentURL = webView.url, isMonitorOrigin(currentURL),
      !currentURL.path.isEmpty, currentURL.path != "/",
      currentURL.path != "/.sms-monitor-memory-shell",
      !requiresInteractiveAuthentication(currentURL), !webView.isLoading
    else { return }

    if needsAuthenticatedPageRecovery {
      attemptAuthenticatedPageRecovery()
    }
  }

  private func persistCurrentToken() {
    guard !manualAuthenticationRequired else { return }
    guard let currentURL = webView.url, !requiresAuthentication(currentURL) else { return }
    let epoch = authenticationEpoch
    guard let profile = credentialStore.profile(for: configuration.id) else { return }
    loginAutomation.extractToken(in: webView, expectedUsername: profile.username) { [weak self] token in
      guard let self, self.authenticationEpoch == epoch, !self.manualAuthenticationRequired else { return }
      guard self.credentialStore.profile(for: self.configuration.id)?.username == profile.username else { return }
      if !token.isEmpty {
        self.credentialStore.updateToken(token, for: self.configuration.id)
        return
      }
    }
  }

  private func persistCookieToken() {
    guard let host = configuration.targetURL.host else { return }
    webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
      guard let self else { return }
      let token = cookies.first { cookie in
        let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let matchesHost = host == domain || host.hasSuffix(".\(domain)")
        return matchesHost && cookie.name.lowercased() == "token" && cookie.value.count > 12
      }?.value ?? ""
      guard !token.isEmpty else { return }
      DispatchQueue.main.async {
        self.credentialStore.updateToken(token, for: self.configuration.id)
      }
    }
  }

  private var loginURL: URL {
    var components = URLComponents(
      url: configuration.targetURL,
      resolvingAgainstBaseURL: false
    )
    components?.path = "/login"
    components?.query = nil
    return components?.url ?? configuration.targetURL
  }

  private var monitoringPageURL: URL {
    guard var components = URLComponents(url: configuration.targetURL, resolvingAgainstBaseURL: false)
    else { return configuration.targetURL }
    if ["/", "/login", "/ga-auth", "/unlock-ip"].contains(components.path) {
      components.path = "/sms-record-list"
    }
    return components.url ?? configuration.targetURL
  }

  private static func timeText(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss"
    return formatter.string(from: date)
  }

  private func scheduleNextScan(after delay: TimeInterval) {
    guard smsMonitoringEnabled else { return }
    nextScanWorkItem?.cancel()
    let safeDelay = max(0, delay)
    nextScanAt = Date().addingTimeInterval(safeDelay)
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.nextScanWorkItem = nil
      self.nextScanAt = nil
      self.scanNow()
    }
    nextScanWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + safeDelay, execute: item)
  }

  private func cancelNextScan() {
    nextScanWorkItem?.cancel()
    nextScanWorkItem = nil
    nextScanAt = nil
  }

  private func scheduleNextScanAfterCurrentRun() {
    let duration = scanStartedAt.map { max(0, Date().timeIntervalSince($0)) } ?? 0
    scanStartedAt = nil
    scheduleNextScan(
      after: MonitorRefreshPolicy.nextScanDelay(
        scanInterval: configuration.scanInterval,
        scanDuration: duration
      )
    )
  }

  private func scheduleScanTimeout(for scanID: UUID) {
    scanTimeoutWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.activeScanID == scanID else { return }
      self.scanTimeoutWorkItem = nil
      self.activeScanID = nil
      self.scanStartedAt = nil
      self.isScanning = false
      self.consecutiveScanFailures += 1
      self.needsImmediateScan = true
      self.scheduleNextScan(after: self.configuration.scanInterval)
      let seconds = Int(Self.maximumScanDuration)
      let message = "扫描超过 \(seconds) 秒；正在自动重载后台连接。"
      NSLog("[SMSMonitor] %@ scan timeout: %@", self.configuration.id, message)
      self.emit(.error(message, Date()), nextScanAt: self.nextScanAt)
      self.reloadPlatformPage()
    }
    scanTimeoutWorkItem = item
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.maximumScanDuration,
      execute: item
    )
  }

  private func emit(_ state: AppMonitorState, nextScanAt: Date?) {
    latestEmittedState = state
    onStateChange?(state, nextScanAt)
    if case .authenticationRequired = state, !isPageActive {
      scheduleInactivePageCompactionIfNeeded()
    }
  }

  private func emitMockState() {
    let scenario = mockScenario?.lowercased() ?? "healthy"
    if scenario == "fleet" {
      if configuration.id == "cg02" {
        emit(.authenticationRequired("等待登录"), nextScanAt: nil)
        return
      }
      if configuration.id == "cg04" {
        emit(.error("连接超时，等待重试。", Date()), nextScanAt: Date().addingTimeInterval(60))
        return
      }
    }

    let mockSuccessCounts: [String: Int] = [
      "bills02-otp": 69,
      "bills": 154,
      "bills3": 82,
      "bills4": 131,
      "cg01": 96,
      "cg03-nine01": 176,
      "bs01": 143,
    ]
    let defaultSuccessCount = scenario == "alert" ? 82 : 154
    let configuredSuccessCount =
      scenario == "fleet"
      ? mockSuccessCounts[configuration.id, default: defaultSuccessCount]
      : defaultSuccessCount
    let successRate = Double(configuredSuccessCount) / Double(configuration.sampleLimit)
    let successCount = min(sampleLimit, Int((Double(sampleLimit) * successRate).rounded()))
    let statuses =
      Array(repeating: "SUCCESS", count: successCount)
      + Array(repeating: "SENT", count: sampleLimit - successCount)
    let metrics = MetricsCalculator.calculate(
      statuses: statuses,
      sampleLimit: sampleLimit
    )
    lastMetrics = metrics
    let state: AppMonitorState =
      metrics.shouldAlert(threshold: configuration.alertThreshold)
      ? .alert(metrics, Date())
      : .healthy(metrics, Date())
    emit(state, nextScanAt: Date().addingTimeInterval(configuration.scanInterval))
  }

  private func requiresAuthentication(_ url: URL) -> Bool {
    ["/login", "/ga-auth", "/unlock-ip"].contains(url.path)
  }

  private func requiresInteractiveAuthentication(_ url: URL) -> Bool {
    requiresAuthentication(url)
  }

  private func resumeAuthenticationOnlyIfNeeded() {
    guard isStarted, !monitoringEnabled, let url = webView.url, isMonitorOrigin(url),
      requiresAuthentication(url)
    else { return }
    NSLog(
      "[SMSMonitor] %@ resuming authentication-only login at %@",
      configuration.id, url.path
    )
    handleAuthenticationRequired(
      "平台需要重新登录。",
      progressMessage: "正在使用已保存账号登录当前页面"
    )
  }

  private func isMonitorOrigin(_ url: URL) -> Bool {
    url.scheme == configuration.targetURL.scheme
      && url.host == configuration.targetURL.host
      && url.port == configuration.targetURL.port
  }

  private func identifyPlatform(continueNPG: @escaping () -> Void) {
    guard isStarted, let url = webView.url, isMonitorOrigin(url) else { return }
    if let tianchengLogin { tianchengLogin.start(); return }
    // A SPA can finish navigation before its platform markers are mounted.
    // Browser-only is a safe fallback, not a permanent identification result.
    if platformIdentified && !browserOnlyPage { continueNPG(); return }
    guard !platformDetectionInProgress else { return }
    platformDetectionInProgress = true
    let detectionWebView = webView
    let detectionEpoch = authenticationEpoch
    TianchengLoginController.detect(in: detectionWebView) { [weak self] detected in
      guard let self else { return }
      self.platformDetectionInProgress = false
      guard self.isStarted, self.webView === detectionWebView,
        self.authenticationEpoch == detectionEpoch,
        self.webView.url == url, self.isMonitorOrigin(url) else { return }
      guard let detected else {
        if self.monitoringEnabled {
          self.scheduleNextScan(after: 5)
        } else {
          self.scheduleAuthenticationMaintenance()
        }
        return
      }
      self.platformIdentified = true
      if detected {
        self.browserOnlyPage = false
        Self.authenticationLogger.notice("Identified Tiancheng platform for \(self.configuration.id, privacy: .public)")
        self.cancelNextScan()
        self.financialRefreshWorkItem?.cancel()
        self.financialRefreshWorkItem = nil
        self.latestDailyFinancialMetrics = nil
        self.lastMetrics = nil
        self.lastMetricsScannedAt = nil
        self.tianchengLogin = TianchengLoginController(
          webView: self.webView, origin: self.configuration.targetURL,
          credentialID: self.configuration.id, store: self.credentialStore,
          runtime: self.automationRuntime, isPageActive: { [weak self] in self?.isPageActive ?? false }
        ) { [weak self] state in self?.handleTianchengState(state) }
        self.tianchengLogin?.start()
      } else if self.monitoringEnabled {
        if PlatformRoutingPolicy.shouldUseNPGMonitoring(
          configurationID: self.configuration.id,
          targetURL: self.configuration.targetURL
        ) {
          continueNPG()
          self.ensureFinancialRefreshScheduled()
        } else if !self.browserOnlyPage {
          self.enterBrowserOnlyMode()
        }
      } else {
        continueNPG()
      }
    }
  }

  private func scheduleAuthenticationMaintenance(after delay: TimeInterval = 5) {
    authenticationDetectionWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.isStarted else { return }
      self.authenticationDetectionWorkItem = nil
      self.maintainAuthentication()
      self.scheduleAuthenticationMaintenance()
    }
    authenticationDetectionWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  private func checkCompactedTianchengSession(now: Date) {
    guard compactedSessionCheckID == nil,
      lastCompactedSessionCheckAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true,
      !isScanning, !isRefreshingFinancial, !PlatformPageOperationActivity.isInUse(webView)
    else { return }
    let id = UUID(), epoch = authenticationEpoch, view = webView
    let profile = credentialStore.profile(for: configuration.id)
    compactedSessionCheckID = id
    lastCompactedSessionCheckAt = now
    DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak view] in
      guard let self, self.compactedSessionCheckID == id else { return }
      self.compactedSessionCheckID = nil
      guard self.isStarted, self.isMemoryCompacted, self.webView === view,
        self.authenticationEpoch == epoch, self.credentialStore.profile(for: self.configuration.id) == profile,
        !PlatformPageOperationActivity.isInUse(self.webView) else { return }
      self.memoryCompactionCooldownUntil = Date().addingTimeInterval(300)
      self.restoreCompactedPageIfNeeded()
    }
    view.callAsyncJavaScript(TianchengMemoryScript.probe,
      arguments: ["expectedUsername": profile?.username ?? ""], in: nil, in: .page
    ) { [weak self] result in
      DispatchQueue.main.async {
        guard let self, self.compactedSessionCheckID == id else { return }
        self.compactedSessionCheckID = nil
        guard self.isStarted, self.isMemoryCompacted, self.compactedTianchengSession,
          self.webView === view, self.authenticationEpoch == epoch,
          self.credentialStore.profile(for: self.configuration.id) == profile else { return }
        let state = (try? result.get()) as? String ?? "unavailable"
        if state == "valid" {
          Self.memoryLogger.notice("Lightweight Tiancheng session valid for \(self.configuration.id, privacy: .public)")
          return
        }
        // An operation lease always wins, including one acquired while the GET was in flight.
        guard !PlatformPageOperationActivity.isInUse(view), state != "blocked" else { return }
        self.memoryCompactionCooldownUntil = Date().addingTimeInterval(state == "expired" || state == "auth" ? 60 : 300)
        Self.memoryLogger.notice("Waking Tiancheng session for \(self.configuration.id, privacy: .public): \(state, privacy: .public)")
        self.restoreCompactedPageIfNeeded()
      }
    }
  }

  private func maintainAuthentication(now: Date = Date()) {
    guard isStarted, mockScenario == nil,
      !isMemoryCompactionInProgress, !isRestoringCompactedPage,
      !webView.isLoading, !autoLoginInProgress else { return }
    let canAutoLogin = credentialStore.profile(for: configuration.id)?.canAutoLogin == true
    if isMemoryCompacted {
      if isPageActive {
        // A user may select or detach the page while a read/write lease is ending.
        if !isScanning, !isRefreshingFinancial, !PlatformPageOperationActivity.isInUse(webView) {
          restoreCompactedPageIfNeeded()
        }
        return
      }
      if compactedTianchengSession {
        checkCompactedTianchengSession(now: now)
        return
      }
      // Successful authenticated reads in this shell already check the session.
      // Keep the fallback wake-up when reads stop, credentials change or auth fails.
      if hasFreshSessionRead(now: now), let compactedAt, let successfulSessionReadAt,
        successfulSessionReadAt >= compactedAt,
        compactedPageURL.map(requiresAuthentication) != true {
        return
      }
      // A lightweight shell cannot receive the site's session-expiry redirect.
      // Wake it periodically without selecting the user's tab or enabling monitoring.
      guard BackgroundAuthenticationPolicy.shouldRestore(
        canAutoLogin: canAutoLogin,
        blocked: accountIdentityConflict || (manualAuthenticationRequired && !accountIdentityRecoveryPending)
          || compactedPageURL?.path == "/unlock-ip"
          || tianchengLogin?.isPausedForManualAuthentication == true,
        cooldownUntil: autoLoginCooldownUntil,
        compactedAt: compactedAt,
        knownExpired: compactedPageURL.map(requiresAuthentication) == true,
        now: now
      ), !isScanning, !isRefreshingFinancial, !PlatformPageOperationActivity.isInUse(webView) else { return }
      restoreCompactedPageIfNeeded()
      return
    }
    if browserOnlyPage {
      identifyPlatform {}
      return
    }
    guard canAutoLogin || isPageActive else { return }
    guard let url = webView.url else {
      if !monitoringEnabled { connectAuthenticationOnlyPage() }
      return
    }
    guard isMonitorOrigin(url) else { return }
    if let tianchengLogin {
      tianchengLogin.start()
      compactInactivePageIfNeeded(now: now)
      return
    }
    if requiresAuthentication(url), canAutoLogin {
      if !isPageActive, !manualAuthenticationRequired, autoLoginCooldownUntil.map({ $0 <= now }) ?? true {
        Self.authenticationLogger.notice("Recovering expired background session for \(self.configuration.id, privacy: .public)")
      }
      handleAuthenticationRequired("平台登录已过期，正在后台恢复。")
    } else if !platformIdentified {
      identifyPlatform {}
    }
  }

  private func enterBrowserOnlyMode() {
    let newlyUnidentified = !browserOnlyPage
    browserOnlyPage = true
    cancelNextScan()
    connectionKickoffWorkItem?.cancel()
    connectionKickoffWorkItem = nil
    connectionKickoffDeadline = nil
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    financialRefreshWorkItem?.cancel()
    financialRefreshWorkItem = nil
    activeScanID = nil
    scanStartedAt = nil
    isScanning = false
    isRefreshingFinancial = false
    latestDailyFinancialMetrics = nil
    lastMetrics = nil
    lastMetricsScannedAt = nil
    if newlyUnidentified {
      Self.authenticationLogger.notice("Platform not yet identified for \(self.configuration.id, privacy: .public); monitoring queries paused")
    }
    emitBrowserOnlyState()
    scheduleInactivePageCompactionIfNeeded()
  }

  private func emitBrowserOnlyState() {
    emit(
      .browserOnly("仅浏览页面；未识别为已接入平台，不发送短信或财务查询。"),
      nextScanAt: nil
    )
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard webView === self.webView else { return }
    isRestoringCompactedPage = false
    guard let url = webView.url else { return }
    NSLog(
      "[SMSMonitor] %@ navigation finished at %@%@",
      configuration.id,
      url.host ?? "(unknown)",
      url.path
    )
    guard !isMemoryCompacted else { return }

    if !monitoringEnabled, requiresAuthentication(url) {
      resumeAuthenticationOnlyIfNeeded()
      return
    }

    if browserOnlyPage {
      emitBrowserOnlyState()
      identifyPlatform {}
      return
    }

    if !platformIdentified || tianchengLogin != nil {
      identifyPlatform { [weak self] in self?.webView(webView, didFinish: navigation) }
      return
    }

    guard monitoringEnabled else {
      resumeAuthenticationOnlyIfNeeded()
      return
    }

    if requiresInteractiveAuthentication(url) {
      Self.authenticationLogger.notice("Authentication page for \(self.configuration.id, privacy: .public) at \(url.path, privacy: .public)")
      handleAuthenticationRequired("平台需要重新登录。")
      return
    }

    guard isMonitorOrigin(url) else { return }
    if manualAuthenticationRequired {
      attemptAuthenticatedPageRecovery()
      return
    }
    if autoLoginInProgress || !autoLoginStage.isEmpty || credentialLoginPending {
      scheduleAutoLoginOutcomeCheck(after: 1)
      return
    }
    persistCurrentToken()
    ensureFinancialRefreshScheduled()
    reconcileAuthenticatedBusinessPageIfNeeded()
    guard needsImmediateScan else { return }
    scheduleConnectionKickoff()
  }

  func webView(
    _ webView: WKWebView,
    didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    guard webView === self.webView else { return }
    isRestoringCompactedPage = false
    guard monitoringEnabled else { return }
    needsImmediateScan = true
    handleScanFailure("平台页面加载失败：\(error.localizedDescription)")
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

  // WebKit context-menu downloads bypass the public navigation conversion callbacks.
  @objc(_webView:contextMenuDidCreateDownload:)
  func contextMenuDownload(_ webView: WKWebView, didCreate download: WKDownload) {
    PlatformDownloadCoordinator.shared.attach(download)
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

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard webView === self.webView else { return }
    if browserOnlyPage {
      emitBrowserOnlyState()
      reloadPlatformPage()
      return
    }
    if !monitoringEnabled {
      tianchengLogin?.stop()
      tianchengLogin = nil
      tianchengAuthenticated = false
      platformIdentified = false
      platformDetectionInProgress = false
      reloadPlatformPage()
      return
    }
    scanTimeoutWorkItem?.cancel()
    scanTimeoutWorkItem = nil
    activeScanID = nil
    scanStartedAt = nil
    isScanning = false
    autoLoginInProgress = false
    autoLoginStage = ""
    autoLoginOutcomeWorkItem?.cancel()
    consecutiveScanFailures = 0
    needsImmediateScan = true
    scheduleNextScan(after: configuration.scanInterval)
    emit(.error("平台页面进程已重启，正在恢复。", Date()), nextScanAt: nextScanAt)
    reloadPlatformPage()
  }
}

final class MonitorController {
  let configurations: [MonitorConfiguration]
  var onStateChange: ((FleetMonitorSnapshot, String?) -> Void)?
  var onSampleLimitChange: ((Int) -> Void)?
  private(set) var sampleLimit: Int

  private static let sampleLimitDefaultsKey = "SMSMonitorSampleLimit.v1"
  private static let disabledModuleIDsDefaultsKey = "SMSMonitorDisabledModuleIDs.v1"
  private static let disabledFinancialModuleIDsDefaultsKey = "SMSMonitorDisabledFinancialModuleIDs.v1"
  private let credentialStore: LocalCredentialStore
  private let automationRuntime: LocalAutomationRuntime
  private let loginAutomation: LoginPageAutomation
  private var monitorsByID: [String: ModuleMonitorController]
  private var orderedMonitorIDs: [String]
  private let workspaceController: PlatformWorkspaceController
  private var snapshotsByID: [String: ModuleMonitorSnapshot]
  private var activityToken: NSObjectProtocol?
  private var hasStarted = false
  private var healthCheckWorkItem: DispatchWorkItem?
  private let googleEnrollment = GoogleEnrollmentProbe()
  private var googleEnrollmentTimer: Timer?
  private var disabledModuleIDs: Set<String>
  private var disabledFinancialModuleIDs: Set<String>

  init(configurations: [MonitorConfiguration]) {
    self.configurations = configurations
    let storedLimit = UserDefaults.standard.integer(forKey: Self.sampleLimitDefaultsKey)
    let initialSampleLimit = SampleLimitPolicy.normalize(
      storedLimit == 0 ? SampleLimitPolicy.defaultValue : storedLimit
    )
    self.sampleLimit = initialSampleLimit
    let storedDisabledModuleIDs = Set(configurations.map(\.id))
    self.disabledModuleIDs = storedDisabledModuleIDs
    let storedDisabledFinancialModuleIDs = storedDisabledModuleIDs
    self.disabledFinancialModuleIDs = storedDisabledFinancialModuleIDs

    let credentialStore = LocalCredentialStore()
    let automationRuntime = LocalAutomationRuntime()
    let loginAutomation = LoginPageAutomation()
    self.credentialStore = credentialStore
    self.automationRuntime = automationRuntime
    self.loginAutomation = loginAutomation
    let monitors = configurations.map {
      ModuleMonitorController(
        configuration: $0,
        sampleLimit: initialSampleLimit,
        credentialStore: credentialStore,
        automationRuntime: automationRuntime,
        loginAutomation: loginAutomation
      )
    }
    self.monitorsByID = Dictionary(
      uniqueKeysWithValues: monitors.map { ($0.configuration.id, $0) }
    )
    self.orderedMonitorIDs = configurations.map(\.id)
    self.workspaceController = PlatformWorkspaceController(
      sampleLimit: initialSampleLimit,
      monitoredPages: monitors.map {
        MonitoredPlatformPage(
          configuration: $0.configuration,
          webView: $0.webView
        )
      },
      credentialStore: credentialStore
    )
    self.snapshotsByID = Dictionary(
      uniqueKeysWithValues: configurations.map {
        (
          $0.id,
          ModuleMonitorSnapshot(
            configuration: $0,
            state: storedDisabledModuleIDs.contains($0.id) ? .disabled : .starting("等待连接"),
            nextScanAt: nil,
            smsMonitoringEnabled: !storedDisabledModuleIDs.contains($0.id),
            financialMonitoringEnabled: !storedDisabledFinancialModuleIDs.contains($0.id)
          )
        )
      }
    )
    self.workspaceController.onAutoLoginSettings = { [weak self] target in
      self?.showAutoLoginSettings(target: target)
    }
    self.workspaceController.onSampleLimitSettings = { [weak self] in
      self?.showSampleLimitSettings()
    }
    self.workspaceController.onPageAdded = { [weak self] page in
      self?.registerPage(page)
    }
    self.workspaceController.onPageUpdated = { [weak self] page in
      self?.updatePage(page)
    }
    self.workspaceController.onPageRemoved = { [weak self] credentialID in
      self?.removePage(credentialID: credentialID)
    }
    self.workspaceController.onPageOrderChanged = { [weak self] credentialIDs in
      self?.applyPageOrder(credentialIDs)
    }
    self.workspaceController.onSelectedPageChanged = { [weak self] credentialID in
      self?.applyActivePage(credentialID)
    }

    for monitor in monitors {
      bind(monitor)
    }
    let activePages = workspaceController.pageDescriptors()
    let activeIDs = Set(activePages.map(\.credentialID))
    for page in activePages {
      registerPage(page)
    }
    for credentialID in Array(monitorsByID.keys) where !activeIDs.contains(credentialID) {
      removePage(credentialID: credentialID)
    }
    applyPageOrder(activePages.map(\.credentialID))
    applyActivePage(workspaceController.selectedCredentialID)
  }

  deinit {
    healthCheckWorkItem?.cancel()
    googleEnrollmentTimer?.invalidate()
    if let activityToken {
      ProcessInfo.processInfo.endActivity(activityToken)
    }
  }

  func start() {
    hasStarted = true
    workspaceController.show(moduleID: orderedMonitorIDs.first)
    let enrollmentTimer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
      self?.checkGoogleEnrollment()
    }
    googleEnrollmentTimer = enrollmentTimer
    RunLoop.main.add(enrollmentTimer, forMode: .common)
    for monitorID in orderedMonitorIDs {
      monitorsByID[monitorID]?.startAuthenticationOnly()
    }
  }

  func showPlatformWindow(moduleID: String? = nil) {
    workspaceController.show(moduleID: moduleID)
  }

  private func persistDisabledModuleIDs() {
    UserDefaults.standard.set(
      disabledModuleIDs.sorted(),
      forKey: Self.disabledModuleIDsDefaultsKey
    )
  }

  func focusFind() {
    workspaceController.focusFind()
  }

  func stop() {
    hasStarted = false
    googleEnrollmentTimer?.invalidate()
    googleEnrollmentTimer = nil
    healthCheckWorkItem?.cancel()
    healthCheckWorkItem = nil
    for monitor in monitorsByID.values {
      monitor.stop()
    }
    workspaceController.stopAll()
  }

  private func showSampleLimitSettings() {
    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "设置监控样本条数"
    alert.informativeText =
      "全部已登录后台将按这个数量统计。可设置 \(SampleLimitPolicy.minimumValue)–\(SampleLimitPolicy.maximumValue) 条，保存后立即重新扫描。"
    alert.addButton(withTitle: "保存并重扫")
    alert.addButton(withTitle: "取消")

    let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 36))
    let label = NSTextField(labelWithString: "最新")
    label.frame = NSRect(x: 18, y: 8, width: 42, height: 20)
    label.alignment = .right

    let field = NSTextField(frame: NSRect(x: 70, y: 4, width: 150, height: 28))
    field.integerValue = sampleLimit
    field.placeholderString = "200"
    field.setAccessibilityLabel("样本条数")

    let stepper = NSStepper(frame: NSRect(x: 224, y: 4, width: 20, height: 28))
    stepper.minValue = Double(SampleLimitPolicy.minimumValue)
    stepper.maxValue = Double(SampleLimitPolicy.maximumValue)
    stepper.increment = 10
    stepper.integerValue = sampleLimit

    let suffix = NSTextField(labelWithString: "条")
    suffix.frame = NSRect(x: 254, y: 8, width: 30, height: 20)

    stepper.target = field
    stepper.action = #selector(NSTextField.takeIntegerValueFrom(_:))
    accessory.addSubview(label)
    accessory.addSubview(field)
    accessory.addSubview(stepper)
    accessory.addSubview(suffix)
    alert.accessoryView = accessory

    alert.beginSheetModal(for: workspaceController.window) { [weak self] response in
      guard response == .alertFirstButtonReturn, let self else { return }
      let normalized = SampleLimitPolicy.normalize(field.integerValue)
      self.sampleLimit = normalized
      UserDefaults.standard.set(normalized, forKey: Self.sampleLimitDefaultsKey)
      self.workspaceController.updateSampleLimit(normalized)
      self.onSampleLimitChange?(normalized)
      for monitor in self.monitorsByID.values {
        monitor.updateSampleLimit(normalized)
      }
    }
  }

  private func googleEnrollmentContext(_ page: PlatformPageDescriptor?) -> GoogleEnrollmentProbe.Context? {
    guard let page, page.webView.window === workspaceController.window,
      let url = GoogleSetupQR.enrollmentURL(in: page.webView, configuredURL: page.startURL) else { return nil }
    let profile = credentialStore.profile(for: page.credentialID)
    guard profile?.totpSecret.isEmpty != false else { return nil }
    return .init(credentialID: page.credentialID, username: profile?.username, view: ObjectIdentifier(page.webView), url: url)
  }

  private func checkGoogleEnrollment() {
    let page = workspaceController.selectedPageDescriptor
    let context = googleEnrollmentContext(page)
    googleEnrollment.check(context, isForeground: { [weak self] in
      guard let self, self.hasStarted, NSApp.isActive, self.workspaceController.window.isKeyWindow,
        self.workspaceController.window.attachedSheet == nil else { return false }
      return self.googleEnrollmentContext(self.workspaceController.selectedPageDescriptor) == context
    }, read: { completion in
      guard let page else { completion(nil); return }
      GoogleSetupQR.read(view: page.webView, configuredURL: page.startURL, completion: completion)
    }, present: { [weak self] context, payload in
      guard let self, let page else { return }
      self.showAutoLoginSettings(target: .init(credentialID: context.credentialID, displayName: page.displayName,
        monitorID: self.monitorsByID[context.credentialID]?.configuration.id), enrollmentPayload: payload)
    })
  }

  private func showAutoLoginSettings(target: PlatformAutoLoginTarget, enrollmentPayload: String? = nil) {
    let existing = credentialStore.profile(for: target.credentialID)

    let alert = NSAlert()
    alert.alertStyle = .informational
    alert.messageText = "\(target.displayName) 自动登录"
    alert.informativeText = "账号、密码、Google 密钥和 Token 只保存在本机加密文件中，不会上传数据库。"
    let saveButton = alert.addButton(withTitle: "保存")
    alert.addButton(withTitle: "删除配置")
    alert.addButton(withTitle: "取消")

    let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 548, height: 252))
    let usernameField = NSTextField(frame: NSRect(x: 112, y: 216, width: 426, height: 26))
    usernameField.stringValue = existing?.username ?? ""
    usernameField.placeholderString = "后台账号"
    usernameField.setAccessibilityLabel("后台账号")

    let passwordControl = AutoLoginSecretField(frame: NSRect(x: 112, y: 178, width: 426, height: 26), label: "密码", canEditWhenShown: true)
    let passwordField = passwordControl.secureField
    passwordField.stringValue = existing?.password ?? ""
    passwordField.placeholderString = "后台密码"

    let totpControl = AutoLoginSecretField(frame: NSRect(x: 112, y: 140, width: 315, height: 26), label: "Google 密钥", canEditWhenShown: true) {
      TOTPSecretPolicy.extractedSecret(from: $0) ?? $0
    }
    let totpField = totpControl.secureField
    totpField.stringValue = existing?.totpSecret ?? ""
    totpField.placeholderString = "没有 Google 二次验证可留空"
    let authenticator = GoogleAuthenticatorPanel(secret: totpControl, username: usernameField,
      generate: { [automationRuntime] secret, timestamp, completion in
        automationRuntime.generateTOTP(secret: secret, timestamp: timestamp, completion: completion)
      }, readQR: { [weak self] completion in
        guard let self, self.workspaceController.selectedCredentialID == target.credentialID,
          let page = self.workspaceController.pageDescriptors().first(where: { $0.credentialID == target.credentialID }),
          page.webView.window === self.workspaceController.window else { completion(nil); return }
        GoogleSetupQR.read(view: page.webView, configuredURL: page.startURL) { [weak self] payload in
          guard let self, self.workspaceController.selectedCredentialID == target.credentialID,
            self.workspaceController.pageDescriptors().contains(where: {
              $0.credentialID == target.credentialID && $0.startURL == page.startURL && $0.webView === page.webView
            }) else { completion(nil); return }
          completion(payload)
        }
      })
    authenticator.scanButton.frame = NSRect(x: 433, y: 140, width: 105, height: 26)
    authenticator.code.frame = NSRect(x: 112, y: 100, width: 103, height: 32)
    authenticator.detail.frame = NSRect(x: 220, y: 105, width: 203, height: 20)
    authenticator.copyButton.frame = NSRect(x: 433, y: 102, width: 105, height: 26)
    authenticator.notice.frame = NSRect(x: 112, y: 75, width: 328, height: 20)

    let enabledButton = NSButton(
      checkboxWithTitle: "Token 失效时自动登录并恢复监控",
      target: nil,
      action: nil
    )
    enabledButton.frame = NSRect(x: 112, y: 47, width: 328, height: 24)
    enabledButton.state = (existing?.autoLoginEnabled ?? true) ? .on : .off

    let tokenState = NSTextField(
      labelWithString: (existing?.token.isEmpty == false) ? "本地 Token：已保存" : "本地 Token：登录成功后自动保存"
    )
    tokenState.frame = NSRect(x: 112, y: 22, width: 328, height: 20)
    tokenState.textColor = .secondaryLabelColor
    tokenState.font = .systemFont(ofSize: 11)

    let saveMessage = NSTextField(labelWithString: "")
    saveMessage.frame = NSRect(x: 112, y: 2, width: 426, height: 20)
    saveMessage.textColor = .systemRed
    saveMessage.font = .systemFont(ofSize: 11)

    for (title, y) in [("账号", 220), ("密码", 182), ("Google 密钥", 144)] {
      let label = NSTextField(labelWithString: title)
      label.frame = NSRect(x: 0, y: CGFloat(y), width: 100, height: 20)
      label.alignment = .right
      accessory.addSubview(label)
    }
    accessory.addSubview(usernameField)
    accessory.addSubview(passwordControl)
    accessory.addSubview(totpControl)
    for control in [authenticator.scanButton, authenticator.code, authenticator.detail, authenticator.copyButton, authenticator.notice] {
      accessory.addSubview(control)
    }
    accessory.addSubview(enabledButton)
    accessory.addSubview(tokenState)
    accessory.addSubview(saveMessage)
    alert.accessoryView = accessory

    let sheet = alert.window
    let saveAction = AutoLoginSettingsSaveAction(button: saveButton, sheet: sheet, message: saveMessage) { [weak self, weak sheet] in
      guard let self else { return "客户端暂时无法保存设置。" }
      let username = (usernameField.currentEditor()?.string ?? usernameField.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !username.isEmpty else {
        sheet?.makeFirstResponder(usernameField)
        return "请填写后台账号，已输入的密码会留在窗口内。"
      }
      let password = passwordControl.enteredValue
      guard !password.isEmpty else { return "请填写后台密码。" }
      let totpSecret = totpControl.enteredValue.trimmingCharacters(in: .whitespacesAndNewlines)
      guard totpSecret.isEmpty || TOTPSecretPolicy.isValid(totpSecret) else {
        return "Google 密钥格式无效，请填写 Base32 密钥或 otpauth 链接。"
      }
      let profile = LocalLoginProfile(
        username: username,
        password: password,
        totpSecret: totpSecret,
        token: existing?.username == username ? (existing?.token ?? "") : "",
        autoLoginEnabled: enabledButton.state == .on
      )
      guard
        self.credentialStore.save(profile, for: target.credentialID),
        self.credentialStore.profile(for: target.credentialID) == profile
      else {
        return "无法保存本机加密配置，请检查应用数据目录权限。"
      }
      return nil
    }
    alert.beginSheetModal(for: workspaceController.window) { [weak self] response in
      withExtendedLifetime(saveAction) {
        passwordControl.hideValue()
        totpControl.hideValue()
        authenticator.stop()
        guard let self else { return }
        if response == .alertSecondButtonReturn {
          self.credentialStore.remove(moduleID: target.credentialID)
        } else if response != .alertFirstButtonReturn {
          return
        }
        self.notifyCredentialsDidChange(target)
      }
    }
    authenticator.start(enrollmentPayload: enrollmentPayload)
  }

  private func notifyCredentialsDidChange(_ target: PlatformAutoLoginTarget) {
    monitorsByID[target.credentialID]?.credentialsDidChange()
  }

  private func handle(
    configuration: MonitorConfiguration,
    state: AppMonitorState,
    nextScanAt: Date?
  ) {
    let smsEnabled = !disabledModuleIDs.contains(configuration.id)
    let financeEnabled = !disabledFinancialModuleIDs.contains(configuration.id)
    guard smsEnabled || financeEnabled else {
      workspaceController.updateMonitorState(moduleID: configuration.id, state: state)
      return
    }
    let visibleState: AppMonitorState = smsEnabled || state.requiresAuthentication
      ? state : .disabled
    snapshotsByID[configuration.id] = ModuleMonitorSnapshot(
      configuration: configuration,
      state: visibleState,
      nextScanAt: smsEnabled ? nextScanAt : nil,
      dailyFinancialMetrics: financeEnabled
        ? monitorsByID[configuration.id]?.latestDailyFinancialMetrics : nil,
      smsMonitoringEnabled: smsEnabled,
      financialMonitoringEnabled: financeEnabled
    )
    workspaceController.updateMonitorState(
      moduleID: configuration.id,
      state: visibleState
    )
    publish(changedModuleID: configuration.id)
  }

  private func publish(changedModuleID: String?) {
    let staleMonitorIDs = expireStaleResults()
    let modules = orderedMonitorIDs.compactMap { snapshotsByID[$0] }
    onStateChange?(FleetMonitorSnapshot(modules: modules), changedModuleID)
    guard !staleMonitorIDs.isEmpty else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      for monitorID in staleMonitorIDs {
        self.monitorsByID[monitorID]?.scanNow()
      }
    }
  }

  private func expireStaleResults(now: Date = Date()) -> [String] {
    var staleMonitorIDs: [String] = []
    for monitorID in orderedMonitorIDs {
      guard let snapshot = snapshotsByID[monitorID],
        snapshot.state.metrics != nil,
        let scannedAt = snapshot.state.scannedAt,
        MonitorRefreshPolicy.resultIsStale(
          scannedAt: scannedAt,
          now: now,
          scanInterval: snapshot.configuration.scanInterval
        )
      else { continue }

      let staleMinutes = Int(
        ceil(MonitorRefreshPolicy.staleAge(
          scanInterval: snapshot.configuration.scanInterval
        ) / 60)
      )
      let expiredState = AppMonitorState.error(
        "监控结果已超过 \(staleMinutes) 分钟未更新，正在重新扫描。",
        scannedAt
      )
      snapshotsByID[monitorID] = ModuleMonitorSnapshot(
        configuration: snapshot.configuration,
        state: expiredState,
        nextScanAt: nil
      )
      workspaceController.updateMonitorState(moduleID: monitorID, state: expiredState)
      staleMonitorIDs.append(monitorID)
    }
    return staleMonitorIDs
  }

  private func scheduleHealthCheck() {
    healthCheckWorkItem?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.healthCheckWorkItem = nil
      self.publish(changedModuleID: nil)
      self.scheduleHealthCheck()
    }
    healthCheckWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: item)
  }

  private func bind(_ monitor: ModuleMonitorController) {
    monitor.onStateChange = { [weak self, weak monitor] state, nextScanAt in
      guard let self, let monitor else { return }
      self.handle(
        configuration: monitor.configuration,
        state: state,
        nextScanAt: nextScanAt
      )
    }
    monitor.onWebViewReplacement = { [weak self, weak monitor] previous, replacement in
      guard let self, let monitor else { return }
      self.workspaceController.replaceWebView(
        credentialID: monitor.configuration.id,
        previous: previous,
        replacement: replacement
      )
    }
  }

  private func configuration(for page: PlatformPageDescriptor) -> MonitorConfiguration {
    MonitorConfiguration(
      id: page.credentialID,
      displayName: page.displayName,
      targetURL: page.startURL,
      profileIdentifier: monitorsByID[page.credentialID]?.configuration.profileIdentifier
        ?? page.profileIdentifier,
      sampleLimit: sampleLimit,
      scanInterval: 60,
      alertThreshold: 0.50
    )
  }

  private func registerPage(_ page: PlatformPageDescriptor) {
    guard monitorsByID[page.credentialID] == nil else {
      updatePage(page)
      return
    }

    disabledModuleIDs.insert(page.credentialID)
    disabledFinancialModuleIDs.insert(page.credentialID)
    let pageConfiguration = configuration(for: page)
    let monitor = ModuleMonitorController(
      configuration: pageConfiguration,
      sampleLimit: sampleLimit,
      credentialStore: credentialStore,
      automationRuntime: automationRuntime,
      loginAutomation: loginAutomation,
      webView: page.webView
    )
    bind(monitor)
    monitorsByID[page.credentialID] = monitor
    orderedMonitorIDs.append(page.credentialID)
    snapshotsByID[page.credentialID] = ModuleMonitorSnapshot(
      configuration: pageConfiguration,
      state: disabledModuleIDs.contains(page.credentialID) ? .disabled : .starting("等待连接"),
      nextScanAt: nil,
      smsMonitoringEnabled: !disabledModuleIDs.contains(page.credentialID),
      financialMonitoringEnabled: !disabledFinancialModuleIDs.contains(page.credentialID)
    )
    workspaceController.updateMonitorState(
      moduleID: page.credentialID,
      state: disabledModuleIDs.contains(page.credentialID) ? .disabled : .starting("等待连接")
    )
    workspaceController.refreshMonitorCount()
    publish(changedModuleID: nil)
    if hasStarted { monitor.startAuthenticationOnly() }
    monitor.setPageActive(workspaceController.activeCredentialIDs.contains(page.credentialID))
  }

  private func applyActivePage(_ credentialID: String?) {
    for (monitorID, monitor) in monitorsByID {
      let active = workspaceController.activeCredentialIDs.contains(monitorID)
      if hasStarted, disabledModuleIDs.contains(monitorID),
        disabledFinancialModuleIDs.contains(monitorID) {
        if active {
          monitor.startAuthenticationOnly()
        }
      }
      monitor.setPageActive(active)
    }
  }

  private func updatePage(_ page: PlatformPageDescriptor) {
    guard let monitor = monitorsByID[page.credentialID] else {
      registerPage(page)
      return
    }
    let pageConfiguration = configuration(for: page)
    let targetChanged = monitor.configuration.targetURL != pageConfiguration.targetURL
    monitor.updateConfiguration(pageConfiguration)
    if let current = snapshotsByID[page.credentialID] {
      snapshotsByID[page.credentialID] = ModuleMonitorSnapshot(
        configuration: pageConfiguration,
        state: targetChanged ? .starting("后台地址已更新，正在重新连接") : current.state,
        nextScanAt: targetChanged ? nil : current.nextScanAt,
        dailyFinancialMetrics: targetChanged ? nil : current.dailyFinancialMetrics,
        smsMonitoringEnabled: current.smsMonitoringEnabled,
        financialMonitoringEnabled: current.financialMonitoringEnabled
      )
    }
    workspaceController.updateMonitorState(
      moduleID: page.credentialID,
      state: snapshotsByID[page.credentialID]?.state ?? .starting("等待连接")
    )
    publish(changedModuleID: page.credentialID)
  }

  private func removePage(credentialID: String) {
    monitorsByID.removeValue(forKey: credentialID)?.stop()
    orderedMonitorIDs.removeAll { $0 == credentialID }
    snapshotsByID.removeValue(forKey: credentialID)
    if disabledModuleIDs.remove(credentialID) != nil { persistDisabledModuleIDs() }
    if disabledFinancialModuleIDs.remove(credentialID) != nil {
      UserDefaults.standard.set(
        disabledFinancialModuleIDs.sorted(),
        forKey: Self.disabledFinancialModuleIDsDefaultsKey
      )
    }
    workspaceController.refreshMonitorCount()
    publish(changedModuleID: nil)
  }

  private func applyPageOrder(_ credentialIDs: [String]) {
    let active = Set(monitorsByID.keys)
    orderedMonitorIDs = credentialIDs.filter { active.contains($0) }
    publish(changedModuleID: nil)
  }
}
