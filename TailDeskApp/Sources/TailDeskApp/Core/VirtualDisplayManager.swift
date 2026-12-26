import CoreGraphics
import Foundation
import ObjectiveC.runtime

/// Creates and manages a macOS CoreGraphics virtual display (`CGVirtualDisplay`) via
/// dynamic Objective-C runtime dispatch (no private headers or bridging headers needed).
/// Used for:
/// 1) Headless / clamshell Macs with zero physical displays attached
/// 2) Adaptive HiDPI resolution matching to mirror the connecting client's exact aspect ratio
@MainActor
final class VirtualDisplayManager {
    private var virtualDisplay: AnyObject?
    private(set) var displayID: CGDirectDisplayID = 0
    private(set) var currentLogicalWidth: UInt32 = 0
    private(set) var currentLogicalHeight: UInt32 = 0
    private(set) var currentHiDPI: Bool = true
    private(set) var currentRefreshRate: Double = 60.0
    private var maxPixelsWide: UInt32 = 0
    private var maxPixelsHigh: UInt32 = 0
    private let queue = DispatchQueue(label: "com.taildesk.virtualdisplay", qos: .userInitiated)

    var isActive: Bool {
        virtualDisplay != nil && displayID != 0
    }

    static var isSupported: Bool {
        NSClassFromString("CGVirtualDisplay") != nil &&
        NSClassFromString("CGVirtualDisplayDescriptor") != nil &&
        NSClassFromString("CGVirtualDisplayMode") != nil &&
        NSClassFromString("CGVirtualDisplaySettings") != nil
    }

    /// Creates (or updates) a virtual display with the requested logical size, HiDPI flag, and refresh rate.
    /// Returns the created `CGDirectDisplayID` on success.
    @discardableResult
    func createOrUpdate(
        logicalWidth: UInt32,
        logicalHeight: UInt32,
        hiDPI: Bool = true,
        refreshRate: Double = 60.0,
        name: String = "TailDesk Virtual Display"
    ) -> CGDirectDisplayID? {
        let w = max(800, min(3840, logicalWidth)) & ~1
        let h = max(600, min(2400, logicalHeight)) & ~1
        let hz = max(30.0, min(120.0, refreshRate))

        if isActive && currentLogicalWidth == w && currentLogicalHeight == h && currentHiDPI == hiDPI && abs(currentRefreshRate - hz) < 0.5 {
            return displayID
        }

        // If already created with matching HiDPI flag and pixel bounds, update settings in place.
        // Recreate cleanly when flipping HiDPI <-> 1x so WindowServer never retains a stale backing scale.
        let reqPixelsW = w * (hiDPI ? 2 : 1)
        let reqPixelsH = h * (hiDPI ? 2 : 1)
        if let existing = virtualDisplay, displayID != 0,
           currentHiDPI == hiDPI,
           reqPixelsW <= maxPixelsWide, reqPixelsH <= maxPixelsHigh {
            if applySettings(to: existing, logicalWidth: w, logicalHeight: h, hiDPI: hiDPI, refreshRate: hz) {
                currentLogicalWidth = w
                currentLogicalHeight = h
                currentHiDPI = hiDPI
                currentRefreshRate = hz
                return displayID
            }
        }

        destroy()

        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return nil
        }

        let maxW = max(5120, reqPixelsW)
        let maxH = max(3200, reqPixelsH)
        let descriptor = descCls.init()
        setObject(descriptor, selector: "setName:", value: name as NSString)
        setObject(descriptor, selector: "setDispatchQueue:", value: queue)
        setUInt32(descriptor, selector: "setVendorID:", value: 0x5444) // "TD"
        setUInt32(descriptor, selector: "setProductID:", value: 0x0001)
        setUInt32(descriptor, selector: "setSerialNum:", value: 0x0001)
        setUInt32(descriptor, selector: "setMaxPixelsWide:", value: maxW)
        setUInt32(descriptor, selector: "setMaxPixelsHigh:", value: maxH)
        // Reasonable 16" physical size in mm for proper macOS font scaling / DPI
        setCGSize(descriptor, selector: "setSizeInMillimeters:", value: CGSize(width: 345.0, height: 215.0))
        // sRGB primaries (D65)
        setCGPoint(descriptor, selector: "setRedPrimary:", value: CGPoint(x: 0.64, y: 0.33))
        setCGPoint(descriptor, selector: "setGreenPrimary:", value: CGPoint(x: 0.30, y: 0.60))
        setCGPoint(descriptor, selector: "setBluePrimary:", value: CGPoint(x: 0.15, y: 0.06))
        setCGPoint(descriptor, selector: "setWhitePoint:", value: CGPoint(x: 0.3127, y: 0.3290))

