import SwiftUI

/// The text size of conversation messages. It follows the system text size until the user picks
/// one of `sizes`; the choice is stored as an index under `storageKey`.
enum ChatTextSize {
    static let storageKey = "chatTextSize"
    static let followsSystem = -1
    static let sizes: [DynamicTypeSize] = [.xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge,
                                           .accessibility1, .accessibility2, .accessibility3]

    /// The stored index one step smaller or larger than the current size, clamped to `sizes`.
    static func step(_ stored: Int, by offset: Int, system: DynamicTypeSize) -> Int {
        let current = sizes.indices.contains(stored) ? stored : (sizes.firstIndex(of: system) ?? sizes.firstIndex(of: .large)!)
        return min(max(current + offset, 0), sizes.count - 1)
    }

    /// The chosen size, or `system` when none is chosen.
    static func size(_ stored: Int, system: DynamicTypeSize) -> DynamicTypeSize {
        sizes.indices.contains(stored) ? sizes[stored] : system
    }

    /// Traits for sizing UIKit fonts, which a SwiftUI dynamic type override does not reach.
    static func traits(_ size: DynamicTypeSize) -> UITraitCollection {
        UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
    }

    static func name(_ size: DynamicTypeSize) -> String {
        switch size {
        case .xSmall: "Extra small"
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .xLarge: "Extra large"
        case .xxLarge: "Extra extra large"
        case .xxxLarge: "Largest"
        case .accessibility1: "Accessibility 1"
        case .accessibility2: "Accessibility 2"
        case .accessibility3: "Accessibility 3"
        default: "Accessibility"
        }
    }
}

extension View {
    /// Apply the stored chat text size, or leave the system size when none is chosen.
    @ViewBuilder func chatTextSize(_ stored: Int) -> some View {
        if ChatTextSize.sizes.indices.contains(stored) {
            dynamicTypeSize(ChatTextSize.sizes[stored])
        } else {
            self
        }
    }
}

/// Smaller, larger and system-size buttons for a conversation's menu.
struct ChatTextSizeControls: View {
    @AppStorage(ChatTextSize.storageKey) private var stored = ChatTextSize.followsSystem
    @Environment(\.dynamicTypeSize) private var system

    var body: some View {
        ControlGroup {
            Button("Smaller text", systemImage: "textformat.size.smaller") { stored = ChatTextSize.step(stored, by: -1, system: system) }
                .disabled(stored == 0)
            Button("Larger text", systemImage: "textformat.size.larger") { stored = ChatTextSize.step(stored, by: 1, system: system) }
                .disabled(stored == ChatTextSize.sizes.count - 1)
        }
        if stored != ChatTextSize.followsSystem {
            Button("Use system text size", systemImage: "textformat.size") { stored = ChatTextSize.followsSystem }
        }
    }
}

/// A settings picker for the chat text size.
struct ChatTextSizePicker: View {
    @AppStorage(ChatTextSize.storageKey) private var stored = ChatTextSize.followsSystem
    @Environment(\.dynamicTypeSize) private var system

    /// Settings rows ignore a dynamic type override, so the preview sizes its font itself.
    private var previewFont: Font {
        let traits = ChatTextSize.traits(ChatTextSize.size(stored, system: system))
        return Font(UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits))
    }

    var body: some View {
        Picker("Text size", selection: $stored) {
            Text("System").tag(ChatTextSize.followsSystem)
            ForEach(ChatTextSize.sizes.indices, id: \.self) { index in
                Text(ChatTextSize.name(ChatTextSize.sizes[index])).tag(index)
            }
        }
        Text("The quick brown fox jumps over the lazy dog.")
            .font(previewFont)
            .foregroundStyle(.secondary)
    }
}
