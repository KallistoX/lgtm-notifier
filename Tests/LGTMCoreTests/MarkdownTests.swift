import Foundation
import Testing
@testable import LGTMCore

private let words = Block.Words(more: "More", image: "Image")
private func read(_ s: String, _ w: Block.Words = words) -> [Block] { Block.parse(s, w) }

@Suite struct MarkdownTests {
    @Test func headingsAndParagraphs() {
        #expect(read("## Title ##\nfirst\nsecond\n\nthird\n#123 no title") == [
            .heading("Title", level: 2), .paragraph("first\nsecond"), .paragraph("third\n#123 no title"),
        ])
        #expect(read("a\r\n\r\nb") == [.paragraph("a"), .paragraph("b")])
        #expect(read("").isEmpty)
    }

    @Test func lists() {
        #expect(read("- a\n  next\n    - deep\n- [x] done\n- [ ] open\n1. one\n2) two") == [
            .item("a\nnext", depth: 0, .dash), .item("deep", depth: 1, .dash),
            .item("done", depth: 0, .checkbox(Checkbox(done: true, place: 25))), .item("open", depth: 0, .checkbox(Checkbox(done: false, place: 36))),
            .item("one", depth: 0, .number(1)), .item("two", depth: 0, .number(2)),
        ])
        // Bold at the start of a line is not a list.
        #expect(read("**bold** and *slanted*") == [.paragraph("**bold** and *slanted*")])
    }

    @Test func tableKeepsEmptyFieldsAndPipes() {
        #expect(read("| A | B |\n|---|:-:|\n| x \\| y | |\n| only one |\n\nText") == [
            .table(header: ["A", "B"], rows: [["x | y", ""], ["only one", ""]]), .paragraph("Text"),
        ])
        #expect(read("| without a separator |") == [.paragraph("| without a separator |")])
    }

    @Test func codeStaysLiteral() {
        #expect(read("```bash\n# no title\n<details>\n- x\n```\nafter") == [
            .code("# no title\n<details>\n- x"), .paragraph("after"),
        ])
        // Never closed: The rest is code, as in Gitea.
        #expect(read("~~~\na\n```\nb") == [.code("a\n```\nb")])
        #expect(read("take `<b>` and `a_b`") == [.paragraph("take `<b>` and `a_b`")])
    }

    @Test func collapsibleParts() {
        let text = """
        <details>
        <summary>Package <b>x</b> (a/x)</summary>

        ### `v2`

        <details><summary>inner</summary>
        deep
        </details>

        </details>

        afterwards
        """
        #expect(read(text) == [
            .details("Package x (a/x)", [.heading("`v2`", level: 3), .details("inner", [.paragraph("deep")])]), .paragraph("afterwards"),
        ])
        #expect(read("<details>\nwithout a header\n</details>") == [.details("More", [.paragraph("without a header")])])
        // Never closed: nothing gets lost.
        #expect(read("<details><summary>a</summary>\nb") == [.details("a", [.paragraph("b")])])
    }

    @Test func quotes() {
        #expect(read("> ⚠️ **Warning**\n> \n> - a\n\n> [!NOTE]\n> x") == [
            .quote([.paragraph("⚠️ **Warning**"), .item("a", depth: 0, .dash)]), .quote([.paragraph("**Note**\nx")]),
        ])
    }

    @Test func htmlAndInvisibleCharacters() {
        #expect(read("<!-- gone\ngone -->a<br>b [@&#8203;x](https://x.test) <sup>c</sup> 1 < 2 <https://y.test>") == [
            .paragraph("a\nb [@x](https://x.test) c 1 < 2 <https://y.test>"),
        ])
        #expect(read(#"<a href="https://x.test/a">here</a> <strong>bold</strong>"#) == [.paragraph("[here](https://x.test/a) **bold**")])
    }

    /// The app does not load images. Badges are only decoration, other images become a link.
    @Test func images() {
        #expect(read("[![ok](https://x.test/a.svg)](https://x.test)\n\n![Before](https://x.test/b.png)\n<img src=\"https://x.test/c.png\">") == [
            .paragraph("[Image: Before](https://x.test/b.png)"),
        ])
        #expect(read("![](https://x.test/b.png)") == [.paragraph("[Image](https://x.test/b.png)")])
    }

    /// The two words that the core inserts itself come from the app. Also in lists, tables and quotes.
    @Test func ownWordsComeFromOutside() {
        let w = Block.Words(more: "Details", image: "Picture"), b = "![a](https://x.test/b.png)"
        let link = "[Picture: a](https://x.test/b.png)"
        #expect(read("\(b)\n\n- \(b)\n\n> \(b)\n\n# \(b)", w) == [.paragraph(link), .item(link, depth: 0, .dash), .quote([.paragraph(link)]), .heading(link, level: 1)])
        #expect(read("| \(b) |\n|---|\n| \(b) |", w) == [.table(header: [link], rows: [[link]])])
        #expect(read("<details>\n\(b)\n</details>\n<details><summary> </summary>\nx\n</details>", w) == [.details("Details", [.paragraph(link)]), .details("Details", [.paragraph("x")])])
    }

    @Test func horizontalRules() { #expect(read("a\n\n---\n\n* * *") == [.paragraph("a"), .rule, .rule]) }

    /// A pull request can have 200,000 characters. Hostile texts must not hang the app.
    @Test(.timeLimit(.minutes(1))) func hugeAndHostileTexts() {
        let part = "### `v1`\n\n- *(web)* Fix [#&#8203;1](https://x.test/1) by <b>a</b> `x`\n\n<details><summary>s</summary>\n\nx\n\n</details>\n\n"
        let (blocks, seconds) = cpuTime { read(String(repeating: part, count: 2000)) }
        #expect(blocks.count == 6000)
        #expect(seconds < 5)
        #expect(!read(String(repeating: ">", count: 50_000)).isEmpty)
        #expect(!read(String(repeating: "<details>\n", count: 5_000) + "x").isEmpty)
        #expect(!read(String(repeating: "`", count: 50_000) + String(repeating: "[", count: 50_000)).isEmpty)
    }
}

