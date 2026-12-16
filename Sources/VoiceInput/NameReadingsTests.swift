import Foundation

/// 実物の同梱 SKK 辞書を使う人名読みの回帰テスト。`--selftest` から実行する。
enum NameReadingsTests {
    static func run() -> Bool {
        guard let lexicon = bundledLexicon() else {
            print("❌ 人名読み: 同梱 SKK 辞書が見つかりません")
            return false
        }

        var failures = 0
        func check(
            _ name: String,
            _ input: String,
            aliases: [String: String],
            expected: String,
            using testLexicon: CorrectionCandidates.Lexicon? = nil
        ) {
            let actual = NameReadings.apply(input, aliases: aliases, lexicon: testLexicon ?? lexicon)
            if actual == expected {
                print("✅ 人名読み: \(name)")
            } else {
                failures += 1
                print("❌ 人名読み: \(name) (入力: \(input) / 期待: \(expected) / 実際: \(actual))")
            }
        }

        let saito = ["さいとう": "齋藤"]
        check("漢字姓と敬称", "斎藤さん", aliases: saito, expected: "齋藤さん")
        check("ひらがな名と敬称", "さいとうさん", aliases: saito, expected: "齋藤さん")
        check("ひらがな名は敬称なしでは置換しない", "さいとう", aliases: saito, expected: "さいとう")
        check("記号の後のひらがな名", "（さいとうさん）", aliases: saito, expected: "（齋藤さん）")
        check("空白の後のひらがな名", "名前は さいとうさん", aliases: saito, expected: "名前は 齋藤さん")
        check("カタカナ名と敬称", "サイトウさんと会う", aliases: saito, expected: "齋藤さんと会う")
        check("助詞の後のカタカナ名", "今日はサイトウさんと会う", aliases: saito, expected: "今日は齋藤さんと会う")
        check("文中の助詞を含むカタカナ名", "打ち合わせでのサイトウさんの発言", aliases: saito, expected: "打ち合わせでの齋藤さんの発言")
        check("複合助詞の後のカタカナ名", "私にもサイトウさんから連絡", aliases: saito, expected: "私にも齋藤さんから連絡")
        check("ひらがなの語の後のカタカナ名", "さっきサイトウさんから電話", aliases: saito, expected: "さっき齋藤さんから電話")
        check("時間語の後のカタカナ名", "朝サイトウさんに会った", aliases: saito, expected: "朝齋藤さんに会った")
        check("助詞のないカタカナ名", "サイトウなら知っている", aliases: saito, expected: "齋藤なら知っている")
        check("文中のひらがな名", "今日はさいとうさんと会う", aliases: saito, expected: "今日は齋藤さんと会う")
        check("複合助詞『では』の後のカタカナ名", "ではサイトウさんに聞きます", aliases: saito, expected: "では齋藤さんに聞きます")
        check("複合助詞『でも』の後のカタカナ名", "でもサイトウさんが", aliases: saito, expected: "でも齋藤さんが")
        check("複合助詞『からは』の後のカタカナ名", "私からはサイトウさんに", aliases: saito, expected: "私からは齋藤さんに")
        check("複合助詞『には』の後のカタカナ名", "会議にはサイトウさんも", aliases: saito, expected: "会議には齋藤さんも")
        check("昨日の後の漢字名", "昨日斎藤さんに会った", aliases: saito, expected: "昨日齋藤さんに会った")
        check("またの後の漢字名", "また斎藤さんに連絡", aliases: saito, expected: "また齋藤さんに連絡")
        check("そしての後の漢字名", "そして斎藤さんが", aliases: saito, expected: "そして齋藤さんが")
        check("昨日の後のカタカナ名", "昨日サイトウさんと会う", aliases: saito, expected: "昨日齋藤さんと会う")
        check("一文字の助動詞の後のカタカナ名", "昨日会ったサイトウさん", aliases: saito, expected: "昨日会った齋藤さん")
        check("一文字の漢字語の後のカタカナ名", "私サイトウさんに", aliases: saito, expected: "私齋藤さんに")
        check("時間語の後のカタカナ名", "今サイトウさんに", aliases: saito, expected: "今齋藤さんに")
        check("かぎ括弧の後の助詞と漢字名", "『A案』は斎藤さんに確認", aliases: saito, expected: "『A案』は齋藤さんに確認")
        check("括弧の後の助詞と漢字名", "（営業）と斎藤さん", aliases: saito, expected: "（営業）と齋藤さん")
        check("文頭の助詞と漢字名", "で斎藤さんは", aliases: saito, expected: "で齋藤さんは")
        check("一文字の助動詞の後の漢字名", "昨日会った斎藤さん", aliases: saito, expected: "昨日会った齋藤さん")
        check("名の後の助詞", "サイトウに連絡", aliases: saito, expected: "齋藤に連絡")
        check("敬称のない名と複合助詞", "サイトウまで連絡", aliases: saito, expected: "齋藤まで連絡")
        check("敬称のない名と引用の助詞", "サイトウって", aliases: saito, expected: "齋藤って")

        let takahashi = ["たかはしゆうすけ": "髙橋祐介"]
        check("長い読みの漢字名だけ", "高橋祐介", aliases: takahashi, expected: "髙橋祐介")
        check("姓と名に分かれた長い読み", "高橋祐介に確認して", aliases: takahashi, expected: "髙橋祐介に確認して")
        check("敬称のない長い人名", "高橋祐介", aliases: takahashi, expected: "髙橋祐介")
        check("漢字とかなに分かれた姓と名", "高橋ゆうすけさん", aliases: takahashi, expected: "髙橋祐介さん")
        check("長い人名と複合助詞", "高橋祐介まで連絡して", aliases: takahashi, expected: "髙橋祐介まで連絡して")
        check("長い人名と終助詞", "担当は高橋祐介だ", aliases: takahashi, expected: "担当は髙橋祐介だ")
        check("かな姓と漢字名の読み", "たかはし祐介さん", aliases: takahashi, expected: "髙橋祐介さん")
        check("カタカナ姓と漢字名の読み", "タカハシ祐介さん", aliases: takahashi, expected: "髙橋祐介さん")
        check("長い人名が短い正しい表記を含む", "高橋祐介に確認して", aliases: ["たかはし": "高橋", "たかはしゆうすけ": "髙橋祐介"], expected: "髙橋祐介に確認して")
        check("短い読みを同時登録しても長い名前を置換", "高橋祐介", aliases: ["たかはし": "高橋", "たかはしゆうすけ": "髙橋祐介"], expected: "髙橋祐介")
        check("短い読みを同時登録しても長い名前に確認を続けられる", "高橋祐介に確認して", aliases: ["たかはし": "高橋", "たかはしゆうすけ": "髙橋祐介"], expected: "髙橋祐介に確認して")
        check("敬称なしの長い名と後続語", "高橋祐介宛に送って", aliases: takahashi, expected: "髙橋祐介宛に送って")
        check("敬称なしの長い名と本人", "高橋祐介本人に確認", aliases: takahashi, expected: "髙橋祐介本人に確認")

        check("かな混じり表記で文字数一致", "一ノ瀬さん", aliases: ["いちのせ": "一之瀬"], expected: "一之瀬さん")

        check("短い候補より長い読みを優先", "しのざきさん", aliases: ["しのざき": "篠崎", "のざき": "野崎"], expected: "篠崎さん")
        check("短い姓候補より長い読みを優先", "たかはしさん", aliases: ["たかはし": "髙橋", "はし": "橋"], expected: "髙橋さん")
        check("長い漢字かな混合名が短い候補に勝つ", "高橋ゆうすけさん", aliases: ["たかはしゆうすけ": "髙橋祐介", "ゆうすけ": "裕介"], expected: "髙橋祐介さん")
        check("かな語の途中にある短い読みを維持", "あきらかに違う", aliases: ["あきら": "明"], expected: "あきらかに違う")

        let mori = ["もり": "森"]
        check("2文字のかな名は敬称があれば置換", "もりさん", aliases: mori, expected: "森さん")
        check("2文字のかな名は敬称がなければ維持", "もり", aliases: mori, expected: "もり")
        check("2文字のカタカナ名は敬称があれば置換", "モリさん", aliases: mori, expected: "森さん")
        check("2文字のカタカナ名は敬称がなければ維持", "モリ", aliases: mori, expected: "モリ")
        check("正しい漢字を維持", "森を見る", aliases: mori, expected: "森を見る")
        check("送り仮名のある語を維持", "盛り付け", aliases: mori, expected: "盛り付け")
        check("かなの後ろが別の語", "もりたさん", aliases: mori, expected: "もりたさん")
        check("別の姓の一部にある『もり』", "やもりさん", aliases: mori, expected: "やもりさん")
        check("漢字とかなの複合語", "大盛りさん", aliases: mori, expected: "大盛りさん")
        check("かな名の前が漢字", "大もりさん", aliases: mori, expected: "大もりさん")
        check("かな名の前が漢字・敬称なし", "大もり", aliases: mori, expected: "大もり")
        check("助詞に見える『か』を姓の途中で境界にしない", "たかはしさん", aliases: ["はし": "橋"], expected: "たかはしさん")
        check("助詞に見える『か』の直後でも姓を分けない", "かやまさん", aliases: ["やま": "山"], expected: "かやまさん")
        check("助詞に見える『し』を姓の途中で境界にしない", "しのざきさん", aliases: ["のざき": "野崎"], expected: "しのざきさん")
        check("2文字かな語の後半を姓にしない", "きたなかむらさん", aliases: ["なかむら": "仲村"], expected: "きたなかむらさん")
        check("かな語の後半を姓にしない", "いしもりさん", aliases: mori, expected: "いしもりさん")
        check("かな語の後半を姓にしない・別の読み", "たかもりさん", aliases: mori, expected: "たかもりさん")
        check("文中の助詞に見える『か』を名前の一部として維持", "今日はかやまさんと会う", aliases: ["やま": "山"], expected: "今日はかやまさんと会う")
        check("文中の助詞に見える『し』を名前の一部として維持", "今日はしのざきさんと会う", aliases: ["のざき": "野崎"], expected: "今日はしのざきさんと会う")
        check("漢字語の後の『か』を姓の一部として維持", "昨日かやまさんと会う", aliases: ["やま": "山"], expected: "昨日かやまさんと会う")
        check("漢字語の後の『し』を姓の一部として維持", "昨日しのざきさんと会った", aliases: ["のざき": "野崎"], expected: "昨日しのざきさんと会った")
        check("文中の短い読みを姓の一部として維持", "今日はたかはしさんと会う", aliases: ["はし": "橋"], expected: "今日はたかはしさんと会う")
        check("漢字の後のひらがな名は置換しない", "私さいとうさん", aliases: saito, expected: "私さいとうさん")
        check("助詞の前がひらがなならひらがな名は置換しない", "これはさいとうさん", aliases: saito, expected: "これはさいとうさん")
        check("助詞の前が英字ならひらがな名を置換", "Aはさいとうさん", aliases: saito, expected: "Aは齋藤さん")

        check("漢字名の途中から始めない", "北中村さん", aliases: ["なかむら": "仲村"], expected: "北中村さん")
        check("一文字の漢字語に続く漢字名は置換しない", "奥中村さん", aliases: ["なかむら": "仲村"], expected: "奥中村さん")

        let koji = ["こうじ": "浩二"]
        check("『ちゃんと』を敬称と誤認しない", "工事ちゃんと終わった", aliases: koji, expected: "工事ちゃんと終わった")
        check("『様子』を敬称と誤認しない", "工事様子を見る", aliases: koji, expected: "工事様子を見る")
        check("『様々』を敬称と誤認しない", "工事様々な事情", aliases: koji, expected: "工事様々な事情")
        check("『様式』を敬称と誤認しない", "工事様式を見る", aliases: koji, expected: "工事様式を見る")
        check("『様相』を敬称と誤認しない", "工事様相を見る", aliases: koji, expected: "工事様相を見る")
        check("『様態』を敬称と誤認しない", "工事様態を見る", aliases: koji, expected: "工事様態を見る")
        check("『氏名』を敬称と誤認しない", "工事氏名を確認", aliases: koji, expected: "工事氏名を確認")
        check("『氏族』を敬称と誤認しない", "工事氏族を調べる", aliases: koji, expected: "工事氏族を調べる")
        check("『君主』を敬称と誤認しない", "工事君主を調べる", aliases: koji, expected: "工事君主を調べる")
        check("『代表的』を敬称と誤認しない", "工事代表的な例", aliases: koji, expected: "工事代表的な例")
        check("『代表作』を敬称と誤認しない", "工事代表作を見る", aliases: koji, expected: "工事代表作を見る")
        check("『代表例』を敬称と誤認しない", "工事代表例を挙げる", aliases: koji, expected: "工事代表例を挙げる")
        check("『先生方』は敬称として扱う", "工事先生方に聞く", aliases: koji, expected: "浩二先生方に聞く")

        var firstOrder: [String: String] = [:]
        firstOrder["かわの"] = "川野"
        firstOrder["こうの"] = "幸野"
        var reverseOrder: [String: String] = [:]
        reverseOrder["こうの"] = "幸野"
        reverseOrder["かわの"] = "川野"
        check("異なる読みの競合を維持", "河野さん", aliases: firstOrder, expected: "河野さん")
        check("辞書の列挙順で結果が変わらない", "河野さん", aliases: reverseOrder, expected: "河野さん")
        check("正しい表記を含む競合も維持", "河野さん", aliases: ["かわの": "河野", "こうの": "幸野"], expected: "河野さん")
        check("長い一致が短い登録表記に優先", "森田さん", aliases: ["もり": "森", "もりた": "盛田"], expected: "盛田さん")

        let unknownReadingLexicon = CorrectionCandidates.Lexicon("やまと /大翔/\n")
        check(
            "読みを得られなくても登録済みの正しい表記を守る",
            "大翔さん",
            aliases: ["ひろと": "大翔", "やまと": "大和"],
            expected: "大翔さん",
            using: unknownReadingLexicon
        )
        check(
            "長い正しい表記の一部を別登録で変えない",
            "髙橋祐介さん",
            aliases: ["たかはしゆうすけ": "髙橋祐介", "ゆうすけ": "裕介"],
            expected: "髙橋祐介さん"
        )

        check("登録なしは何も変えない", "斎藤さん", aliases: [:], expected: "斎藤さん")
        return failures == 0
    }

    private static func bundledLexicon() -> CorrectionCandidates.Lexicon? {
        var locations: [URL] = []
        if let resourceURL = Bundle.main.resourceURL {
            locations.append(resourceURL.appendingPathComponent("SKK-JISYO.L"))
        }

        var directory = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            guard let current = directory else { break }
            locations.append(current.appendingPathComponent("Resources/SKK-JISYO.L"))
            directory = current.deletingLastPathComponent()
        }

        for location in locations {
            guard let contents = try? String(contentsOf: location, encoding: .japaneseEUC) else { continue }
            return CorrectionCandidates.Lexicon(contents)
        }
        return nil
    }
}
