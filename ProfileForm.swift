import Foundation
#if PROFILE_TESTS
typealias Object = [String:Any]
#endif

// The displacement is a fraction of the crop square, independent of screen size.
struct AvatarCrop:Equatable {
    var turns = 0
    var reflected = false
    var scale:CGFloat = 1
    // Both displacements use the crop diameter as the unit. Offset is the
    // image centre relative to the aperture, never relative to the screen.
    var offset = CGSize.zero
    var aperture = CGSize.zero
    static let diameter:CGFloat = 0.78
    func circle(_ side:CGFloat) -> CGRect {
        let d = side * Self.diameter
        return CGRect(x:(side-d)/2 + aperture.width*d,y:(side-d)/2 + aperture.height*d,width:d,height:d)
    }
    func limit(_ size:CGSize) -> CGFloat { min(8,max(1,min(size.width,size.height)/120)) }
    private func pixelSide(_ size:CGSize) -> CGFloat {
        max(1,(min(size.width,size.height)/scale).rounded())
    }
    func adjusted(_ source:CGSize,magnification:CGFloat = 1,drag:CGSize = .zero,anchor:CGSize = .zero) -> AvatarCrop {
        var next = self
        next.scale = min(limit(source),max(1,scale*magnification))
        let side = next.pixelSide(source)
        let ratio = pixelSide(source)/side
        let horizontal = (turns % 2 == 0 ? source.width : source.height)/side
        let vertical = (turns % 2 == 0 ? source.height : source.width)/side
        func clamp(_ value:CGFloat,_ extent:CGFloat) -> CGFloat {
            let bound = max(0,(extent-1)/2)
            return min(bound,max(-bound,value))
        }
        next.offset = CGSize(width:clamp(offset.width*ratio+anchor.width*(1-ratio)+drag.width,horizontal),
                             height:clamp(offset.height*ratio+anchor.height*(1-ratio)+drag.height,vertical))
        return next
    }
    func movingCircle(_ source:CGSize,by delta:CGSize) -> Self {
        let margin = (1/Self.diameter-1)/2
        let dx = min(margin,max(-margin,aperture.width+delta.width))-aperture.width
        let dy = min(margin,max(-margin,aperture.height+delta.height))-aperture.height
        // Stop at the edge of the photo, even if the screen has room left.
        var next = adjusted(source,drag:CGSize(width:-dx,height:-dy))
        next.aperture = CGSize(width:aperture.width+offset.width-next.offset.width,
                               height:aperture.height+offset.height-next.offset.height)
        return next
    }
    // Project the visible square back into oriented source pixels. The
    // preview, confirmation thumbnail and JPEG use this exact integral rect.
    func pixels(_ source:CGSize) -> CGRect {
        let side = pixelSide(source)
        var x = reflected ? -offset.width : offset.width
        var y = offset.height
        for _ in 0..<turns { (x,y) = (y,-x) }
        func origin(_ extent:CGFloat,_ shift:CGFloat) -> CGFloat {
            min(extent-side,max(0,((extent-side)/2-shift*side).rounded()))
        }
        return CGRect(x:origin(source.width,x),y:origin(source.height,y),width:side,height:side)
    }
    func displayOffset(_ source:CGSize) -> CGSize {
        let rect = pixels(source)
        var x = (source.width/2-rect.midX)/rect.width
        var y = (source.height/2-rect.midY)/rect.height
        for _ in 0..<turns { (x,y) = (-y,x) }
        return CGSize(width:reflected ? -x : x,height:y)
    }
    mutating func rotate() {
        turns = (turns + (reflected ? 3 : 1)) % 4
        offset = CGSize(width:-offset.height,height:offset.width)
    }
    mutating func flip() {
        reflected.toggle()
        offset.width = -offset.width
    }
}

