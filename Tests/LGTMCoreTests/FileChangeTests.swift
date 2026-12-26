import Foundation
import Testing
@testable import LGTMCore

private func read(_ s: String) -> [FileChange] { FileChange.parse(Data(s.utf8)) }

@Suite struct FileChangeTests {
    @Test func linesWithNumbers() throws {
        let a = read("""
        diff --git a/src/a.txt b/src/a.txt
        index 1..2 100644
        --- a/src/a.txt
        +++ b/src/a.txt
        @@ -3,3 +3,4 @@ func f()
         same
        -image: gitea:28.4.0
        +image: gitea:28.5.0
        +new
         end
        \\ No newline at end of file

        """)
        let d = try #require(a.first)
        #expect(a.count == 1 && d.path == "src/a.txt" && d.name == "a.txt" && d.folder == "src" && d.kind == .modified)
        #expect(d.plus == 2 && d.minus == 1)
        #expect(d.lines.map(\.kind) == [.hunk, .same, .removed, .added, .added, .same])
        #expect(d.lines.map(\.old) == [nil, 3, 4, nil, nil, 5])
        #expect(d.lines.map(\.new) == [nil, 3, nil, 4, 5, 6])
        #expect(d.lines[0].text == "func f()")
        #expect(Set(d.lines.map(\.id)).count == 6)
    }

    /// In a version bump the version should stand out, not just the one digit.
    @Test func highlightsTheDifference() {
        func differs(_ a: String, _ b: String) -> [String?] {
            read("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-\(a)\n+\(b)\n")[0].lines.dropFirst().map { z in
                z.differs.map { String(Array(z.text)[$0]) }
            }
        }
        #expect(differs("image: gitea:28.4.0 # a", "image: gitea:28.5.0 # a") == ["28.4.0", "28.5.0"])
        #expect(differs("something else", "entirely new") == [nil, nil])
        #expect(differs("a b", "a b c") == [nil, " c"])
    }

    @Test func addedDeletedRenamedBinary() {
        let a = read("""
        diff --git a/new b/new
        new file mode 100644
        index 0..1
        --- /dev/null
        +++ b/new
        @@ -0,0 +1 @@
        +x
        diff --git a/gone b/gone
        deleted file mode 100644
        --- a/gone
        +++ /dev/null
        @@ -1 +0,0 @@
        -x
        diff --git a/old name.txt b/new name.txt
        similarity index 100%
        rename from old name.txt
        rename to new name.txt
        diff --git a/image 1.png b/image 1.png
        index 1..2 100644
        Binary files a/image 1.png and b/image 1.png differ
        diff --git "a/\\303\\244.txt" "b/\\303\\244.txt"
        --- "a/\\303\\244.txt"
        +++ "b/\\303\\244.txt"
        @@ -1 +1 @@
        -a
        +b
        """)
        #expect(a.map(\.path) == ["new", "gone", "new name.txt", "image 1.png", "ä.txt"])
        #expect(a.map(\.kind) == [.added, .deleted, .renamed, .modified, .modified])
        #expect(a[2].previously == "old name.txt")
        #expect(a.map(\.binary) == [false, false, false, true, false])
    }

    /// In a diff, a deleted line "-- a/x" looks like a file header.
    @Test func contentIsNoHeader() {
        let a = read("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n--- a/evil\n-diff --git a/y b/y\n+++ b/evil\n+@@ -1 +1 @@\n")
        #expect(a.count == 1 && a[0].path == "x" && a[0].plus == 2 && a[0].minus == 2)
        #expect(a[0].lines[1].text == "-- a/evil")
    }

    @Test func windowsLineEndingsAndEmptyInput() {
        let a = read("diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n-a\r\n+b\r\n c\r\n")
        #expect(a[0].lines.dropFirst().map(\.text) == ["a", "b", "c"])
        #expect(read("").isEmpty)
        #expect(read("Nonsense\n@@ broken\n").isEmpty)
        #expect(read("diff --git a/x b/x\n@@ broken @@\n+a\n").count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func hugeDiffStaysFast() {
        let lines = (0..<50_000).map { "-old \($0)\n+new \($0)" }.joined(separator: "\n")
        let text = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1,50000 +1,50000 @@\n\(lines)\n"
        let (a, seconds) = cpuTime { read(text) }
        #expect(a[0].plus == 50_000)
        #expect(seconds < 10)
    }

    @Test func generatedFiles() {
        for p in ["flake.lock", "a/.terraform.lock.hcl", "package-lock.json", "uv.lock", "go.sum"] {
            #expect(read("diff --git a/\(p) b/\(p)\n")[0].generated)
        }
        #expect(!read("diff --git a/blocklist.txt b/blocklist.txt\n")[0].generated)
    }
}
