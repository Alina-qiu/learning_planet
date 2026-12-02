import Flutter
import UIKit
import UserNotifications

#if targetEnvironment(simulator) && LP_QUIET_SIMULATOR_TEST
// Only the dedicated XCTest simulator host includes this observer. Flutter holds
// lifecycle delegates weakly. Register first and let the real handlers claim the
// notification. Deliberately do not implement or advertise background fetch.
final class SimulatorReceiptObserver: NSObject, FlutterApplicationLifeCycleDelegate {
  static let shared = SimulatorReceiptObserver()
  static var forwarded: ((String) -> Void)?
  var payload: ((UIApplication, [AnyHashable: Any]) -> Void)?
  private(set) var registrationStatus = "pending"
  var registration: ((UIApplication, String) -> Void)?
  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    registrationStatus = "registered"
    registration?(application, registrationStatus)
  }
  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    registrationStatus = "failed"
    registration?(application, registrationStatus)
  }
  func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) -> Bool {
    payload?(application, userInfo)
    return false
  }
}
#endif

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let parentPush = ParentPush()
  private let taskPush = ParentPush(taskReminders: true)
  private let nativeDiagnostics = NativeDiagnostics()
  private let worksheetFiles = WorksheetShareFiles()
  private var worksheetShare: (id: UUID, sheet: UIActivityViewController, result: FlutterResult, cancelled: Bool)?
  private lazy var taskNotifications = TaskNotificationDelegate(forward: self, taskPush: taskPush)
  #if targetEnvironment(simulator) && LP_QUIET_SIMULATOR_TEST
  override func forwardingTarget(for aSelector: Selector!) -> Any? {
    let target = super.forwardingTarget(for: aSelector)
    if target != nil, let selector = aSelector {
      switch NSStringFromSelector(selector) {
      case "application:didReceiveRemoteNotification:fetchCompletionHandler:": SimulatorReceiptObserver.forwarded?("host-remote")
      case "application:performFetchWithCompletionHandler:": SimulatorReceiptObserver.forwarded?("host-fetch")
      default: break
      }
    }
    return target
  }
  #endif
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Register before any Flutter engine is needed. Flutter forwards this
    // optional UIApplication callback dynamically through lifecycle delegates.
    // Swift imports addApplicationLifeCycleDelegate: as add(_:).
    #if targetEnvironment(simulator) && LP_QUIET_SIMULATOR_TEST
    add(SimulatorReceiptObserver.shared)
    #endif
    add(parentPush)
    add(taskPush)
    nativeDiagnostics.start()
    UNUserNotificationCenter.current().delegate = taskNotifications
    // A terminated document picker can leave its staging ZIP behind. Only our
    // export filenames are eligible; unrelated temporary imports are retained.
    try? Self.purgeExportTemporaryFiles()
    DispatchQueue.main.async { [weak self] in try? self?.worksheetFiles.recover() }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let worksheetChannel = FlutterMethodChannel(name: "learning_planet/worksheet_share",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    worksheetChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleWorksheetShare(call, result: result)
    }
    let diagnosticChannel = FlutterMethodChannel(name: "learning_planet/native_diagnostics",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    diagnosticChannel.setMethodCallHandler { [weak self] call, result in
      self?.nativeDiagnostics.handle(call, result: result)
    }
    let pushChannel = FlutterMethodChannel(name: "learning_planet/parent_push",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    pushChannel.setMethodCallHandler { [weak self] call, result in
      self?.parentPush.handle(call, result: result)
    }
    let taskPushChannel = FlutterMethodChannel(name: "learning_planet/task_push",
      binaryMessenger: engineBridge.applicationRegistrar.messenger())
    taskPushChannel.setMethodCallHandler { [weak self] call, result in
      self?.taskPush.handle(call, result: result)
    }
    let exportChannel = FlutterMethodChannel(
      name: "learning_planet/export_temporary_files",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    exportChannel.setMethodCallHandler { call, result in
      guard call.method == "purge" else {
        result(FlutterMethodNotImplemented)
        return
      }
      do {
        try Self.purgeExportTemporaryFiles()
        result(nil)
      } catch {
        result(FlutterError(code: "export_cleanup_failed", message: "导出临时文件清理失败", details: nil))
      }
    }
    let protectionChannel = FlutterMethodChannel(
      name: "learning_planet/local_file_protection",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    protectionChannel.setMethodCallHandler { call, result in
      guard call.method == "protect",
        let arguments = call.arguments as? [String: Any],
        let path = arguments["path"] as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      do {
        try Self.protectLocalFiles(path: path)
        result(nil)
      } catch {
        result(FlutterError(code: "local_protection_failed", message: "本机文件保护未能启用", details: nil))
      }
    }
  }

  private func handleWorksheetShare(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
      let id = (args["request"] as? String).flatMap({ UUID(uuidString: $0) }) else {
      result(FlutterError(code: "invalid_share", message: "分享请求无效", details: nil)); return
    }
    if call.method == "cancel" {
      if let active = worksheetShare, active.id == id {
        worksheetShare?.cancelled = true
        active.sheet.dismiss(animated: false) { [weak self] in self?.finishWorksheetShare(id, completed: false) }
      }
      result(nil)
      return
    }
    guard call.method == "share" else { result(FlutterMethodNotImplemented); return }
    guard let job = (args["job"] as? String).flatMap({ UUID(uuidString: $0) }),
      let payload = args["bytes"] as? FlutterStandardTypedData,
      let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
        .first(where: { $0.activationState == .foregroundActive }),
      let host = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController,
      host.viewIfLoaded?.window != nil, host.presentedViewController == nil, host.transitionCoordinator == nil,
      !host.isBeingDismissed,
      worksheetShare == nil else {
      result(FlutterError(code: "share_unavailable", message: "暂时无法打开系统分享面板", details: nil)); return
    }
    do {
      let file = try worksheetFiles.stage(payload.data, job: job, request: id)
      let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
      if let popover = sheet.popoverPresentationController {
        popover.sourceView = host.view
        popover.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
      }
      worksheetShare = (id, sheet, result, false)
      sheet.completionWithItemsHandler = { [weak self] _, completed, _, _ in
        DispatchQueue.main.async { self?.finishWorksheetShare(id, completed: completed) }
      }
      host.present(sheet, animated: true)
      DispatchQueue.main.async { [weak self, weak sheet] in
        if sheet?.presentingViewController == nil {
          self?.finishWorksheetShare(id, completed: false)
        }
      }
    } catch {
      result(FlutterError(code: "share_failed", message: "无法准备分享文件", details: nil))
    }
  }

  private func finishWorksheetShare(_ id: UUID, completed: Bool) {
    guard let active = worksheetShare, active.id == id else { return }
    worksheetShare = nil
    do {
      try worksheetFiles.finish(id)
      active.result(completed && !active.cancelled)
    } catch {
      active.result(FlutterError(code: "share_cleanup_failed", message: "分享临时文件清理失败", details: nil))
    }
  }

  private static func protectLocalFiles(path: String) throws {
    let manager = FileManager.default
    var directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    let expected = try manager.url(
      for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: true
    ).standardizedFileURL
    // Restrict this method to our own Application Support directory.
    guard directory.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path else {
      throw NSError(domain: "LocalFileProtection", code: 1)
    }
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try directory.setResourceValues(values)
    try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
    // New database/sidecar files inherit the directory protection. Apply it
    // explicitly to existing database and interrupted migration files too.
    let prefixes = ["learning_planet.sqlite", "learning_planet.encrypted.sqlite"]
    for file in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
      guard prefixes.contains(where: { file.lastPathComponent == $0 || file.lastPathComponent.hasPrefix($0 + "-") || file.lastPathComponent.hasPrefix($0 + ".") }) else { continue }
      guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
        throw NSError(domain: "LocalFileProtection", code: 2)
      }
      try manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
    }
  }

  private static func purgeExportTemporaryFiles() throws {
    let manager = FileManager.default
    let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    let uuid = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
    let pattern = "^learning-planet-\(uuid)-\(uuid)\\.zip$"
    let files = try manager.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
    )
    for file in files where file.lastPathComponent.range(of: pattern, options: .regularExpression) != nil {
      let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      if values.isRegularFile == true && values.isSymbolicLink != true {
        try manager.removeItem(at: file)
      }
    }
  }
}