struct ProfileFields:Equatable {
    let uid:Int
    let name:String
    let gender:Int
    let about:String
    let avatar:String?
    init?(_ data:Object,uid:Int) {
        guard number(data["id"]) == uid,let name = data["username"] as? String,
              let gender = number((data["gender"] as? Object)?["id"]) ?? number(data["gender"]),
              data["about"] is String || data["about"] is NSNull else { return nil }
        self.uid = uid
        self.name = name
        self.gender = gender
        self.about = data["about"] as? String ?? ""
        self.avatar = (data["avatar"] as? Object)?["filename"] as? String
    }
    func payload(name:String,about:String,photo:String?) -> Object {
        var data:Object = ["update_type":"info","username":name,"gender":gender,"about":about]
        if let photo { data["avatar"] = photo }
        return data
    }
    static func multipart(_ jpeg:Data,boundary:String) -> Data {
        var data = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"content\"; filename=\"avatar.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        data.append(jpeg)
        data.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return data
    }
}

#if PROFILE_TESTS
@main enum ProfileChecks {
    static func main() {
        let row:Object = ["id":7,"username":"Тест","gender":["id":0],"about":NSNull()]
        precondition(ProfileFields(row,uid:8) == nil)
        let fields = ProfileFields(row,uid:7)!
        let edit = fields.payload(name:"Новое",about:"Описание",photo:nil)
        precondition(edit["avatar"] == nil && edit["cover"] == nil && edit["gender"] as? Int == 0)
        let photo = fields.payload(name:fields.name,about:fields.about,photo:"photo.jpg")
        precondition(photo["avatar"] as? String == "photo.jpg" && photo["username"] as? String == "Тест")
        let bytes = ProfileFields.multipart(Data("image".utf8),boundary:"test")
        let part = String(decoding:bytes,as:UTF8.self)
        precondition(part.contains("name=\"content\"") && part.hasSuffix("\r\n\r\nimage\r\n--test--\r\n"))
        let source = CGSize(width:1200,height:600)
        var crop = AvatarCrop().adjusted(source,drag:CGSize(width:50,height:5))
        precondition(crop.offset == CGSize(width:0.5,height:0))
        crop.rotate()
        precondition(crop.offset == CGSize(width:0,height:0.5))
        crop.flip()
        crop = crop.adjusted(source,magnification:20,drag:CGSize(width:-30,height:30))
        precondition(crop.scale == 5 && crop.offset == CGSize(width:-2,height:4.5))
        crop = crop.adjusted(source,magnification:0.01)
        precondition(crop.scale == 1 && crop.offset.width == 0 && crop.offset.height == 0.5)
        let initial = crop
        for _ in 0..<4 { crop.rotate() }
        precondition(crop == initial)
        crop.flip(); crop.flip()
        precondition(crop == initial)
        let two = AvatarCrop().adjusted(source,magnification:2)
        precondition(two.pixels(source) == CGRect(x:450,y:150,width:300,height:300))
        let moved = two.movingCircle(source,by:CGSize(width:0.1,height:-0.1))
        precondition(moved.pixels(source) == CGRect(x:480,y:120,width:300,height:300))
        let focus = CGSize(width:0.25,height:-0.1)
        let anchored = AvatarCrop().adjusted(source,magnification:2,anchor:focus)
        precondition(anchored.pixels(source) == CGRect(x:525,y:120,width:300,height:300))
        for size in [source,CGSize(width:601,height:1227),CGSize(width:120,height:120),CGSize(width:2048,height:2048)] {
            for zoom:CGFloat in [1,1.4,2,2.33,4,5.73,8] {
                for shift:CGFloat in [-10,-0.16,0,0.12,10] {
                    var state = AvatarCrop().adjusted(size,magnification:zoom,drag:CGSize(width:shift,height:-shift))
                    state = state.movingCircle(size,by:CGSize(width:1,height:-1))
                    let frame = state.circle(350)
                    precondition(frame.minX >= -0.001 && frame.minY >= -0.001 && frame.maxX <= 350.001 && frame.maxY <= 350.001)
                    let region = state.pixels(size)
                    precondition(CGRect(origin:.zero,size:size).contains(region) && region.width >= 120 && region.width == region.height)
                    for _ in 0..<2 {
                        for _ in 0..<4 {
                            precondition(state.pixels(size) == region)
                            let actual = state.displayOffset(size)
                            precondition(abs(actual.width-state.offset.width) < 1/region.width && abs(actual.height-state.offset.height) < 1/region.width)
                            state.rotate()
                        }
                        state.flip()
                    }
                }
            }
        }
        print("Avatar pixel selection, pinch anchor, edge clamps and preview checks passed")
        print("Avatar crop, scale, rotation and reflection checks passed")
        print("Profile edit and avatar request checks passed")
    }
}
#else
import PhotosUI
import SwiftUI
import ImageIO

