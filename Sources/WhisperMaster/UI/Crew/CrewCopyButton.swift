import AppKit
import SwiftUI

/// An outlined button that puts a shell command on the clipboard. The Coding tab never runs these commands. The
/// kit refuses a person-only call from an agent or from this app, so a person pastes the command in Terminal.
struct CrewCopyButton: View {
    let title: String
    let text: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
        }
        .outlinedButton()
        .onChange(of: text) { _, _ in copied = false }
        // The label goes back after two seconds. The task ends on its own if the view goes away.
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
        .accessibilityHint("Copies the command to the clipboard")
    }
}
