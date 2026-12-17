import Foundation

enum PreviewEditTests {
    static func run() -> Bool {
        var edit = PreviewEdits()
        var passed = true
        func check(_ ok: Bool, _ name: String) {
            if !ok { print("FAIL: 途中削除 " + name); passed = false }
        }
        check(PreviewBackspace.matches(51, []) && !PreviewBackspace.matches(117, [])
              && !PreviewBackspace.matches(51, .maskCommand) && !PreviewBackspace.matches(51, .maskAlternate)
              && !PreviewBackspace.matches(51, .maskShift) && !PreviewBackspace.matches(51, .maskControl)
              && !PreviewBackspace.matches(51, .maskSecondaryFn), "単独のBackspaceだけ")
        edit.update("明日は木曜")
        edit.backspace()
        edit.backspace()
        check(edit.visible == "明日は", "連続削除")
        edit.update("明日は")
        edit.update("明日は木曜、金曜")
        check(edit.visible == "明日は金曜", "仮の文が一度短くなっても復活しない")
        edit.update("明日は木曜金曜です")
        check(edit.visible == "明日は金曜です", "続けて話す")
        check(edit.applying(to: "明日は木曜、金曜です。") == "明日は金曜です。", "句読点の差")
        edit.backspace()
        edit.backspace()
        check(edit.applying(to: "明日は木曜金曜です") == "明日は金曜", "二か所を修正")
        edit = PreviewEdits()
        edit.update("明日👨‍👩‍👧")
        edit.backspace()
        check(edit.visible == "明日", "合成文字")
        edit.backspace()
        edit.backspace()
        edit.backspace()
        check(edit.visible.isEmpty && edit.applying(to: "明日👨‍👩‍👧。").isEmpty, "全部消す")
        edit.update("明日👨‍👩‍👧来週")
        check(edit.visible == "来週", "全削除後の言い直し")
        edit = PreviewEdits()
        edit.update("駅で会う駅")
        edit.backspace()
        check(edit.applying(to: "駅で会う駅です") == "駅で会うです", "同じ文字の区別")
        check(edit.applying(to: "別の文章です") == "別の文章です", "無関係な文字を消さない")
        check(PreviewEdits().applying(to: "次の録音") == "次の録音", "録音ごとにリセット")
        if passed { print("PASS: 途中の削除・言い直し・全削除・録音の分離") }
        return passed
    }
}
