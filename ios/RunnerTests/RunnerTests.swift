#if targetEnvironment(simulator) && LP_QUIET_SIMULATOR_TEST
import Flutter
import ObjectiveC
import UIKit
import UserNotifications
import XCTest
@testable import Runner

private enum Probe {
  static let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("ac09-receipt", isDirectory: true)
  static let run = UUID().uuidString.lowercased()
  static var source = ""
  static let scope = UUID().uuidString.lowercased()
  static let ids = ["quiet": UUID().uuidString.lowercased(), "scope": UUID().uuidString.lowercased(),
                    "expired": UUID().uuidString.lowercased(),
                    "allowed": UUID().uuidString.lowercased()]
  // 12:00 UTC. The device advances this synthetic server anchor using its own continuous clock.
  static let anchor: Int64 = 1_773_057_600_000

  static func write(_ name: String, _ evidence: [String: Any]) throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: evidence.merging(["run": run, "source": source]) { _, new in new })
    try data.write(to: root.appendingPathComponent(name + ".json"), options: .atomic)
  }
}

@MainActor private final class FixtureBackgroundTask {
  var identifier = UIBackgroundTaskIdentifier.invalid
  func start() {
    identifier = UIApplication.shared.beginBackgroundTask(withName: "XCTest native receipt") { [weak self] in
      Task { @MainActor in self?.end() }
    }
  }
  func end() {
    if identifier != .invalid {
      UIApplication.shared.endBackgroundTask(identifier)
      identifier = .invalid
    }
  }
}

// Unrelated notifications leave a count. Per-case evidence contains only fixture values.
private func writeObservation(_ name: String, _ values: [String: Any]) {
  do { try Probe.write(name, values) }
  catch { XCTFail("Could not record " + name + ": " + String(describing: error)) }
}

private func observeTask(_ stage: ParentPush.ReceiptStage, _ payload: [AnyHashable: Any], _ state: Int) {
  guard let id = payload["message_id"] as? String,
    let name = Probe.ids.first(where: { $0.value == id })?.key else { return }
  switch stage {
  case .entered: writeObservation("entered-" + name, ["message": id, "state": state])
  case .claimed: writeObservation("claimed-" + name, ["message": id, "state": state, "handled": true])
  case .completed(let outcome):
    let parameters = ["scope_nonce", "issued_ms", "scheduled_ms", "expires_ms", "version",
                      "message_id", "timezone", "quiet_start", "quiet_end", "kind", "settings_version"]
    let data = Dictionary(uniqueKeysWithValues: parameters.compactMap { key in
      (payload[key] as? String).map { (key, $0) }
    })
    writeObservation(name, ["payload": data, "aps": payload["aps"] as? [String: Any] ?? [:],
      "state": state, "result": outcome.rawValue, "message": id])
  }
}

final class RunnerTests: XCTestCase {
  @MainActor
  func testBackgroundQuietReceipt() async throws {
    try await checkReceipts(source: "system")
  }

  @MainActor
  func testNativeDelegateReceipt() async throws {
    try await checkReceipts(source: "native")
  }

