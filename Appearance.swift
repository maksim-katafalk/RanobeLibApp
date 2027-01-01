import SwiftUI

// Bind to the preference in actual views (including pushed destinations and sheets).
struct AccentRow:View {
    let title:String
    let systemImage:String
    init(_ title:String,systemImage:String) {
        self.title = title
        self.systemImage = systemImage
    }
    var body:some View {
        Label { Text(title).actionForeground() } icon: {
            Image(systemName:systemImage).symbolRenderingMode(.monochrome).actionForeground()
        }
    }
}

// Apply the foreground directly to labels that can otherwise inherit
// a plain button or navigation bar's monochrome foreground.
private struct ActionForeground:ViewModifier {
    @AppStorage("accent") private var index = Accent.standard
    @Environment(\.isEnabled) private var enabled
    func body(content:Content) -> some View {
        content.foregroundStyle(enabled ? Accent.color(index) : Color(uiColor:.tertiaryLabel))
    }
}
extension View {
    func actionForeground() -> some View { modifier(ActionForeground()) }
}

struct AccentButton:View {
    let title:String
    let symbol:String?
    let action:()->Void
    init(_ title:String,systemImage:String? = nil,action:@escaping ()->Void) {
        self.title = title
        self.symbol = systemImage
        self.action = action
    }
    var body:some View {
        Button(action:action) {
            if let symbol { AccentRow(title,systemImage:symbol) }
            else { Text(title).actionForeground() }
        }
    }
}

struct AccentSwitchStyle:ToggleStyle {
    func makeBody(configuration:Configuration) -> some View {
        AccentSwitch(configuration:configuration)
    }
}
private struct AccentSwitch:View {
    let configuration:ToggleStyleConfiguration
    @AppStorage("accent") private var index = Accent.standard
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        let color = Accent.color(index)
        // The native white thumb needs a distinct track for the monochrome accent.
        let mono = Color(white:scheme == .dark ? 0.54 : 0.21)
        Toggle(isOn:configuration.$isOn) {
            configuration.label.actionForeground()
        }.toggleStyle(.switch).tint(index == 0 ? mono : color)
    }
}

// Use a local native control. UIAppearance would also recolor system pickers.
struct AccentSegments<Choice:Hashable>:UIViewRepresentable {
    private let title:String
    @Binding private var selection:Choice
    private let items:[(String,Choice)]
    @AppStorage("accent") private var accent = Accent.standard
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    init(_ title:String,selection:Binding<Choice>,items:[(String,Choice)]) {
        self.title = title
        self._selection = selection
        self.items = items
    }
    func makeUIView(context:Context) -> UISegmentedControl {
        let control = UISegmentedControl(items:items.map{$0.0})
        control.setContentHuggingPriority(.defaultLow,for:.horizontal)
        control.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        return control
    }
    func sizeThatFits(_ proposal:ProposedViewSize,uiView:UISegmentedControl,context:Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width:width,height:max(uiView.intrinsicContentSize.height,34))
    }
    @MainActor final class Coordinator {
        var action:UIAction?
        var apply:((Int)->Void)?
        var palette:Int?
        var scheme:ColorScheme?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateUIView(_ control:UISegmentedControl,context:Context) {
        let driver = context.coordinator
        if driver.action == nil {
            let handler = UIAction { [weak driver] event in
                guard let sender = event.sender as? UISegmentedControl else { return }
                driver?.apply?(sender.selectedSegmentIndex)
            }
            control.addAction(handler,for:.valueChanged)
            driver.action = handler
        }
        driver.apply = { [items, binding = $selection] i in
            if items.indices.contains(i), binding.wrappedValue != items[i].1 { binding.wrappedValue = items[i].1 }
        }
        if control.numberOfSegments != items.count {
            control.removeAllSegments()
            for (i,item) in items.enumerated() { control.insertSegment(withTitle:item.0,at:i,animated:false) }
        } else {
            for (i,item) in items.enumerated() where control.titleForSegment(at:i) != item.0 { control.setTitle(item.0,forSegmentAt:i) }
        }
        let selected = items.firstIndex(where:{$0.1 == selection}) ?? UISegmentedControl.noSegment
        if control.selectedSegmentIndex != selected { control.selectedSegmentIndex = selected }
        control.isEnabled = enabled
        control.accessibilityLabel = title
        if driver.palette != accent || driver.scheme != scheme {
            driver.palette = accent
            driver.scheme = scheme
            let traits = UITraitCollection(userInterfaceStyle:scheme == .dark ? .dark : .light)
            control.selectedSegmentTintColor = UIColor(Accent.fill(accent)).resolvedColor(with:traits)
            control.setTitleTextAttributes([.foregroundColor:UIColor.label],for:.normal)
            control.setTitleTextAttributes([.foregroundColor:UIColor(Accent.ink(accent)).resolvedColor(with:traits)],for:.selected)
        }
    }
}

