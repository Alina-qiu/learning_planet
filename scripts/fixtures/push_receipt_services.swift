// Hosted counterparts to the platform types used by ParentPush. The receipt
// handler, plan command, preferences, and delivery policy compile from Runner.
import Foundation

typealias FlutterResult = (Any?) -> Void
struct FlutterMethodCall {
  let method: String
  let arguments: Any?
}
struct FlutterError { let code: String; let message: String; let details: Any? }
let FlutterMethodNotImplemented = "not-implemented"
protocol FlutterApplicationLifeCycleDelegate {}

final class UIApplication {
  static let shared = UIApplication()
  enum State: Int { case background, active }
  var applicationState = State.background
  func registerForRemoteNotifications() {}
}
enum UIBackgroundFetchResult: String { case noData, newData, failed }
enum UNAuthorizationStatus { case authorized, provisional, denied }
struct UNNotificationSettings { var authorizationStatus = UNAuthorizationStatus.authorized }
struct UNNotificationSound { static let `default` = UNNotificationSound() }
class UNNotificationContent { var userInfo: [AnyHashable: Any] = [:] }
final class UNMutableNotificationContent: UNNotificationContent {
  var title = ""
  var body = ""
  var sound: UNNotificationSound?
}
struct UNNotificationRequest {
  let identifier: String
  let content: UNNotificationContent
  let trigger: Any?
}
struct UNNotification { let request: UNNotificationRequest }

final class UNUserNotificationCenter {
  private static let shared = UNUserNotificationCenter()
  static func current() -> UNUserNotificationCenter { shared }
  var pending: [String: UNNotificationRequest] = [:]
  var delivered: [String: UNNotificationRequest] = [:]
  var onAdd: ((UNNotificationRequest) -> Void)?
  var beforePendingReply: (() -> Void)?
  private var adds: [(UNNotificationRequest, (Error?) -> Void)] = []

  func getNotificationSettings(completionHandler: (UNNotificationSettings) -> Void) {
    completionHandler(UNNotificationSettings())
  }
  func getPendingNotificationRequests(completionHandler: ([UNNotificationRequest]) -> Void) {
    let next = beforePendingReply
    beforePendingReply = nil
    next?()
    completionHandler(Array(pending.values))
  }
  func getDeliveredNotifications(completionHandler: ([UNNotification]) -> Void) {
    completionHandler(delivered.values.map { UNNotification(request: $0) })
  }
  func removePendingNotificationRequests(withIdentifiers ids: [String]) {
    for id in ids { pending.removeValue(forKey: id) }
  }
  func removeDeliveredNotifications(withIdentifiers ids: [String]) {
    for id in ids { delivered.removeValue(forKey: id) }
  }
  func add(_ request: UNNotificationRequest, withCompletionHandler reply: @escaping (Error?) -> Void) {
    adds.append((request, reply))
    onAdd?(request)
  }
  func acceptFirst(pendingOnly: Bool = false) {
    let (request, reply) = adds.removeFirst()
    if pendingOnly { pending[request.identifier] = request } else { delivered[request.identifier] = request }
    reply(nil)
  }
}

enum PushReceiptTestClock {
  static let noonUTC: Int64 = 1_773_057_600_000
  static var deltas: [Int64] = [0]
  static func read() -> (wall: Int64, elapsed: Int64, boot: String) {
    let delta = deltas.count > 1 ? deltas.removeFirst() : deltas[0]
    return (noonUTC + delta, 1000 + delta, "boot")
  }
}
