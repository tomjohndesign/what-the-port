import Foundation
import Testing
@testable import WhatThePort

struct WorkspaceDiskTests {
    @Test func readsKilobytesFromDu() {
        #expect(WorkspaceDisk.parse("1725360\t/Users/me/conductor/workspaces/app/lahore\n") == 1_725_360 * 1024)
        #expect(WorkspaceDisk.parse("du: ./secret: Permission denied\n42\t/tmp/x\n") == 42 * 1024)
        #expect(WorkspaceDisk.parse("") == nil)
        #expect(WorkspaceDisk.parse("du: /nope: No such file or directory") == nil)
    }

    @Test func measuresOnlyProjectFolders() throws {
        let home = NSHomeDirectory()
        #expect(!WorkspaceDisk.isMeasurable("/"))
        #expect(!WorkspaceDisk.isMeasurable(home))
        #expect(!WorkspaceDisk.isMeasurable(home + "/"))
        #expect(!WorkspaceDisk.isMeasurable("/Users"))
        #expect(!WorkspaceDisk.isMeasurable(home.uppercased()))
        #expect(!WorkspaceDisk.isMeasurable("/Users/../"))
        #expect(!WorkspaceDisk.isMeasurable("relative/path"))
        #expect(!WorkspaceDisk.isMeasurable("/definitely/not/a/folder/\(UUID().uuidString)"))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wtp-disk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(count: 256 * 1024).write(to: folder.appendingPathComponent("blob"))
        #expect(WorkspaceDisk.isMeasurable(folder.path))
        let size = try #require(WorkspaceDisk.measure(folder.path))
        #expect(size >= 256 * 1024)

        // A symlink to the home folder resolves to it, so it's refused too.
        let link = folder.appendingPathComponent("home-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: home)
        #expect(!WorkspaceDisk.isMeasurable(link.path + "/"))
    }

    @Test func formatsWithOneDecimal() {
        #expect(WorkspaceDisk.format(12_340 * 1_048_576) == "12.1 GB")
        #expect(WorkspaceDisk.format(642 * 1_048_576) == "642 MB")
    }

    @Test func paneWorkspaceKeepsItsPath() throws {
        let workspace = try #require(PaneWorkspace(environment: [
            "PANE_SESSION_ID": "694ece4b",
            "PANE_WORKSPACE_PATH": "/Users/me/app/worktrees/pricing-page",
        ]))
        #expect(workspace.path == "/Users/me/app/worktrees/pricing-page")
    }
}
