import Foundation
import ImageIO
import Vision
import CoreImage

enum CreditOCR {
    private static let context = CIContext(options:[.cacheIntermediates:false])
    private static func read(_ image:CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.preferBackgroundProcessing = true
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.008
        let available = (try? request.supportedRecognitionLanguages()) ?? []
        let languages = ["ru-RU","en-US"].filter { available.contains($0) }
        if !languages.isEmpty { request.recognitionLanguages = languages }
        let handler = VNImageRequestHandler(cgImage:image,options:[:])
        do { try handler.perform([request]) } catch { return "" }
        return (request.results ?? []).compactMap{$0.topCandidates(1).first?.string}.joined(separator:"\n")
    }
    static func check(_ bytes:Data) -> Bool {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(bytes as CFData,nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source,0,
                    [kCGImageSourceCreateThumbnailFromImageAlways:true,
                     kCGImageSourceCreateThumbnailWithTransform:true,
                     kCGImageSourceThumbnailMaxPixelSize:2400] as CFDictionary) else { return false }
            let first = read(image)
            if PageRules.suspicious(first) { return true }
            guard !Task.isCancelled else { return false }
            // High contrast pass helps reversed text on dark recruitment cards.
            let inverted = CIImage(cgImage:image).applyingFilter("CIColorControls",
                parameters:[kCIInputSaturationKey:0,kCIInputContrastKey:1.55]).applyingFilter("CIColorInvert")
            guard let second = context.createCGImage(inverted,from:inverted.extent) else { return false }
            return PageRules.suspicious(first + "\n" + read(second))
        }
    }
}

#if OCR_TESTS
import AppKit

@main enum CreditChecks {
    static func sample(_ lines:[String]) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:900,pixelsHigh:1400,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let context = NSGraphicsContext(bitmapImageRep:rep)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.black.setFill()
        NSRect(x:0,y:0,width:900,height:1400).fill()
        NSColor(white:0.22,alpha:1).setFill()
        NSRect(x:40,y:120,width:820,height:730).fill()
        for (i,line) in lines.enumerated() {
            (line as NSString).draw(at:NSPoint(x:62,y:CGFloat(755-i*73)),withAttributes:[.font:NSFont.systemFont(ofSize:34,weight:.medium),.foregroundColor:NSColor.white])
        }
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using:.png,properties:[:])!
    }
    static func main() {
        let recruitment = sample(["КЛИН & ТАЙП: TEAM","ПЕРЕВОД: TEAM","БЕТА: TEAM","НАМ НУЖНЫ КЛИНЕРЫ","ТАЙПЕРЫ (ОБУЧАЕМ)","ПО ПОВОДУ ВСТУПЛЕНИЯ ПИСАТЬ","VK.COM/GROUP","DISCORD: TINY.CC/GROUP"])
        let dialogue = sample(["Это был мой первый день в городе.","Через час мы уже шли по улице."])
        precondition(CreditOCR.check(recruitment),"OCR did not detect the sample recruitment card")
        precondition(!CreditOCR.check(dialogue),"Dialogue was detected as a credit page")
        print("Vision OCR checks passed")
    }
}
#endif
