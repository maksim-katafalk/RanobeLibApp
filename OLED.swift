import SwiftUI

extension EnvironmentValues {
    @Entry var appOLED:Bool = false
}

// A row background is a list trait. Set it on the rows inside each container
// so it also reaches lazy rows, leaving standard list styles intact when off.
struct AppList<Rows:View>:View {
    @Environment(\.appOLED) private var oled
    let rows:Rows
    init(@ViewBuilder content:()->Rows) { rows = content() }
    init<Data:RandomAccessCollection,Row:View>(_ data:Data,@ViewBuilder content:@escaping (Data.Element)->Row)
        where Data.Element:Identifiable,Rows == ForEach<Data,Data.Element.ID,Row> {
        rows = ForEach(data,content:content)
    }
    var body:some View {
        List { rows.listRowBackground(oled ? Color.black : nil) }
    }
}

struct AppForm<Rows:View>:View {
    @Environment(\.appOLED) private var oled
    @ViewBuilder let rows:Rows
    var body:some View {
        Form { rows.listRowBackground(oled ? Color.black : nil) }
    }
}

private struct OLEDSurface:ViewModifier {
    @Environment(\.appOLED) private var oled
    @AppStorage("accent") private var accent = Accent.standard
    let plain:Bool
    func body(content:Content) -> some View {
        content.tint(Accent.color(accent))
            .scrollContentBackground(oled || plain ? .hidden : .automatic)
            // Large titles scroll with the content. Leave their scroll edge
            // automatic so an opaque bar cannot cover the title on iOS 26.
            .toolbarColorScheme(oled ? .dark : nil,for:.navigationBar)
            .background {
                // Keep content identity, selection, scroll and focus on a live toggle.
                if oled {
                    Color.black.ignoresSafeArea()
                        .presentationBackground(Color.black)
                        .preferredColorScheme(.dark)
                        .toolbarBackground(Color.black,for:.tabBar)
                        .toolbarBackground(.visible,for:.tabBar)
                } else if plain {
                    Color(uiColor:.systemBackground).ignoresSafeArea()
                }
            }
    }
}

// Full-bleed pages can be white or black regardless of the app theme.
// Match the native inline bar and status area to the interface, not the paper.
struct ReaderNavigationBar:ViewModifier {
    @Environment(\.appOLED) private var oled
    @Environment(\.colorScheme) private var scheme
    let visible:Bool

    func body(content:Content) -> some View {
        let visibility:Visibility = visible ? .visible : .hidden
        let appearance:ColorScheme = oled ? .dark : scheme
        let backdrop:Color = appearance == .dark ? .black : .white
        content
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(visibility,for:.navigationBar)
            .toolbarBackground(backdrop.opacity(oled ? 1 : 0.96),for:.navigationBar)
            .toolbarBackground(visibility,for:.navigationBar)
            .toolbarColorScheme(appearance,for:.navigationBar)
    }
}

private struct AppCard:ViewModifier {
    @Environment(\.appOLED) private var oled
    let radius:CGFloat
    let enabled:Bool
    func body(content:Content) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        content.background(enabled ? (oled ? Color.black : Color(uiColor:.secondarySystemBackground)) : .clear,in:shape)
            .overlay {
                if oled && enabled { shape.strokeBorder(.white.opacity(0.18),lineWidth:0.7).allowsHitTesting(false) }
            }
    }
}

private struct AppPanel<S:ShapeStyle>:ViewModifier {
    @Environment(\.appOLED) private var oled
    let standard:S
    func body(content:Content) -> some View {
        content.background(oled ? AnyShapeStyle(Color.black) : AnyShapeStyle(standard))
    }
}
private struct ShapedPanel<S:ShapeStyle,B:InsettableShape>:ViewModifier {
    @Environment(\.appOLED) private var oled
    let style:S
    let shape:B
    func body(content:Content) -> some View {
        content.background(oled ? AnyShapeStyle(Color.black) : AnyShapeStyle(style),in:shape)
            .overlay {
                if oled { shape.strokeBorder(.white.opacity(0.18),lineWidth:0.7).allowsHitTesting(false) }
            }
    }
}
extension View {
    func appPanel<S:ShapeStyle,B:InsettableShape>(_ style:S,in shape:B) -> some View {
        modifier(ShapedPanel(style:style,shape:shape))
    }
    func oledSurface(plain:Bool = false) -> some View { modifier(OLEDSurface(plain:plain)) }
    func appCard(_ radius:CGFloat,enabled:Bool = true) -> some View { modifier(AppCard(radius:radius,enabled:enabled)) }
    func appPanel<S:ShapeStyle>(_ style:S) -> some View { modifier(AppPanel(standard:style)) }
}
