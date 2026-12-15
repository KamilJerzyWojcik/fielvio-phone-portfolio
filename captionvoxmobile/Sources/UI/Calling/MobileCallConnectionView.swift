import SwiftUI

struct MobileCallConnectionView<Model: CallingScreenModel>: View {
    @ObservedObject var model: Model
    let requiresSetup: Bool
    @State private var serviceURL: String
    @State private var accessCode = ""
    @FocusState private var accessCodeFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    init(model: Model, requiresSetup: Bool = false) {
        self.model = model
        self.requiresSetup = requiresSetup
        _serviceURL = State(initialValue: model.serviceURL)
    }

    private var validURL: Bool {
        guard CallServiceEndpoint.validate(serviceURL) != nil else { return false }
        return !accessCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.hasSavedAccessCode
    }

    var body: some View {
        VStack(spacing: 0) {
            MobileSheetHeader(title: .callsConnection) {
                if !requiresSetup {
                    MobileHeaderAction(.callsDone) {
                        model.cancelServiceSetup()
                        dismiss()
                    }
                    .accessibilityIdentifier("calls.connection.done")
                }
            }
            if model.canConnectTelnyx { telnyxConnection }
            else { manualConnection }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(MobilePalette.background.ignoresSafeArea())
        .tint(MobilePalette.accent)
    }

    private var telnyxConnection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.serviceBusy {
                HStack(spacing: 12) {
                    ProgressView()
                    MobileText(.callsCheckingConnection)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("calls.connection.status")
                MobileHeaderAction(.cancel, action: model.cancelServiceSetup)
                    .accessibilityIdentifier("calls.connection.cancel")
            } else if let numbers = model.telnyxPhoneNumbers, !numbers.isEmpty {
                telnyxNumbers(numbers)
            } else if let number = model.outgoingPhoneNumber {
                connectedTelnyx(number)
            } else {
                if model.telnyxPhoneNumbers?.isEmpty == true {
                    MobileText(.callsTelnyxNoNumbers)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("calls.telnyx.empty")
                }
                MobileTelnyxConnectButton(title: .callsConnectTelnyx, action: model.connectTelnyx)
            }
            if let key = model.telnyxError {
                MobileText(key)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("calls.telnyx.error")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func telnyxNumbers(_ numbers: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            MobileText(.callsChooseTelnyxNumber)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            MobileTelnyxNumberChoices(numbers: numbers, action: model.selectTelnyxNumber)
        }
    }

    private func connectedTelnyx(_ number: String) -> some View {
        let layout = verticalSizeClass == .compact
            ? AnyLayout(HStackLayout(alignment: .center, spacing: 12))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        return layout {
            VStack(alignment: .leading, spacing: 4) {
                MobileText(.callsTelnyxOutgoingNumber)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: number)
                    .font(.title3)
                    .monospacedDigit()
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .mobileCardSurface()
                    .accessibilityIdentifier("calls.telnyx.outgoing")
            }
            if model.errorKey == .callsServiceAccessRejected {
                MobileTelnyxConnectButton(title: .callsConnectTelnyx, action: model.connectTelnyx)
            }
            Button(role: .destructive) { model.disconnectTelnyx() } label: {
                MobileText(.callsDisconnectTelnyx)
            }
            .buttonStyle(MobileActionStyle(prominent: false, destructive: true))
            .accessibilityIdentifier("calls.telnyx.disconnect")
        }
    }

    private var manualConnection: some View {
        Form {
            Section { MobileText(.callsConnectionHint).foregroundStyle(.secondary) }
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    MobileText(.callsServiceURL).font(.caption).foregroundStyle(.secondary)
                    TextField(text: $serviceURL) { MobileText(.callsURLPlaceholder) }
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .frame(minHeight: 44).mobileAccessibilityLabel(.callsServiceURL)
                        .accessibilityIdentifier("calls.serviceURL")
                }
                VStack(alignment: .leading, spacing: 4) {
                    MobileText(.callsAccessCode).font(.caption).foregroundStyle(.secondary)
                    SecureField(text: $accessCode) { MobileText(model.hasSavedAccessCode ? .callsAccessCodeSaved : .callsAccessCode) }
                        .textInputAutocapitalization(.never).autocorrectionDisabled().frame(minHeight: 44)
                        .focused($accessCodeFocused).submitLabel(.done)
                        .onSubmit { accessCodeFocused = false }
                        .mobileAccessibilityLabel(.callsAccessCode).accessibilityIdentifier("calls.accessCode")
                }
            }
            Section {
                if model.serviceBusy {
                    HStack { ProgressView(); MobileText(.callsCheckingConnection) }
                        .accessibilityIdentifier("calls.connection.status")
                } else {
                    MobileText(model.isConfigured ? .callsServiceReady : .callsServiceNotConnected)
                        .accessibilityIdentifier("calls.connection.status")
                }
                if let key = model.errorKey { MobileText(key).foregroundStyle(.red).accessibilityIdentifier("calls.connection.error") }
                if model.serviceBusy {
                    MobileHeaderAction(.cancel, action: model.cancelServiceSetup)
                        .accessibilityIdentifier("calls.connection.cancel")
                }
                Button { model.configureService(url: serviceURL, accessCode: accessCode) } label: {
                    MobileText(.callsConnect).frame(maxWidth: .infinity, minHeight: 44)
                }.disabled(!validURL || model.serviceBusy || model.active)
                    .accessibilityIdentifier("calls.connection.save")
            }
        }
    }
}

struct MobileTelnyxConnectButton: View {
    let title: MobileStringKey
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: action) {
            if typeSize.isAccessibilitySize {
                MobileText(title)
            } else {
                MobileLabel(title, systemImage: "person.crop.circle.badge.checkmark")
            }
        }
        .buttonStyle(MobileActionStyle())
        .accessibilityIdentifier("calls.telnyx.connect")
    }
}

struct MobileTelnyxNumberChoices: View {
    let numbers: [String]
    var confirmingNumber: String?
    var retryNumber: String?
    let action: (String) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }
                .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var rows: some View {
        VStack(spacing: 8) {
            ForEach(numbers, id: \.self) { number in
                Button { action(number) } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: number).monospacedDigit()
                            if let status = status(for: number) {
                                MobileText(status)
                                    .font(.footnote)
                                    .foregroundStyle(confirmingNumber == number ? Color.secondary : MobilePalette.accent)
                            }
                        }
                        Spacer(minLength: 0)
                        if confirmingNumber == number {
                            ProgressView().accessibilityHidden(true)
                        } else {
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .mobileCardSurface()
                }
                .buttonStyle(MobileSelectionButtonStyle())
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(verbatim: accessibilityTitle(for: number)))
                .accessibilityIdentifier("calls.telnyx.number." + number)
                .disabled(confirmingNumber != nil)
            }
        }
    }

    private func status(for number: String) -> MobileStringKey? {
        if confirmingNumber == number { return .onboardingConfirmingNumber }
        if retryNumber == number { return .onboardingRetry }
        return nil
    }

    private func accessibilityTitle(for number: String) -> String {
        guard let status = status(for: number) else { return number }
        return number + ", " + MobileLocalization.text(status, locale: locale)
    }
}
