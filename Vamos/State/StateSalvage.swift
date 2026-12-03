import Foundation

/// 一部が壊れた state.json から、読めるところを拾う（13 章、N-14）。
/// JSON として読めて、版が今のものと同じときだけ行う。読めない項目（タブ、アーカイブの 1 件など）は落とし、
/// 壊れた ID や日時は作り直す。落とした数と、キーそのものがないなどの形の傷も数える
enum StateSalvage {
    struct Result {
        var state: BrowserState
        /// 落とした項目と、形の傷の数
        var dropped: Int
        /// 必須の配列（Space・プロファイル・タブの一覧など）をまるごと落とした。数は 1 でも失うものが大きいので、読める控えを優先する
        var lostWholeArray = false
    }

    static func salvage(_ data: Data) -> Result? {
        guard var json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? (try? JSONSerialization.jsonObject(with: mended(data)) as? [String: Any]),
              let version = json["formatVersion"] as? Int, version >= 1, version <= BrowserState.currentFormatVersion else { return nil }
        // 前の版なら、先に今の版の形へ移す（移行は形の崩れた値を飛ばす）
        for v in version..<BrowserState.currentFormatVersion {
            guard let step = StateMigration.steps[v] else { return nil }
            json = step(json)
            json["formatVersion"] = v + 1
        }
        var salvager = Salvager()
        guard let fixed = salvager.state(json),
              let encoded = try? JSONSerialization.data(withJSONObject: fixed),
              let state = try? StateCoding.decoder().decode(BrowserState.self, from: encoded) else { return nil }
        return Result(state: state.repaired(), dropped: salvager.dropped, lostWholeArray: salvager.lostArrays > 0)
    }

    /// ビットの反転でよく起きる傷を繕う：UTF-8 として正しくない並びは U+FFFD に、制御文字は空白にする
    /// （このアプリの書き出しは、文字列の中の制御文字を必ずエスケープするので、生の制御文字は傷）
    static func mended(_ data: Data) -> Data {
        var bytes = Array(String(decoding: data, as: UTF8.self).utf8)
        for i in bytes.indices where bytes[i] < 0x20 { bytes[i] = 0x20 }
        return Data(bytes)
    }

    private struct Salvager {
        var dropped = 0
        /// まるごと読めなかった必須の配列の数
        var lostArrays = 0
        let decoder = StateCoding.decoder()
        let fallbackDate = "2001-01-01T00:00:00Z"

        func decodes<T: Decodable>(_ type: T.Type, _ value: Any) -> Bool {
            guard JSONSerialization.isValidJSONObject([value]), let data = try? JSONSerialization.data(withJSONObject: [value]) else { return false }
            return (try? decoder.decode([T].self, from: data)) != nil
        }

        func isUUID(_ value: Any?) -> Bool { (value as? String).flatMap(UUID.init(uuidString:)) != nil }

        func isDate(_ value: Any?) -> Bool {
            guard let text = value as? String else { return false }
            return (try? decoder.decode([Date].self, from: Data("[\"\(text)\"]".utf8))) != nil
        }

        /// 必須の配列。なければ形の傷として数え、空にする
        mutating func array(_ dict: [String: Any], _ key: String) -> [Any] {
            guard let value = dict[key] as? [Any] else {
                dropped += 1
                lostArrays += 1
                return []
            }
            return value
        }

        mutating func fixID(_ dict: inout [String: Any], _ key: String) {
            if !isUUID(dict[key]) {
                dropped += dict[key] == nil ? 1 : 0
                dict[key] = UUID().uuidString
            }
        }

        mutating func tab(_ value: Any) -> Any? {
            guard var tab = value as? [String: Any] else { dropped += 1; return nil }
            fixID(&tab, "id")
            if !isDate(tab["lastActiveAt"]) { tab["lastActiveAt"] = fallbackDate }
            if !(tab["title"] is String) { tab["title"] = "" }
            if tab["customTitle"] != nil, !(tab["customTitle"] is String) { tab["customTitle"] = nil }
            if tab["savedURL"] != nil, !decodes(URL.self, tab["savedURL"]!) { tab["savedURL"] = nil }
            if tab["url"] == nil || !decodes(URL.self, tab["url"]!) {
                // 登録した URL が読めれば、そちらで開く
                guard let saved = tab["savedURL"] else { dropped += 1; return nil }
                tab["url"] = saved
            }
            guard decodes(Tab.self, tab) else { dropped += 1; return nil }
            return tab
        }

