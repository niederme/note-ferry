import Foundation

/// A deterministic, realistic ~400 KB Markdown note: headings, paragraphs, nested lists, tasks,
/// quotes, code fences, a few tables, links, escapes, CJK, Arabic and emoji.
enum SampleDocument {
    static let showcase = """
    # Product review notes

    The team agreed to **keep the launch small** and review *customer feedback* before expanding. See the [launch checklist](https://example.com/checklist) and `release.sh` for details, and note that \\*this is not italic\\*.

    ## What worked

    - **Clear ownership.** Maya will review the final copy with the support team.
      - Nested item with a [reference](https://example.org/ref) and _underscored emphasis_.
        - Third level: ~~old plan~~ replaced by the new one.
    - **Useful evidence.** José’s café 🧭 provided feedback; no measured improvement was claimed.

    1. Review the checklist.
    2. Publish when the team is ready.
       - Keep the first announcement brief.
    3. Collect feedback.

    - [ ] Draft the follow-up email
    - [x] Record the decision

    > A customer quote with **emphasis** and a [link](https://example.com/quote).
    > Second line of the quote.

    ```swift
    let literal = "**not bold**"   // fenced code keeps its source
    ```

    | Criterion | Weight | Evidence |
    | :--- | ---: | :---: |
    | **Experience** | 35% | Shipped app |
    | Ownership | 30% | Release plan |
    | 東京オフィス | 15% | 進行中 ✅ |

    多言語: 東京で会議を行いました。**重要**な決定がありました。 العربية: تمت مراجعة **الخطة** بنجاح. Emoji 🚢📝👩🏽‍💻

    ---

    """

    private static let sentences = [
        "The quarterly review covered onboarding, retention and the support backlog in more detail than last time.",
        "Maya asked whether the **pricing change** should wait until the new billing provider is fully migrated.",
        "José suggested we keep the *first announcement* short and link to the [full write-up](https://example.com/notes) instead.",
        "Nobody claimed a measured improvement; the numbers in `metrics.csv` are still provisional.",
        "We agreed that \\*literal asterisks\\* in customer quotes must survive copy and paste unchanged.",
        "東京チームは来週までに翻訳の確認を終える予定です。**品質**を優先します。",
        "فريق الدعم سيراجع **الملاحظات** قبل الإطلاق ويرسل التقرير يوم الخميس.",
        "Emoji survive too: 🚢 shipped, 📝 noted, ✅ done, 👩🏽‍💻 pairing, 🇯🇵 locale.",
        "A long sentence that keeps going so the paragraph wraps across several visual lines in a normal window width, which matters for cursor movement tests and for measuring layout cost on wrapped text.",
        "The design review flagged _two_ accessibility issues and one ~~blocking~~ minor contrast problem.",
    ]

    static func make(targetBytes: Int = 400_000) -> String {
        var out = showcase
        var i = 0
        func s(_ k: Int) -> String { sentences[(i * 7 + k) % sentences.count] }
        while out.utf8.count < targetBytes {
            i += 1
            var sec = "## Section \(i): \(["Planning", "Research", "Support", "Release", "Design"][i % 5]) notes\n\n"
            sec += "\(s(0)) \(s(1)) \(s(2))\n\n"
            sec += "- \(s(3))\n  - \(s(4))\n    - Third level item \(i) with **bold** text\n- Item two of section \(i)\n\n"
            sec += "1. First numbered step for \(i)\n2. Second numbered step\n   - Nested bullet under a number\n\n"
            sec += "- [ ] Open task \(i): \(s(5))\n- [x] Done task \(i)\n\n"
            if i % 2 == 0 {
                sec += "> \(s(6))\n> Quote continues with *emphasis* in section \(i).\n\n"
                sec += "```swift\nlet section = \(i)   // **not bold** inside code\nfunc render() { print(\"section \\(section)\") }\n```\n\n"
            }
            if i % 20 == 0 {
                sec += "| Name | Owner | Status |\n| --- | :---: | ---: |\n| Row \(i) | Maya | **Done** |\n| 日本語の行 | José | Pending |\n| صف عربي | Layla | 🚧 |\n\n"
            }
            sec += "### Details \(i)\n\n\(s(7)) \(s(8))\n\n\(s(9))\n\n"
            if i % 3 == 0 { sec += "---\n\n" }
            out += sec
        }
        out += "Final paragraph of the note."
        return out
    }
}
