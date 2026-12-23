import MailcabinCore
import SwiftUI

/// 收件人：地址变成一个个小标签，输入时从联系人里补全
struct RecipientField: View {
    let title: LocalizedStringKey
    @Binding var people: [MailAddress]
    var autofocus = false
    let changed: () -> Void
    @Environment(AppModel.self) private var app
    @State private var text = ""
    @State private var suggestions: [MailAddress] = []
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(title).foregroundStyle(.secondary)
                FlowLayout(spacing: 6) {
                    ForEach(people) { person in RecipientChip(person: person) { remove(person) } }
                    TextField("", text: $text)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                        .submitLabel(.next)
                        .onSubmit(commit)
                        .frame(minWidth: FlowLayout.fieldWidth)
                        .padding(.vertical, 5)
                        .accessibilityLabel(title)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            if focused, !suggestions.isEmpty { SuggestionList(people: suggestions, pick: add) }
        }
        .contentShape(.rect)
        .onTapGesture { focused = true }
        .onChange(of: text) { _, new in
            // 打了逗号、分号或在完整地址后面打空格：变成标签
            if let last = new.last, ",;，；\n".contains(last) || (last == " " && MailAddress(parsing: new)?.isValid == true) { commit() }
        }
        .onChange(of: focused) { _, now in if !now { commit() } }
        .task(id: text) { await suggest() }
        .task { if autofocus, people.isEmpty { try? await Task.sleep(for: .milliseconds(350)); focused = true } }
    }

    private func suggest() async {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            suggestions = []
            return
        }
        try? await Task.sleep(for: .milliseconds(180))
        guard !Task.isCancelled, let found = try? await app.call({ try await $0.contacts(matching: query) }), !Task.isCancelled else { return }
        let chosen = Set(people.map(\.id))
        suggestions = found.filter { !chosen.contains($0.id) }.prefix(5).map(\.self)
    }

    private func commit() {
        let parts = text.split(whereSeparator: { ",;，；\n".contains($0) }).compactMap { MailAddress(parsing: String($0)) }
        text = ""
        suggestions = []
        guard !parts.isEmpty else { return }
        for person in parts where !people.contains(where: { $0.id == person.id }) { people.append(person) }
        changed()
    }

    private func add(_ person: MailAddress) {
        text = ""
        suggestions = []
        if !people.contains(where: { $0.id == person.id }) { people.append(person) }
        changed()
    }

    private func remove(_ person: MailAddress) {
        people.removeAll { $0.id == person.id }
        changed()
    }
}

private struct RecipientChip: View {
    let person: MailAddress
    let remove: () -> Void

    var body: some View {
        Menu {
            Text(person.address)
            Button("移除", systemImage: "minus.circle", role: .destructive, action: remove)
        } label: {
            Text(person.display)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .foregroundStyle(person.isValid ? AnyShapeStyle(.tint) : AnyShapeStyle(.red))
                .background(person.isValid ? AnyShapeStyle(.tint.opacity(0.13)) : AnyShapeStyle(.red.opacity(0.13)), in: .capsule)
        }
        .accessibilityLabel(person.isValid ? person.display : String(localized: "地址不对：\(person.address)"))
    }
}

private struct SuggestionList: View {
    let people: [MailAddress]
    let pick: (MailAddress) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(people) { person in
                Button { pick(person) } label: {
                    HStack(spacing: 10) {
                        AvatarView(person: person, size: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(person.display).font(.subheadline).foregroundStyle(Color.primary)
                            if !person.name.isEmpty { Text(person.address).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 7)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
        .background(.fill.quaternary)
    }
}

/// 一行放不下就换行；最后一个（输入框）占满剩下的宽度
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    /// 输入框至少留这么宽，不够才换行
    static let fieldWidth: CGFloat = 60

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        return CGSize(width: width, height: frames(subviews, width: width).map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for (view, frame) in zip(subviews, frames(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var out: [CGRect] = []
        var (x, y, row) = (CGFloat(0), CGFloat(0), CGFloat(0))
        for (i, view) in subviews.enumerated() {
            let last = i == subviews.count - 1
            var size = view.sizeThatFits(ProposedViewSize(width: last ? Self.fieldWidth : width, height: nil))
            size.width = min(size.width, width)
            if x > 0, x + size.width > width { (x, y, row) = (0, y + row + spacing, 0) }
            if last { size.width = width - x }
            out.append(CGRect(x: x, y: y, width: size.width, height: size.height))
            x += size.width + spacing
            row = max(row, size.height)
        }
        return out
    }
}
