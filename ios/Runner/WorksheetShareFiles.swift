import Foundation

/// Each system activity owns its URL until completion or dismissal. Request
/// IDs keep a late callback from removing another activity's document.
final class WorksheetShareFiles {
  enum Failure: Error { case invalid, busy }
  private let temporaryDirectory: URL
  private let directory: URL
  private(set) var active: UUID?

  init(temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
    self.temporaryDirectory = temporaryDirectory
    directory = temporaryDirectory.appendingPathComponent("learning-planet-worksheet-share", isDirectory: true)
  }

  func recover() throws {
    guard active == nil else { return }
    let manager = FileManager.default
    if manager.fileExists(atPath: directory.path) {
      let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isDirectory == true, values.isSymbolicLink != true else { throw Failure.invalid }
      try manager.removeItem(at: directory)
    }
    // Earlier versions of printing placed the PDF directly in tmp.
    for file in try manager.contentsOfDirectory(at: temporaryDirectory, includingPropertiesForKeys: [.isRegularFileKey]) {
      let name = file.lastPathComponent
      guard name.hasPrefix("worksheet-"), name.hasSuffix(".pdf"),
        UUID(uuidString: String(name.dropFirst(10).dropLast(4))) != nil else { continue }
      if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
        try manager.removeItem(at: file)
      }
    }
  }

  func stage(_ bytes: Data, job: UUID, request: UUID) throws -> URL {
    guard active == nil else { throw Failure.busy }
    guard !bytes.isEmpty else { throw Failure.invalid }
    try recover()
    let folder = directory.appendingPathComponent(request.uuidString, isDirectory: true)
    let file = folder.appendingPathComponent("worksheet-" + job.uuidString.lowercased() + ".pdf")
    #if os(iOS)
    let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
    #else
    let attributes: [FileAttributeKey: Any] = [:]
    #endif
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
    do {
      #if os(iOS)
      try bytes.write(to: file, options: [.atomic, .completeFileProtection])
      #else
      try bytes.write(to: file, options: .atomic)
      #endif
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
    active = request
    return file
  }

  func finish(_ request: UUID) throws {
    guard active == request else { return }
    active = nil
    let folder = directory.appendingPathComponent(request.uuidString, isDirectory: true)
    if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
  }
}
