internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let clips: [(String, String)] = [
    ("<h2>One <em>two</em></h2><p>three<br>four</p>", "## One *two*\n\nthree\\\nfour"), ("<ul><li>a</li><li>b<ul><li>c</li></ul></li></ul>", "- a\n- b\n  - c"),
    ("<ul><li>a</li><ul><li>b</li></ul><li>c</li></ul>", "- a\n  - b\n- c"), ("<ol start=\"9\"><li>a</li><li>b<p>c</p><p>d</p></li></ol>", "9. a\n\n10. b\n\n    c\n\n    d"),
    ("<li>a</li><li>b</li>", "- a\n- b"), ("<ul>\n  <li><input type=\"checkbox\" checked> a</li>\n  <li><input type=\"checkbox\"> b</li>\n</ul>", "- [x] a\n- [ ] b"),
    ("<ul><li>[ ] a</li></ul>", "- [ ] a"), ("<blockquote><p>a</p><p>b</p></blockquote>", "> a\n>\n> b"),
    ("<pre><code class=\"hljs language-swift\">let a = 1\n```\n</code></pre>", "````swift\nlet a = 1\n```\n````"), ("<p>a <code>b`c</code> <code>`d`</code></p><hr>", "a ``b`c`` `` `d` ``\n\n---"),
    ("<p><a href=\"https://a.example/b (c)\">d <b>e</b></a></p><p>f</p>", "[d **e**](<https://a.example/b (c)>)\n\nf"),
    ("<ul><li><img src=\"https://a.example/b.png\" alt=\"c\"></li><li><img src=\"data:image/png;base64,AAAA\" alt=\"d\"></li></ul>", "- ![c](https://a.example/b.png)\n- d"),
    (
        "<table><thead><tr><th>a</th><th style=\"text-align: right\">b</th><th align=\"center\">c</th></tr></thead><tbody><tr><td>1|2</td><td>3<br>4</td></tr></tbody></table>",
        "| a | b | c |\n| --- | --: | :-: |\n| 1\\|2 | 3<br>4 |  |"
    ), ("<b style=\"font-weight:normal\"><p>a</p><ul><li><span style=\"font-weight: 700; font-style: italic\">b </span>c</li></ul></b>", "a\n\n- ***b*** c"),
    ("<h1>a</h1><unknown-tag>1. b</unknown-tag><style>p{}</style><p># c</p><p>- d *e* [f]</p>", "# a\n\n1\\. b\n\n\\# c\n\n\\- d \\*e\\* \\[f\\]"), ("<h1>\u{1F680} é</h1>", "# \u{1F680} é"),
    ("<pre><button>Copy</button><code>let a = 1</code></pre>", "```\nlet a = 1\n```"),
    ("<h1>a<br>b</h1><p>c<br># d<br>---</p><p>&gt;e &amp;lt;</p>", "# a b\n\nc\\\n\\# d\\\n\\---\n\n\\>e \\&lt;")
]

// --- [TESTS] ---------------------------------------------------------------------------

struct HTMLNodeTests {
    @Test(arguments: clips) func aPageArrivesAsMarkdown(html: String, markdown: String) { expectNoDifference(HTMLNode.markdown(from: html), markdown) }

    @Test(arguments: ["", "plain", "<div>let a = 1</div><div>let b = 2</div>", "<meta charset=\"utf-8\"><span>word</span>", "<p>one paragraph</p>"]) func leavesTextWithoutStructureToThePlainPaste(
        html: String
    ) { expectNoDifference(HTMLNode.markdown(from: html), nil) }

    @Test(.timeLimit(.minutes(1))) func readsAnAttributeUnderManyElementsOnce() {
        let (opening, closing) = (String(repeating: "<span>", count: 30), String(repeating: "</span>", count: 30))
        expectNoDifference(HTMLNode.markdown(from: "<pre>\(opening)<code class=\"language-swift\">a</code>\(closing)</pre>"), "```swift\na\n```")
        expectNoDifference(HTMLNode.markdown(from: "<ul><li>\(opening)<input type=\"checkbox\" checked>\(closing) a</li></ul>"), "- [x] a")
    }

    @Test(.timeLimit(.minutes(1))) func endsOnElementsNestedWithoutLimit() {
        _ = HTMLNode.markdown(from: "<h1>a</h1>" + String(repeating: "<div><b>", count: 50_000))
        _ = HTMLNode.markdown(from: "<h1>a</h1>" + String(repeating: "<ul><li>", count: 50_000))
        expectNoDifference(HTMLNode.markdown(from: "<h1>a</h1>" + String(repeating: "<div>", count: 200) + "b <style>p{}</style><i>c</i>"), "# a\n\nb c")
    }
}
