import AppKit

for n in [16,32,128,256,512] {
    for scale in [1,2] {
        let side = n*scale
        let image = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:side,pixelsHigh:side,
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
            bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep:image)
        let factor = CGFloat(side)/1024
        NSGraphicsContext.current!.cgContext.scaleBy(x:factor,y:factor)
        let body = NSBezierPath(roundedRect:NSRect(x:92,y:92,width:840,height:840),xRadius:194,yRadius:194)
        let top = NSColor(srgbRed:0.21,green:0.62,blue:1,alpha:1)
        let bottom = NSColor(srgbRed:0.04,green:0.20,blue:0.78,alpha:1)
        NSGradient(starting:bottom,ending:top)!.draw(in:body,angle:78)
        NSColor.white.setFill()
        let eye = NSBezierPath()
        eye.move(to:NSPoint(x:158,y:512))
        eye.curve(to:NSPoint(x:866,y:512),controlPoint1:NSPoint(x:353,y:823),controlPoint2:NSPoint(x:671,y:823))
        eye.curve(to:NSPoint(x:158,y:512),controlPoint1:NSPoint(x:671,y:201),controlPoint2:NSPoint(x:353,y:201))
        eye.fill()
        for (r,color) in [(174.0,top),(133.0,bottom),(56.0,NSColor.white)] {
            color.setFill()
            NSBezierPath(ovalIn:CGRect(x:512-r,y:512-r,width:2*r,height:2*r)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 1 ? "" : "@2x"
        try image.representation(using:.png,properties:[:])!.write(to:
            URL(fileURLWithPath:".build/Vision.iconset/icon_\(n)x\(n)\(suffix).png"))
    }
}

// Store each PNG at its standard ICNS type. No conversion service is needed.
func chunk(_ code: String, _ payload: Data) -> Data {
    var count = UInt32(payload.count + 8).bigEndian
    return Data(code.utf8) + withUnsafeBytes(of: &count) { Data($0) } + payload
}
var icons = Data()
for (i,n) in [16,32,128,256,512].enumerated() {
    for (suffix,keys) in [("",["icp4","icp5","ic07","ic08","ic09"]),
                           ("@2x",["ic11","ic12","ic13","ic14","ic10"])] {
        let path = ".build/Vision.iconset/icon_\(n)x\(n)\(suffix).png"
        icons.append(chunk(keys[i],try Data(contentsOf:URL(fileURLWithPath:path))))
    }
}
try chunk("icns",icons).write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
