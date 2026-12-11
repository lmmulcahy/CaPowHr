//
//  AppIdentity.swift
//  CaPowHr Watch App
//
//  The App Group comes from the build, not from a string in the code
//  (docs/specs/app-identity.md). Config/Identity.xcconfig sets
//  CAPOWHR_APP_GROUP; Info.plist carries it under `appGroupInfoKey`.
//

import Foundation

enum AppIdentity {
    /// Info.plist key holding the App Group (`$(CAPOWHR_APP_GROUP)`).
    static let appGroupInfoKey = "CaPowHrAppGroup"

    /// The App Group in an Info dictionary; nil if missing, empty, not a
    /// string, or an unexpanded build setting.
    static func appGroup(in info: [String: Any]?) -> String? {
        guard let value = info?[appGroupInfoKey] as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }
}
