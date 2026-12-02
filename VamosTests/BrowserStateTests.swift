import Foundation
import Testing
@testable import Vamos

struct BrowserStateTests {
    @Test func 初期状態はプロファイルとSpaceを1つずつ持つ() {
        let state = BrowserState.initial()
        #expect(state.profiles.count == 1)
        #expect(state.spaces.count == 1)
        #expect(state.activeSpaceID == state.spaces[0].id)
        #expect(state.spaces[0].profileID == state.profiles[0].id)
        #expect(state.formatVersion == BrowserState.currentFormatVersion)
    }

    @Test func 書いて読むと一致する() throws {
        var state = BrowserState.initial()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let pinnedTab = Tab(id: UUID(), url: URL(string: "https://example.com/a")!, title: "A", customTitle: "あ", savedURL: URL(string: "https://example.com/")!, lastActiveAt: date)
        let folder = Folder(id: UUID(), name: "仕事", isOpen: false, children: [.tab(pinnedTab)])
        let tab = Tab(id: UUID(), url: URL(string: "https://example.org/")!, title: "B", customTitle: nil, savedURL: nil, lastActiveAt: date)
        state.spaces[0].pinned = [.folder(folder)]
        state.spaces[0].tabs = [tab]
        state.spaces[0].selectedTabID = tab.id
        state.spaces[0].split = Split(leftTabID: pinnedTab.id, rightTabID: tab.id, ratio: 0.5, activeSide: .right)
        state.permissions = [SitePermission(profileID: state.profiles[0].id, origin: "https://example.com", kind: .camera, decision: .allow)]
        state.archive = [ArchivedTab(url: URL(string: "https://example.net/")!, title: "C", spaceID: state.spaces[0].id, archivedAt: date, closedByUser: true)]
        state.settings.archiveAfterHours = nil

        let data = try StateCoding.encoder().encode(state)
        let decoded = try StateCoding.decoder().decode(BrowserState.self, from: data)
        #expect(decoded == state)
    }

    @Test func 修復_存在しないプロファイルを指すSpaceは先頭のプロファイルへ付け替える() {
        var state = BrowserState.initial()
        state.spaces[0].profileID = UUID()
        #expect(state.repaired().spaces[0].profileID == state.profiles[0].id)
    }

    @Test func 修復_存在しないものを指す参照を外す() {
        var state = BrowserState.initial()
        state.activeSpaceID = UUID()
        state.spaces[0].selectedTabID = UUID()
        state.spaces[0].split = Split(leftTabID: UUID(), rightTabID: UUID(), ratio: 0.5, activeSide: .left)
        let repaired = state.repaired()
        #expect(repaired.activeSpaceID == repaired.spaces[0].id)
        #expect(repaired.spaces[0].selectedTabID == nil)
        #expect(repaired.spaces[0].split == nil)
    }

    @Test func 修復_お気に入りとフォルダの中のタブは選択として残す() {
        var state = BrowserState.initial()
        let favorite = Tab(id: UUID(), url: URL(string: "https://example.com/")!, title: "F", customTitle: nil, savedURL: URL(string: "https://example.com/")!, lastActiveAt: .now)
        let inFolder = Tab(id: UUID(), url: URL(string: "https://example.org/")!, title: "P", customTitle: nil, savedURL: URL(string: "https://example.org/")!, lastActiveAt: .now)
        state.profiles[0].favorites = [favorite]
        state.spaces[0].pinned = [.folder(Folder(id: UUID(), name: "f", isOpen: true, children: [.folder(Folder(id: UUID(), name: "g", isOpen: false, children: [.tab(inFolder)]))]))]
        state.spaces[0].selectedTabID = favorite.id
        state.spaces[0].split = Split(leftTabID: favorite.id, rightTabID: inFolder.id, ratio: 0.5, activeSide: .left)
        #expect(state.repaired() == state)
    }

    @Test func 修復_空のプロファイルとSpaceは1つずつ作る() {
        var state = BrowserState.initial()
        state.profiles = []
        state.spaces = []
        let repaired = state.repaired()
        #expect(repaired.profiles.count == 1)
        #expect(repaired.spaces.count == 1)
        #expect(repaired.spaces[0].profileID == repaired.profiles[0].id)
        #expect(repaired.activeSpaceID == repaired.spaces[0].id)
    }
}
