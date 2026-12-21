import CoreGraphics

// Vision and Core Image both use a bottom-left origin. Convert to the
// top-left origin of BGRA memory only once, after restoring full-frame units.
package struct FaceCrop {
    package let rect: CGRect
    package let localFace: CGRect
    private let frame: Point

    package init?(face: CGRect, frame: Point) {
        let bounds = CGRect(x:0,y:0,width:frame.x,height:frame.y)
        let box = CGRect(x:face.minX*frame.x, y:face.minY*frame.y,
                         width:face.width*frame.x, height:face.height*frame.y).intersection(bounds)
        guard !box.isNull, box.width >= 24, box.height >= 24 else { return nil }
        self.frame = frame
        let crop = box.insetBy(dx:-0.32*box.width,dy:-0.32*box.height).integral.intersection(bounds)
        rect = crop
        localFace = CGRect(x:(box.minX-crop.minX)/crop.width,y:(box.minY-crop.minY)/crop.height,
                           width:box.width/crop.width,height:box.height/crop.height)
    }

    package func global(_ box: CGRect) -> CGRect {
        CGRect(x:(rect.minX+box.minX*rect.width)/frame.x,
               y:(rect.minY+box.minY*rect.height)/frame.y,
               width:box.width*rect.width/frame.x,height:box.height*rect.height/frame.y)
    }
}