@MainActor private extension Service {
    func profileFields(_ uid:Int) async throws -> ProfileFields {
        guard user == uid,!Privacy.isOn else { throw Problem("Профиль недоступен.") }
        let reply = try await request("/user/\(uid)",fields:["about","gender","background"])
        guard user == uid,let data = reply["data"] as? Object,let result = ProfileFields(data,uid:uid) else {
            throw Problem("Не удалось получить все поля профиля. Изменения не отправлены.")
        }
        return result
    }
    func saveFields(_ original:ProfileFields,name:String,about:String,jpeg:Data?) async throws {
        let uid = original.uid
        let latest = try await profileFields(uid)
        guard latest == original else { throw Problem("Профиль уже изменился. Откройте настройки профиля заново.") }
        var photo:String?
        if let jpeg {
            let result = try await request("/upload/image/avatar",profileID:uid,jpeg:jpeg)
            guard let file = (result["data"] as? Object)?["filename"] as? String,!file.isEmpty else {
                throw Problem("Сервер не подтвердил загрузку аватара.")
            }
            photo = file
        }
        try Task.checkCancellation()
        let body = original.payload(name:name,about:about,photo:photo)
        let reply = try await request("/user/\(uid)",body:body,profileID:uid)
        guard user == uid,let result = reply["data"] as? Object,number(result["id"]) == uid,
              let saved = result["username"] as? String else {
            throw Problem("Сервер не подтвердил изменения. Обновите профиль перед повтором.")
        }
        self.name = saved
        if let path = (result["avatar"] as? Object)?["url"] as? String,path.hasPrefix("https://") {
            avatar = URL(string:path)
        }
    }
}

struct EditAccount:View {
    let uid:Int
    let photoOnly:Bool
    @EnvironmentObject private var api:Service
    @Environment(\.dismiss) private var dismiss
    @AppStorage("privateReading") private var incognito = false
    @State private var baseline:ProfileFields?
    @State private var name = ""
    @State private var about = ""
    @State private var picker:PhotosPickerItem?
    @State private var jpeg:Data?
    @State private var issue:String?
    @State private var busy = false
    @State private var processing = false
    @State private var confirm = false
    @State private var attempt = 0