        guard let display = allocInitWithObject(dispCls, selector: "initWithDescriptor:", arg: descriptor) else {
            return nil
        }

        guard applySettings(to: display, logicalWidth: w, logicalHeight: h, hiDPI: hiDPI, refreshRate: hz) else {
            return nil
        }

        let did = getUInt32(display, selector: "displayID")
        guard did != 0 else { return nil }

        self.virtualDisplay = display
        self.displayID = did
        self.currentLogicalWidth = w
        self.currentLogicalHeight = h
        self.currentHiDPI = hiDPI
        self.currentRefreshRate = hz
        self.maxPixelsWide = maxW
        self.maxPixelsHigh = maxH
        return did
    }

    func destroy() {
        virtualDisplay = nil
        displayID = 0
        currentLogicalWidth = 0
        currentLogicalHeight = 0
        maxPixelsWide = 0
        maxPixelsHigh = 0
    }

    private func applySettings(
        to display: AnyObject,
        logicalWidth: UInt32,
        logicalHeight: UInt32,
        hiDPI: Bool,
        refreshRate: Double
    ) -> Bool {
        guard let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type else {
            return false
        }

        // Advertise a single deterministic mode so macOS WindowServer stays locked to the
        // requested logical size and refresh rate instead of oscillating between modes.
        guard let mPrimary = allocInitMode(modeCls, width: logicalWidth, height: logicalHeight, refreshRate: refreshRate) else {
            return false
        }
        let modes: [AnyObject] = [mPrimary]

        let settings = settingsCls.init()
        setUInt32(settings, selector: "setHiDPI:", value: hiDPI ? 1 : 0)
        setObject(settings, selector: "setModes:", value: modes as NSArray)
        return callBoolWithObject(display, selector: "applySettings:", arg: settings)
    }

    // MARK: - Typed Objective-C Runtime Helpers

    private func setObject(_ obj: AnyObject, selector: String, value: AnyObject) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(object_getClass(obj), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(obj, sel, value)
    }

    private func setUInt32(_ obj: AnyObject, selector: String, value: UInt32) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(object_getClass(obj), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, UInt32) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(obj, sel, value)
    }

    private func setCGSize(_ obj: AnyObject, selector: String, value: CGSize) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(object_getClass(obj), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, CGSize) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(obj, sel, value)
    }

    private func setCGPoint(_ obj: AnyObject, selector: String, value: CGPoint) {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(object_getClass(obj), sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(obj, sel, value)
    }

    private func getUInt32(_ obj: AnyObject, selector: String) -> UInt32 {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(object_getClass(obj), sel) else { return 0 }
        typealias Fn = @convention(c) (AnyObject, Selector) -> UInt32
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(obj, sel)
    }

    private func callBoolWithObject(_ obj: AnyObject, selector: String, arg: AnyObject) -> Bool {
        let sel = NSSelectorFromString(selector)
        guard let method = class_getInstanceMethod(object_getClass(obj), sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(obj, sel, arg)
    }

    private func allocInitWithObject(_ cls: NSObject.Type, selector: String, arg: AnyObject) -> AnyObject? {
        let allocSel = NSSelectorFromString("alloc")
        guard let allocMethod = class_getClassMethod(cls, allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocFn.self)
        guard let raw = allocFn(cls, allocSel) else { return nil }

        let initSel = NSSelectorFromString(selector)
        guard let initMethod = class_getInstanceMethod(cls, initSel) else {
            Unmanaged<AnyObject>.fromOpaque(raw).release()
            return nil
        }
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitFn.self)
        guard let initialized = initFn(raw, initSel, arg) else { return nil }
        // Transfer the single +1 retained reference from alloc/init directly to Swift ARC so dealloc runs on nil.
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }

    private func allocInitMode(_ cls: NSObject.Type, width: UInt32, height: UInt32, refreshRate: Double) -> AnyObject? {
        let allocSel = NSSelectorFromString("alloc")
        guard let allocMethod = class_getClassMethod(cls, allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocFn.self)
        guard let raw = allocFn(cls, allocSel) else { return nil }

        let initSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let initMethod = class_getInstanceMethod(cls, initSel) else {
            Unmanaged<AnyObject>.fromOpaque(raw).release()
            return nil
        }
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
        let initFn = unsafeBitCast(method_getImplementation(initMethod), to: InitFn.self)
        guard let initialized = initFn(raw, initSel, width, height, refreshRate) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue()
    }
}