  @MainActor
  private func checkReceipts(source: String) async throws {
    Probe.source = source
    let center = UNUserNotificationCenter.current()
    let granted = try await center.requestAuthorization(options: [.alert, .sound, .provisional])
    XCTAssertTrue(granted)
    let settings = await center.notificationSettings()
    XCTAssertTrue([UNAuthorizationStatus.authorized, .provisional].contains(settings.authorizationStatus))

    let selector = NSSelectorFromString("application:didReceiveRemoteNotification:fetchCompletionHandler:")
    let original = try XCTUnwrap(class_getInstanceMethod(ParentPush.self, selector))
    let originalTypes = String(cString: try XCTUnwrap(method_getTypeEncoding(original)))
    let app = UIApplication.shared
    let appDelegate = try XCTUnwrap(app.delegate as? AppDelegate)
    let remoteBeforeDidFinish = try XCTUnwrap(appDelegate.remoteReceiptSupportedBeforeDidFinish)
    XCTAssertTrue(remoteBeforeDidFinish)
    let remoteSupported = appDelegate.responds(to: selector)
    XCTAssertTrue(remoteSupported)
    let fetch = NSSelectorFromString("application:performFetchWithCompletionHandler:")
    let lifecycle = SimulatorReceiptObserver.shared
    var counts: [String: Int] = [:]
    func count(_ name: String, state: Int) {
      counts[name, default: 0] += 1
      writeObservation(name, ["state": state, "count": counts[name]!])
    }
    // FlutterAppDelegate dynamically forwards these optional selectors. A routing
    // observation identifies the selector but has no access to its arguments.
    SimulatorReceiptObserver.forwarded = { name in
      if Thread.isMainThread { count(name, state: app.applicationState.rawValue) }
      else { DispatchQueue.main.async { count(name, state: -1) } }
    }
    lifecycle.payload = { application, payload in
      let state = application.applicationState.rawValue
      if let id = payload["message_id"] as? String,
        let name = Probe.ids.first(where: { $0.value == id })?.key {
        writeObservation("app-" + name, ["message": id, "state": state])
      } else { count("app-unmatched", state: state) }
    }
    ParentPush.observeTaskReceipt = observeTask
    defer {
      SimulatorReceiptObserver.forwarded = nil
      lifecycle.payload = nil
      lifecycle.registration = nil
      ParentPush.observeTaskReceipt = nil
    }
    if source == "system" {
      lifecycle.registration = { application, status in
        writeObservation("registration", ["callback": status, "registered": application.isRegisteredForRemoteNotifications])
      }
      if lifecycle.registrationStatus != "pending" { lifecycle.registration?(app, lifecycle.registrationStatus) }
      app.registerForRemoteNotifications()
      for _ in 0..<50 where lifecycle.registrationStatus == "pending" {
        try await Task.sleep(nanoseconds: 100_000_000)
      }
    }

    // The real AppDelegate's task delegate receives the notification. This
    // separate controller sets up the same app-wide preferences via production
    // native commands; it is never registered as a lifecycle delegate.
    let config = ParentPush(taskReminders: true)
    func command(_ name: String, _ args: [String: Any] = [:]) async -> Any? {
      await withCheckedContinuation { continuation in
        config.handle(FlutterMethodCall(methodName: name, arguments: args)) {
          continuation.resume(returning: $0)
        }
      }
    }
    let cleared = await command("disable")
    let revision = try XCTUnwrap(cleared as? NSNumber)
    let begin = await command("beginClockSample", ["revision": revision])
    let sample = try XCTUnwrap(begin as? String)
    let enabled = await command("enable", ["revision": revision, "scope_nonce": Probe.scope,
      "server_ms": Probe.anchor, "expires_ms": Probe.anchor + 1_800_000, "settings_version": 1,
      "clock_sample": sample])
    XCTAssertEqual(enabled as? Bool, true)
    let at = Probe.anchor - 90_000
    let slot: [String: Any] = ["at": at, "timezone": "UTC", "quiet_start": "00:00:00", "quiet_end": "00:00:00"]
    let accepted = await command("plan", ["revision": revision, "slots": [slot]])
    XCTAssertEqual(accepted as? Bool, true)
    let subscription = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
      object: nil, queue: .main) { _ in
      DispatchQueue.main.async {
        do { try Probe.write("background", ["state": UIApplication.shared.applicationState.rawValue]) }
        catch { XCTFail("Could not record background state: \(error)") }
      }
    }
    defer { NotificationCenter.default.removeObserver(subscription) }

