import Foundation
import Testing
@testable import WhatThePort

struct AgentSessionTests {
    @Test func claudeSessionIsBusyOnlyWhileItsProcessRuns() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wtp-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files: [(pid: Int, id: String, status: String)] = [(100, "busy-alive", "busy"), (101, "idle-alive", "idle"), (102, "busy-crashed", "busy")]
        for file in files {
            let json = #"{"pid":\#(file.pid),"sessionId":"\#(file.id)","status":"\#(file.status)"}"#
            try json.write(to: folder.appendingPathComponent("\(file.pid).json"), atomically: true, encoding: .utf8)
        }
        try "not json".write(to: folder.appendingPathComponent("100.abc.key"), atomically: true, encoding: .utf8)

        let busy = AgentSessionResolver.busyClaudeSessions(in: folder) { $0 != 102 }
        #expect(busy == ["busy-alive"])
    }

    @Test func codexTurnIsOpenBetweenStartAndCompletion() {
        func event(_ type: String) -> String { #"{"type":"event_msg","payload":{"type":"\#(type)"}}"# }
        let item = #"{"type":"event_msg","payload":{"type":"item_completed","text":"mentions task_complete"}}"#
        #expect(AgentSessionResolver.codexTurnIsOpen([event("task_started"), item].joined(separator: "\n")))
        #expect(!AgentSessionResolver.codexTurnIsOpen([event("task_started"), item, event("task_complete")].joined(separator: "\n")))
        #expect(!AgentSessionResolver.codexTurnIsOpen([event("task_started"), event("turn_aborted")].joined(separator: "\n")))
        #expect(AgentSessionResolver.codexTurnIsOpen([event("task_complete"), event("task_started"), item].joined(separator: "\n")))
        // A recently written log whose tail is all output is mid-turn.
        #expect(AgentSessionResolver.codexTurnIsOpen(item))
    }
}
