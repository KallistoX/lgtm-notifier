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
            .item("done", depth: 0, .checkbox(true)), .item("open", depth: 0, .checkbox(false)),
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
