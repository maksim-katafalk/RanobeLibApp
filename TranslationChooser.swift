import SwiftUI

struct TranslationChooser:View {
    @AppStorage("accent") private var accent = Accent.standard
    let groups:[TranslationGroup]
    let preferred:String?
    let picks:Set<String>
    let apply:(Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        NavigationStack {
            AppList {
                Section {
                    Button { apply([]) } label: {
                        AccentRow("Автоматически",systemImage:picks.isEmpty ? "checkmark.circle.fill" : "circle")
                    }
                    Button { apply(["*"]) } label: {
                        AccentRow("Все переводы",systemImage:picks.contains("*") ? "checkmark.circle.fill" : "circle")
                    }
                } footer: {
                    if let preferred { Text("Основной перевод · \(preferred)").bold() }
                    Text("В «Авто» выбираем команду с наибольшим числом глав. При равенстве учитываем закладку. Для пропущенных, закрытых и ещё не проверенных глав ищем другой перевод.")
                }
                Section {
                    ForEach(groups) { group in
                        let on = picks.contains(group.id)
                        Button {
                            var updated = picks
                            if picks.contains("*") { updated = [group.id] }
                            else if on { updated.remove(group.id) }
                            else { updated.insert(group.id) }
                            apply(updated)
                        } label: {
                            HStack {
                                Image(systemName:on ? "checkmark.circle.fill" : "circle").foregroundStyle(.tint)
                                Text(group.label).foregroundStyle(on ? Accent.color(accent) : Color.primary)
                                Spacer()
                                Text("\(group.count)").foregroundStyle(.secondary).monospacedDigit()
                            }.contentShape(Rectangle())
                        }.accessibilityAddTraits(on ? .isSelected : [])
                    }
                } header: { Text("Переводчики") } footer: {
                    Text("При ручном выборе видны только главы выбранных команд. Справа указано число разных глав. Если снять последнюю отметку, включится автовыбор.")
                }
            }.oledSurface().navigationTitle("Перевод").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Готово") { dismiss() } } }
        }.presentationDetents([.medium,.large])
    }
}
