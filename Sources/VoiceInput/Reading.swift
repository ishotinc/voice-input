import Foundation

/// Only full pronunciations. Never use a recognition error or a job title as a shortcut.
enum Reading {
    static let terms: [String:String] = [
        "freee":"ふりー","Claude":"くろーど","Codex":"こーでっくす","UTAGE":"うたげ",
        "Orca":"おるか","VoiceInput":"ぼいすいんぷっと","GitHub":"ぎっとはぶ",
        "Google Docs":"ぐーぐるどっくす","Google":"ぐーぐる","e-Tax":"いーたっくす",
        "Claude Code":"くろーどこーど","ChatGPT":"ちゃっとじーぴーてぃー","OpenAI":"おーぷんえーあい",
        "Gemini":"じぇみに","Chatwork":"ちゃっとわーく","Tailscale":"ているすけーる",
        "Notion":"のーしょん","Slack":"すらっく","Canva":"きゃんば","Figma":"ふぃぐま",
        "MacBook":"まっくぶっく","Mac mini":"まっくみに","iPhone":"あいふぉん",
        "iPad":"あいぱっど","iCloud":"あいくらうど","Apple":"あっぷる","Safari":"さふぁり",
        "Chrome":"くろーむ","Microsoft":"まいくろそふと","Excel":"えくせる","PowerPoint":"ぱわーぽいんと",
        "WordPress":"わーどぷれす","YouTube":"ゆーちゅーぶ","Instagram":"いんすたぐらむ",
        "LINE":"らいん","Zoom":"ずーむ","Gmail":"じーめーる","Karabiner":"からびな",
        "Whisper":"うぃすぱー","Haiku":"はいく","Sonnet":"そねっと","Opus":"おーぱす",
        "SEO":"えすいーおー","AIO":"えーあいおー","LP":"えるぴー","GA4":"じーえーふぉー",
        "API":"えーぴーあい","PDF":"ぴーでぃーえふ","MCP":"えむしーぴー","AI":"えーあい",
        "GAS":"がす","Git":"ぎっと","Python":"ぱいそん","Swift":"すうぃふと",
        "JavaScript":"じゃばすくりぷと","TypeScript":"たいぷすくりぷと","Docker":"どっかー",
        "Anthropic":"あんそろぴっく","Antigravity":"あんちぐらびてぃ","Discord":"でぃすこーど",
        "Google Drive":"ぐーぐるどらいぶ","Google Meet":"ぐーぐるみーと","AirDrop":"えあどろっぷ"
    ]
    static let index = Dictionary(uniqueKeysWithValues: terms.map { ($0.key.lowercased(),$0.value) })
    static func kana(_ phrase:String) -> String? { index[phrase.lowercased()] }
}
