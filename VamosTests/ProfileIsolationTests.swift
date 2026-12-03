import Foundation
import Testing
import WebKit
@testable import Vamos

/// v0.1 完了条件 (1) の土台：プロファイルが違えば、タブのデータストアが別になり、Cookie が混ざらない（9.2）
@MainActor
struct ProfileIsolationTests {
    /// 試験の宿主は Vamos なので、永続のデータストアを作ると利用者と同じコンテナに残る。
    /// 作り方を差し替え、プロファイルのデータストア ID ごとに、メモリだけのものを渡す
    @Test func プロファイルの違うタブはCookieを共有しない() async throws {
        let browser = Browser(state: .initial())
        let home = browser.state.profiles[0]
        let workID = browser.createProfile(name: "仕事")
        let work = try #require(browser.state.profile(workID))
        let blank = URL(string: "about:blank")!

        let homeTab = browser.openTab(url: blank, origin: .user, select: true)
        let workSpace = browser.createSpace(name: "仕事", color: "#3478f6", profileID: workID)
        browser.switchSpace(workSpace)
        let workTab = browser.openTab(url: blank, origin: .user, select: true)
        // 同じプロファイルの、別の Space のタブ
        let homeSpace2 = browser.createSpace(name: "家 2", color: "#30a46c", profileID: home.id)
        browser.switchSpace(homeSpace2)
        let homeTab2 = browser.openTab(url: blank, origin: .user, select: true)

        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosIsolation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var requested: [UUID] = []
        var made: [UUID: WKWebsiteDataStore] = [:]
        let access = TabRuntime.DataStoreAccess(make: { identifier in
            requested.append(identifier)
            let store = WKWebsiteDataStore.nonPersistent()
            made[identifier] = store
            return store
        }, remove: { _ in })
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: access)
        let homeStore = try #require(runtime.view(for: homeTab)?.webView.configuration.websiteDataStore)
        let workStore = try #require(runtime.view(for: workTab)?.webView.configuration.websiteDataStore)
        let homeStore2 = try #require(runtime.view(for: homeTab2)?.webView.configuration.websiteDataStore)

        // プロファイルのデータストア ID で 1 回ずつ作り、同じプロファイルの別の Space では使い回す
        #expect(requested == [home.dataStoreID, work.dataStoreID])
        #expect(homeStore === made[home.dataStoreID])
        #expect(workStore === made[work.dataStoreID])
        #expect(homeStore === homeStore2)
        #expect(homeStore !== workStore)
        #expect(!homeStore.isPersistent && !workStore.isPersistent)

        // 同じサイトに、プロファイルごとに別のログイン Cookie を置く
        func cookie(_ value: String) -> HTTPCookie {
            HTTPCookie(properties: [.name: "session", .value: value, .domain: "isolation.example", .path: "/", .secure: true])!
        }
        await homeStore.httpCookieStore.setCookie(cookie("home"))
        await workStore.httpCookieStore.setCookie(cookie("work"))
        let homeCookies = await homeStore.httpCookieStore.allCookies().filter { $0.domain == "isolation.example" }
        let workCookies = await workStore.httpCookieStore.allCookies().filter { $0.domain == "isolation.example" }
        #expect(homeCookies.map(\.value) == ["home"])
        #expect(workCookies.map(\.value) == ["work"])

        runtime.discard([homeTab, workTab, homeTab2], removeSavedState: true)
    }
}
