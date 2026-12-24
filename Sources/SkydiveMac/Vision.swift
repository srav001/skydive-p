import AppKit
import CryptoKit
import ImageIO
import ScreenCaptureKit
import SkydiveCore
import UniformTypeIdentifiers

/// One in-memory image of a single app window. Never capture a display to
/// infer pixels belonging to the target, even when it spans two displays.
struct WindowImage: Sendable {
    let image: CGImage
    let bounds: CGRect
    let id: CGWindowID

    // Stills and live frames must select and scale the same single window.
    // A display crop could include another app, a password prompt or our bar.
    static func source(_ screen: Screen) async throws -> (SCWindow, SCContentFilter, SCStreamConfiguration) {
        guard screen.scanComplete else {
            throw Guidance("I couldn’t check the whole window for private fields. Try a smaller window or name a control.")
        }
        guard !screen.containsSecrets, !screen.secure, !screen.bounds.isEmpty else {
            throw Guidance("This window can’t be captured safely.")
        }
        guard Access.screen.granted else {
            throw Guidance("Allow Screen Recording to find controls that Accessibility can’t see.", permission: Access.screen.name)
        }
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let matches = content.windows.filter {
            $0.owningApplication?.processID == screen.app.pid && $0.windowLayer == 0 &&
                abs($0.frame.minX - screen.bounds.minX) <= 2 && abs($0.frame.minY - screen.bounds.minY) <= 2 &&
                abs($0.frame.width - screen.bounds.width) <= 2 && abs($0.frame.height - screen.bounds.height) <= 2
        }
        let selected = matches.count == 1 ? matches : matches.filter { $0.title == screen.window }
        guard selected.count == 1, let window = selected.first else { throw NativeScreen.changed }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(2, 1536 / max(window.frame.width, window.frame.height))
        config.width = max(1, Int((window.frame.width * scale).rounded()))
        config.height = max(1, Int((window.frame.height * scale).rounded()))
        config.showsCursor = false
        config.capturesAudio = false
        config.captureMicrophone = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        try Task.checkCancellation()
        return (window, filter, config)
    }

    static func capture(_ screen: Screen) async throws -> WindowImage {
        let (window, filter, config) = try await source(screen)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return WindowImage(image: image, bounds: window.frame, id: window.windowID)
    }

    var encoded: Data {
        get throws {
            let data = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { throw Guidance("Couldn’t prepare the window image.") }
            CGImageDestinationAddImage(writer, image, nil)
            guard CGImageDestinationFinalize(writer) else { throw Guidance("Couldn’t read the window image.") }
            return data as Data
        }
    }

    /// CGImage cropping and AX both start at the top left. Round inward:
    /// never include a label just outside the editor.
    func crop(to rect: CGRect) throws -> WindowImage {
        guard !rect.isEmpty, bounds.contains(rect) else { throw NativeScreen.changed }
        let x = CGFloat(image.width) / bounds.width, y = CGFloat(image.height) / bounds.height
        let left = ceil((rect.minX - bounds.minX) * x), top = ceil((rect.minY - bounds.minY) * y)
        let width = floor((rect.maxX - bounds.minX) * x) - left
        let height = floor((rect.maxY - bounds.minY) * y) - top
        guard width > 0, height > 0,
              let region = image.cropping(to: CGRect(x: left, y: top, width: width, height: height)) else {
            throw NativeScreen.changed
        }
        return WindowImage(image: region, bounds: rect, id: id)
    }

    /// OCR boxes are bottom-up fractions; Accessibility and CGEvents use
    /// global points measured down from the top of the primary display.
    static func project(_ rect: CGRect, into bounds: CGRect) -> CGRect {
        CGRect(x: bounds.minX + rect.minX * bounds.width, y: bounds.minY + (1 - rect.maxY) * bounds.height,
               width: rect.width * bounds.width, height: rect.height * bounds.height)
    }

    func pointTarget(_ point: CGPoint, label: String) throws -> Control {
        let center = CGPoint(x: bounds.minX + point.x * bounds.width, y: bounds.minY + point.y * bounds.height)
        guard bounds.contains(center) else { throw NativeScreen.changed }
        return Control(-1, role: "Point", label: label,
                       rect: CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22), source: .vision)
    }

    /// A repeated icon can look identical after its row or recipient changes.
    /// Without an AX identity, bind approval to the whole reviewed window.
    func fingerprint() throws -> VisualStamp {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data else { throw NativeScreen.changed }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return withExtendedLifetime(context) {
            let pixels = Data(bytesNoCopy: bytes, count: context.bytesPerRow * image.height, deallocator: .none)
            return VisualStamp(window: id, digest: SHA256.hash(data: pixels))
        }
    }
}

struct VisualStamp: Sendable, Equatable {
    let window: CGWindowID
    let digest: SHA256.Digest
}