    private var trimmed:String { name.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var changed:Bool {
        guard let baseline,!trimmed.isEmpty else { return false }
        return photoOnly ? jpeg != nil : trimmed != baseline.name || about != baseline.about
    }
    @State private var draft:AvatarDraft?
    @State private var editing:AvatarDraft?
    private nonisolated static func decodePhoto(_ input:Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(input as CFData,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:2048
              ] as CFDictionary) else { throw Problem("Выберите другое изображение.") }
        let side = min(image.width,image.height)
        guard side >= 120 else { throw Problem("Нужно изображение минимум 120 × 120 пикселей.") }
        return image
    }
    var body:some View {
        AppForm {
            if let message = issue {
                Section {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                    if baseline == nil { AccentButton("Повторить") { attempt += 1 } }
                }
            }
            if baseline != nil {
                if photoOnly {
                    Section {
                        HStack {
                            Spacer()
                            Group {
                                if let jpeg,let image = UIImage(data:jpeg) { Image(uiImage:image).resizable().scaledToFill() }
                                else { BookCover(url:api.avatar) }
                            }.frame(width:128,height:128).clipShape(Circle())
                            Spacer()
                        }
                        PhotosPicker(selection:$picker,matching:.images) { AccentRow("Выбрать фото",systemImage:"photo") }
                        if let draft {
                            AccentButton("Изменить кадр",systemImage:"crop") { editing = draft }.disabled(processing)
                        }
                        if processing { ProgressView() }
                    } footer: { Text("После выбора фото настройте кадр. Пока вы не нажмёте «Сохранить», аватар в профиле останется прежним.") }
                } else {
                    Section("Имя пользователя") { TextField("Имя",text:$name).appInput("ranobelib.input.name").autocorrectionDisabled().textInputAutocapitalization(.never) }
                    Section("О себе") { TextField("Описание",text:$about,axis:.vertical).appInput("ranobelib.input.about").lineLimit(4...12) }
                }
                Section {
                    AccentButton("Сохранить") { confirm = true }.disabled(!changed || processing || api.online != true)
                    if busy { ProgressView("Сохранение…") }
                    if api.online == false { Text(ConnectionNotice.offline).foregroundStyle(.secondary) }
                }
            } else if issue == nil { ProgressView("Загрузка профиля…") }
        }
        .disabled(busy).oledSurface()
        .navigationTitle(photoOnly ? "Аватар" : "Редактирование профиля").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(busy)
        .task(id:attempt) {
            issue = nil
            do {
                let current = try await api.profileFields(uid)
                name = current.name
                about = current.about
                baseline = current
            } catch { issue = api.explain(error) }
        }
        .task(id:picker) {
            guard let picker else { return }
            processing = true
            issue = nil
            defer { if !Task.isCancelled { processing = false; self.picker = nil } }
            do {
                guard let data = try await picker.loadTransferable(type:Data.self) else { throw Problem("Не удалось прочитать фото.") }
                try Task.checkCancellation()
                let image = try await Task.detached(priority:.userInitiated) { try Self.decodePhoto(data) }.value
                try Task.checkCancellation()
                editing = AvatarDraft(image:image)
            } catch { if !Task.isCancelled { issue = "Не удалось подготовить фото. Выберите другое изображение размером от 120 × 120." } }
        }
        .fullScreenCover(item:$editing) { photo in
            AvatarEditor(photo:photo) { result,bytes in
                draft = result
                jpeg = bytes
                issue = nil
            }
        }
        .onChange(of:api.user) { _,user in if user != uid { dismiss() } }
        .onChange(of:incognito) { _,value in if value { dismiss() } }
        .alert(photoOnly ? "Заменить аватар на RanobeLib?" : "Сохранить профиль на RanobeLib?",isPresented:$confirm) {
            Button("Отмена",role:.cancel) {}
            Button("Сохранить") {
                guard let baseline,!busy,changed else { return }
                busy = true
                issue = nil
                Task {
                    defer { busy = false }
                    do {
                        try await api.saveFields(baseline,name:photoOnly ? baseline.name : trimmed,about:about,jpeg:jpeg)
                        dismiss()
                    } catch { issue = api.explain(error) }
                }
            }
        }
    }
}

private struct AvatarDraft:Identifiable {
    let id = UUID()
    let image:CGImage
    var crop = AvatarCrop()
    var size:CGSize { CGSize(width:image.width,height:image.height) }
    @MainActor func render() -> Data? {
        guard let region = image.cropping(to:crop.pixels(size)) else { return nil }
        let side = min(512,CGFloat(region.width))
        let bounds = CGRect(x:0,y:0,width:side,height:side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size:bounds.size,format:format).jpegData(withCompressionQuality:0.92) { renderer in
            UIColor.white.setFill()
            renderer.fill(bounds)
            let ctx = renderer.cgContext
            ctx.interpolationQuality = .high
            ctx.translateBy(x:side/2,y:side/2)
            ctx.scaleBy(x:crop.reflected ? -1 : 1,y:1)
            ctx.rotate(by:CGFloat(crop.turns) * .pi / 2)
            UIImage(cgImage:region).draw(in:CGRect(x:-side/2,y:-side/2,width:side,height:side))
        }
    }
}

