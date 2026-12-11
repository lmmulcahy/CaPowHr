//
//  AppIdentityTests.swift
//  CaPowHr Watch AppTests
//
//  Acceptance tests for docs/specs/app-identity.md AC1–AC4. AC5–AC7 are
//  build-setting checks.
//  These tests run inside the watch app (TEST_HOST), so Bundle.main is the
//  built watch app.
//

import Testing
import Foundation
@testable import CaPowHr_Watch_App

struct AppIdentityTests {

    // MARK: - Reading the App Group (AC1, AC2)

    @Test("AC1: the App Group is the CaPowHrAppGroup value in the Info dictionary")
    func ac1_readsInfoValue() {
        #expect(AppIdentity.appGroupInfoKey == "CaPowHrAppGroup")
        let info: [String: Any] = ["CaPowHrAppGroup": "group.com.example.CaPowHr"]
        #expect(AppIdentity.appGroup(in: info) == "group.com.example.CaPowHr")
    }

    @Test("AC2: no dictionary, no key, or an empty, non-text or unexpanded value gives no App Group")
    func ac2_unusableValues() {
        #expect(AppIdentity.appGroup(in: nil) == nil)
        #expect(AppIdentity.appGroup(in: [:]) == nil)
        #expect(AppIdentity.appGroup(in: ["CaPowHrAppGroup": ""]) == nil)
        #expect(AppIdentity.appGroup(in: ["CaPowHrAppGroup": 42]) == nil)
        #expect(AppIdentity.appGroup(in: ["CaPowHrAppGroup": "$(CAPOWHR_APP_GROUP)"]) == nil)
        #expect(AppIdentity.appGroup(in: ["CaPowHrAppGroup": "group.$(CAPOWHR_BUNDLE_PREFIX).CaPowHr"]) == nil)
    }

    // MARK: - The built watch app (AC3, AC4)

    @Test("AC3: the watch app's Info.plist has a resolved App Group, and AppSettings uses it")
    func ac3_builtAppGroup() throws {
        let value = try #require(Bundle.main.object(forInfoDictionaryKey: "CaPowHrAppGroup") as? String)
        #expect(value.hasPrefix("group."))
        #expect(!value.contains("$("))
        #expect(AppSettings.appGroupIdentifier == value)
    }

    @Test("AC4: the bundle ID and the App Group share one prefix")
    func ac4_samePrefix() throws {
        let bundleID = try #require(Bundle.main.bundleIdentifier)
        let suffix = ".CaPowHr.watchkitapp"
        #expect(bundleID.hasSuffix(suffix))
        let prefix = String(bundleID.dropLast(suffix.count))
        #expect(!prefix.isEmpty)
        let group = try #require(Bundle.main.object(forInfoDictionaryKey: "CaPowHrAppGroup") as? String)
        #expect(group == "group.\(prefix).CaPowHr")
    }
}
