import SwiftUI

@main
struct FielvioPhoneApp: App {
    @StateObject private var model = MobileModel()
    @AppStorage(MobileLanguagePreference.storageKey) private var language = ""
    @Environment(\.scenePhase) private var scenePhase

    private var supportedCodes: Set<String> { Set(model.languages.map(\.code)) }
    private var languageChoice: Binding<String> {
        Binding(get: { MobileLanguagePreference.normalizedChoice(language, supportedCodes: supportedCodes) ?? language },
                set: { language = MobileLanguagePreference.normalizedChoice($0, supportedCodes: supportedCodes) ?? $0 })
    }

    var body: some Scene {
        WindowGroup {
            MobileRootView(model: model, calls: model.calls, language: languageChoice)
                .environment(\.locale, Locale(identifier: MobileLanguagePreference.localeIdentifier(
                    choice: language, preferredLanguages: Locale.preferredLanguages, supportedCodes: supportedCodes)))
                .onAppear {
                    migrateLanguage()
                    model.calls.restoreCallIfNeeded()
                    model.checkOnboarding()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { model.checkOnboarding() }
                }
                .onChange(of: language) { _, _ in migrateLanguage() }
                .onChange(of: supportedCodes) { _, _ in migrateLanguage() }

        }
    }

    private func migrateLanguage() {
        guard let normalized = MobileLanguagePreference.migrate(in: .standard, supportedCodes: supportedCodes),
              normalized != language else { return }
        language = normalized
    }
}