        mutating func tabs(_ values: [Any]) -> [Any] { values.compactMap { tab($0) } }

        mutating func nodes(_ values: [Any]) -> [Any] {
            values.compactMap { value -> Any? in
                guard let node = value as? [String: Any] else { dropped += 1; return nil }
                if let t = node["tab"] { return tab(t).map { ["tab": $0] } }
                guard var folder = node["folder"] as? [String: Any] else { dropped += 1; return nil }
                fixID(&folder, "id")
                if !(folder["name"] is String) { folder["name"] = String(localized: "フォルダ") }
                if !decodes(Bool.self, folder["isOpen"] as Any) { folder["isOpen"] = true }
                folder["children"] = nodes(array(folder, "children"))
                return ["folder": folder]
            }
        }

        mutating func state(_ json: [String: Any]) -> [String: Any]? {
            var json = json
            var profiles: [Any] = []
            for value in array(json, "profiles") {
                guard var profile = value as? [String: Any] else { dropped += 1; continue }
                fixID(&profile, "id")
                fixID(&profile, "dataStoreID")
                if !(profile["name"] is String) { profile["name"] = String(localized: "プロファイル") }
                profile["favorites"] = tabs(array(profile, "favorites"))
                guard decodes(Profile.self, profile) else { dropped += 1; continue }
                profiles.append(profile)
            }
            json["profiles"] = profiles
            let firstProfile = (profiles.first as? [String: Any])?["id"] ?? UUID().uuidString

            var spaces: [Any] = []
            for value in array(json, "spaces") {
                guard var space = value as? [String: Any] else { dropped += 1; continue }
                fixID(&space, "id")
                if !isUUID(space["profileID"]) { space["profileID"] = firstProfile }
                if !(space["name"] is String) { space["name"] = "Space" }
                if !(space["color"] is String) { space["color"] = SpaceColor.swatches[0] }
                if space["selectedTabID"] != nil, !isUUID(space["selectedTabID"]) { space["selectedTabID"] = nil }
                if let split = space["split"], !decodes(Split.self, split) { space["split"] = nil }
                if let theme = space["theme"], !decodes(SpaceTheme.self, theme) { space["theme"] = nil }
                if space["icon"] != nil, !(space["icon"] is String) { space["icon"] = nil }
                space["pinned"] = nodes(array(space, "pinned"))
                space["tabs"] = tabs(array(space, "tabs"))
                guard decodes(Space.self, space) else { dropped += 1; continue }
                spaces.append(space)
            }
            json["spaces"] = spaces
            if !isUUID(json["activeSpaceID"]) {
                json["activeSpaceID"] = (spaces.first as? [String: Any])?["id"] ?? UUID().uuidString
            }

            // ウィンドウ（9.16）：読めないものは落とす。1 つもなければ起動時に作る
            json["windows"] = (json["windows"] as? [Any] ?? []).compactMap { value -> Any? in
                guard var window = value as? [String: Any] else { dropped += 1; return nil }
                if let views = window["spaces"] as? [Any] {
                    window["spaces"] = views.filter { decodes(WindowState.SpaceView.self, $0) || { dropped += 1; return false }() }
                }
                guard decodes(WindowState.self, window) else { dropped += 1; return nil }
                return window
            }
            if json["focusedWindowID"] != nil, !isUUID(json["focusedWindowID"]) { json["focusedWindowID"] = nil }

            json["archive"] = (json["archive"] as? [Any] ?? []).filter { decodes(ArchivedTab.self, $0) || { dropped += 1; return false }() }
            json["permissions"] = (json["permissions"] as? [Any] ?? []).filter { decodes(SitePermission.self, $0) || { dropped += 1; return false }() }
            json["blockerExceptions"] = (json["blockerExceptions"] as? [Any] ?? []).filter { $0 is String }
            json["pendingStoreRemovals"] = (json["pendingStoreRemovals"] as? [Any] ?? []).filter(isUUID)
            if !decodes(Settings.self, json["settings"] as Any) {
                dropped += 1
                json["settings"] = (try? JSONSerialization.jsonObject(with: StateCoding.encoder().encode(Settings.default))) ?? [:]
            }
            return json
        }
    }
}
