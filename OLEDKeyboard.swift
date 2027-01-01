import Foundation

struct OLEDLayout {
    enum Page { case letters,numbers,symbols }
    var russian:Bool
    var upper = false
    var page:Page = .letters
    var lines:[String] {
        switch page {
        case .letters:
            let letters = russian ? ["йцукенгшщзхъ","фывапролджэ","ячсмитьбюё"] : ["qwertyuiop","asdfghjkl","zxcvbnm"]
            return upper ? letters.map{$0.uppercased()} : letters
        case .numbers: return ["1234567890","-/:;()₽&@\"",".,?!'_%"]
        case .symbols: return ["[]{}#%^*+=","~<>€$£¥•|\\",".,?!'…№"]
        }
    }
    mutating func shift() {
        switch page {
        case .letters: upper.toggle()
        case .numbers: page = .symbols
        case .symbols: page = .numbers
        }
    }
    mutating func language() { russian.toggle(); page = .letters; upper = false }
    mutating func numbers() { page = page == .letters ? .numbers : .letters; upper = false }
    static func enabled(mode:Int,oled:Bool) -> Bool { mode == 0 ? oled : mode == 1 }
}

#if OLED_TESTS
@main enum OLEDChecks {
    static func main() {
        var keys = OLEDLayout(russian:true)
        let ru = Set("абвгдеёжзийклмнопрстуфхцчшщъыьэюя")
        precondition(Set(keys.lines.joined()) == ru)
        keys.shift()
        precondition(Set(keys.lines.joined()) == Set(String(ru).uppercased()))
        keys.language()
        precondition(Set(keys.lines.joined()) == Set("abcdefghijklmnopqrstuvwxyz"))
        keys.numbers()
        precondition(keys.lines[0] == "1234567890")
        keys.shift()
        precondition(keys.lines.joined().contains("#") && keys.page == .symbols)
        keys.numbers()
        precondition(!keys.upper && keys.page == .letters)
        for oled in [false,true] {
            precondition(OLEDLayout.enabled(mode:0,oled:oled) == oled)
            precondition(OLEDLayout.enabled(mode:1,oled:oled))
            precondition(!OLEDLayout.enabled(mode:2,oled:oled))
        }
        print("OLED keyboard RU, EN, shift, numbers, symbols and independent preferences passed")
    }
}
#else
import SwiftUI
import WebKit

// SwiftUI may put the accessibility identifier on a hosting element rather
// than the actual UITextView. Match the bounds of marked app fields as well.
private struct InputArea:UIViewRepresentable {
    static let areas = NSHashTable<UIView>.weakObjects()
    func makeUIView(context:Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        Self.areas.add(v)
        return v
    }
    func updateUIView(_ uiView:UIView,context:Context) {}
    static func owns(_ field:UIView) -> Bool {
        if field is UISearchTextField || field.accessibilityIdentifier?.hasPrefix("ranobelib.input.") == true { return true }
        let center = CGPoint(x:field.bounds.midX,y:field.bounds.midY)
        return areas.allObjects.contains { marker in
            marker.window === field.window && marker.bounds.insetBy(dx:-4,dy:-4).contains(field.convert(center,to:marker))
        }
    }
}
extension View {
    func appInput(_ key:String) -> some View {
        accessibilityIdentifier(key).background { InputArea() }
    }
}

