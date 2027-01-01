import SwiftUI
import WebKit
import ImageIO

enum NovelImages {
    static func embed(_ source:[Leaf],wifi:Bool) async throws -> [Leaf] {
        var rows = source
        var total = 0
        for i in rows.indices {
            guard let path = rows[i].illustration,let link = NovelParser.imageURL(path),let url = URL(string:link) else { continue }
            try Task.checkCancellation()
            guard !Privacy.isOn else { throw CancellationError() }
            var req = URLRequest(url:url,timeoutInterval:35)
            req.httpShouldHandleCookies = false
            req.allowsCellularAccess = !wifi
            req.setValue("https://ranobelib.me/",forHTTPHeaderField:"Referer")
            let (bytes,response) = try await URLSession.shared.data(for:req)
            total += bytes.count
            guard total < 48*1024*1024,(response as? HTTPURLResponse)?.statusCode == 200,
                  let type = response.mimeType,["image/png","image/jpeg","image/webp","image/gif","image/avif"].contains(type),
                  let image = CGImageSourceCreateWithData(bytes as CFData,nil),CGImageSourceGetCount(image)>0 else {
                throw Problem("Не удалось сохранить иллюстрацию. Повторите загрузку главы.")
            }
            rows[i].illustration = "data:"+type+";base64,"+bytes.base64EncodedString()
        }
        return rows
    }
}

