// ManagedDocsTests.swift: docs/mdm.md, the schema and the sample profile match the keys SturtBar reads.

import Foundation
import Testing
@testable import SturtBarCore

struct ManagedDocsTests {
    private static let docs = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("docs", isDirectory: true)
    private static let domain = "com.michaelpalmes.sturtbar"
    private static let keys = Set(ManagedSettingKey.allCases.map(\.rawValue))

    /// Each row of the "## Keys" table: the key and its type.
    private static func documentedRows() throws -> [(key: String, type: String)] {
        let page = try String(contentsOf: self.docs.appendingPathComponent("mdm.md"), encoding: .utf8)
        let lines = page.components(separatedBy: "\n")
        let start = try #require(lines.firstIndex(of: "## Keys"))
        return lines[(start + 1)...]
            .prefix { !$0.hasPrefix("## ") }
            .filter { $0.hasPrefix("| `") }
            .map { row in
                let cells = row.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                return (cells[0].trimmingCharacters(in: CharacterSet(charactersIn: "`")), cells[1])
            }
    }

    private static func expectedType(_ key: ManagedSettingKey) -> String {
        key == .keychainReadStrategy ? "string" : "boolean"
    }

    @Test
    func `the guide lists every key once, with its type`() throws {
        let rows = try Self.documentedRows()
        #expect(rows.count == Self.keys.count)
        #expect(Set(rows.map(\.key)) == Self.keys)
        for row in rows {
            let key = try #require(ManagedSettingKey(rawValue: row.key))
            #expect(row.type == Self.expectedType(key), "\(row.key)")
        }
    }

    @Test
    func `the schema describes every key and no other`() throws {
        let data = try Data(contentsOf: Self.docs.appendingPathComponent("mdm/\(Self.domain).schema.json"))
        let schema = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: [String: Any]])
        #expect(schema["additionalProperties"] as? Bool == false)
        #expect(Set(properties.keys) == Self.keys)
        for (name, property) in properties {
            let key = try #require(ManagedSettingKey(rawValue: name))
            #expect(property["type"] as? String == Self.expectedType(key), "\(name)")
            #expect((property["title"] as? String)?.isEmpty == false, "\(name)")
            #expect((property["description"] as? String)?.isEmpty == false, "\(name)")
        }
        let readers = properties[ManagedSettingKey.keychainReadStrategy.rawValue]?["enum"] as? [String]
        #expect(Set(readers ?? []) == Set(ClaudeOAuthKeychainReadStrategy.allCases.map(\.rawValue)))
    }

    @Test
    func `the sample profile forces only keys SturtBar reads, and each one takes effect`() throws {
        let data = try Data(contentsOf: Self.docs.appendingPathComponent("mdm/sturtbar-sample.mobileconfig"))
        let profile = try #require(PropertyListSerialization
            .propertyList(from: data, format: nil) as? [String: Any])
        let payload = try #require((profile["PayloadContent"] as? [[String: Any]])?.first)
        #expect(payload["PayloadType"] as? String == "com.apple.ManagedClient.preferences")
        let domains = try #require(payload["PayloadContent"] as? [String: [String: Any]])
        #expect(Array(domains.keys) == [Self.domain])
        let forced = try #require((domains[Self.domain]?["Forced"] as? [[String: Any]])?.first)
        let settings = try #require(forced["mcx_preference_settings"] as? [String: Any])
        #expect(!settings.isEmpty)

        var values: [ManagedSettingKey: ManagedSettingValue] = [:]
        for (name, value) in settings {
            let key = try #require(ManagedSettingKey(rawValue: name), "the sample forces \(name)")
            values[key] = ManagedSettingValue(propertyListValue: value as CFPropertyList)
        }
        #expect(!values.values.contains(.unreadable))
        let policy = ManagedSettings(source: FakeManagedSettings(values))
        for key in values.keys where key != .keychainReadStrategy {
            #expect(policy.forcesOff(key), "\(key.rawValue)")
        }

        let identifiers = [profile, payload].compactMap { $0["PayloadUUID"] as? String }
        #expect(identifiers.compactMap(UUID.init(uuidString:)).count == 2)
        #expect(Set(identifiers).count == 2)
    }
}
