// 界面语言（中文 / English）。选择保存在用户偏好里；默认跟随系统语言。

import SwiftUI

enum Lang: String { case zh, en }

final class L10n: ObservableObject {
    static let shared = L10n()
    @Published var lang: Lang { didSet { UserDefaults.standard.set(lang.rawValue, forKey: "lang") } }

    private init() {
        if let s = UserDefaults.standard.string(forKey: "lang"), let l = Lang(rawValue: s) {
            lang = l
        } else {
            lang = (Locale.preferredLanguages.first ?? "").hasPrefix("zh") ? .zh : .en
        }
    }
}

/// 按当前语言返回中文或英文文本
func tr(_ zh: String, _ en: String) -> String { L10n.shared.lang == .en ? en : zh }
