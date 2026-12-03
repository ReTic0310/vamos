import Foundation

/// パスワードの CSV（9.7）。Apple のパスワードアプリの書き出し（`Title,URL,Username,Password,Notes,OTPAuth`）を読む。
/// 列は見出しの名前で探す（大文字・小文字は問わない）ので、Chrome の書き出し（`name,url,username,password,note`）も読める
enum PasswordCSV {
    struct Item: Equatable, Sendable {
        var title: String
        var url: String
        var username: String
        var password: String

        /// URL のオリジン。スキームがなければ https とみなす。http・https 以外は nil
        var origin: PasswordOrigin? {
            let text = url.trimmingCharacters(in: .whitespaces)
            let origin = text.contains("://") ? PasswordOrigin(text) : PasswordOrigin("https://" + text)
            return origin?.isWeb == true ? origin : nil
        }
    }

    struct Parsed: Equatable, Sendable {
        var items: [Item]
        /// URL かパスワードのない行（取り込まない）
        var skipped: Int
    }

    enum Failure: Error, Equatable {
        /// 見出しに URL か Password の列がない
        case missingColumns
        case empty
    }

    /// 見出しで列を探し、URL とパスワードのある行だけを返す
    static func parse(_ text: String) throws -> Parsed {
        let rows = records(text).filter { !($0.count == 1 && $0[0].isEmpty) }
        guard let header = rows.first else { throw Failure.empty }
        let names = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        func column(_ candidates: String...) -> Int? { names.firstIndex { candidates.contains($0) } }
        guard let url = column("url", "website", "login_uri"), let password = column("password", "login_password") else {
            throw Failure.missingColumns
        }
        let username = column("username", "login_username", "user name")
        let title = column("title", "name")
        var items: [Item] = []
        var skipped = 0
        for row in rows.dropFirst() {
            func value(_ index: Int?) -> String {
                guard let index, index < row.count else { return "" }
                return row[index]
            }
            let item = Item(title: value(title), url: value(url).trimmingCharacters(in: .whitespacesAndNewlines),
                            username: value(username), password: value(password))
            if item.url.isEmpty || item.password.isEmpty {
                skipped += 1
            } else {
                items.append(item)
            }
        }
        return Parsed(items: items, skipped: skipped)
    }

    /// RFC 4180 の CSV を行と欄に分ける。引用符の中のカンマ・改行・重ねた引用符（""）を扱う。先頭の BOM は捨てる
    static func records(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var iterator = Array(text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text).makeIterator()
        var pending: Character? = nil
        func next() -> Character? {
            if let c = pending { pending = nil; return c }
            return iterator.next()
        }
        while let c = next() {
            if quoted {
                if c == "\"" {
                    if let following = next() {
                        if following == "\"" { field.append("\"") } else { quoted = false; pending = following }
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(c)
                }
                continue
            }
            switch c {
            case "\"" where field.isEmpty:
                quoted = true
            case ",":
                row.append(field)
                field = ""
            case "\n", "\r\n", "\r":
                row.append(field)
                rows.append(row)
                row = []
                field = ""
            default:
                field.append(c)
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }
}