/// Whoever taps a checkbox changes this one character. Everything else has to stay the way it is in Gitea, also what the app does not show.
@Suite struct CheckboxTests {
    /// Like the overview that Renovate writes, with everything that could move a place.
    private static let overview = """
    This issue lists updates. <!-- - [ ] not a checkbox --> Ä 🧑‍🧑‍🧒 e\u{301}

    ## Pending

     - [ ] <!-- approve-branch=renovate/a-1.x -->Update a to v1
     - [ ] <!-- approve-branch=renovate/b-1.x -->Update b to v1
     - [x] <!-- approve-branch=renovate/b-1.x -->Update b to v1
     - [ ] <!--
    over two lines --><!-- and another -->🔐 **All of them**

    ```
    - [ ] code
    ```

    ~~~~
    - [ ] code
    ~~~
    - [ ] still code
    ~~~~

    > [!NOTE]
    > - [ ] in a quote
    > > 1. [X] in a quote in a quote

    <details><summary>a</summary>- [ ] right after the title

    - [x] inside
      - [ ] <!-- x -->deeper

    and more </details>- [ ] right after the end

    - [ ] with a <!-- [ ] --> comment
    - [x]\tafter a tab
    """
    /// What it looks like, without the places.
    private static let wanted = [false, false, true, false, false, true, false, true, false, false, false, true]

    private func place(_ b: Checkbox, in text: String) -> String {
        let all = Array(text.utf8)
        return String(decoding: all[(b.place - 1)...(b.place + 1)], as: UTF8.self)
    }

    @Test(arguments: ["\n", "\r\n"]) func knowsItsPlace(_ lineEnd: String) {
        let text = Self.overview.replacingOccurrences(of: "\n", with: lineEnd), boxes = read(text).checkboxes
        #expect(boxes.map(\.done) == Self.wanted)
        #expect(boxes.map { place($0, in: text) } == Self.wanted.enumerated().map { i, done in done ? (i == 5 ? "[X]" : "[x]") : "[ ]" })
        #expect(Set(boxes.map(\.place)).count == boxes.count && boxes.map(\.place) == boxes.map(\.place).sorted())
    }

    /// One byte, and only this checkbox looks different afterwards.
    @Test(arguments: ["\n", "\r\n"]) func changesNothingElse(_ lineEnd: String) throws {
        let text = Self.overview.replacingOccurrences(of: "\n", with: lineEnd), boxes = read(text).checkboxes
        for (i, b) in boxes.enumerated() {
            let new = try #require(b.toggled(in: text)), old = Array(text.utf8), bytes = Array(new.utf8)
            try #require(bytes.count == old.count)
            #expect(bytes.indices.filter { bytes[$0] != old[$0] } == [b.place] && bytes[b.place] == UInt8(ascii: b.done ? " " : "x"))
            var expected = Self.wanted
            expected[i].toggle()
            #expect(read(new).checkboxes.map(\.done) == expected)
        }
    }

    /// And back again, unless it was a capital X.
    @Test func twiceIsTheSameAsBefore() throws {
        let text = "- [ ] a\r\n- [x] b"
        for b in read(text).checkboxes {
            let once = try #require(b.toggled(in: text)), again = try #require(read(once).checkboxes.first { $0.place == b.place })
            #expect(again.done != b.done && again.toggled(in: once).map { Array($0.utf8) } == Array(text.utf8))
        }
    }

    /// A checkbox from another text, from before a change, or one that nobody sees as one.
    @Test func onlyWhereThereIsOne() throws {
        let b = try #require(read("- [ ] a").checkboxes.first)
        #expect(b.toggled(in: "- [ ] b") == "- [x] b")
        for other in ["", "- [", "- [x] a", "x- [ ] a", "+  [ ] a", "a [ ] b", "```\n[ ]", "- [ ]", "- [ ]a", "<!-- - [ ] a"] { #expect(b.toggled(in: other) == nil, "\(other)") }
        let text = "```\n- [ ] a\n```\n- [ ] b"
        #expect(read(text).checkboxes.map(\.place) == [19])
        for place in [-1, 7, 18, 20, 500] { #expect(Checkbox(done: false, place: place).toggled(in: text) == nil) }
        #expect(Checkbox(done: true, place: 19).toggled(in: text) == nil)
    }

    /// Never closed, so it is text, as in Gitea. And what looks like an end inside of a comment is one.
    @Test func comments() {
        #expect(read("<!-- - [ ] a\n- [ ] b").checkboxes.map(\.place) == [16])
        #expect(read("<!--> - [ ] a -->\n- [ ] b").checkboxes.map(\.place) == [21])
        #expect(read("<!-- a --> b -->\n- [ ] c").checkboxes.map(\.place) == [20])
    }

    @Test(.timeLimit(.minutes(1))) func manyAndHostile() throws {
        let text = String(repeating: " - [ ] <!-- a=b -->Update ä\r\n", count: 7000)
        let (boxes, seconds) = cpuTime { read(text).checkboxes }
        #expect(boxes.count == 7000 && boxes.last?.toggled(in: text) != nil)
        #expect(seconds < 5)
        let (none, again) = cpuTime { read(String(repeating: "<!--", count: 50_000)).checkboxes }
        #expect(none.isEmpty && again < 5)
    }
}