// Confine the input view to this window. Never replace a secure or web input,
// an existing custom input view, or a field on an authentication controller.
struct KeyboardBridge:UIViewRepresentable {
    @AppStorage("debug.keyboard") private var dark = false
    @AppStorage("debug.oled") private var oled = false
    @AppStorage("debug.oledKeyboardMode") private var mode = 0
    @AppStorage("accent") private var accent = Accent.standard
    func makeUIView(context:Context) -> Anchor { Anchor() }
    func updateUIView(_ view:Anchor,context:Context) {
        view.configure(custom:OLEDLayout.enabled(mode:mode,oled:oled),dark:dark || oled,accent:accent)
    }
    final class Anchor:UIView {
        private weak var active:UIView?
        private var custom = false
        private var dark = false
        private var accent = Accent.standard
        private var systemForFocus = false
        init() {
            super.init(frame:.zero)
            isUserInteractionEnabled = false
            let center = NotificationCenter.default
            for event in [UITextField.textDidBeginEditingNotification,UITextView.textDidBeginEditingNotification] {
                center.addObserver(self,selector:#selector(began(_:)),name:event,object:nil)
            }
            for event in [UITextField.textDidEndEditingNotification,UITextView.textDidEndEditingNotification] {
                center.addObserver(self,selector:#selector(ended(_:)),name:event,object:nil)
            }
        }
        required init?(coder:NSCoder) { nil }
        func configure(custom:Bool,dark:Bool,accent:Int) {
            guard self.custom != custom || self.dark != dark || self.accent != accent else { return }
            if self.custom != custom { systemForFocus = false }
            self.custom = custom
            self.dark = dark
            self.accent = accent
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }
        @objc private func began(_ note:Notification) {
            guard let field = note.object as? UIView,let window,field.window === window else { return }
            if let text = field as? UITextField, text.isSecureTextEntry { return }
            if let text = field as? UITextView, text.isSecureTextEntry { return }
            var parent:UIView? = field
            while let view = parent {
                if view is WKWebView { return }
                parent = view.superview
            }
            guard InputArea.owns(field) else { return }
            if active !== field { systemForFocus = false }
            active = field
            apply()
            // SwiftUI can reset input traits during its initial focus transaction.
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }
        @objc private func ended(_ note:Notification) {
            guard let field = note.object as? UIView,field === active else { return }
            active = nil
            if let keyboard = field.inputView as? BlackKeyboard {
                keyboard.stopRepeating()
                assign(nil,to:field)
            }
        }
        private func assign(_ keyboard:UIView?,to field:UIView) {
            if let input = field as? UITextField { input.inputView = keyboard }
            if let editor = field as? UITextView { editor.inputView = keyboard }
        }
        private func apply() {
            guard let field = active,field.isFirstResponder,field.window === window,
                  field.inputView == nil || field.inputView is BlackKeyboard else { return }
            var refresh = false
            let appearance:UIKeyboardAppearance = dark ? .dark : .default
            if let input = field as? UITextField,!input.isSecureTextEntry {
                if input.keyboardAppearance != appearance { input.keyboardAppearance = appearance; refresh = true }
            } else if let editor = field as? UITextView,!editor.isSecureTextEntry {
                if editor.keyboardAppearance != appearance { editor.keyboardAppearance = appearance; refresh = true }
            } else { return }
            if custom && !systemForFocus {
                if let keyboard = field.inputView as? BlackKeyboard {
                    keyboard.update(accent)
                } else {
                    let keyboard = BlackKeyboard(target:field,accent:accent) { [weak self] in
                        self?.systemForFocus = true
                        self?.apply()
                    }
                    assign(keyboard,to:field)
                    refresh = true
                }
            } else if let keyboard = field.inputView as? BlackKeyboard {
                keyboard.stopRepeating()
                assign(nil,to:field)
                refresh = true
            }
            if refresh { field.reloadInputViews() }
        }
    }
}

// Input stays inside the focused field. Nothing reads, buffers or logs its text.
private final class BlackKeyboard:UIInputView {
    private weak var target:UIView?
    private var layout = OLEDLayout(russian:true)
    private let keys = UIStackView()
    private let restore:()->Void
    private var accent:Int
    private var repeating:Task<Void,Never>?
    private var input:UIKeyInput? { target as? UIKeyInput }
    init(target:UIView,accent:Int,restore:@escaping ()->Void) {
        self.target = target
        self.accent = accent
        self.restore = restore
        super.init(frame:CGRect(x:0,y:0,width:375,height:254),inputViewStyle:.default)
        autoresizingMask = [.flexibleWidth]
        overrideUserInterfaceStyle = .dark
        backgroundColor = .black
        layout.russian = UserDefaults.standard.string(forKey:"debug.keyboardLanguage") != "en"
        keys.translatesAutoresizingMaskIntoConstraints = false
        keys.axis = .vertical
        keys.distribution = .fillEqually
        keys.spacing = 6
        addSubview(keys)
        let guide = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            keys.topAnchor.constraint(equalTo:guide.topAnchor,constant:6),
            keys.bottomAnchor.constraint(equalTo:guide.bottomAnchor,constant:-6),
            keys.centerXAnchor.constraint(equalTo:guide.centerXAnchor),
            keys.widthAnchor.constraint(lessThanOrEqualToConstant:820),
            keys.widthAnchor.constraint(lessThanOrEqualTo:guide.widthAnchor,constant:-8)
        ])
        let width = keys.widthAnchor.constraint(equalTo:guide.widthAnchor,constant:-8)
        width.priority = .defaultHigh
        width.isActive = true
        rebuild()
    }
    required init?(coder:NSCoder) { nil }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopRepeating() }
    }
    func update(_ index:Int) {
        if index != accent { accent = index; rebuild() }
    }
    func stopRepeating() { repeating?.cancel(); repeating = nil }
    private func key(_ title:String,symbol:String? = nil,emphasis:Bool = false,action:@escaping (BlackKeyboard)->Void) -> UIButton {
        let button = UIButton(type:.system)
        button.accessibilityLabel = title
        button.layer.cornerRadius = 7
        button.layer.cornerCurve = .continuous
        button.backgroundColor = emphasis ? UIColor(Accent.fill(accent)) : UIColor(white:0.115,alpha:1)
        let ink = emphasis ? UIColor(Accent.ink(accent)) : UIColor.white
        button.tintColor = ink
        button.setTitleColor(ink,for:.normal)
        if let symbol { button.setImage(UIImage(systemName:symbol),for:.normal) }
        else {
            button.setTitle(title,for:.normal)
            button.titleLabel?.font = .systemFont(ofSize:title.count == 1 ? 21 : 15,weight:.medium)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.65
        }
        button.addAction(UIAction { [weak self] _ in if let self { action(self) } },for:.touchUpInside)
        return button
    }
    private func eraseKey() -> UIButton {
        let button = key("Удалить",symbol:"delete.left") { _ in }
        button.addAction(UIAction { [weak self] _ in
            self?.stopRepeating()
            self?.input?.deleteBackward()
            self?.repeating = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for:.milliseconds(420))
                    while !Task.isCancelled,self?.target?.isFirstResponder == true {
                        self?.input?.deleteBackward()
                        try await Task.sleep(for:.milliseconds(85))
                    }
                } catch {}
            }
        },for:.touchDown)
        button.addAction(UIAction { [weak self] _ in self?.stopRepeating() },
                         for:[.touchUpInside,.touchUpOutside,.touchCancel,.touchDragExit])
        return button
    }
    private func insert(_ text:String) {
        guard target?.isFirstResponder == true else { return }
        input?.insertText(text)
        if layout.upper { layout.upper = false; rebuild() }
    }
    private func rebuild() {
        stopRepeating()
        keys.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i,line) in layout.lines.enumerated() {
            let row = UIStackView()
            row.spacing = 4
            row.distribution = .fillEqually
            if i == 2 {
                let shift = key(layout.page == .letters ? "Сменить регистр" : "Сменить символы",
                                symbol:layout.page == .letters ? (layout.upper ? "shift.fill" : "shift") : "arrow.left.arrow.right") {
                    $0.layout.shift(); $0.rebuild()
                }
                row.addArrangedSubview(shift)
            }
            for letter in line {
                let text = String(letter)
                row.addArrangedSubview(key(text) { $0.insert(text) })
            }
            if i == 2 { row.addArrangedSubview(eraseKey()) }
            keys.addArrangedSubview(row)
        }
        let bottom = UIStackView()
        bottom.spacing = 4
        let numeric = key(layout.page == .letters ? "123" : (layout.russian ? "АБВ" : "ABC")) {
            $0.layout.numbers(); $0.rebuild()
        }
        let language = key(layout.russian ? "EN" : "РУ") { board in
            board.layout.language()
            UserDefaults.standard.set(board.layout.russian ? "ru" : "en",forKey:"debug.keyboardLanguage")
            board.rebuild()
        }
        let system = key("iOS") { $0.restore() }
        system.accessibilityLabel = "Системная клавиатура"
        let space = key(layout.russian ? "Пробел" : "Space") { $0.insert(" ") }
        let enter = key(target is UITextView ? "Новая строка" : "Готово",symbol:target is UITextView ? "return" : "checkmark",emphasis:true) { board in
            if board.target is UITextView { board.insert("\n") }
            else {
                (board.target as? UITextField)?.sendActions(for:.editingDidEndOnExit)
                board.target?.resignFirstResponder()
            }
        }
        let hide = key("Скрыть клавиатуру",symbol:"keyboard.chevron.compact.down") { $0.target?.resignFirstResponder() }
        for button in [numeric,language,system,space,enter,hide] {
            bottom.addArrangedSubview(button)
            if button !== space { button.widthAnchor.constraint(equalTo:bottom.widthAnchor,multiplier:0.133).isActive = true }
        }
        keys.addArrangedSubview(bottom)
    }
}
#endif