// iOS exposes this callback only while the application is in the foreground.
// Background local presentation remains owned by the operating system.
private final class TaskNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
  private weak var forward: UNUserNotificationCenterDelegate?
  private let taskPush: ParentPush
  init(forward: UNUserNotificationCenterDelegate, taskPush: ParentPush) {
    self.forward = forward
    self.taskPush = taskPush
    super.init()
  }
  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    let content = notification.request.content
    if content.userInfo["task_push"] != nil {
      // UN delegates may run off-main. Serialize the final gate check with
      // scope/plan changes and native disable before choosing presentation.
      DispatchQueue.main.async {
        completionHandler(self.taskPush.canPresent(content) ? [.banner, .sound] : [])
      }
      return
    }
    let text = content.userInfo["payload"] as? String
    let data = text?.data(using: .utf8)
    let payload = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let task = content.threadIdentifier == "learning_tasks" || (payload?["child"] != nil && payload?["key"] != nil)
    if task && !Self.allowed(payload) { completionHandler([]); return }
    let selector = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))
    if let delegate = forward, delegate.responds(to: selector) {
      delegate.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
    } else { completionHandler([]) }
  }
  private static func allowed(_ row: [String: Any]?) -> Bool {
    guard let row = row, row["kind"] as? String == "task-reminder-v1",
      let at = row["at"] as? NSNumber, let name = row["timezone"] as? String,
      let zone = TimeZone(identifier: name), let start = row["quiet_start"] as? String,
      let end = row["quiet_end"] as? String else { return false }
    let pattern = "^([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]$"
    guard start.range(of: pattern, options: .regularExpression) != nil,
      end.range(of: pattern, options: .regularExpression) != nil else { return false }
    let now = Date()
    let elapsed = now.timeIntervalSince1970 * 1000 - at.doubleValue
    guard at.doubleValue.isFinite, elapsed >= 0, elapsed < 900000 else { return false }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let local = calendar.component(.hour, from: now) * 3600 + calendar.component(.minute, from: now) * 60 + calendar.component(.second, from: now)
    func seconds(_ text: String) -> Int {
      let parts = text.split(separator: ":").compactMap { Int($0) }
      return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }
    let a = seconds(start), b = seconds(end)
    return a == b || !(a < b ? local >= a && local < b : local >= a || local < b)
  }
  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void) {
    let selector = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))
    if let delegate = forward, delegate.responds(to: selector) {
      delegate.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
    } else { completionHandler() }
  }
  func userNotificationCenter(_ center: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) {
    forward?.userNotificationCenter?(center, openSettingsFor: notification)
  }
}
