import Foundation
import Testing
@testable import Vamos

/// サイトの権限の決定（9.9）
@MainActor
struct SitePermissionTests {
    let site = "https://meet.example.com"

    private func makeBrowser() -> (Browser, UUID) {
        let browser = Browser(state: .initial())
        return (browser, browser.state.profiles[0].id)
    }

    @Test func 決めていないうちは聞く() {
        let (browser, profile) = makeBrowser()
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.camera]) == .ask)
        #expect(browser.permission(profileID: profile, origin: site, kinds: []) == .deny)
    }

    @Test func 許可と拒否はオリジンと種類ごとに覚える() {
        let (browser, profile) = makeBrowser()
        browser.setPermission(profileID: profile, origin: site, kinds: [.camera], decision: .allow)
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.camera]) == .allow)
        // 別の種類・別のオリジン・ポート違いは聞き直す
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.microphone]) == .ask)
        #expect(browser.permission(profileID: profile, origin: "https://example.com", kinds: [.camera]) == .ask)
        #expect(browser.permission(profileID: profile, origin: site + ":8443", kinds: [.camera]) == .ask)
        // 両方求められたら、決めていない方があるので聞く
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.camera, .microphone]) == .ask)

        browser.setPermission(profileID: profile, origin: site, kinds: [.microphone], decision: .deny)
        // 1 つでも断っていれば断る
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.camera, .microphone]) == .deny)
    }

    @Test func 決め直すと前の決定を置き換える() {
        let (browser, profile) = makeBrowser()
        browser.setPermission(profileID: profile, origin: site, kinds: [.camera, .microphone], decision: .deny)
        browser.setPermission(profileID: profile, origin: site, kinds: [.camera, .microphone], decision: .allow)
        #expect(browser.state.permissions.count == 2)
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.camera, .microphone]) == .allow)
    }

    @Test func プロファイルが違えば決定を共有しない() {
        let (browser, profile) = makeBrowser()
        let other = browser.createProfile(name: "仕事")
        browser.setPermission(profileID: profile, origin: site, kinds: [.camera], decision: .allow)
        #expect(browser.permission(profileID: other, origin: site, kinds: [.camera]) == .ask)
        // ないプロファイルには保存しない
        browser.setPermission(profileID: UUID(), origin: site, kinds: [.camera], decision: .allow)
        #expect(browser.state.permissions.count == 1)
    }

    @Test func 取り消すとまた聞く() {
        let (browser, profile) = makeBrowser()
        browser.setPermission(profileID: profile, origin: site, kinds: [.camera, .microphone], decision: .allow)
        let camera = try! #require(browser.state.permissions.first { $0.kind == .camera })
        browser.removePermission(id: camera.id)
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.camera]) == .ask)
        #expect(browser.permission(profileID: profile, origin: site, kinds: [.microphone]) == .allow)
    }

    @Test func プロファイルを消すと決定も消える() {
        let (browser, _) = makeBrowser()
        let other = browser.createProfile(name: "仕事")
        browser.setPermission(profileID: other, origin: site, kinds: [.camera], decision: .allow)
        browser.deleteProfile(other)
        #expect(browser.state.permissions.isEmpty)
    }
}
