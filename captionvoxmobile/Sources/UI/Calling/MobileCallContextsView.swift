import SwiftUI

struct MobileCallContextsView: View {
    @ObservedObject var store: CallContextStore
    let selectedID: UUID?
    let select: (UUID?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editing: CallContext?

    var body: some View {
        VStack(spacing: 0) {
            MobileSheetHeader(title: .callsContextTitle) {
                MobileHeaderAction(.callsDone) { dismiss() }
                    .accessibilityIdentifier("calls.context.done")
            }
            List {
                Section {
                    Button { editing = CallContext() } label: {
                        MobileLabel(.callsContextAdd, systemImage: "plus.circle")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .disabled(!store.isAvailable)
                    .accessibilityIdentifier("calls.context.add")
                    if let key = store.errorKey { MobileText(key).foregroundStyle(.red) }
                } footer: {
                    MobileText(.callsContextSharing)
                }
                Section {
                    Button { choose(nil) } label: {
                        optionLabel(selected: store.context(with: selectedID) == nil) {
                            MobileText(.callsContextNone)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(store.context(with: selectedID) == nil ? .isSelected : [])
                    .accessibilityIdentifier("calls.context.none")
                    ForEach(store.contexts) { context in
                        contextRow(context)
                    }
                }
            }
            .sheet(item: $editing) { context in
                MobileCallContextEditor(draft: context, store: store) {
                    if selectedID == context.id { select(nil) }
                }
            }
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .tint(MobilePalette.accent)
    }

    private func contextRow(_ context: CallContext) -> some View {
        let selected = selectedID == context.id
        return HStack(spacing: 8) {
            Button { choose(context.id) } label: {
                optionLabel(selected: selected) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: context.name).font(.headline)
                        Text(verbatim: context.notes).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("calls.context.item.\(context.id.uuidString)")
            Button { editing = context } label: {
                MobileIconLabel("pencil")
            }
            .buttonStyle(.borderless)
            .mobileAccessibilityLabel(.callsContextEdit)
            .accessibilityValue(Text(verbatim: context.name))
            .accessibilityIdentifier("calls.context.edit.\(context.id.uuidString)")
        }
    }

    private func optionLabel<Content: View>(selected: Bool, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            content()
            Spacer(minLength: 0)
            if selected { Image(systemName: "checkmark.circle.fill").foregroundStyle(MobilePalette.accent).accessibilityHidden(true) }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func choose(_ id: UUID?) {
        select(id)
        dismiss()
    }
}

private struct MobileCallContextEditor: View {
    @State var draft: CallContext
    @ObservedObject var store: CallContextStore
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var showDelete = false

    private var existing: Bool { store.context(with: draft.id) != nil }

    var body: some View {
        VStack(spacing: 0) {
            MobileSheetHeader(title: existing ? .callsContextEdit : .callsContextAdd) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { cancel; save }
                    VStack(alignment: .trailing, spacing: 4) { cancel; save }
                }
            }
            Form {
                Section {
                    TextField(text: $draft.name) { MobileText(.callsContextName) }
                        .frame(minHeight: 44)
                        .mobileAccessibilityLabel(.callsContextName)
                        .accessibilityIdentifier("calls.context.name")
                    TextField(text: $draft.notes, axis: .vertical) { MobileText(.callsContextNotes) }
                        .lineLimit(3...6)
                        .padding(.vertical, 8)
                        .mobileAccessibilityLabel(.callsContextNotes)
                        .accessibilityIdentifier("calls.context.notes")
                } footer: {
                    MobileText(.callsContextNotesHint)
                }
                if draft.exceedsLimits { MobileText(.callsContextTooLong).foregroundStyle(.red) }
                if let key = store.errorKey { MobileText(key).foregroundStyle(.red) }
                if existing {
                    Section {
                        Button(role: .destructive) { showDelete = true } label: {
                            MobileLabel(.callsContextDelete, systemImage: "trash")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .accessibilityIdentifier("calls.context.delete")
                    }
                }
            }
            .alert(MobileLocalization.text(.callsContextDeleteTitle, locale: locale), isPresented: $showDelete) {
                Button(role: .cancel) {} label: { MobileText(.cancel) }
                Button(role: .destructive) {
                    if store.delete(draft.id) { onDelete(); dismiss() }
                } label: { MobileText(.callsContextDeleteAction) }
            }
        }
        .background(MobilePalette.background.ignoresSafeArea())
        .tint(MobilePalette.accent)
    }

    private var cancel: some View {
        MobileHeaderAction(.cancel) { dismiss() }
            .accessibilityIdentifier("calls.context.cancel")
    }

    private var save: some View {
        MobileHeaderAction(.callsSave) { if store.save(draft) { dismiss() } }
            .disabled(draft.validated() == nil)
            .accessibilityIdentifier("calls.context.save")
    }
}
