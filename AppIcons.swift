import Foundation

private let palettes = IslandBadge.palettes

#if ICON_BUILD
import CoreGraphics
import ImageIO

@main enum GenerateAppIcons {
    static func main() throws {
        precondition(Set(IslandBadge.keys).count == 6)
        for option in palettes {
            let badge = IslandBadge(key:option.name,revision:17)
            let data = try JSONEncoder().encode(badge)
            let restored = try JSONDecoder().decode(IslandBadge.self,from:data)
            precondition(restored == badge && restored != IslandBadge(key:option.name))
            precondition(IslandBadge.identify(restored.bundleName) == option.name)
            precondition(restored.palette.name == option.name)
            precondition(restored.palette.rgb != option.background && restored.palette.trim != option.background)
            for size in ["20","29","40","60","76","83.5"] {
                precondition(IslandBadge.identify(restored.bundleName+size+"@2x.png") == option.name)
            }
            precondition(IslandBadge.resolve(saved:option.name,reported:nil) == option.name)
            precondition(IslandBadge.resolve(saved:option.name,reported:"Paper") == option.name)
        }
        precondition(IslandBadge.resolve(saved:nil,reported:"MonoDark60@3x.png") == "Noir")
        precondition(IslandBadge.resolve(saved:nil,reported:"Ember60x60") == "Ember")
        precondition(IslandBadge.resolve(saved:"missing",reported:"Sun76@2x~ipad.png") == "Sun")
        precondition(IslandBadge.resolve(saved:nil,reported:nil) == "Icon")
        precondition(IslandBadge(key:"MonoDark").palette.name == "Noir")
        precondition(IslandBadge(key:"Noir").palette.name == "Noir")
        precondition(IslandBadge(key:"MonoDark60~iphone@3x.png").palette.name == "Noir")
        precondition(IslandBadge(key:"missing").palette.name == "Icon")
        precondition(IslandBadge(key:"MonoDark").palette.rgb == 0xffffff)
        precondition(IslandBadge(key:"MonoDark").palette.background == 0)
        print("Icon selection, widget artwork identity and state round trips passed")
        let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let catalog = URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true)
        try FileManager.default.createDirectory(at:catalog,withIntermediateDirectories:true)
        let info:[String:Any] = ["author":"xcode","version":1]
        try JSONSerialization.data(withJSONObject:["info":info]).write(to:catalog.appendingPathComponent("Contents.json"))
        func image(_ file:String) -> CGImage {
            let input = CGImageSourceCreateWithURL(URL(fileURLWithPath:file) as CFURL,nil)!
            return CGImageSourceCreateImageAtIndex(input,0,nil)!
        }
        let site = image("SiteIcon.png")
        
