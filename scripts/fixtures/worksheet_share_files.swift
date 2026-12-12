import Foundation

@main enum CheckWorksheetShareFiles {
  static func main() throws {
    let manager = FileManager.default
    let tmp = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try manager.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: tmp) }
    let files = WorksheetShareFiles(temporaryDirectory: tmp)
    let job = UUID(), first = UUID(), second = UUID()
    let bytes = Data("%PDF-1.7 fixture".utf8)
    let filename = "worksheet-" + job.uuidString.lowercased() + ".pdf"
    precondition(WorksheetShareFiles.jobID(filename: filename) == job)
    for invalid in ["../" + filename, "/" + filename, filename + ".pdf", "answer.pdf", "worksheet-0000.pdf"] {
      precondition(WorksheetShareFiles.jobID(filename: invalid) == nil)
    }
    let old = tmp.appendingPathComponent("worksheet-\(UUID().uuidString).pdf")
    let unrelated = tmp.appendingPathComponent("other.pdf")
    let link = tmp.appendingPathComponent("worksheet-\(UUID().uuidString).pdf")
    let unrelatedDirectory = tmp.appendingPathComponent("worksheet-\(UUID().uuidString).pdf", isDirectory: true)
    for path in [old, unrelated] { try bytes.write(to: path) }
    try manager.createSymbolicLink(at: link, withDestinationURL: unrelated)
    try manager.createDirectory(at: unrelatedDirectory, withIntermediateDirectories: true)
    try files.recover()
    precondition(!manager.fileExists(atPath: old.path))
    precondition(manager.fileExists(atPath: link.path))
    precondition(manager.fileExists(atPath: unrelated.path) && manager.fileExists(atPath: unrelatedDirectory.path))
    let file = try files.stage(bytes, job: job, request: first)
    let actual = try Data(contentsOf: file)
    precondition(actual == bytes && file.lastPathComponent == "worksheet-\(job.uuidString.lowercased()).pdf")
    do {
      _ = try files.stage(bytes, job: job, request: second)
      fatalError("A concurrent share was accepted")
    } catch WorksheetShareFiles.Failure.busy { }
    try files.recover()
    precondition(manager.fileExists(atPath: file.path))
    try files.finish(second)
    precondition(manager.fileExists(atPath: file.path))
    try files.finish(first)
    try files.finish(first)
    precondition(!manager.fileExists(atPath: file.path))
    let abandoned = try files.stage(bytes, job: job, request: first)
    try WorksheetShareFiles(temporaryDirectory: tmp).recover()
    precondition(!manager.fileExists(atPath: abandoned.path) && manager.fileExists(atPath: unrelated.path))
    print("Worksheet share file lifecycle passed")
  }
}