    let empty = await center.deliveredNotifications()
    XCTAssertFalse(empty.contains { $0.request.identifier == "task-remote-v1" })
    let wall = Date().timeIntervalSince1970
    let lease = FixtureBackgroundTask()
    if source == "native" {
      lease.start()
      XCTAssertNotEqual(lease.identifier, .invalid)
    }
    defer { lease.end() }
    try Probe.write("ready", ["ids": Probe.ids, "scope": Probe.scope, "anchor": Probe.anchor,
      "scheduled": at, "state": UIApplication.shared.applicationState.rawValue, "started": wall,
      "registrationRequested": source == "system", "registered": app.isRegisteredForRemoteNotifications,
      "registrationCallback": source == "system" ? lifecycle.registrationStatus : "notRequested",
      "backgroundRefreshStatus": app.backgroundRefreshStatus.rawValue,
      "remoteSelectorSupported": remoteSupported, "remoteSelectorSupportedBeforeDidFinish": remoteBeforeDidFinish,
      "fetchSelectorSupported": appDelegate.responds(to: fetch),
      "pid": ProcessInfo.processInfo.processIdentifier, "authorization": settings.authorizationStatus.rawValue,
      "selector": NSStringFromSelector(selector), "encoding": originalTypes])

    // The host backgrounds Runner, sends each case using its selected source,
    // and returns the same process to the foreground after all completions.
    var resumed = false
    let cases = ["quiet", "scope", "expired", "allowed"]
    var next = 0
    for _ in 0..<2000 {
      if source == "native", app.applicationState == .background, next < cases.count {
        let name = cases[next]
        let file = Probe.root.appendingPathComponent("invoke-" + Probe.run + "-" + name + ".json")
        if FileManager.default.fileExists(atPath: file.path) {
          let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
          XCTAssertEqual(data["message_id"] as? String, Probe.ids[name])
          // Invoke the real UIApplicationDelegate selector. Flutter forwards it to the same registered task delegate.
          let delegate = try XCTUnwrap(app.delegate)
          let state = app.applicationState.rawValue
          let outcome: UIBackgroundFetchResult = try await withCheckedThrowingContinuation { continuation in
            let called: Void? = delegate.application?(app, didReceiveRemoteNotification: data,
              fetchCompletionHandler: { continuation.resume(returning: $0) })
            if called == nil { continuation.resume(throwing: NSError(domain: "MissingUIApplicationDelegateSelector", code: 1)) }
          }
          try Probe.write("invoked-" + name, ["message": Probe.ids[name]!, "state": state, "result": outcome.rawValue])
          next += 1
          if next == cases.count { lease.end() }
        }
      }
      if FileManager.default.fileExists(atPath: Probe.root.appendingPathComponent("resume-" + Probe.run).path),
        UIApplication.shared.applicationState == .active { resumed = true; break }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    XCTAssertTrue(resumed)
    if source == "native" { XCTAssertEqual(next, cases.count) }
    var delivered: [String] = []
    for _ in 0..<40 {
      let notifications = await center.deliveredNotifications()
      delivered = notifications.compactMap { note in
        guard note.request.identifier == "task-remote-v1",
          let data = note.request.content.userInfo["task_push"] as? [String: String] else { return nil }
        return data["message_id"]
      }
      if delivered == [Probe.ids["allowed"]!] { break }
      try await Task.sleep(nanoseconds: 200_000_000)
    }
    let row = try XCTUnwrap(UserDefaults.standard.dictionary(forKey: "task_push_gate_v1"))
    let seen = try XCTUnwrap(row["seen"] as? [String])
    XCTAssertEqual(seen, [try XCTUnwrap(Probe.ids["allowed"])])
    XCTAssertEqual(delivered, seen)
    try Probe.write("complete", ["delivered": delivered, "seen": seen,
      "quietSuppressed": !seen.contains(Probe.ids["quiet"]!), "scopeRejected": !seen.contains(Probe.ids["scope"]!),
      "expiredRejected": !seen.contains(Probe.ids["expired"]!)])
    _ = await command("disable")
  }
}
#else
import Flutter
import UIKit
import XCTest

class RunnerTests: XCTestCase {

  func testExample() {
    // If you add code to the Runner application, consider adding tests here.
    // See https://developer.apple.com/documentation/xctest for more information about using XCTest.
  }

}
#endif