        let color = CGColorSpace(name:CGColorSpace.sRGB)!
        let format = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        func context(_ n:Int) -> CGContext {
            CGContext(data:nil,width:n,height:n,bitsPerComponent:8,bytesPerRow:4*n,space:color,bitmapInfo:format)!
        }
        // Both the white letter and blue brackets have a full blue channel.
        for palette in palettes {
            var source = site
            if palette.name != "Icon" {
                let w = site.width
                let ctx = context(w)
                ctx.draw(site,in:CGRect(x:0,y:0,width:w,height:w))
                let ptr = ctx.data!.assumingMemoryBound(to:UInt8.self)
                let bg = Int(ptr[2])
                precondition(bg < 200)
                for i in 0..<(w*w) {
                    let alpha = max(0,Int(ptr[i*4+2])-bg)
                    for ch in 0..<3 {
                        let shift = (2-ch)*8
                        let a = Int((palette.rgb >> shift) & 255)
                        let b = Int((palette.background >> shift) & 255)
                        ptr[i*4+ch] = UInt8((b*(255-bg-alpha)+a*alpha)/(255-bg))
                    }
                }
                source = ctx.makeImage()!
            }
            let basename = IslandBadge(key:palette.name).bundleName
            let catalogKey = basename == "Icon" ? "AppIcon" : basename
            let set = catalog.appendingPathComponent(catalogKey+".appiconset",isDirectory:true)
            try FileManager.default.createDirectory(at:set,withIntermediateDirectories:true)
            // Ship both the system catalog and standalone variants. A re-signer
            // may edit the catalog, but should not strand the smaller icon slots.
            for (file,size) in [("20",20),("20@2x",40),("20@3x",60),
                                ("29",29),("29@2x",58),("29@3x",87),
                                ("40",40),("40@2x",80),("40@3x",120),
                                ("60",60),("60@2x",120),("60@3x",180),
                                ("76",76),("76@2x",152),("83.5@2x",167),("1024",1024)] {
                let ctx = context(size)
                ctx.interpolationQuality = .high
                ctx.draw(source,in:CGRect(x:0,y:0,width:size,height:size))
                let url = size == 1024 ? set.appendingPathComponent("Icon.png") : root.appendingPathComponent(basename+file+".png")
                let out = CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil)!
                CGImageDestinationAddImage(out,ctx.makeImage()!,nil)
                precondition(CGImageDestinationFinalize(out))
                if size == 180 {
                    try Data(contentsOf:url).write(to:root.appendingPathComponent("Preview-"+palette.name+".png"))
                }
            }
            let icon = ["filename":"Icon.png","idiom":"universal","platform":"ios","size":"1024x1024"]
            let contents:[String:Any] = ["images":[icon],"info":info]
            try JSONSerialization.data(withJSONObject:contents).write(to:set.appendingPathComponent("Contents.json"))
        }
        let file = root.appendingPathComponent("Info.plist")
        var plist = try PropertyListSerialization.propertyList(from:Data(contentsOf:file),format:nil) as! [String:Any]
        for ipad in [true,false] {
            var variants = [String:Any]()
            let sizes = (ipad ? ["60","76","83.5"] : ["60"]) + ["40","29","20"]
            for item in palettes.dropFirst() {
                let basename = IslandBadge(key:item.name).bundleName
                variants[basename] = ["CFBundleIconName":basename,"CFBundleIconFiles":sizes.map{basename+$0}] as [String:Any]
            }
            plist[ipad ? "CFBundleIcons~ipad" : "CFBundleIcons"] = [
                "CFBundlePrimaryIcon":["CFBundleIconName":"AppIcon","CFBundleIconFiles":sizes.map{"Icon"+$0}] as [String:Any],
                "CFBundleAlternateIcons":variants
            ] as [String:Any]
        }
        try PropertyListSerialization.data(fromPropertyList:plist,format:.xml,options:0).write(to:file,options:.atomic)
        print("Icon catalog checks passed")
    }
}
#else
import SwiftUI
@MainActor enum ChosenIcon {
    // On upgrade a previous build may not have stored the selection. Capture
    // a known system variant while foregrounded, before a background update
    // where UIKit may report nil. An explicit choice wins for this session.
    private static let preference = "icon.confirmed.v2"
    private static var confirmedHere:String?
    static var name:String {
        if let confirmedHere { return confirmedHere }
        return IslandBadge.resolve(saved:UserDefaults.standard.string(forKey:preference),
                                   reported:UIApplication.shared.alternateIconName)
    }
    static func rememberInstalledVariant() {
        guard confirmedHere == nil,
              let key = IslandBadge.identify(UIApplication.shared.alternateIconName),key != "Icon",
              UserDefaults.standard.string(forKey:preference) != key else { return }
        UserDefaults.standard.set(key,forKey:preference)
    }
    static func confirm(_ key:String) {
        confirmedHere = key
        UserDefaults.standard.set(key,forKey:preference)
        IslandController.shared.iconChanged()
    }
}
struct IconPicker:View {
    @AppStorage("accent") private var accent = Accent.standard
    @State private var active = ChosenIcon.name
    @State private var changing = false
    @State private var details = ""
    @State private var error = false
    @Environment(\.scenePhase) private var phase
    private func preview(_ key:String) -> Image {
        for name in ["Preview-"+key,key+"60@3x",key+"60@2x"] {
            if let path = Bundle.main.path(forResource:name,ofType:"png"),let icon = UIImage(contentsOfFile:path) {
                return Image(uiImage:icon).renderingMode(.original)
            }
        }
        return Image(systemName:"app.fill")
    }
    private var restriction:String? {
        guard #available(iOS 26.1, *) else {
            return UIDevice.current.userInterfaceIdiom == .pad
                ? "Смена иконок не поддерживается на версиях iPadOS ниже 26.1."
                : "Смена иконок не поддерживается на версиях iOS ниже 26.1."
        }
        return UIApplication.shared.supportsAlternateIcons ? nil : "Для этой установки iOS не разрешает смену иконки."
    }
    func change(_ key:String) {
        guard restriction == nil,!changing else { return }
        let system = UIApplication.shared.alternateIconName
        // Allow reapplying a previously confirmed choice after re-signing.
        if key == active && (key == "Icon" ? system == nil : IslandBadge.identify(system) == key) {
            ChosenIcon.confirm(key)
            return
        }
        let name = IslandBadge(key:key).bundleName
        if key != "Icon" {
            let icons = Bundle.main.object(forInfoDictionaryKey:"CFBundleIcons") as? [String:Any]
            let variants = icons?["CFBundleAlternateIcons"] as? [String:Any]
            guard variants?[name] != nil,
                  FileManager.default.fileExists(atPath:Bundle.main.bundleURL.appendingPathComponent(name+"60@3x.png").path) else {
                details = "В установленной копии нет ресурсов для этой иконки. Проверьте параметры подписи IPA."
                EventLog.shared.write(.app,"Нет ресурсов сменной иконки",failed:true)
                error = true
                return
            }
        }
        changing = true
        UIApplication.shared.setAlternateIconName(key == "Icon" ? nil : name) { problem in
            DispatchQueue.main.async {
                changing = false
                if let issue = problem as NSError? {
                    details = "\(issue.localizedDescription) (\(issue.domain), код \(issue.code))"
                    EventLog.shared.write(.app,"Ошибка смены иконки",error:issue)
                    error = true
                    active = ChosenIcon.name
                } else {
                    ChosenIcon.confirm(key)
                    active = key
                    EventLog.shared.write(.app,"iOS приняла смену иконки")
                }
            }
        }
    }
    var body:some View {
        let reason = restriction
        let locked = reason != nil
        let selection = locked ? Color.secondary : Accent.color(accent)
        AppList {
            Section {
            ForEach(palettes.indices,id:\.self) { i in
                let entry = palettes[i]
                Button { change(entry.name) } label: {
                    HStack(spacing:16) {
                        preview(entry.name).resizable().frame(width:58,height:58)
                            .clipShape(RoundedRectangle(cornerRadius:13,style:.continuous))
                            .overlay(RoundedRectangle(cornerRadius:13).stroke(Color.primary.opacity(0.15)))
                            .grayscale(locked ? 1 : 0)
                            .opacity(locked ? 0.45 : 1)
                        Text(entry.label).foregroundStyle(locked ? Color.secondary : (entry.name == active ? selection : Color.primary))
                        Spacer()
                        if entry.name == active { Image(systemName:"checkmark.circle.fill").font(.title2).foregroundStyle(selection) }
                    }.frame(minHeight:68).contentShape(Rectangle())
                }.disabled(changing || locked).accessibilityAddTraits(active == entry.name ? .isSelected : [])
            }
            } footer: { if let reason { Text(reason) } }
        }.oledSurface().navigationTitle("Иконка приложения").navigationBarTitleDisplayMode(.inline)
        .onChange(of:phase) { _,state in if state == .active && !changing { active = ChosenIcon.name } }
        .alert("Не удалось сменить иконку",isPresented:$error) { Button("Закрыть") {} } message: { Text(details) }
    }
}
#endif