struct LayoutOptions:View {
    @AppStorage("searchList") var rows = false
    @AppStorage("searchColumns") var columns = 3
    @AppStorage("accent") var accent = Accent.standard
    @AppStorage("chapterStyle") var style = 0
    var chapters:Bool = false
    var color:Color { Accent.color(accent) }
    var selected:Int { rows ? 1 : columns }
    var body:some View {
        AppList {
            if chapters {
                Section {
                    ForEach(0..<3,id:\.self) { i in
                        Button { style = i } label: {
                            VStack(alignment:.leading,spacing:10) {
                                HStack {
                                    Text(ChapterPreview.names[i]).font(.headline)
                                    Spacer()
                                    Image(systemName:style == i ? "checkmark.circle.fill" : "circle")
                                }.foregroundStyle(style == i ? color : Color.secondary)
                                ChapterPreview(index:i)
                            }.padding(.vertical,8).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(style == i ? .isSelected : [])
                    }
                } header: { Text("Вид оглавления") }
            } else {
                Section {
                    HStack(alignment:.top,spacing:6) {
                        ForEach([2,3,1],id:\.self) { count in
                            Button {
                                if count != 1 { columns = count }
                                rows = count == 1
                            } label: {
                                VStack(spacing:11) {
                                    mini(count)
                                    Text(count == 1 ? "Список" : "\(count) столбца")
                                        .font(.subheadline).minimumScaleFactor(0.7).lineLimit(1)
                                    Image(systemName:selected == count ? "checkmark.circle.fill" : "circle").font(.title3)
                                }
                                .foregroundStyle(selected == count ? color : Color.secondary)
                                .frame(maxWidth:.infinity).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityAddTraits(selected == count ? .isSelected : [])
                        }
                    }.padding(.vertical,8)
                } header: { Text("Расположение тайтлов") } footer: {
                    Text("По умолчанию в ряд помещаются три обложки. При увеличенном размере текста для универсального доступа включается список.")
                }
            }
        }.oledSurface().navigationTitle(chapters ? "Список глав" : "Отображение поиска")
        .navigationBarTitleDisplayMode(.inline)
    }
    func mini(_ count:Int) -> some View {
        VStack(spacing:2) {
            ForEach(0..<(count == 2 ? 3 : 4),id:\.self) { index in
                HStack(spacing:2) {
                    if count == 1 {
                        RoundedRectangle(cornerRadius:1.7).frame(width:10)
                        VStack(spacing:2) {
                            Capsule().frame(height:2)
                            Capsule().frame(height:2).opacity(0.6)
                        }
                    } else {
                        ForEach(0..<count,id:\.self) { _ in RoundedRectangle(cornerRadius:1.6) }
                    }
                }.opacity(index == (count == 2 ? 2 : 3) ? 0.48 : 1)
            }
        }.padding(.horizontal,4).padding(.vertical,9).frame(width:39,height:79)
            .overlay(RoundedRectangle(cornerRadius:9).stroke(lineWidth:2))
    }
}
struct ChapterPreview:View {
    static let names = ["Компактный","Подробный","Карточки"]
    let index:Int
    var body:some View {
        VStack(spacing:7) {
            ForEach([12,11],id:\.self) { n in
                HStack(spacing:10) {
                    if index == 2 {
                        Text("\(n)").font(.headline).frame(width:39,height:42).background(.tint.opacity(0.16),in:RoundedRectangle(cornerRadius:8)).foregroundStyle(.tint)
                    }
                    VStack(alignment:.leading,spacing:3) {
                        Text("Том 1 · Глава \(n) — \(n == 12 ? "Возвращение" : "Встреча")").lineLimit(1)
                            .font(index == 0 ? .subheadline : .headline)
                        Text("22.12.2026 · Перевод").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if index != 0 { Image(systemName:"arrow.down.circle").foregroundStyle(.tint) }
                }.padding(index == 2 ? 9 : 0).background(Color.white.opacity(index == 2 ? 0.06 : 0),in:RoundedRectangle(cornerRadius:11))
                if n == 12 && index != 2 { Divider() }
            }
        }.foregroundStyle(Color.primary).multilineTextAlignment(.leading)
    }
}

enum PaperColor {
    static func resolve(_ index:Int) -> UIColor {
        switch index {
        case 1:return .black
        case 2:return UIColor(white:0.16,alpha:1)
        case 3:return .white
        default:return .systemBackground
        }
    }
}

private struct ReaderPreferences:View {
    @AppStorage("accent") private var accent = Accent.standard
    @AppStorage("reader.background") private var paper = 0
    @AppStorage("novel.size") private var fontSize = 20
    @AppStorage("novel.margin") private var margin = 20
    @AppStorage("novel.spacing") private var spacing = 15
    @AppStorage("novel.font") private var fontFace = 0
    @AppStorage("reader.tapEdges") private var edges = false
    @AppStorage("reader.counter") private var counter = false
    @AppStorage("reader.awake") private var awake = false
    @AppStorage("reader.startHidden") private var startHidden = false
    @AppStorage("reader.mode") private var mode = 0
    var body:some View {
        Section("Страницы") {
            Picker("Цвет фона",selection:$paper) {
                Text("Как в приложении").tag(0)
                Text("Чёрный").tag(1)
                Text("Графитовый").tag(2)
                Text("Белый").tag(3)
            }.foregroundStyle(Accent.color(accent))
            Picker("Шрифт",selection:$fontFace) {
                Text("Системный").tag(0)
                Text("Georgia").tag(1)
                Text("Palatino").tag(2)
                Text("Times New Roman").tag(3)
            }
            Stepper("Размер текста · \(fontSize) пт",value:$fontSize,in:14...36)
            Stepper("Межстрочный интервал · \(Double(spacing)/10,specifier:"%.1f")",value:$spacing,in:11...22)
            Stepper("Поля · \(margin) пт",value:$margin,in:8...48,step:4)
            Toggle("Счётчик страниц",isOn:$counter)
            Toggle("Скрывать панели при открытии",isOn:$startHidden)
        }
        Section {
            Toggle("Листать касанием по краям",isOn:$edges)
        } footer: {
            Text("Нажмите в центре, чтобы показать панели. Для перехода вперёд коснитесь " + (mode == 2 ? "левого" : "правого") + " края экрана.")
        }
        Section {
            Toggle("Не гасить экран",isOn:$awake)
        } footer: {
            Text("Пока глава открыта, экран не блокируется автоматически. Это увеличивает расход заряда.")
        }
    }
}

struct ReadingLayoutOptions:View {
    @AppStorage("reader.mode") private var mode = 0
    @AppStorage("reader.noPrefetch") private var noPrefetch = false
    @AppStorage("reader.noBackSwipe") private var noBackSwipe = false
    @AppStorage("noAdvance") private var noAdvance = false
    @AppStorage("accent") private var accent = Accent.standard
    @Environment(\.dynamicTypeSize) private var size
    static let names = ["Лента","Слева направо","Справа налево"]
    static func name(_ i:Int) -> String { names.indices.contains(i) ? names[i] : names[0] }
    private var color:Color { Accent.color(accent) }
    private var caption:String {
        switch mode {
        case 1:return "Листайте влево, чтобы открыть следующую страницу."
        case 2:return "Листайте вправо, чтобы открыть следующую страницу."
        default:return "Страницы идут друг за другом по вертикали. Листайте вверх, чтобы читать дальше."
        }
    }
    private func phone(_ index:Int) -> some View {
        VStack(spacing:4) {
            if index == 0 {
                RoundedRectangle(cornerRadius:2).frame(height:13).opacity(0.35)
                Image(systemName:"arrow.down").font(.title3.bold())
                RoundedRectangle(cornerRadius:2).frame(height:17)
            } else {
                RoundedRectangle(cornerRadius:2).frame(height:15).opacity(0.45)
                Image(systemName:index == 1 ? "arrow.right" : "arrow.left").font(.title3.bold())
                HStack(spacing:2) {
                    Rectangle().opacity(index == 1 ? 1 : 0.4)
                    Rectangle().opacity(index == 2 ? 1 : 0.4)
                }.frame(height:15).clipShape(RoundedRectangle(cornerRadius:2))
            }
        }.padding(.horizontal,5).frame(width:40,height:80)
            .overlay(RoundedRectangle(cornerRadius:9,style:.continuous).stroke(lineWidth:2))
            .accessibilityHidden(true)
    }
    private func choice(_ i:Int) -> some View {
        let stack = size.isAccessibilitySize ? AnyLayout(HStackLayout(spacing:16)) : AnyLayout(VStackLayout(spacing:10))
        return Button { mode = i } label: {
            stack {
                phone(i)
                Text(Self.name(i)).font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center).lineLimit(2,reservesSpace:true).minimumScaleFactor(0.75)
                if size.isAccessibilitySize { Spacer(minLength:0) }
                Image(systemName:mode == i ? "checkmark.circle.fill" : "circle").font(.title3)
            }
            .foregroundStyle(mode == i ? color : Color.secondary)
            .frame(maxWidth:.infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(Self.name(i)).accessibilityAddTraits(mode == i ? .isSelected : [])
    }
    var body:some View {
        AppList {
            Section {
                let stack = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:20)) : AnyLayout(HStackLayout(alignment:.top,spacing:6))
                stack { ForEach(0..<3,id:\.self) { i in choice(i) } }.padding(.vertical,10)
            } header: { Text("Направление чтения") } footer: { Text(caption) }
            ReaderPreferences()
            Section {
                Toggle("Переход к следующей главе",isOn:Binding(get:{!noAdvance},set:{noAdvance = !$0}))
                Toggle("Свайп вниз к предыдущей главе",isOn:Binding(get:{!noBackSwipe},set:{noBackSwipe = !$0}))
            } footer: {
                Text("Для перехода между главами используйте кнопки в начале и конце текста.")
            }
            Section {
                Toggle("Предзагрузка следующей главы",isOn:Binding(get:{!noPrefetch},set:{noPrefetch = !$0}))
            } footer: {
                Text("Во время чтения приложение заранее загрузит текст следующей главы. Предзагрузка расходует трафик и отключена при чтении офлайн и в приватном режиме.")
            }
        }
        .toggleStyle(AccentSwitchStyle())
        .oledSurface().navigationTitle("Режим чтения").navigationBarTitleDisplayMode(.inline)

    }
}

// Keep the selected tab in sync when a tab's navigation stack is reused by UIKit.
struct WindowAccent:UIViewRepresentable {
    let index:Int
    let tab:Int
    @Environment(\.colorScheme) var scheme
    final class Anchor:UIView {
        var accent:UIColor = .label
        var lastIndex:Int?
        var lastTab:Int?
        var lastScheme:ColorScheme?
        override func didMoveToWindow() { super.didMoveToWindow(); apply() }
        func apply() {
            guard let window else { return }
            window.tintColor = accent
            func visit(_ controller:UIViewController) {
                if let tabs = controller as? UITabBarController { tabs.tabBar.tintColor = accent }
                if let nav = controller as? UINavigationController { nav.navigationBar.tintColor = accent }
                for child in controller.children { visit(child) }
                if let presented = controller.presentedViewController, presented.presentingViewController === controller {
                    visit(presented)
                }
            }
            if let root = window.rootViewController { visit(root) }
        }
    }
    func makeUIView(context:Context) -> Anchor {
        let v = Anchor()
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ uiView:Anchor,context:Context) {
        let traits = UITraitCollection(userInterfaceStyle:scheme == .dark ? .dark : .light)
        guard uiView.lastIndex != index || uiView.lastTab != tab || uiView.lastScheme != scheme else { return }
        uiView.lastIndex = index
        uiView.lastTab = tab
        uiView.lastScheme = scheme
        uiView.accent = UIColor(Accent.color(index)).resolvedColor(with:traits)
        DispatchQueue.main.async { [weak uiView] in uiView?.apply() }
    }
}

struct AccentValue:View {
    let title:String
    let value:String
    init(_ title:String,value:String) { self.title = title; self.value = value }
    var body:some View {
        LabeledContent {
            Text(value).multilineTextAlignment(.trailing).actionForeground()
        } label: { Text(title).actionForeground() }
    }
}