#if targetEnvironment(simulator)
import Flutter
import ObjectiveC
import PDFKit
import UIKit
import XCTest
@testable import Runner

final class WorksheetShareTests: XCTestCase {
  // Let UIKit advance scene activation and presentation transitions on the main run loop.
  @MainActor
  private func waitFor<T>(_ message: String, timeout: TimeInterval = 10, _ value: () -> T?) async throws -> T {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while ProcessInfo.processInfo.systemUptime < deadline {
      if let result = value() { return result }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    return try XCTUnwrap(value(), message)
  }

  @MainActor
  private func fixture() async throws -> (FlutterViewController, FlutterMethodChannel) {
    let host: FlutterViewController = try await waitFor("Expected a visible foreground Flutter host", timeout: 45) {
      for case let scene as UIWindowScene in UIApplication.shared.connectedScenes
        where scene.activationState == .foregroundActive {
        for case let root as FlutterViewController in scene.windows.compactMap(\.rootViewController)
          where root.viewIfLoaded?.window != nil && root.presentedViewController == nil && root.transitionCoordinator == nil {
          return root
        }
      }
      return nil
    }
    let control = FlutterMethodChannel(name: "learning_planet/test/worksheet_share", binaryMessenger: host.binaryMessenger)
    var ready = false, pingInFlight = false
    _ = try await waitFor("Dart worksheet share fixture did not start", timeout: 45) {
      if !ready && !pingInFlight {
        pingInFlight = true
        control.invokeMethod("ready", arguments: nil) { result in
          ready = (result as? Bool) == true
          pingInFlight = false
        }
      }
      return ready ? true : nil
    }
    addTeardownBlock { @MainActor in
      if let panel = host.presentedViewController, !panel.isBeingDismissed { host.dismiss(animated: false) }
      _ = try await self.waitFor("The system panel must close before the next XCTest") {
        host.presentedViewController == nil ? true : nil
      }
    }
    return (host, control)
  }

  @MainActor
  private func samplePDF(landscape: Bool = false) -> Data {
    let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: landscape ? 842 : 595,
                                                       height: landscape ? 595 : 842))
    return renderer.pdfData { page in
      page.beginPage()
      ("1 + 2 = ____" as NSString).draw(at: CGPoint(x: 48, y: 48), withAttributes: nil)
    }
  }

  private var directory: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("learning-planet-worksheet-share")
  }

  @MainActor
  private func cancel(_ id: UUID, using control: FlutterMethodChannel) async throws {
    var acknowledged: Bool?
    control.invokeMethod("cancel", arguments: id.uuidString) { acknowledged = ($0 as? Bool) == true }
    let success = try await waitFor("Dart did not acknowledge cancellation") { acknowledged }
    XCTAssertTrue(success)
  }

  @MainActor
  func testSystemShareCancellationAndRequestIsolation() async throws {
    let (host, control) = try await fixture()
    let job = UUID(), first = UUID(), second = UUID()
    let pdf = samplePDF()
    for request in [first, second] {
      let folder = directory.appendingPathComponent(request.uuidString)
      let file = folder.appendingPathComponent("worksheet-" + job.uuidString.lowercased() + ".pdf")
      var replies = [Any?]()
      control.invokeMethod("share", arguments: [
        "filename": file.lastPathComponent, "request": request.uuidString, "bytes": FlutterStandardTypedData(bytes: pdf),
      ]) { replies.append($0) }
      defer {
        if replies.isEmpty { control.invokeMethod("cancel", arguments: request.uuidString) }
      }
      let sheet: UIActivityViewController = try await waitFor("Expected the system share sheet to be visible") {
        guard let sheet = host.presentedViewController as? UIActivityViewController,
              sheet.viewIfLoaded?.window != nil, !sheet.isBeingPresented, sheet.transitionCoordinator == nil
          else { return nil }
        return sheet
      }
      XCTAssertEqual(try Data(contentsOf: file), pdf)
      XCTAssertTrue(replies.isEmpty, "Opening the sheet must not complete the Flutter request")

      if request == second {
        try await cancel(first, using: control)
        XCTAssertTrue(host.presentedViewController === sheet && !sheet.isBeingDismissed)
        XCTAssertEqual(try Data(contentsOf: file), pdf)
        XCTAssertTrue(replies.isEmpty)
      }
      try await cancel(request, using: control)
      _ = try await waitFor("Cancellation must dismiss the sheet and return the pending result") {
        !replies.isEmpty && host.presentedViewController == nil && host.transitionCoordinator == nil ? true : nil
      }
      XCTAssertEqual(replies.count, 1)
      XCTAssertEqual(replies[0] as? Bool, false)
      XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
  }

  @MainActor
  private final class OutputCall {
    let id = UUID()
    let filename = "worksheet-" + UUID().uuidString.lowercased() + ".pdf"
    var replies = [Any?]()

    init(_ method: String, _ pdf: Data, using control: FlutterMethodChannel, remainingMs: Int? = nil) {
      var args: [String: Any] = [
        "filename": filename, "request": id.uuidString, "bytes": FlutterStandardTypedData(bytes: pdf),
      ]
      if let remainingMs { args["remainingMs"] = remainingMs }
      control.invokeMethod(method, arguments: args) { [weak self] in self?.replies.append($0) }
    }
  }

  @MainActor
  private func visiblePicker(_ host: FlutterViewController) async throws -> UIDocumentPickerViewController {
    return try await waitFor("The Files export picker should be visible") {
      guard let picker = host.presentedViewController as? UIDocumentPickerViewController,
            picker.viewIfLoaded?.window != nil, !picker.isBeingPresented, picker.transitionCoordinator == nil else { return nil }
      return picker
    }
  }

  @MainActor
  func testFilesPickerRevocationAndExpiry() async throws {
    let (host, control) = try await fixture()
    let pdf = samplePDF()
    for remaining in [nil, 5_000] as [Int?] {
      let call = OutputCall("save", pdf, using: control, remainingMs: remaining)
      defer { if call.replies.isEmpty { control.invokeMethod("cancel", arguments: call.id.uuidString) } }
      _ = try await visiblePicker(host)
      let folder = directory.appendingPathComponent(call.id.uuidString)
      let file = folder.appendingPathComponent(call.filename)
      XCTAssertEqual(try Data(contentsOf: file), pdf)
      XCTAssertTrue(call.replies.isEmpty)
      if remaining == nil { try await cancel(call.id, using: control) }
      // In the timed case the Dart host sends no cancel. The native clock must
      // remove the file and dismiss the still-open Files picker by itself.
      _ = try await waitFor("The closed picker should return just once and drop its source", timeout: 15) {
        host.presentedViewController == nil && !call.replies.isEmpty ? true : nil
      }
      XCTAssertEqual(call.replies.count, 1)
      XCTAssertEqual(call.replies.first as? Bool, false)
      XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
  }

  @MainActor
  func testFilesPickerCompletedCopyKeepsDestination() async throws {
    let (host, control) = try await fixture()
    let pdf = samplePDF()
    let call = OutputCall("save", pdf, using: control)
    defer { if call.replies.isEmpty { control.invokeMethod("cancel", arguments: call.id.uuidString) } }
    let picker = try await visiblePicker(host)
    let folder = directory.appendingPathComponent(call.id.uuidString)
    let source = folder.appendingPathComponent(call.filename)
    XCTAssertTrue(call.replies.isEmpty, "The live picker must still own the pending save")
    let bytes = try XCTUnwrap(try? Data(contentsOf: source), "Missing staged PDF while the Files picker is visible")
    XCTAssertEqual(bytes, pdf)
    let manager = FileManager.default
    let documents = try manager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let output = documents.appendingPathComponent("WorksheetTest-" + call.id.uuidString, isDirectory: true)
    try manager.createDirectory(at: output, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: output) }
    let destination = output.appendingPathComponent(call.filename)
    // Files owns the copy and its remote UI. Exercise its successful delegate
    // boundary with a distinct on-disk copy; the destination must survive
    // both cleanup and a later revocation of the completed request.
    try bytes.write(to: destination, options: .withoutOverwriting)
    let delegate = try XCTUnwrap(picker.delegate)
    delegate.documentPicker?(picker, didPickDocumentsAt: [destination])
    picker.dismiss(animated: false)
    _ = try await waitFor("The completed Files callback should return success") {
      !call.replies.isEmpty && host.presentedViewController == nil ? true : nil
    }
    try await cancel(call.id, using: control)
    XCTAssertEqual(call.replies.count, 1)
    XCTAssertEqual(call.replies.first as? Bool, true)
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    XCTAssertEqual(try Data(contentsOf: destination), pdf)
  }

  @MainActor
  func testPrintPreviewCancellationReleasesOriginalPDF() async throws {
    let (host, control) = try await fixture()
    let printer = UIPrintInteractionController.shared
    let previousDelegate = printer.delegate
    let previousPaperSelection = printer.showsPaperSelectionForLoadedPapers
    let portrait = samplePDF()
    XCTAssertEqual(WorksheetSystemOutput.printOrientation(for: portrait), .portrait)
    XCTAssertEqual(WorksheetSystemOutput.printOrientation(for: samplePDF(landscape: true)), .landscape)
    let document = try XCTUnwrap(PDFDocument(data: portrait))
    let page = try XCTUnwrap(document.page(at: 0))
    page.rotation = 90
    let pdf = try XCTUnwrap(document.dataRepresentation())
    // Inspect the actual public UIKit setter at handoff; a presented system
    // sheet can internalize the item and stop exposing it as Data via its getter.
    let setter = #selector(setter: UIPrintInteractionController.printingItem)
    let method = try XCTUnwrap(class_getInstanceMethod(type(of: printer), setter))
    let implementation = method_getImplementation(method)
    typealias SetItem = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    let setItem = unsafeBitCast(implementation, to: SetItem.self)
    var receivedOriginal = false
    let record: @convention(block) (AnyObject, AnyObject?) -> Void = { target, item in
      if Thread.isMainThread, target === printer, (item as? Data) == pdf { receivedOriginal = true }
      setItem(target, setter, item)
    }
    let observed = imp_implementationWithBlock(record)
    method_setImplementation(method, observed)
    defer {
      method_setImplementation(method, implementation)
      imp_removeBlock(observed)
    }
    let call = OutputCall("print", pdf, using: control)
    defer { if call.replies.isEmpty { control.invokeMethod("cancel", arguments: call.id.uuidString) } }
    let preview: UIViewController = try await waitFor("UIKit must actually present its printing options") {
      guard let panel = host.presentedViewController, panel.viewIfLoaded?.window != nil,
            !panel.isBeingPresented, panel.transitionCoordinator == nil else { return nil }
      return panel
    }
    XCTAssertTrue(receivedOriginal, "UIKit must receive the exact original PDF")
    XCTAssertEqual(printer.printInfo?.jobName, call.filename)
    XCTAssertEqual(printer.printInfo?.orientation, .landscape)
    XCTAssertTrue(printer.showsPaperSelectionForLoadedPapers)
    XCTAssertNotNil(printer.delegate)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(call.id.uuidString).path))
    try await cancel(UUID(), using: control)
    XCTAssertTrue(call.replies.isEmpty && host.presentedViewController === preview && !preview.isBeingDismissed)
    try await cancel(call.id, using: control)
    _ = try await waitFor("UIKit must dismiss the print panel and resolve the Flutter request") {
      preview.viewIfLoaded?.window == nil && !call.replies.isEmpty ? true : nil
    }
    XCTAssertEqual(call.replies.count, 1)
    XCTAssertEqual(call.replies.first as? Bool, false)
    XCTAssertNil(printer.printingItem)
    XCTAssertTrue(printer.delegate === previousDelegate)
    XCTAssertEqual(printer.showsPaperSelectionForLoadedPapers, previousPaperSelection)
  }
}
#endif
