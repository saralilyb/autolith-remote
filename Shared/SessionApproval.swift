import Foundation

/// A command or tool approval the session waits on, which the app may answer.
struct SessionApproval: Codable, Equatable, Sendable {
    struct Option: Codable, Equatable, Sendable, Identifiable {
        let value: String
        var description: String?
        var id: String { value }
    }
    let id: String
    var kind: String?
    var title: String?
    var entry: String?
    var options: [Option]?
    /// The choice that settled it; empty when it was dismissed.
    var value: String?

    var heading: String {
        switch kind {
        case "command": "Run this command?"
        case "external-tool": "Allow this tool call?"
        default: title.flatMap { $0.isEmpty ? nil : $0 } ?? "Approval needed"
        }
    }

    /// Allowing it once is the usual answer; without that choice, the first that is not a refusal.
    var primary: Option? {
        let choices = options ?? []
        return choices.first { $0.value == "once" } ?? choices.first { $0.value != "deny" }
    }

    var refusal: Option? { options?.first { $0.value == "deny" } }

    /// Every other choice, such as remembering a mode for the session.
    var others: [Option] {
        (options ?? []).filter { $0.value != primary?.value && $0.value != refusal?.value }
    }

    static func label(_ option: Option) -> String {
        switch option.value {
        case "once": "Allow once"
        case "always": "Always allow here"
        case "auto": "Decide automatically"
        case "sandbox": "Sandbox this session"
        case "full": "Full access for this session"
        case "deny": "Deny"
        default: option.value.prefix(1).uppercased() + option.value.dropFirst()
        }
    }
}
