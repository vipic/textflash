import SwiftUI

struct NewGroupSheet: View {
    let onCreate: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .foregroundStyle(SettingsPalette.onAccent)
                    .frame(width: 30, height: 30)
                    .background(SettingsPalette.accent, in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                Text(L10n.t("snippets.group.new.title"))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(SettingsPalette.primaryText)
            }

            TextField(L10n.t("snippets.group.name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($nameFocused)

            HStack(spacing: 8) {
                Spacer()
                Button(L10n.t("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("snippets.group.new.create")) {
                    onCreate(trimmedName)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .background(SettingsPalette.window)
        .onAppear { nameFocused = true }
    }
}
