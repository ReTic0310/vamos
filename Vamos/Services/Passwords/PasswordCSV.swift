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
        /// 引用符（"）を閉じないままファイルが終わる。どこまでが 1 つの欄か分からないので、1 行も読み込まない
        /// （閉じない引用符のあとの行が、前の行のパスワードに混ざる）
        case unterminatedQuote
    }

    /// 見出しで列を探し、URL とパスワードのある行だけを返す。
    /// Vamos が書き出した CSV（見出しに `escapeColumn` がある）では、式に見えないよう先頭に足した `'` を外す（`escaped`）
    static func parse(_ text: String) throws -> Parsed {
        var unterminated = false
        let rows = records(text, unterminated: &unterminated).filter { !($0.count == 1 && $0[0].isEmpty) }
        guard !unterminated else { throw Failure.unterminatedQuote }
        guard let header = rows.first else { throw Failure.empty }
        let names = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let unescape = names.contains(escapeColumn)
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
                return unescape ? unescaped(row[index]) : row[index]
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

    // MARK: 書き出し

    /// Chrome と同じ列（`name,url,username,password,note`）に、Vamos の書き出しの印の列（`escapeColumn`、中身は空）を足した CSV。
    /// カンマ・引用符・改行・前後の空白を含む欄は引用符で囲み、中の引用符は重ねる（RFC 4180）。
    /// 表計算ソフトで開いたときに式にならないよう、式の始まりに見える欄の先頭に `'` を足す（`escaped`）。
    /// Vamos の `parse` は `'` を外して元に戻す。Chrome・パスワードアプリは知らない列を読み飛ばすが、`'` は外さない
    static func export(_ items: [Item]) -> String {
        var lines = ["name,url,username,password,note,\(escapeColumn)"]
        for item in items {
            lines.append([item.title, item.url, item.username, item.password, "", ""].map { quoted(escaped($0)) }.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Vamos が書き出した CSV の印の列。この列があれば、読み込みで `escaped` を元に戻す
    static let escapeColumn = "vamos_escaped"

    /// 表計算ソフトが式とみなす始まり（`=` `+` `-` `@`、タブ、CR）
    static let formulaStarts: Set<Character> = ["=", "+", "-", "@", "\t", "\r"]

    /// 式に見える欄の先頭に `'` を足す（OWASP の CSV injection の対策）。
    /// `'` で始まる欄にも足す：書き出した CSV では「`'` で始まる欄は、どれも Vamos が `'` を 1 つ足したもの」になり、
    /// 読み込みで先頭の `'` を 1 つ外せば必ず元に戻る（`'` で始まる本物のパスワードも、`''…` と書いて `'…` に戻る）
    static func escaped(_ field: String) -> String {
        guard let first = field.unicodeScalars.first, formulaStarts.contains(Character(first)) || first == "'" else { return field }
        return "'" + field
    }

    /// `escaped` を元に戻す（Vamos が書き出した CSV だけに使う。ほかのアプリの CSV の `'` はそのまま）
    static func unescaped(_ field: String) -> String {
        field.hasPrefix("'") ? String(field.dropFirst()) : field
    }

    /// `items` の書き出しで、先頭に `'` を足す欄があるか（書き出したあとの知らせに使う）
    static func needsEscaping(_ items: [Item]) -> Bool {
        items.contains { item in [item.title, item.url, item.username, item.password].contains { escaped($0) != $0 } }
    }

    private static func quoted(_ field: String) -> String {
        let needs = field.contains { $0 == "," || $0 == "\"" || $0.isNewline } || field.first?.isWhitespace == true || field.last?.isWhitespace == true
        guard needs else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// 書き出した CSV を、持ち主だけが読める権限（0600）で書く。すでにあるファイルも 0600 にしてから中身を替える
    static func write(_ text: String, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fchmod(fd, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let data = Data(text.utf8)
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += n
            }
        }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// RFC 4180 の CSV を行と欄に分ける。引用符の中のカンマ・改行・重ねた引用符（""）を扱う。先頭の BOM は捨てる
    static func records(_ text: String) -> [[String]] {
        var unterminated = false
        return records(text, unterminated: &unterminated)
    }

    /// `unterminated`：引用符を閉じないままファイルが終わった（そのときの最後の欄は、ほかの行を飲み込んでいる）
    static func records(_ text: String, unterminated: inout Bool) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var quoted = false
        // 文字（書記素）ではなく Unicode のスカラーで分ける。欄が結合文字（U+0301 など）で始まると、文字では前のカンマ・引用符と
        // 1 文字にまとまり、区切りと分からなくなる
        var iterator = (text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text).unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil
        func next() -> Unicode.Scalar? {
            if let c = pending { pending = nil; return c }
            return iterator.next()
        }
        func endField() {
            row.append(String(field))
            field = String.UnicodeScalarView()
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
                endField()
            case "\r", "\n":
                if c == "\r", let following = next(), following != "\n" { pending = following }
                endField()
                rows.append(row)
                row = []
            default:
                field.append(c)
            }
        }
        unterminated = quoted
        if !field.isEmpty || !row.isEmpty {
            endField()
            rows.append(row)
        }
        return rows
    }
}
