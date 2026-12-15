import SwiftUI

struct MobileCallingOnboardingView<Model: CallingScreenModel>: View {
    @ObservedObject var model: Model
    let choosingNumber: Bool
    @State private var selectedNumber: String?

    var body: some View {
        MobileOnboardingLayout {
            MobileOnboardingHeading(
                step: choosingNumber ? .onboardingNumberStep : .onboardingTelnyxStep,
                title: choosingNumber ? .callsChooseTelnyxNumber : .onboardingConnectTitle,
                detail: choosingNumber ? .onboardingNumberHint : .onboardingTelnyxHint,
                symbol: choosingNumber ? "phone" : "link"
            )
        } actions: {
            if choosingNumber {
                numberActions
            } else {
                connectActions
            }
        }
        .onChange(of: choosingNumber) { _, _ in selectedNumber = nil }
    }

    @ViewBuilder private var connectActions: some View {
        if model.serviceBusy {
            MobileStatusView(key: .onboardingCheckingTelnyx, busy: true)
                .accessibilityIdentifier("calls.connection.status")
            MobileHeaderAction(.cancel, action: model.cancelServiceSetup)
                .accessibilityIdentifier("calls.connection.cancel")
        } else {
            if model.telnyxPhoneNumbers?.isEmpty == true {
                MobileStatusView(key: .callsTelnyxNoNumbers)
                    .accessibilityIdentifier("calls.telnyx.empty")
            } else if let error = model.telnyxError {
                feedback(error)
            }
            MobileTelnyxConnectButton(
                title: model.telnyxPhoneNumbers?.isEmpty == true ? .onboardingReconnectTelnyx : .onboardingOpenTelnyx,
                action: model.connectTelnyx
            )
        }
    }

    @ViewBuilder private var numberActions: some View {
        if let numbers = model.telnyxPhoneNumbers {
            MobileTelnyxNumberChoices(
                numbers: numbers,
                confirmingNumber: model.serviceBusy ? selectedNumber : nil,
                retryNumber: model.telnyxError != nil ? selectedNumber : nil
            ) { number in
                selectedNumber = number
                model.selectTelnyxNumber(number)
            }
        }
        if let error = model.telnyxError {
            feedback(error)
        }
        MobileHeaderAction(.previous) {
            selectedNumber = nil
            model.cancelServiceSetup()
        }
        .accessibilityIdentifier("onboarding.number.back")
        .disabled(model.serviceBusy)
    }

    private func feedback(_ key: MobileStringKey) -> some View {
        MobileStatusView(key: key, failed: true)
            .accessibilityIdentifier("calls.telnyx.error")
    }
}

struct MobileOnboardingCheckView: View {
    let busy: Bool
    let error: MobileStringKey
    let retry: () -> Void

    var body: some View {
        MobileOnboardingLayout {
            MobileOnboardingHeading(
                title: busy ? .onboardingCheckingTitle : .onboardingRetryTitle,
                symbol: "phone.connection"
            )
        } actions: {
            if busy {
                ProgressView()
                    .mobileAccessibilityLabel(.onboardingCheckingTitle)
                    .accessibilityIdentifier("onboarding.checking")
            } else {
                MobileStatusView(key: error, failed: true)
                    .accessibilityIdentifier("onboarding.check.error")
                Button(action: retry) { MobileText(.onboardingRetry) }
                    .buttonStyle(MobileActionStyle())
                    .accessibilityIdentifier("onboarding.check.retry")
            }
        }
    }
}

struct MobileOnboardingStepLabel: View {
    let key: MobileStringKey

    var body: some View {
        MobileText(key)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(MobilePalette.accent)
    }
}

private struct MobileOnboardingHeading: View {
    var step: MobileStringKey? = nil
    let title: MobileStringKey
    var detail: MobileStringKey? = nil
    let symbol: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: symbol)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(MobilePalette.accent)
                    .frame(width: 52, height: 52)
                    .mobileCardSurface()
                    .accessibilityHidden(true)
            }
            if let step, !typeSize.isAccessibilitySize {
                MobileOnboardingStepLabel(key: step)
            }
            MobileText(title)
                .font(.title.bold())
                .accessibilityAddTraits(.isHeader)
            if let detail {
                MobileText(detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MobileOnboardingLayout<Introduction: View, Actions: View>: View {
    @ViewBuilder let introduction: () -> Introduction
    @ViewBuilder let actions: () -> Actions
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if verticalSize == .compact {
                HStack(alignment: .center, spacing: 24) {
                    ViewThatFits(in: .vertical) {
                        introduction().fixedSize(horizontal: false, vertical: true)
                        ScrollView { introduction() }.scrollBounceBehavior(.basedOnSize)
                    }
                    actionColumn
                }
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    Spacer(minLength: 0)
                    introduction()
                    Spacer(minLength: 0)
                    actionColumn
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, verticalSize == .compact || typeSize.isAccessibilitySize ? 12 : 24)
        .frame(maxWidth: verticalSize == .compact ? 760 : 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var actionColumn: some View {
        VStack(alignment: .leading, spacing: 12, content: actions)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
