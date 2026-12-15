import RufEtchCore
import SwiftUI

/// Rufus' "Windows User Experience" dialog, shown after Flash! for Windows installers.
struct WindowsCustomizationSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let onContinue: () -> Void

    @State private var bypassRequirements = false
    @State private var bypassOnlineAccount = false
    @State private var createAccount = false
    @State private var accountName = ThisMac.userName
    @State private var copyRegional = false
    @State private var disableDataCollection = false
    @State private var disableBitLocker = false

    private var isWindows11: Bool { model.windowsMedia?.family == .windows11 }
    private var accountNameInvalid: Bool { createAccount && UnattendBuilder.accountName(accountName) == nil }
    private var accountNameHint: (text: String, warning: Bool)? {
        guard createAccount else { return nil }
        let trimmed = accountName.trimmingCharacters(in: .whitespaces)
        guard let effective = UnattendBuilder.accountName(accountName) else {
            return trimmed.isEmpty ? ("Enter a name.", true) : ("Windows reserves this name. Choose another one.", true)
        }
        return effective == trimmed ? nil : ("Will be created as “\(effective)”", false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Customize the Windows installation?").font(.title2.bold())
            Text("Your choices are saved as autounattend.xml on the drive. Windows Setup applies them when the PC starts from the drive.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                if isWindows11 {
                    Toggle("Remove the requirement for 4 GB+ RAM, Secure Boot and TPM 2.0", isOn: $bypassRequirements)
                }
                if isWindows11 {
                    Toggle("Remove the requirement for an online Microsoft account", isOn: $bypassOnlineAccount)
                }
                HStack {
                    Toggle("Create a local account named", isOn: $createAccount)
                    TextField("Name", text: $accountName).frame(width: 160).disabled(!createAccount)
                }
                if let hint = accountNameHint {
                    Text(hint.text).font(.caption).foregroundStyle(hint.warning ? Color.orange : Color.secondary)
                }
                Toggle("Use the same regional options as this Mac (time zone, formats, keyboard)", isOn: $copyRegional)
                Toggle("Turn off data collection (skip the privacy questions)", isOn: $disableDataCollection)
                Toggle("Turn off automatic BitLocker drive encryption", isOn: $disableBitLocker)
            }
            .toggleStyle(.checkbox)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Continue") {
                    save()
                    dismiss()
                    onContinue()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(accountNameInvalid)
            }
        }
        .padding(24)
        .frame(width: 540)
        .onAppear(perform: load)
    }

    private func load() {
        let options = model.customization
        bypassRequirements = options.bypassRequirements
        bypassOnlineAccount = options.bypassOnlineAccount
        createAccount = options.localAccount != nil
        if let name = options.localAccount { accountName = name }
        copyRegional = options.regional != nil
        disableDataCollection = options.disableDataCollection
        disableBitLocker = options.disableBitLocker
    }

    private func save() {
        var options = WindowsCustomization()
        options.bypassRequirements = isWindows11 && bypassRequirements
        options.bypassOnlineAccount = isWindows11 && bypassOnlineAccount
        options.localAccount = createAccount ? accountName : nil
        options.regional = copyRegional ? ThisMac.regionalSettings() : nil
        options.disableDataCollection = disableDataCollection
        options.disableBitLocker = disableBitLocker
        model.customization = options
    }
}
