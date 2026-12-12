import CoreFoundation
import CoreGraphics
import Darwin
import Flutter
import UIKit

/// Owns one pending system panel, its Flutter reply, and its private source.
/// File providers, share recipients and print services own accepted copies.
@MainActor
final class WorksheetSystemOutput: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate, UIPrintInteractionControllerDelegate {
  private enum Panel {
    case sheet(UIViewController, presenter: UIViewController)
    case printer(UIPrintInteractionController, previousDelegate: UIPrintInteractionControllerDelegate?, previouslyShowedPaperSelection: Bool)
  }

  private struct Request {
    let id: UUID
    let panel: Panel
    let deadline: TimeInterval?
    let result: FlutterResult
    var cancelled = false
  }

  private let files = WorksheetShareFiles()
  private var active: Request?
  private var expiry: Timer?

  override init() {
    super.init()
    for name in [UIScene.willEnterForegroundNotification, UIScene.didActivateNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(resumed(_:)), name: name, object: nil)
    }
  }

  func recover() { try? files.recover() }

  // This clock also advances while the device sleeps. Recheck on wake even if
  // UIKit suspended the timer while its panel was open.
  private var now: TimeInterval {
    var base = mach_timebase_info_data_t()
    mach_timebase_info(&base)
    return Double(mach_continuous_time()) * Double(base.numer) / Double(base.denom) / 1_000_000_000
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard ["share", "save", "print", "cancel"].contains(call.method) else { result(FlutterMethodNotImplemented); return }
    guard let args = call.arguments as? [String: Any],
          let id = (args["request"] as? String).flatMap(UUID.init(uuidString:)) else {
      result(FlutterError(code: "invalid_request", message: "练习卷请求无效", details: nil)); return
    }
    if call.method == "cancel" {
      cancel(id)
      result(nil)
      return
    }
    let deadline: TimeInterval?
    if let value = args["remainingMs"] {
      guard let ms = value as? NSNumber, CFGetTypeID(ms) != CFBooleanGetTypeID(),
            ms.doubleValue.isFinite, ms.doubleValue > 0 else { result(false); return }
      deadline = now + ms.doubleValue / 1000
    } else {
      deadline = nil
    }
    let legacyJob = (args["job"] as? String).flatMap(UUID.init(uuidString:))
    let job: UUID?
    if let filename = args["filename"] as? String {
      job = WorksheetShareFiles.jobID(filename: filename)
    } else {
      job = args["filename"] == nil && call.method == "share" ? legacyJob : nil
    }
    guard let job, args["job"] == nil || legacyJob == job,
          let payload = args["bytes"] as? FlutterStandardTypedData, !payload.data.isEmpty else {
      result(FlutterError(code: "invalid_request", message: "练习卷文件无效", details: nil)); return
    }
    guard active == nil,
          let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
          let host = scene.windows.lazy.filter({ !$0.isHidden }).compactMap({ $0.rootViewController as? FlutterViewController }).first,
          host.viewIfLoaded?.window != nil, host.presentedViewController == nil,
          host.transitionCoordinator == nil, !host.isBeingDismissed else {
      result(FlutterError(code: "output_unavailable", message: "暂时无法打开系统面板", details: nil)); return
    }
    let anchor = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
    if call.method == "print" {
      guard UIPrintInteractionController.isPrintingAvailable, UIPrintInteractionController.canPrint(payload.data),
            let orientation = Self.printOrientation(for: payload.data) else {
        result(FlutterError(code: "print_unavailable", message: "当前无法打印这份练习卷", details: nil)); return
      }
      let printer = UIPrintInteractionController.shared
      let panel = Panel.printer(printer, previousDelegate: printer.delegate,
                                previouslyShowedPaperSelection: printer.showsPaperSelectionForLoadedPapers)
      guard begin(id, panel, deadline, result) else { return }
      let info = UIPrintInfo.printInfo()
      info.jobName = "worksheet-" + job.uuidString.lowercased() + ".pdf"
      info.outputType = .general
      info.orientation = orientation
      printer.printInfo = info
      printer.delegate = self
      printer.showsPaperSelectionForLoadedPapers = true
      // UIKit renders the existing A4 PDF directly. No print file is written.
      printer.printingItem = payload.data
      let finished: UIPrintInteractionController.CompletionHandler = { [weak self] _, completed, error in
        DispatchQueue.main.async { self?.finish(id, completed: completed, error: error) }
      }
      let shown = host.traitCollection.userInterfaceIdiom == .pad
        ? printer.present(from: anchor, in: host.view, animated: true, completionHandler: finished)
        : printer.present(animated: true, completionHandler: finished)
      if !shown { finish(id, completed: false) }
      return
    }
    do {
      let file = try files.stage(payload.data, job: job, request: id)
      let sheet: UIViewController
      if call.method == "save" {
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        picker.delegate = self
        sheet = picker
      } else {
        let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        share.completionWithItemsHandler = { [weak self] _, completed, _, error in
          DispatchQueue.main.async { self?.finish(id, completed: completed, error: error) }
        }
        sheet = share
      }
      sheet.popoverPresentationController?.sourceView = host.view
      sheet.popoverPresentationController?.sourceRect = anchor
      guard begin(id, .sheet(sheet, presenter: host), deadline, result) else { return }
      host.present(sheet, animated: true) { [weak self, weak sheet, weak host] in
        guard let self, let sheet, let host else { return }
        if self.sheetRequest(sheet) != id {
          // A cancelled request can finish while UIKit is still attaching its controller.
          self.dismiss(sheet, from: host) {}
        } else if !self.attached(sheet, to: host) {
          self.finish(id, completed: false)
        }
      }
      if sheet is UIDocumentPickerViewController { sheet.presentationController?.delegate = self }
      // UIKit can also reject a presentation without calling completion. Only end a stalled
      // open after the normal presentation window, with neither an attachment nor a transition.
      DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak host, weak sheet] in
        guard let self, let sheet, let host, self.sheetRequest(sheet) == id,
              !self.attached(sheet, to: host), host.transitionCoordinator == nil,
              sheet.transitionCoordinator == nil else { return }
        self.finish(id, completed: false)
      }
    } catch {
      result(FlutterError(code: "output_failed", message: "无法准备练习卷文件", details: nil))
    }
  }

  private func begin(_ id: UUID, _ panel: Panel, _ deadline: TimeInterval?, _ result: @escaping FlutterResult) -> Bool {
    active = Request(id: id, panel: panel, deadline: deadline, result: result)
    guard let deadline else { return true }
    let remaining = deadline - now
    guard remaining > 0 else { finish(id, completed: false); return false }
    scheduleExpiry(after: remaining)
    return true
  }

  private func scheduleExpiry(after remaining: TimeInterval) {
    expiry?.invalidate()
    let timer = Timer(timeInterval: remaining, target: self, selector: #selector(timerFired(_:)), userInfo: nil, repeats: false)
    expiry = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  @objc private func resumed(_ note: Notification) { checkExpiry() }
  @objc private func timerFired(_ timer: Timer) { checkExpiry() }

  private func checkExpiry() {
    guard let active, !active.cancelled, let deadline = active.deadline else { return }
    let remaining = deadline - now
    if remaining <= 0 { cancel(active.id) } else { scheduleExpiry(after: remaining) }
  }

  private func cancel(_ id: UUID) {
    guard let request = active, request.id == id, !request.cancelled else { return }
    active?.cancelled = true
    switch request.panel {
    case .sheet(let sheet, let host):
      let dismiss: () -> Void = { [weak self] in
        self?.dismiss(sheet, from: host) { self?.finish(id, completed: false) }
      }
      if sheet.isBeingPresented, let transition = sheet.transitionCoordinator,
         transition.animate(alongsideTransition: nil, completion: { _ in dismiss() }) { return }
      dismiss()
    case .printer(let printer, _, _):
      printer.dismiss(animated: false)
      finish(id, completed: false)
    }
  }

  private func sheetRequest(_ sheet: UIViewController) -> UUID? {
    guard let active, case .sheet(let current, _) = active.panel, current === sheet else { return nil }
    return active.id
  }

  private func attached(_ sheet: UIViewController, to host: UIViewController) -> Bool {
    host.presentedViewController === sheet || sheet.presentingViewController != nil || sheet.isBeingPresented || sheet.viewIfLoaded?.window != nil
  }

  private func dismiss(_ sheet: UIViewController, from host: UIViewController, completion: @escaping () -> Void) {
    if host.presentedViewController === sheet { host.dismiss(animated: false, completion: completion) }
    else if sheet.presentingViewController != nil { sheet.dismiss(animated: false, completion: completion) }
    else { completion() }
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    if let id = sheetRequest(controller) { finish(id, completed: !urls.isEmpty) }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    if let id = sheetRequest(controller) { finish(id, completed: false) }
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    if let id = sheetRequest(presentationController.presentedViewController) { finish(id, completed: false) }
  }

  func printInteractionController(_ controller: UIPrintInteractionController, choosePaper paperList: [UIPrintPaper]) -> UIPrintPaper {
    let pointsPerMillimeter: CGFloat = 72 / 25.4
    let a4 = CGSize(width: 210 * pointsPerMillimeter, height: 297 * pointsPerMillimeter)
    return UIPrintPaper.bestPaper(forPageSize: a4, withPapersFrom: paperList)
  }

  static func printOrientation(for data: Data) -> UIPrintInfo.Orientation? {
    guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
          let page = pdf.page(at: 1) else { return nil }
    let size = page.getBoxRect(.cropBox).standardized.size
    let quarterTurn = abs(page.rotationAngle % 180) == 90
    let width = quarterTurn ? size.height : size.width
    let height = quarterTurn ? size.width : size.height
    return width > height ? .landscape : .portrait
  }

  private func finish(_ id: UUID, completed: Bool, error: Error? = nil) {
    guard let request = active, request.id == id else { return }
    active = nil
    expiry?.invalidate()
    expiry = nil
    if case .printer(let printer, let previousDelegate, let previouslyShowedPaperSelection) = request.panel {
      printer.printingItem = nil
      printer.delegate = previousDelegate
      printer.showsPaperSelectionForLoadedPapers = previouslyShowedPaperSelection
    }
    do {
      try files.finish(id)
      if request.cancelled || request.deadline.map({ now >= $0 }) == true {
        request.result(false)
      } else if error != nil {
        request.result(FlutterError(code: "output_failed", message: "系统未能完成练习卷导出", details: nil))
      } else {
        request.result(completed)
      }
    } catch {
      request.result(FlutterError(code: "output_cleanup_failed", message: "练习卷临时文件清理失败", details: nil))
    }
  }
}