struct NovelView:UIViewRepresentable {
    let rows:[Leaf]
    let mode:Int
    let page:Int
    let jump:Int
    let paper:Int
    let edges:Bool
    let next:Bool
    let previous:Bool
    var changed:(Int)->Void
    var toggle:()->Void
    var turn:(Int)->Void
    @Environment(\.colorScheme) var scheme
    @AppStorage("novel.size") var size = 20
    @AppStorage("novel.margin") var margin = 20
    @AppStorage("novel.spacing") var spacing = 15
    @AppStorage("novel.font") var font = 0
    @MainActor final class Coordinator:NSObject,WKScriptMessageHandler {
        var parent:NovelView
        var config = ""
        var jump = -1
        init(_ value:NovelView) { parent = value }
        func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage) {
            guard message.frameInfo.isMainFrame,let n = message.body as? Int else { return }
            switch n {
            case -2: parent.turn(-1)
            case -1: parent.turn(1)
            case 0: parent.toggle()
            default: if n > 0 && n <= parent.rows.count { parent.changed(n) }
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context:Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator,name:"position")
        let web = WKWebView(frame:.zero,configuration:config)
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        web.isOpaque = false
        web.backgroundColor = .clear
        return web
    }
    static func dismantleUIView(_ web:WKWebView,coordinator:Coordinator) {
        web.stopLoading()
        web.configuration.userContentController.removeScriptMessageHandler(forName:"position")
    }
    func updateUIView(_ web:WKWebView,context:Context) {
        let c = context.coordinator
        c.parent = self
        let dark = paper == 1 || paper == 2 || (paper == 0 && scheme == .dark)
        let key = "\(size)-\(margin)-\(spacing)-\(font)-\(dark)-\(paper)-\(edges)-\(next)-\(previous)"
        if key != c.config {
            c.config = key
            c.jump = jump
            web.loadHTMLString(html(dark),baseURL:URL(string:"https://ranobelib.me/"))
        } else if c.jump != jump {
            c.jump = jump
            web.evaluateJavaScript("go(\(page))",completionHandler:nil)
        }
    }
    func html(_ dark:Bool) -> String {
        let fonts = ["-apple-system","Georgia","Palatino","Times New Roman"]
        let face = fonts.indices.contains(font) ? fonts[font] : fonts[0]
        let pad = min(48,max(8,margin))
        let words = rows.reduce(0){$0 + ($1.prose?.split(whereSeparator:{$0.isWhitespace}).count ?? 0)}
        let body = rows.map { row -> String in
            var text = (row.prose ?? "").replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;").replacingOccurrences(of:">",with:"&gt;")
            if let raw = row.illustration,raw.hasPrefix("data:image/") || NovelParser.imageURL(raw) != nil {
                let src = raw.replacingOccurrences(of:"\"",with:"&quot;").replacingOccurrences(of:"<",with:"&lt;")
                text += "<img alt=\"Иллюстрация\" src=\"\(src)\">"
            }
            return "<p>\(text)</p>"
        }.joined()
        return """
        <!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: https://ranobelib.me https://cover.cdnlibs.org">
        <style>
        *{box-sizing:border-box}body{margin:0;color:\(dark ? "#eee":"#171717");font:\(min(36,max(14,size)))px/\(Double(min(22,max(11,spacing)))/10) \(face),serif}
        main{position:fixed;inset:0;overflow:auto;overscroll-behavior:none;direction:\(mode==2 ? "rtl":"ltr")}
        article{padding:18px \(pad)px 80px;max-width:820px;margin:auto}
        p{direction:ltr;white-space:pre-wrap;overflow-wrap:anywhere;margin:0 0 .75em;orphans:2;widows:2}
        img{display:block;max-width:100%;max-height:75vh;margin:auto;object-fit:contain}
        button{display:block;direction:ltr;font:600 16px -apple-system;padding:14px 20px;border-radius:20px;margin:12px auto;color:inherit;background:#8883;border:none;break-inside:avoid}
        small{font:12px -apple-system;position:fixed;right:12px;bottom:2px;opacity:.72;pointer-events:none}
        \(mode==0 ? "" : "main{inset:14px 0 24px;overflow-y:hidden;scroll-snap-type:x mandatory}article{padding:0 \(pad)px;max-width:none;height:100%;column-width:calc(100vw - \(2*pad)px);column-gap:\(2*pad)px;column-fill:auto}i{position:absolute;top:0;width:1px;height:1px;scroll-snap-align:start}")
        </style>
        <main><article>\(previous ? "<button onclick='send(-2)'>Предыдущая глава</button>":"")\(body)\(next ? "<button onclick='send(-1)'>Следующая глава</button>":"")</article></main><small></small>
        <script>
        const box=document.querySelector('main'),all=[...document.querySelectorAll('p')],hor=\(mode != 0),sign=\(mode==2 ? -1:1);
        let pos=\(page),timer,last=0;
        function send(n){window.webkit.messageHandlers.position.postMessage(n)}
        function report(){
          let edge=box.getBoundingClientRect(),at=all.findIndex(p=>[...p.getClientRects()].some(r=>r.bottom>edge.top+1&&r.top<edge.bottom&&r.right>1&&r.left<innerWidth-1));
          let end=hor?Math.abs(box.scrollLeft)+innerWidth>=box.scrollWidth-2:box.scrollTop+box.clientHeight>=box.scrollHeight-2;
          pos=end&&((hor?box.scrollWidth:box.scrollHeight)> (hor?innerWidth:box.clientHeight)+2)?all.length:at<0?pos:at+1;
          if(pos!==last){last=pos;send(pos)}
          document.querySelector('small').textContent='≈ '+Math.max(1,Math.ceil(\(words)*(1-(pos-1)/all.length)/210))+' мин';
        }
        function go(n){
          pos=Math.max(1,Math.min(all.length,n));last=0;
          let r=all[pos-1].getClientRects()[0];
          if(r&&hor){let x=sign>0?r.left:innerWidth-r.right;box.scrollLeft=sign*Math.floor((Math.abs(box.scrollLeft)+x)/innerWidth)*innerWidth}
          else if(r)box.scrollTop+=r.top;
          requestAnimationFrame(report)
        }
        function layout(){
          box.querySelectorAll('i').forEach(i=>i.remove());
          if(hor){let count=Math.ceil(box.scrollWidth/innerWidth);for(let n=0;n<count;n++){let i=document.createElement('i');i.style.insetInlineStart=n*innerWidth+'px';box.append(i)}}
          go(pos)
        }
        box.onscroll=()=>{clearTimeout(timer);timer=setTimeout(report,110)};
        box.onclick=e=>{if(e.target.closest('button')||getSelection().toString())return;
        if(\(edges)&&(e.clientX<innerWidth*.25||e.clientX>innerWidth*.75)){let step=e.clientX<innerWidth*.25?-1:1;box.scrollBy({left:hor?innerWidth*step:0,top:hor?0:innerHeight*.87*step,behavior:'smooth'})}else send(0)};
        onresize=layout;onload=layout;requestAnimationFrame(layout)
        </script>
        """
    }
}
