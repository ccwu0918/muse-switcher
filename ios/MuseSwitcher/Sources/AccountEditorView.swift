import SwiftUI

struct AccountEditorView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let account: AccountRecord?

    @State private var alias = ""
    @State private var email = ""
    @State private var note = ""
    @State private var tags = ""
    @State private var color = AppStore.palette[0]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("帳號名稱（例如：工作用）", text: $alias)
                    TextField("電子郵件（選填，只用來辨識）", text: $email)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("基本資料")
                } footer: {
                    if account == nil {
                        Text("新增後會開啟 Muse 登入頁面，請在頁面中登入這個 Meta 帳號。登入資料只存在這台裝置，並與其他帳號隔離。")
                    }
                }
                Section("標籤與備註") {
                    TextField("標籤，以逗號分隔", text: $tags)
                    TextField("備註", text: $note, axis: .vertical)
                        .lineLimit(2...5)
                }
                Section("顏色") {
                    HStack {
                        ForEach(AppStore.palette, id: \.self) { hex in
                            Circle()
                                .fill(Color(hex: hex))
                                .frame(width: 28, height: 28)
                                .overlay(Circle().stroke(Color.primary, lineWidth: color == hex ? 2 : 0))
                                .onTapGesture { color = hex }
                        }
                    }
                }
            }
            .navigationTitle(account == nil ? String(localized: "新增帳號") : String(localized: "編輯帳號"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(account == nil ? String(localized: "新增") : String(localized: "儲存")) { save() }
                }
            }
            .onAppear {
                guard let a = account else { return }
                alias = a.alias
                email = a.email ?? ""
                note = a.note
                tags = a.tags.joined(separator: ", ")
                color = a.avatarColor
            }
        }
    }

    private func save() {
        let tagList = tags
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let trimmedAlias = alias.trimmingCharacters(in: .whitespaces)
        let trimmedEmail = email.trimmingCharacters(in: .whitespaces)
        if var a = account {
            a.alias = trimmedAlias.isEmpty ? a.alias : trimmedAlias
            a.email = trimmedEmail.isEmpty ? nil : trimmedEmail
            a.note = note
            a.tags = tagList
            a.avatarColor = color
            store.updateAccount(a)
        } else {
            var created = store.addAccount(alias: trimmedAlias, email: trimmedEmail, note: note, tags: tagList)
            created.avatarColor = color
            store.updateAccount(created)
        }
        dismiss()
    }
}
