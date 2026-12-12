import Foundation

private enum Scenario: String, CaseIterable {
  case quietDuringPersistence, expiryDuringPersistence, quietDuringSystemAdd
  case cancel, reschedule, pendingSystemRequest, retainedSharedSlot, newerValidReceipt, cancelAfterRestart
  case planRestoredDuringCleanup, disabledDuringCleanup
}

private final class ReceiptCheck {
  private let scenario: Scenario
  private let center = UNUserNotificationCenter.current()
  private let push = ParentPush(taskReminders: true)
  private let defaults = UserDefaults.standard
  private let noon = PushReceiptTestClock.noonUTC
  private let nonce = "10000000-0000-4000-8000-000000000001"
  private let oldID = "10000000-0000-4000-8000-000000000002"
  private let newID = "10000000-0000-4000-8000-000000000003"
  private var oldSlot: Int64 { noon - 120_000 }
  private var otherSlot: Int64 { noon - 60_000 }
  private var quietStart: String { scenario == .expiryDuringPersistence ? "12:59:59" : "12:00:02" }
  private var planFinished = false
  private var oldAddAccepted = false
  private var addCount = 0
  private var replies: [String: UIBackgroundFetchResult] = [:]
  private var finished = false
  private var supersededPlanRejected = false
  private let next: () -> Void

  init(_ scenario: Scenario, next: @escaping () -> Void) { self.scenario = scenario; self.next = next }