// Keep gesture coordinates in a fixed view, independent of the transformed
// image. A pinch owns both scale and centroid motion until the fingers lift.
private struct AvatarGestures:UIViewRepresentable {
    @Binding var crop:AvatarCrop
    let size:CGSize
    func makeUIView(context:Context) -> Surface { Surface(self) }
    func updateUIView(_ ui:Surface,context:Context) { ui.model = self }

    final class Surface:UIView,UIGestureRecognizerDelegate {
        var model:AvatarGestures
        private var base = AvatarCrop()
        private var start = CGPoint.zero
        private var movingRing = false
        private var panning = false
        private var pinching = false
        init(_ value:AvatarGestures) {
            model = value
            super.init(frame:.zero)
            let pan = UIPanGestureRecognizer(target:self,action:#selector(drag(_:)))
            pan.maximumNumberOfTouches = 1
            let pinch = UIPinchGestureRecognizer(target:self,action:#selector(zoom(_:)))
            pan.delegate = self
            pinch.delegate = self
            addGestureRecognizer(pan)
            addGestureRecognizer(pinch)
            isMultipleTouchEnabled = true
        }
        required init?(coder:NSCoder) { fatalError() }
        func gestureRecognizer(_ g:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith other:UIGestureRecognizer) -> Bool {
            g.view === self && other.view === self
        }
        @objc private func drag(_ g:UIPanGestureRecognizer) {
            guard !pinching,bounds.width > 0 else { return }
            let delta = g.translation(in:self)
            if g.state == .began {
                base = model.crop
                let ring = base.circle(bounds.width)
                let finger = g.location(in:self)
                let radius = hypot(finger.x-delta.x-ring.midX,finger.y-delta.y-ring.midY)
                movingRing = abs(radius-ring.width/2) <= 22
                panning = true
            }
            guard panning else { return }
            guard g.state == .began || g.state == .changed || g.state == .ended else { panning = false; return }
            let d = base.circle(bounds.width).width
            let shift = CGSize(width:delta.x/d,height:delta.y/d)
            model.crop = movingRing ? base.movingCircle(model.size,by:shift) : base.adjusted(model.size,drag:shift)
            if g.state == .ended { panning = false }
        }
        @objc private func zoom(_ g:UIPinchGestureRecognizer) {
            if g.state == .began {
                pinching = true
                panning = false
                base = model.crop
                start = g.location(in:self)
            }
            guard pinching else { return }
            guard g.state == .began || g.state == .changed else { pinching = false; return }
            guard g.numberOfTouches >= 2,bounds.width > 0 else { return }
            let ring = base.circle(bounds.width)
            let focal = CGSize(width:(start.x-ring.midX)/ring.width,height:(start.y-ring.midY)/ring.height)
            let now = g.location(in:self)
            let shift = CGSize(width:(now.x-start.x)/ring.width,height:(now.y-start.y)/ring.height)
            model.crop = base.adjusted(model.size,magnification:g.scale,drag:shift,anchor:focal)
        }
    }
}

private struct AvatarEditor:View {
    @State private var photo:AvatarDraft
    @State private var cropError = false
    @Environment(\.dismiss) private var dismiss
    @AppStorage("accent") private var index = Accent.standard
    let done:(AvatarDraft,Data)->Void
    init(photo:AvatarDraft,done:@escaping (AvatarDraft,Data)->Void) {
        _photo = State(initialValue:photo)
        self.done = done
    }
    private func frameView(_ side:CGFloat) -> some View {
        let crop = photo.crop
        let circle = crop.circle(side)
        let d = circle.width
        let shift = crop.displayOffset(photo.size)
        let factor = d/crop.pixels(photo.size).width
        let rect = CGRect(x:0,y:0,width:side,height:side)
        return Color(white:0.14).frame(width:side,height:side)
            .overlay {
                Image(decorative:photo.image,scale:1).resizable()
                    .frame(width:photo.size.width*factor,height:photo.size.height*factor).background(.white)
                    .rotationEffect(.degrees(Double(crop.turns)*90))
                    .scaleEffect(x:crop.reflected ? -1 : 1,y:1)
                    .position(x:circle.midX+shift.width*d,y:circle.midY+shift.height*d)
            }
            .clipped()
            .overlay {
                Path { p in p.addRect(rect); p.addEllipse(in:circle) }
                    .fill(.black.opacity(0.58),style:FillStyle(eoFill:true))
                Circle().strokeBorder(.white.opacity(0.95),lineWidth:1.5)
                    .frame(width:d,height:d).position(x:circle.midX,y:circle.midY)
            }
            .overlay { AvatarGestures(crop:$photo.crop,size:photo.size).frame(width:side,height:side) }
            .accessibilityLabel("Кадр аватара")
    }
    @ViewBuilder private var preview:some View {
        if let region = photo.image.cropping(to:photo.crop.pixels(photo.size)) {
            Image(decorative:region,scale:1).resizable()
                .frame(width:58,height:58)
                .rotationEffect(.degrees(Double(photo.crop.turns)*90))
                .scaleEffect(x:photo.crop.reflected ? -1 : 1,y:1)
                .background(.white).clipShape(Circle()).accessibilityLabel("Результат обрезки")
        }
    }
    private var controls:some View {
        VStack(spacing:16) {
            HStack(spacing:14) {
                preview
                Text("Тяните за ободок, чтобы переместить круг. Внутри круга двигайте фото. Для увеличения разведите два пальца.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            let limit = photo.crop.limit(photo.size)
            if limit > 1 {
                HStack {
                    Image(systemName:"minus.magnifyingglass")
                    Slider(value:Binding(get:{ photo.crop.scale },set:{ value in
                        photo.crop = photo.crop.adjusted(photo.size,magnification:value/photo.crop.scale)
                    }),in:1...limit).accessibilityLabel("Масштаб")
                    Image(systemName:"plus.magnifyingglass")
                }
            }
            HStack(spacing:24) {
                Button { photo.crop.rotate() } label: { Image(systemName:"rotate.right").frame(width:44,height:44) }.accessibilityLabel("Повернуть на 90 градусов")
                Button { photo.crop.flip() } label: { Image(systemName:"arrow.left.and.right.righttriangle.left.righttriangle.right").frame(width:44,height:44) }.accessibilityLabel("Отразить по горизонтали")
                Button("Сбросить") { photo.crop = AvatarCrop() }.disabled(photo.crop == AvatarCrop())
            }.buttonStyle(.borderless)
        }.padding(.horizontal,16).frame(maxWidth:480)
    }
    var body:some View {
        NavigationStack {
            GeometryReader { area in
                let wide = area.size.width > area.size.height * 1.25
                let side = max(1,min(540,wide ? area.size.width*0.49 : area.size.width-24,
                                     wide ? area.size.height-12 : area.size.height*0.62))
                let layout = wide ? AnyLayout(HStackLayout(spacing:8)) : AnyLayout(VStackLayout(spacing:16))
                layout {
                    frameView(side)
                    ScrollView { controls }.scrollBounceBehavior(.basedOnSize)
                }.frame(maxWidth:.infinity,maxHeight:.infinity).padding(.vertical,6)
            }.oledSurface(plain:true).navigationTitle("Кадрирование").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { AccentButton("Отмена") { dismiss() } }
                ToolbarItem(placement:.confirmationAction) {
                    AccentButton("Готово") {
                        guard let bytes = photo.render() else { cropError = true; return }
                        done(photo,bytes)
                        dismiss()
                    }
                }
            }
        }.tint(Accent.color(index))
        .alert("Не удалось обрезать фото",isPresented:$cropError) { Button("OK",role:.cancel) {} }
    }
}
#endif
