import SwiftUI

/// The email addresses on one profile: add, edit and remove.
///
/// Nothing is written until Add, Save, Remove or Return. Cancel and Escape
/// discard what was typed.
struct SpeakerEmailSection: View {
    let profileID: UUID
    let viewModel: SpeakerLibraryViewModel

    private enum Field { case add, edit }

    @State private var newAddress = ""
    @State private var addError: String?
    /// The saved address being edited, or nil when no row is in edit mode.
    @State private var editingAddress: String?
    @State private var editedAddress = ""
    /// A failed Save or Remove, shown under the row it belongs to.
    @State private var rowError: (address: String, message: String)?
    @State private var isSaving = false
    @FocusState private var focus: Field?

    private var addresses: [String] { viewModel.emailAddresses[profileID, default: []] }

    var body: some View {
        Section("Email addresses") {
            ForEach(addresses, id: \.self) { address in
                VStack(alignment: .leading, spacing: 4) {
                    if editingAddress == address {
                        editRow(address)
                    } else {
                        savedRow(address)
                    }
                    if let rowError, rowError.address == address { errorLabel(rowError.message) }
                }
            }
            // The row can be gone by the time the failure comes back.
            if let rowError, !addresses.contains(rowError.address) { errorLabel(rowError.message) }

            HStack {
                TextField("New email address", text: $newAddress, prompt: Text("name@example.com"))
                    .labelsHidden()
                    .textContentType(.emailAddress)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .add)
                    .onSubmit(add)
                    .onExitCommand(perform: cancelAdd)
                    .onChange(of: newAddress) { addError = nil }
                if !newAddress.isEmpty {
                    Button("Cancel", action: cancelAdd)
                        .accessibilityLabel("Cancel new email address")
                }
                Button("Add", action: add)
                    .disabled(isBlank(newAddress) || isSaving)
                    .accessibilityLabel("Add email address")
            }
            if let addError { errorLabel(addError) }

            Text("An email address only connects a calendar invitation to this person. Recognizing their voice needs a voice signature, which you add with “Remember this voice” in a transcript. A profile can have either one without the other.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func savedRow(_ address: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(address)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(address)
                sharedNote(address)
            }
            Spacer()
            Button("Edit") { beginEditing(address) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Edit \(address)")
            Button("Remove", role: .destructive) { remove(address) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Remove \(address)")
        }
        .disabled(isSaving)
    }

    private func editRow(_ address: String) -> some View {
        HStack {
            TextField("Email address", text: $editedAddress)
                .labelsHidden()
                .textContentType(.emailAddress)
                .autocorrectionDisabled()
                .focused($focus, equals: .edit)
                .onSubmit { save(address) }
                .onExitCommand(perform: cancelEditing)
                .onChange(of: editedAddress) { rowError = nil }
                .onAppear { focus = .edit }
            Button("Cancel", action: cancelEditing)
                .accessibilityLabel("Cancel editing \(address)")
            Button("Save") { save(address) }
                .disabled(isBlank(editedAddress) || isSaving)
                .accessibilityLabel("Save email address")
        }
    }

    @ViewBuilder private func sharedNote(_ address: String) -> some View {
        if let note = viewModel.sharedEmailNote(for: address, profileID: profileID) {
            Label(note, systemImage: "person.2")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .font(.caption)
            .foregroundStyle(.red)
    }

    private func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func beginEditing(_ address: String) {
        editingAddress = address
        editedAddress = address
        rowError = nil
    }

    private func cancelEditing() {
        editingAddress = nil
        rowError = nil
    }

    private func cancelAdd() {
        newAddress = ""
        addError = nil
    }

    private func add() {
        guard !isBlank(newAddress), !isSaving else { return }
        let submitted = newAddress
        perform {
            if let message = await viewModel.addEmailAddress(submitted, to: profileID) {
                addError = message
                announce(message)
            } else {
                newAddress = ""
                announce("Email address added.")
            }
        }
    }

    private func save(_ address: String) {
        guard !isBlank(editedAddress), !isSaving else { return }
        let submitted = editedAddress
        perform {
            if let message = await viewModel.updateEmailAddress(address, to: submitted, for: profileID) {
                rowError = (address, message)
                announce(message)
            } else {
                editingAddress = nil
                announce("Email address saved.")
            }
        }
    }

    private func remove(_ address: String) {
        guard !isSaving else { return }
        rowError = nil
        perform {
            if let message = await viewModel.removeEmailAddress(address, from: profileID) {
                rowError = (address, message)
                announce(message)
            } else {
                announce("Email address removed.")
            }
        }
    }

    private func perform(_ work: @escaping @MainActor () async -> Void) {
        isSaving = true
        Task {
            await work()
            isSaving = false
        }
    }

    private func announce(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }
}