  private func setPlan(_ slots: [Int64], using handler: ParentPush, expected: Bool = true, completion: @escaping () -> Void) {
    let entries = slots.map { ["at": $0, "timezone": "UTC", "quiet_start": quietStart,
      "quiet_end": "12:59:59"] as [String: Any] }
    handler.handle(FlutterMethodCall(method: "plan", arguments: ["revision": 3, "slots": entries])) { result in
      precondition(result as? Bool == expected)
      completion()
    }
  }
  private func submit(_ id: String, at slot: Int64) {
    let data: [AnyHashable: Any] = ["aps": ["content-available": 1],
      "version": "task-push-v1", "scope_nonce": nonce, "kind": "task",
      "message_id": id, "settings_version": "1", "issued_ms": String(noon), "expires_ms": String(noon + 60_000),
      "scheduled_ms": String(slot), "quiet_start": quietStart, "quiet_end": "12:59:59", "timezone": "UTC"]
    let claimed = push.application(UIApplication.shared, didReceiveRemoteNotification: data) { [self] outcome in
      precondition(replies[id] == nil)
      replies[id] = outcome
      if scenario == .cancelAfterRestart && id == oldID {
        let reopened = ParentPush(taskReminders: true)
        setPlan([], using: reopened) { self.planFinished = true; self.checkResult() }
      }
      if id == oldID && (scenario == .planRestoredDuringCleanup || scenario == .disabledDuringCleanup) {
        center.beforePendingReply = {
          if self.scenario == .planRestoredDuringCleanup {
            self.setPlan([self.oldSlot], using: self.push) {
              self.planFinished = true
              self.checkResult()
            }
            self.submit(self.newID, at: self.oldSlot)
          } else {
            self.push.handle(FlutterMethodCall(method: "disable", arguments: nil)) { result in
              precondition(result as? Int64 == 4)
              self.planFinished = true
              self.checkResult()
            }
          }
        }
        setPlan([], using: push, expected: false) { self.supersededPlanRejected = true; self.checkResult() }
      }
      checkResult()
    }
    precondition(claimed)
  }
  private func whenSubmitted(_ request: UNNotificationRequest) {
    addCount += 1
    let data = request.content.userInfo["task_push"] as! [String: String]
    if data["message_id"] == newID { center.acceptFirst(); return }
    if scenario == .quietDuringSystemAdd { PushReceiptTestClock.deltas = [3000] }
    switch scenario {
    case .cancel, .reschedule, .pendingSystemRequest, .retainedSharedSlot, .newerValidReceipt:
      let slots: [Int64]
      switch scenario {
      case .retainedSharedSlot: slots = [oldSlot]
      case .reschedule, .newerValidReceipt: slots = [otherSlot]
      default: slots = []
      }
      setPlan(slots, using: push) {
        precondition(self.oldAddAccepted || self.scenario == .retainedSharedSlot,
          "Cancellation acknowledged before the in-flight notification finished")
        self.planFinished = true
        self.checkResult()
      }
      if scenario == .newerValidReceipt { submit(newID, at: otherSlot) }
    default: break
    }
    oldAddAccepted = true
    center.acceptFirst(pendingOnly: scenario == .pendingSystemRequest)
  }
  func run() {
    center.pending.removeAll()
    center.delivered.removeAll()
    let parent = UNNotificationRequest(identifier: "parent-remote-v1-weekly", content: UNMutableNotificationContent(), trigger: nil)
    center.delivered[parent.identifier] = parent
    PushReceiptTestClock.deltas = [0]
    defaults.removeObject(forKey: "task_push_plan_v1")
    defaults.set(3, forKey: "task_push_revision_v1")
    defaults.set(["clock_version": PushDeliveryPolicy.clockVersion, "nonce": nonce, "seen": [String](), "settings": 1,
      "server": noon, "expires": noon + 86_400_000, "rtt": 0, "elapsed": 1000, "boot": "boot",
      "wall": noon] as [String: Any], forKey: "task_push_gate_v1")
    center.onAdd = whenSubmitted
    setPlan([oldSlot, otherSlot], using: push) {
      switch self.scenario {
      case .quietDuringPersistence:
        PushReceiptTestClock.deltas = [0, 3000]
        self.planFinished = true
      case .expiryDuringPersistence:
        PushReceiptTestClock.deltas = [0, 60_000]
        self.planFinished = true
      case .quietDuringSystemAdd: self.planFinished = true
      default: break
      }
      self.submit(self.oldID, at: self.oldSlot)
    }
  }
  private func checkResult() {
    let expectsNew = scenario == .newerValidReceipt || scenario == .planRestoredDuringCleanup
    if (scenario == .planRestoredDuringCleanup || scenario == .disabledDuringCleanup) && !supersededPlanRejected { return }
    guard !finished, planFinished, replies[oldID] != nil, !expectsNew || replies[newID] != nil else { return }
    finished = true
    let current = (center.delivered["task-remote-v1"]?.content.userInfo["task_push"] as? [String: String])?["message_id"]
    let expected = expectsNew ? newID : scenario == .retainedSharedSlot ? oldID : nil
    precondition(current == expected && center.pending["task-remote-v1"] == nil,
      "Unexpected task still present at completion of \(scenario.rawValue)")
    precondition(center.delivered["parent-remote-v1-weekly"] != nil)
    if scenario == .quietDuringPersistence || scenario == .expiryDuringPersistence {
      precondition(addCount == 0 && replies[oldID] == .noData)
    } else { precondition(addCount == (expectsNew ? 2 : 1)) }
    if scenario == .quietDuringSystemAdd { precondition(replies[oldID] == .noData) }
    if scenario == .retainedSharedSlot { precondition(replies[oldID] == .newData) }
    if expectsNew { precondition(replies[newID] == .newData) }
    print("PASS \(scenario.rawValue)")
    center.onAdd = nil
    DispatchQueue.main.async { self.next() }
  }
}

@main struct PushReceiptHandlerChecks {
  static func main() {
    let scenarios = Scenario.allCases
    func run(_ index: Int) {
      guard index < scenarios.count else {
        for key in ["task_push_gate_v1", "task_push_revision_v1", "task_push_plan_v1"] {
          UserDefaults.standard.removeObject(forKey: key)
        }
        print("All \(scenarios.count) native receipt handler checks passed.")
        exit(0)
      }
      ReceiptCheck(scenarios[index]) { run(index + 1) }.run()
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 20) { fatalError("Native receipt handler timed out") }
    DispatchQueue.main.async { run(0) }
    dispatchMain()
  }
}
