import Foundation

// Force-quit tests for autosave. The driver starts this same binary as a child that types into
// a library note through an Autosaver, kills it with SIGKILL (a force quit gives the app no
// chance to save), then opens the library and checks how much typing was lost.
//
//   autosave-crash-tests              run every scenario (CONTINUOUS_SECONDS, default 60)
//   autosave-crash-tests child <dir> <scenario>
//
// Pass criteria from the 3.0 plan: a force quit loses at most about the last second of typing,
// tested after a pause, after a minute of continuous typing, and mid-interview.

let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789 ")
let keystrokeInterval: TimeInterval = 0.02 // 50 characters a second, a fast typist
func typedText(_ count: Int) -> String { String((0..<count).map { alphabet[$0 % alphabet.count] }) }
func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

struct InterviewDraft: Codable, Equatable {
    var formatVersion = 1
    var currentQuestion = "q2"
    var answers: [String: String]
}

func runChild(directory: URL, scenario: String) throws -> Never {
    let store = try LibraryStore(directory: directory)
    let note = try store.createNote()
    _ = try store.saveSource(note.id, text: "Source", context: "")
    say("note \(note.id.uuidString)")
    let body = Autosaver<String>(save: { try store.saveBody(note.id, markdown: $0) })
    let interview = Autosaver<String>(save: { try store.saveInterview(note.id, json: $0) })
    var typed = 0
    func type() {
        typed += 1
        if scenario == "interview" {
            let draft = InterviewDraft(answers: ["q1": "Sam owns the budget", "q2": typedText(typed)])
            interview.update(String(data: try! JSONEncoder().encode(draft), encoding: .utf8)!)
        } else {
            body.update(typedText(typed))
        }
        say("typed \(typed)")
        Thread.sleep(forTimeInterval: keystrokeInterval)
    }
    switch scenario {
    case "pause":
        for _ in 0..<150 { type() }  // three seconds of typing
        Thread.sleep(forTimeInterval: 1.5)
        say("paused")
        while true { Thread.sleep(forTimeInterval: 1) } // Force quit while idle.
    default:
        break
    }
    while true { type() }
}

func runScenario(_ scenario: String, typingSeconds: TimeInterval) throws -> (lost: Int, typed: Int) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("note-ferry-crash-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["child", directory.path, scenario]
    let pipe = Pipe()
    child.standardOutput = pipe
    let lock = NSLock()
    var noteID: UUID?, typed = 0, paused = false, buffer = ""
    pipe.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        guard !data.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        buffer += String(decoding: data, as: UTF8.self)
        while let newline = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<newline]); buffer.removeSubrange(...newline)
            if line.hasPrefix("note ") { noteID = UUID(uuidString: String(line.dropFirst(5))) }
            else if line.hasPrefix("typed ") { typed = Int(line.dropFirst(6)) ?? typed }
            else if line == "paused" { paused = true }
        }
    }
    try child.run()
    let deadline = Date().addingTimeInterval(typingSeconds + 10)
    if scenario == "pause" {
        while Date() < deadline { lock.lock(); let done = paused; lock.unlock(); if done { break }; Thread.sleep(forTimeInterval: 0.01) }
    } else {
        Thread.sleep(forTimeInterval: typingSeconds)
    }
    kill(child.processIdentifier, SIGKILL)
    child.waitUntilExit()
    Thread.sleep(forTimeInterval: 0.1)
    pipe.fileHandleForReading.readabilityHandler = nil
    lock.lock(); let total = typed; let id = noteID; lock.unlock()
    guard child.terminationReason == .uncaughtSignal, let id else { fatalError("\(scenario): child did not start or was not force quit") }

    let note = try LibraryStore(directory: directory).note(id)
    let saved: String
    if scenario == "interview" {
        guard let json = note.interviewJSON, let draft = try? JSONDecoder().decode(InterviewDraft.self, from: Data(json.utf8)) else {
            fatalError("interview: no interview progress was saved")
        }
        guard draft.answers["q1"] == "Sam owns the budget", draft.currentQuestion == "q2" else { fatalError("interview: earlier answers or the current question were lost") }
        saved = draft.answers["q2"] ?? ""
    } else {
        saved = note.bodyMarkdown
    }
    guard typedText(saved.count) == saved else { fatalError("\(scenario): the saved text is not what was typed") }
    // The child prints after each update, so at most one keystroke may be typed but unprinted.
    return (max(0, total - saved.count), total)
}

if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "child" {
    try runChild(directory: URL(fileURLWithPath: CommandLine.arguments[2]), scenario: CommandLine.arguments[3])
}

let continuous = TimeInterval(ProcessInfo.processInfo.environment["CONTINUOUS_SECONDS"] ?? "") ?? 60
// About one second of typing at 50 characters a second, plus a little scheduling slack.
let allowedLoss = Int((AutosavePolicy().maxInterval + 0.25) / keystrokeInterval)
for (scenario, seconds) in [("pause", 0.0), ("continuous", continuous), ("interview", 5.0)] {
    let result = try runScenario(scenario, typingSeconds: seconds)
    let limit = scenario == "pause" ? 0 : allowedLoss
    guard result.lost <= limit else {
        fatalError("\(scenario): force quit lost \(result.lost) of \(result.typed) characters, more than \(limit)")
    }
    print("\(scenario): force quit after \(result.typed) characters lost \(result.lost) (limit \(limit))")
}
print("Passed autosave force-quit checks: after a pause, after \(Int(continuous)) s of continuous typing, and mid-interview.")
