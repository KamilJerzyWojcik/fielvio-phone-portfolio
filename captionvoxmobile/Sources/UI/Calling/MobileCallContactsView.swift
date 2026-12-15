import SwiftUI

struct MobileCallContactsView: View {
    @ObservedObject var store: CallContactStore
    let languages: [LanguageRegistry.Language]
    let sourceLanguage: String
    let targetLanguage: String
    let select: (CallContact) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var editing: CallContact?

    private var filtered: [CallContact] { store.contacts.filter { $0.matches(query) } }
    private var canAdd: Bool { store.errorKey != .callsContactsLoadFailed }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MobileSheetHeader(title: .callsContacts) {
                    MobileHeaderAction(.callsDone) { dismiss() }
                        .accessibilityIdentifier("calls.contacts.done")
                }
                contactContent
            }
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(MobilePalette.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(item: $editing) { contact in
                MobileCallContactEditor(contact: contact, store: store, languages: languages) {
                    query = ""
                }
            }
        }
        .tint(MobilePalette.accent)
    }

    private var contactContent: some View {
        let matches = filtered
        return VStack(alignment: .leading, spacing: 12) {
            let toolbar = verticalSizeClass == .compact
                ? AnyLayout(HStackLayout(spacing: 12))
                : AnyLayout(VStackLayout(spacing: 12))
            toolbar {
                addContact
                if !store.contacts.isEmpty { searchField }
            }
            if let key = store.errorKey {
                MobileText(key).font(.footnote).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("calls.contacts.error")
            }
            if matches.isEmpty {
                if canAdd { emptyState }
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    contactRows(matches)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
                .accessibilityIdentifier("calls.contacts.results")
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, verticalSizeClass == .compact ? 8 : 16)
    }

    private var addContact: some View {
        Button {
            searchFocused = false
            editing = CallContact(sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
        } label: {
            MobileLabel(.callsNewContact, systemImage: "plus")
        }
        .buttonStyle(MobileActionStyle())
        .disabled(!canAdd)
        .accessibilityIdentifier("calls.contacts.add")
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(text: $query) { MobileText(.callsSearchContacts) }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { searchFocused = false }
                .frame(minHeight: 48)
                .mobileAccessibilityLabel(.callsSearchContacts)
                .accessibilityIdentifier("calls.contacts.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    MobileIconLabel("xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .mobileAccessibilityLabel(.callsClearContactSearch)
                .accessibilityIdentifier("calls.contacts.clear")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, query.isEmpty ? 14 : 2)
        .mobileCardSurface()
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: store.contacts.isEmpty ? "person.crop.circle" : "magnifyingglass")
                .font(.title2)
                .foregroundStyle(MobilePalette.accent)
                .accessibilityHidden(true)
            MobileText(store.contacts.isEmpty ? .callsNoContacts : .callsNoMatchingContacts)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("calls.contacts.empty")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 16)
        .mobileCardSurface()
    }

    private func contactRows(_ contacts: [CallContact]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(contacts) { contact in
                if contact.id != contacts.first?.id { Divider().padding(.leading, 16) }
                contactRow(contact)
            }
        }
        .mobileCardSurface()
    }

    private func contactRow(_ contact: CallContact) -> some View {
        HStack(spacing: 8) {
            Button {
                searchFocused = false
                select(contact)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: contact.displayName).font(.headline).foregroundStyle(.primary)
                    if !contact.company.isEmpty && contact.company != contact.displayName {
                        Text(verbatim: contact.company).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if contact.phoneNumber != contact.displayName {
                        Text(verbatim: contact.phoneNumber).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("calls.contact.\(contact.id.uuidString)")

            Button {
                searchFocused = false
                editing = contact
            } label: {
                MobileIconLabel("pencil")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(MobilePalette.accent)
                    .background(MobilePalette.selectedSurface, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .mobileAccessibilityLabel(.callsEditContact)
            .accessibilityValue(Text(verbatim: contact.displayName))
            .accessibilityIdentifier("calls.contact.edit.\(contact.id.uuidString)")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
    }
}

private struct MobileCallContactEditor: View {
    private enum Field: Hashable {
        case firstName, lastName, company
    }

    @State var contact: CallContact
    @FocusState private var focusedField: Field?
    @ObservedObject var store: CallContactStore
    let languages: [LanguageRegistry.Language]
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize

    private var valid: Bool { (try? contact.validated(allowedLanguageCodes: Set(languages.map(\.code)))) != nil }
    private var editing: Bool { store.contacts.contains(where: { $0.id == contact.id }) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MobileSheetHeader(title: editing ? .callsEditContact : .callsNewContact) {
                    HStack(spacing: 8) {
                        MobileHeaderAction(.cancel) { dismiss() }
                            .accessibilityIdentifier("calls.contact.cancel")
                        MobileHeaderAction(.callsSave) {
                            if store.save(contact) {
                                onSave()
                                dismiss()
                            }
                        }
                        .disabled(!valid)
                        .accessibilityIdentifier("calls.contact.save")
                    }
                }
                fields
            }
            .background(MobilePalette.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
        }
        .tint(MobilePalette.accent)
    }

    private var fields: some View {
        Form {
            Section {
                field(.callsFirstName, text: $contact.firstName, field: .firstName, next: .lastName, contentType: .givenName)
                field(.callsLastName, text: $contact.lastName, field: .lastName, next: .company, contentType: .familyName)
                field(.callsOptionalCompany, text: $contact.company, field: .company, contentType: .organizationName)
                MobilePhoneNumberField(text: $contact.phoneNumber, id: "calls.contact.phone")
            } header: {
                MobileText(.callsContactDetails)
            }

            Section {
                NavigationLink {
                    MobileChoiceList(title: .callsMyLanguage, listID: "calls.contact.sourceList",
                        entries: languages.map { .init(id: $0.code, title: $0.nativeName) }, selected: contact.sourceLanguage,
                        backID: "calls.contact.language.back") { code in
                        let previous = contact.sourceLanguage
                        contact.sourceLanguage = code
                        if contact.targetLanguage == code { contact.targetLanguage = previous }
                    }
                } label: {
                    languageLabel(.callsMyLanguage, code: contact.sourceLanguage)
                }
                .accessibilityIdentifier("calls.contact.source")

                NavigationLink {
                    MobileChoiceList(title: .callsTheirLanguage, listID: "calls.contact.targetList",
                        entries: languages.filter { $0.code != contact.sourceLanguage }.map { .init(id: $0.code, title: $0.nativeName) },
                        selected: contact.targetLanguage,
                        backID: "calls.contact.language.back") { contact.targetLanguage = $0 }
                } label: {
                    languageLabel(.callsTheirLanguage, code: contact.targetLanguage)
                }
                .accessibilityIdentifier("calls.contact.target")
            } header: {
                MobileText(.callsContactLanguages)
            }

            if let key = store.errorKey {
                Section {
                    MobileText(key).foregroundStyle(.red)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
    }

    private func field(_ key: MobileStringKey, text: Binding<String>, field: Field,
                       next: Field? = nil, contentType: UITextContentType) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            MobileText(key)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(text: text) { Text(verbatim: "") }
                .textContentType(contentType)
                .textInputAutocapitalization(.words)
                .submitLabel(next == nil ? .done : .next)
                .focused($focusedField, equals: field)
                .onSubmit { focusedField = next }
                .frame(minHeight: 44)
                .mobileAccessibilityLabel(key)
                .accessibilityIdentifier("calls.contact.\(field)")
        }
        .padding(.vertical, 3)
    }

    private func languageLabel(_ title: MobileStringKey, code: String) -> some View {
        let value = languages.first(where: { $0.code == code })?.nativeName ?? code
        let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            MobileText(title)
                .foregroundStyle(.primary)
            if !textSize.isAccessibilitySize { Spacer(minLength: 0) }
            Text(verbatim: value)
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
    }
}
