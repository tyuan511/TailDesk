import AppKit
import CoreVideo
import Metal
import MetalKit
import QuartzCore
import SwiftUI

/// Zero-copy Metal renderer supporting native NV12 (8-bit) and P010 (10-bit) bi-planar YUV
/// directly from VideoToolbox IOSurfaces on a dedicated `.userInteractive` render queue.
/// Shared Metal device, command queue, compiled YUV/BGRA pipelines, and sampler.
/// Compiled once off the critical path so opening a viewer window never stalls on MSL compilation.
final class MetalSharedResources: @unchecked Sendable {
    static let shared = MetalSharedResources()

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let yuvPipeline: MTLRenderPipelineState?
    let bgraPipeline: MTLRenderPipelineState?
    let samplerState: MTLSamplerState?

    static func prewarm() {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = MetalSharedResources.shared
        }
    }

    private init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        guard let dev else {
            self.yuvPipeline = nil
            self.bgraPipeline = nil
            self.samplerState = nil
            return
        }

        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut {
            float4 position [[position]];
            float2 uv;
        };
        vertex VertexOut vs_main(uint vid [[vertex_id]], constant float4 *xform [[buffer(0)]]) {
            const float2 positions[4] = {
                float2(-1.0, -1.0),
                float2( 1.0, -1.0),
                float2(-1.0,  1.0),
                float2( 1.0,  1.0)
            };
            const float2 uvs[4] = {
                float2(0.0, 1.0),
                float2(1.0, 1.0),
                float2(0.0, 0.0),
                float2(1.0, 0.0)
            };
            float4 xf = *xform;
            VertexOut out;
            out.position = float4(positions[vid] * xf.xy + xf.zw, 0.0, 1.0);
            out.uv = uvs[vid];
            return out;
        }
        // Zero-copy BT.709 / BT.601 bi-planar YUV (NV12 / P010) -> RGB on GPU
        // with optional 5-tap Contrast-Adaptive Luma Sharpening (CAS-inspired, halo-free).
        // flags: bit 0 = fullRange, bit 1 = bt601, bit 2 = 10-bit (P010), bit 3 = subtle sharpen, bit 4 = crisp text sharpen
        fragment float4 fs_yuv(
            VertexOut in [[stage_in]],
            texture2d<float> yTex [[texture(0)]],
            texture2d<float> uvTex [[texture(1)]],
            sampler samp [[sampler(0)]],
            constant uint *flags [[buffer(0)]]
        ) {
            float y = yTex.sample(samp, in.uv).r;
            bool fullRange = ((*flags) & 1u) != 0u;
            bool isBT601 = ((*flags) & 2u) != 0u;
            bool is10Bit = ((*flags) & 4u) != 0u;
            bool sharpenSubtle = ((*flags) & 8u) != 0u;
            bool sharpenCrisp = ((*flags) & 16u) != 0u;
            if (sharpenSubtle || sharpenCrisp) {
                float2 texel = 1.0 / float2(yTex.get_width(), yTex.get_height());
                float n = yTex.sample(samp, in.uv + float2(0.0, -texel.y)).r;
                float s = yTex.sample(samp, in.uv + float2(0.0,  texel.y)).r;
                float w = yTex.sample(samp, in.uv + float2(-texel.x, 0.0)).r;
                float e = yTex.sample(samp, in.uv + float2( texel.x, 0.0)).r;
                float mn = min(y, min(min(n, s), min(w, e)));
                float mx = max(y, max(max(n, s), max(w, e)));
                float contrast = mx - mn;
                float amp = clamp(min(mn, 1.0 - mx) / max(mx, 1e-4), 0.0, 1.0);
                float strength = sharpenCrisp ? -0.42 : -0.24;
                float weight = strength * sqrt(amp) * smoothstep(0.012, 0.11, contrast);
                float sharpened = (y + weight * (n + s + w + e)) / (1.0 + 4.0 * weight);
                y = clamp(sharpened, mn, mx);
            }
            float uvMid = is10Bit ? (32768.0 / 65535.0) : (128.0 / 255.0);
            float2 uv = uvTex.sample(samp, in.uv).rg - uvMid;
            float r, g, b;
            if (fullRange) {
                y = clamp(y, 0.0, 1.0);
                if (isBT601) {
                    r = y + 1.402000 * uv.y;
                    g = y - 0.344136 * uv.x - 0.714136 * uv.y;
                    b = y + 1.772000 * uv.x;
                } else {
                    r = y + 1.574800 * uv.y;
                    g = y - 0.187324 * uv.x - 0.468124 * uv.y;
                    b = y + 1.855600 * uv.x;
                }
            } else {
                float yMin = is10Bit ? (4096.0 / 65535.0) : (16.0 / 255.0);
                float yScale = is10Bit ? (65535.0 / 56064.0) : (255.0 / 219.0);
                y = clamp((y - yMin) * yScale, 0.0, 1.0);
                if (isBT601) {
                    r = y + 1.596027 * uv.y;
                    g = y - 0.391762 * uv.x - 0.812968 * uv.y;
                    b = y + 2.017232 * uv.x;
                } else {
                    r = y + 1.792741 * uv.y;
                    g = y - 0.213249 * uv.x - 0.532909 * uv.y;
                    b = y + 2.112402 * uv.x;
                }
            }
            return float4(saturate(float3(r, g, b)), 1.0);
        }
        fragment float4 fs_bgra(
            VertexOut in [[stage_in]],
            texture2d<float> tex [[texture(0)]],
            sampler samp [[sampler(0)]]
        ) {
            return float4(tex.sample(samp, in.uv).rgb, 1.0);
        }
        """
        var yuv: MTLRenderPipelineState?
        var bgra: MTLRenderPipelineState?
        if let lib = try? dev.makeLibrary(source: shaderSource, options: nil),
           let vs = lib.makeFunction(name: "vs_main") {
            if let fsYuv = lib.makeFunction(name: "fs_yuv") {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vs
                desc.fragmentFunction = fsYuv
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                yuv = try? dev.makeRenderPipelineState(descriptor: desc)
            }
            if let fsBgra = lib.makeFunction(name: "fs_bgra") {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vs
                desc.fragmentFunction = fsBgra
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                bgra = try? dev.makeRenderPipelineState(descriptor: desc)
            }
        }
        self.yuvPipeline = yuv
        self.bgraPipeline = bgra

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        self.samplerState = dev.makeSamplerState(descriptor: sampDesc)
    }
}

private struct SendableTextureHold: @unchecked Sendable {
    let textures: [CVMetalTexture]
}

final class MetalRemoteCanvasView: NSView {
    var onInputEvent: ((RemoteInputEvent) -> Void)?
    var onFileDrop: (([URL]) -> Void)?
    var onTopEdgeHover: ((Bool) -> Void)?
    var onSelectDisplayIndex: ((Int) -> Void)?
    var onZoomChanged: ((Double) -> Void)?
    var onEscapeShortcuts: (() -> Void)?
    var onShortcutTapPermissionNeeded: (() -> Void)?
    var onExitRelativeMouse: (() -> Void)?
    var onLaserAnnotate: ((String, Double, Double) -> Void)?

    var laserAnnotateMode: Bool = false {
        didSet {
            window?.invalidateCursorRects(for: self)
        }
    }

    var modifierRemap: ModifierRemapMode = .none
    var mouseSensitivity: Double = 1.0

    var onNeedsRedraw: (() -> Void)?

    var sharpnessLevel: SharpnessLevel = .auto {
        didSet {
            videoSizeLock.lock()
            renderSharpness = sharpnessLevel
            videoSizeLock.unlock()
            if oldValue != sharpnessLevel { onNeedsRedraw?() }
        }
    }

    var inputEnabled: Bool = true {
        didSet {
            if oldValue && !inputEnabled {
                cancelPendingMove()
                cancelPendingScroll()
                onInputEvent?(.releaseAll)
                setRelativeMouseLocked(false)
            }
            window?.invalidateCursorRects(for: self)
        }
    }

    var localCursorEnabled: Bool = true {
        didSet {
            if oldValue != localCursorEnabled {
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    var remoteCursorShape: RemoteCursorShape = .arrow {
        didSet {
            if oldValue != remoteCursorShape {
                window?.invalidateCursorRects(for: self)
                if localCursorEnabled && inputEnabled && !relativeMouseMode, let window, window.isKeyWindow {
                    let pt = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                    if videoContentRect().contains(pt) {
                        CursorMonitor.nsCursor(for: remoteCursorShape).set()
                    }
                }
            }
        }
    }

    var captureShortcuts: Bool = false {
        didSet {
            if oldValue != captureShortcuts {
                updateKeyMonitor()
            }
        }
    }

    var relativeMouseMode: Bool = false {
        didSet {
            if oldValue != relativeMouseMode {
                setRelativeMouseLocked(relativeMouseMode && inputEnabled && (window?.isKeyWindow == true))
                updateKeyMonitor()
            }
        }
    }

    var scaleMode: VideoScaleMode = .fit {
        didSet {
            videoSizeLock.lock()
            renderScaleMode = scaleMode
            if oldValue != scaleMode {
                renderPanOffset = .zero
            }
            videoSizeLock.unlock()
            window?.invalidateCursorRects(for: self)
            if oldValue != scaleMode { onNeedsRedraw?() }
        }
    }

    var zoomScale: Double = 1.0 {
        didSet {
            let clamped = max(1.0, min(4.0, zoomScale))
            if clamped != zoomScale { zoomScale = clamped; return }
            videoSizeLock.lock()
            renderZoomScale = clamped
            if clamped <= 1.001 && renderScaleMode == .fit {
                renderPanOffset = .zero
            }
            videoSizeLock.unlock()
            clampPanOffset()
            window?.invalidateCursorRects(for: self)
            if abs(oldValue - clamped) > 0.001 { onNeedsRedraw?() }
        }
    }

    nonisolated(unsafe) private let metalLayer = CAMetalLayer()
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    nonisolated(unsafe) private var textureCache: CVMetalTextureCache?
    nonisolated(unsafe) private var textureCacheFlushCounter: UInt64 = 0
    nonisolated(unsafe) private var yuvPipeline: MTLRenderPipelineState?
    nonisolated(unsafe) private var bgraPipeline: MTLRenderPipelineState?
    nonisolated(unsafe) private var samplerState: MTLSamplerState?
    nonisolated(unsafe) private var currentVideoSize: CGSize = .zero
    nonisolated(unsafe) private var renderScaleMode: VideoScaleMode = .fit
    nonisolated(unsafe) private var renderSharpness: SharpnessLevel = .auto
    nonisolated(unsafe) private var renderZoomScale: Double = 1.0
    nonisolated(unsafe) private var renderPanOffset: CGPoint = .zero
    nonisolated(unsafe) private var cachedDisplayHz: Double = 60.0
    private let videoSizeLock = NSLock()
    private var trackingArea: NSTrackingArea?
    private var lastMoveSentAt: CFTimeInterval = 0
    private var lastLaserSentAt: CFTimeInterval = 0
    private var pendingMove: (x: Double, y: Double, dragButton: Int?)?
    nonisolated(unsafe) private var pendingMoveTask: DispatchWorkItem?
    private var scrollAccumX: Double = 0
    private var scrollAccumY: Double = 0
    private var scrollLastPhase: UInt32 = 0
    private var scrollLastMomentum: UInt32 = 0
    nonisolated(unsafe) private var scrollFlushTask: DispatchWorkItem?
    private var lastTopEdgeState = false
    nonisolated(unsafe) private var keyMonitor: Any?
    private var globalShortcutTap: GlobalShortcutTap?
    nonisolated(unsafe) private var isRelativeCursorLocked = false
    nonisolated(unsafe) private var resignObservers: [NSObjectProtocol] = []

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        let shared = MetalSharedResources.shared
        self.device = shared.device
        self.commandQueue = shared.commandQueue
        self.yuvPipeline = shared.yuvPipeline
        self.bgraPipeline = shared.bgraPipeline
        self.samplerState = shared.samplerState
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
        configureMetal()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        pendingMoveTask?.cancel()
        scrollFlushTask?.cancel()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        for obs in resignObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        CGAssociateMouseAndMouseCursorPosition(1)
        if isRelativeCursorLocked {
            DispatchQueue.main.async {
                NSCursor.unhide()
            }
        }
    }

    private func setRelativeMouseLocked(_ locked: Bool) {
        guard locked != isRelativeCursorLocked else { return }
        isRelativeCursorLocked = locked
        if locked {
            window?.makeFirstResponder(self)
            CGAssociateMouseAndMouseCursorPosition(0)
            NSCursor.hide()
        } else {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for obs in resignObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        resignObservers.removeAll()

        if let window {
            let nc = NotificationCenter.default
            resignObservers.append(
                nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.setRelativeMouseLocked(false)
                        self?.releaseAllInput()
                    }
                }
            )
            resignObservers.append(
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        if self.relativeMouseMode && self.inputEnabled {
                            self.setRelativeMouseLocked(true)
                        }
                    }
                }
            )
            resignObservers.append(
                nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.setRelativeMouseLocked(false)
                        self?.releaseAllInput()
                    }
                }
            )
        } else {
            setRelativeMouseLocked(false)
            globalShortcutTap?.stop()
            globalShortcutTap = nil
            releaseAllInput()
        }
        updateKeyMonitor()
    }

    override func resignFirstResponder() -> Bool {
        setRelativeMouseLocked(false)
        releaseAllInput()
        return super.resignFirstResponder()
    }

    private func releaseAllInput() {
        cancelPendingMove()
        cancelPendingScroll()
        guard inputEnabled else { return }
        onInputEvent?(.releaseAll)
    }

    private func updateKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        globalShortcutTap?.stop()
        globalShortcutTap = nil
        guard (captureShortcuts || relativeMouseMode), window != nil else { return }

        if captureShortcuts {
            let tap = GlobalShortcutTap()
            tap.isActiveCheck = { [weak self] in
                guard let self, self.inputEnabled, self.captureShortcuts,
                      let win = self.window, win.isKeyWindow, NSApp.isActive else { return false }
                return true
            }
            tap.onForwardInput = { [weak self] ev in
                self?.onInputEvent?(ev)
            }
            tap.onSelectDisplayIndex = { [weak self] idx in
                self?.onSelectDisplayIndex?(idx)
            }
            tap.onEscapeTriggered = { [weak self] in
                guard let self else { return }
                self.setRelativeMouseLocked(false)
                self.onExitRelativeMouse?()
                self.onEscapeShortcuts?()
            }
            if tap.start() {
                globalShortcutTap = tap
            }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            guard let win = self.window,
                  win.isKeyWindow,
                  event.window == win else {
                return event
            }

            let flags = event.modifierFlags
            // Safety escape hatch: Ctrl+Option+Esc exits shortcut capture & relative mouse even if canvas isn't first responder.
            if event.type == .keyDown,
               event.keyCode == 53 /* Esc */,
               flags.contains(.control),
               flags.contains(.option),
               !flags.contains(.command) {
                self.onInputEvent?(.releaseAll)
                self.setRelativeMouseLocked(false)
                self.onExitRelativeMouse?()
                self.onEscapeShortcuts?()
                return nil
            }

            guard self.inputEnabled, self.captureShortcuts else {
                return event
            }

            // Always keep Ctrl+Cmd+F available to exit/enter macOS fullscreen safely.
            if event.type == .keyDown,
               event.keyCode == 3 /* F */,
               flags.contains(.command),
               flags.contains(.control),
               !flags.contains(.option),
               !flags.contains(.shift) {
                return event
            }

            // Ctrl+Option+1..9 switches remote display directly.
            if event.type == .keyDown,
               let idx = Self.displayHotkeyIndex(for: event) {
                self.onSelectDisplayIndex?(idx)
                return nil
            }

            // Cmd+V with Finder file URLs on local pasteboard transfers files directly.
            if event.type == .keyDown,
               self.tryHandlePasteFiles(event) {
                return nil
            }

            // Intercept Command/Control system combinations that AppKit menus would otherwise swallow.
            let hasSysModifier = flags.contains(.command) || flags.contains(.control)
            let isCmdKeyCombo = hasSysModifier && (event.type == .keyDown || event.type == .keyUp)
            if isCmdKeyCombo {
                let (kc, cgFlags) = self.remappedKeyAndFlags(keyCode: event.keyCode, nsFlags: flags)
                if event.type == .keyDown {
                    self.onInputEvent?(.keyDown(keyCode: kc, flags: cgFlags))
                } else {
                    self.onInputEvent?(.keyUp(keyCode: kc, flags: cgFlags))
                }
                return nil
            }
            return event
        }
    }

    private func configureMetal() {
        guard let device else { return }
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        // Double-buffered swapchain with displaySyncEnabled=false delivers the lowest
        // consistent presentation latency (~10-16ms @ 60Hz) without WindowServer 3-frame FIFO queuing.
        metalLayer.displaySyncEnabled = false
        metalLayer.maximumDrawableCount = 2
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 1).cgColor

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2.0
        if let hz = window?.screen?.maximumFramesPerSecond, hz >= 24 {
            videoSizeLock.lock()
            cachedDisplayHz = Double(hz)
            videoSizeLock.unlock()
        }
        metalLayer.contentsScale = scale
        let newSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if metalLayer.drawableSize != newSize {
            metalLayer.drawableSize = newSize
            onNeedsRedraw?()
        }
    }

    nonisolated func displayRefreshHz() -> Double {
        videoSizeLock.lock()
        let hz = cachedDisplayHz
        videoSizeLock.unlock()
        return hz
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea {
            removeTrackingArea(ta)
        }
        let opts: NSTrackingArea.Options = [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect]
        let ta = NSTrackingArea(rect: bounds, options: opts, owner: self, userInfo: nil)
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func resetCursorRects() {
        discardCursorRects()
        guard inputEnabled, localCursorEnabled else { return }
        let rect = videoContentRect()
        guard rect.width > 0 && rect.height > 0 else { return }
        addCursorRect(rect, cursor: CursorMonitor.nsCursor(for: remoteCursorShape))
    }

    override func cursorUpdate(with event: NSEvent) {
        guard inputEnabled, localCursorEnabled else {
            super.cursorUpdate(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if videoContentRect().contains(pt) {
            CursorMonitor.nsCursor(for: remoteCursorShape).set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if lastTopEdgeState {
            lastTopEdgeState = false
            onTopEdgeHover?(false)
        }
    }

    // May block while WindowServer owns both drawables. Call only from the
    // render queue, before taking the latest decoded frame out of its slot.
    nonisolated func acquireDrawable() -> CAMetalDrawable? { metalLayer.nextDrawable() }

    /// Returns true if a drawable was committed.
    @discardableResult
    nonisolated func display(
        pixelBuffer: CVPixelBuffer,
        drawable: CAMetalDrawable,
        timing: FrameStageTimestamps?,
        onPresented: @escaping @Sendable (FrameStageTimestamps) -> Void
    ) -> Bool {
        guard let cache = textureCache,
              let queue = commandQueue,
              let sampler = samplerState else { return false }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        videoSizeLock.lock()
        let prevSize = currentVideoSize
        currentVideoSize = CGSize(width: w, height: h)
        let mode = renderScaleMode
        let sharp = renderSharpness
        let zoom = renderZoomScale
        let panPt = renderPanOffset
        videoSizeLock.unlock()

        if prevSize != CGSize(width: w, height: h) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.clampPanOffset()
                self.window?.invalidateCursorRects(for: self)
            }
        }

        let pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        let isBiPlanarYUV = (pixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                             pixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                             pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                             pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                             pixFmt == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange ||
                             pixFmt == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange ||
                             pixFmt == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange ||
                             pixFmt == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
        let isBiPlanar = planeCount == 2 && isBiPlanarYUV

        guard let cmdBuf = queue.makeCommandBuffer() else { return false }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1.0)
        pass.colorAttachments[0].storeAction = .store

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return false }

        let drawW = Double(drawable.texture.width)
        let drawH = Double(drawable.texture.height)
        let videoAspect = Double(w) / max(1.0, Double(h))
        let viewAspect = drawW / max(1.0, drawH)
        var sx: Double = 1.0
        var sy: Double = 1.0
        switch mode {
        case .fit:
            if videoAspect > viewAspect {
                sy = viewAspect / videoAspect
            } else {
                sx = videoAspect / viewAspect
            }
            sx *= zoom
            sy *= zoom
        case .fill:
            sx = zoom
            sy = zoom
        case .actual:
            sx = (Double(w) / max(1.0, drawW)) * zoom
            sy = (Double(h) / max(1.0, drawH)) * zoom
        }
        let maxPanNDCX = max(0.0, sx - 1.0)
        let maxPanNDCY = max(0.0, sy - 1.0)
        let layerScale = Double(metalLayer.contentsScale > 0 ? metalLayer.contentsScale : 2.0)
        let viewPtW = max(1.0, drawW / layerScale)
        let viewPtH = max(1.0, drawH / layerScale)
        let panNDCX = max(-maxPanNDCX, min(maxPanNDCX, Double(panPt.x) * 2.0 / viewPtW))
        let panNDCY = max(-maxPanNDCY, min(maxPanNDCY, Double(panPt.y) * 2.0 / viewPtH))
        var xform = SIMD4<Float>(Float(sx), Float(sy), Float(panNDCX), Float(panNDCY))

        if isBiPlanar, let pipeline = yuvPipeline {
            let is10Bit = (pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                           pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                           pixFmt == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange ||
                           pixFmt == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
            let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
            let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm
            let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

            var yTexRef: CVMetalTexture?
            var uvTexRef: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, yFmt, w, h, 0, &yTexRef) == kCVReturnSuccess,
                  CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, uvFmt, uvW, uvH, 1, &uvTexRef) == kCVReturnSuccess,
                  let yCV = yTexRef, let uvCV = uvTexRef,
                  let yTex = CVMetalTextureGetTexture(yCV),
                  let uvTex = CVMetalTextureGetTexture(uvCV) else {
                enc.endEncoding()
                return false
            }

            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&xform, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(uvTex, index: 1)
            enc.setFragmentSamplerState(sampler, index: 0)
            let isFullRange = (pixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                               pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                               pixFmt == kCVPixelFormatType_444YpCbCr8BiPlanarFullRange ||
                               pixFmt == kCVPixelFormatType_444YpCbCr10BiPlanarFullRange)
            var isBT601 = false
            if let mat = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
                isBT601 = CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
            }
            let isScaled = (mode != .actual) && (abs(Int(drawW) - w) > 2 || abs(Int(drawH) - h) > 2)
            let sharpBit: UInt32
            switch sharp {
            case .off: sharpBit = 0
            case .auto: sharpBit = isScaled ? 8 : 0
            case .crisp: sharpBit = 16
            }
            var yuvFlags: UInt32 = (isFullRange ? 1 : 0) | (isBT601 ? 2 : 0) | (is10Bit ? 4 : 0) | sharpBit
            enc.setFragmentBytes(&yuvFlags, length: MemoryLayout<UInt32>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()

            // Keep CVMetalTexture wrappers alive until GPU completes sampling.
            let hold = SendableTextureHold(textures: [yCV, uvCV])
            cmdBuf.addCompletedHandler { _ in
                withExtendedLifetime(hold) {}
            }
            textureCacheFlushCounter &+= 1
            if textureCacheFlushCounter.isMultiple(of: 60) {
                CVMetalTextureCacheFlush(cache, 0)
            }
        } else if pixFmt == kCVPixelFormatType_32BGRA, let pipeline = bgraPipeline {
            var cvTex: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex) == kCVReturnSuccess,
                  let cv = cvTex,
                  let tex = CVMetalTextureGetTexture(cv) else {
                enc.endEncoding()
                return false
            }
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&xform, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            let hold = SendableTextureHold(textures: [cv])
            cmdBuf.addCompletedHandler { _ in
                withExtendedLifetime(hold) {}
            }
            textureCacheFlushCounter &+= 1
            if textureCacheFlushCounter.isMultiple(of: 60) {
                CVMetalTextureCacheFlush(cache, 0)
            }
        } else {
            enc.endEncoding()
            return false
        }

        if let baseTiming = timing {
            drawable.addPresentedHandler { presented in
                // A zero timestamp doesn't confirm presentation; don't turn
                // a discarded drawable into a frame using the callback clock.
                if presented.presentedTime > 0 {
                    var completed = baseTiming
                    completed.presentedNs = UInt64((presented.presentedTime * 1_000_000_000.0).rounded())
                    onPresented(completed)
                }
            }
        }
        cmdBuf.present(drawable)
        cmdBuf.commit()
        return true
    }

    private func normalizedPoint(for event: NSEvent, clamp: Bool = false) -> (Double, Double)? {
        let pt = convert(event.locationInWindow, from: nil)
        let rect = videoContentRect()
        guard rect.width > 0 && rect.height > 0 else { return nil }
        var nx = (pt.x - rect.origin.x) / rect.width
        var ny = 1.0 - (pt.y - rect.origin.y) / rect.height
        if clamp {
            nx = max(0, min(1, nx))
            ny = max(0, min(1, ny))
        } else {
            guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        }
        return (Double(nx), Double(ny))
    }

    private func contentDimensions() -> (width: CGFloat, height: CGFloat) {
        videoSizeLock.lock()
        let size = currentVideoSize
        let mode = renderScaleMode
        let zoom = renderZoomScale
        videoSizeLock.unlock()
        guard size.width > 0 && size.height > 0 else { return (bounds.width, bounds.height) }
        switch mode {
        case .fit:
            let videoAspect = size.width / size.height
            let viewAspect = bounds.width / max(1, bounds.height)
            if videoAspect > viewAspect {
                let h = bounds.width / videoAspect
                return (bounds.width * zoom, h * zoom)
            } else {
                let w = bounds.height * videoAspect
                return (w * zoom, bounds.height * zoom)
            }
        case .fill:
            return (bounds.width * zoom, bounds.height * zoom)
        case .actual:
            let backing = window?.backingScaleFactor ?? 2.0
            let ptW = (size.width / max(1.0, backing)) * zoom
            let ptH = (size.height / max(1.0, backing)) * zoom
            return (ptW, ptH)
        }
    }

    private func clampPanOffset() {
        let (cw, ch) = contentDimensions()
        let maxX = max(0, (cw - bounds.width) / 2.0)
        let maxY = max(0, (ch - bounds.height) / 2.0)
        videoSizeLock.lock()
        renderPanOffset.x = max(-maxX, min(maxX, renderPanOffset.x))
        renderPanOffset.y = max(-maxY, min(maxY, renderPanOffset.y))
        videoSizeLock.unlock()
    }

    private func isPannable() -> Bool {
        let (cw, ch) = contentDimensions()
        return cw > bounds.width + 1.0 || ch > bounds.height + 1.0
    }

    private func videoContentRect() -> CGRect {
        let (cw, ch) = contentDimensions()
        videoSizeLock.lock()
        let pan = renderPanOffset
        videoSizeLock.unlock()
        return CGRect(
            x: (bounds.width - cw) / 2.0 + pan.x,
            y: (bounds.height - ch) / 2.0 + pan.y,
            width: cw,
            height: ch
        )
    }

    private func updatePanForEdgeCursor(at pt: CGPoint) {
        guard isPannable(), !relativeMouseMode else { return }
        let (cw, ch) = contentDimensions()
        let maxX = max(0, (cw - bounds.width) / 2.0)
        let maxY = max(0, (ch - bounds.height) / 2.0)
        // Map cursor position smoothly across the view so every corner of a 1:1 / zoomed display is reachable.
        let nx = max(0, min(1, pt.x / max(1, bounds.width)))
        let ny = max(0, min(1, pt.y / max(1, bounds.height)))
        let margin: CGFloat = 0.08
        let tx = max(0, min(1, (nx - margin) / (1.0 - 2.0 * margin)))
        let ty = max(0, min(1, (ny - margin) / (1.0 - 2.0 * margin)))
        videoSizeLock.lock()
        let oldPan = renderPanOffset
        if maxX > 0 { renderPanOffset.x = maxX - tx * (2.0 * maxX) }
        if maxY > 0 { renderPanOffset.y = maxY - ty * (2.0 * maxY) }
        let moved = abs(renderPanOffset.x - oldPan.x) > 0.5 || abs(renderPanOffset.y - oldPan.y) > 0.5
        videoSizeLock.unlock()
        if moved { onNeedsRedraw?() }
    }

    override func magnify(with event: NSEvent) {
        var next = max(1.0, min(4.0, zoomScale * (1.0 + Double(event.magnification))))
        if event.phase == .ended && next < 1.04 {
            next = 1.0
        }
        zoomScale = next
        onZoomChanged?(next)
    }

    override func smartMagnify(with event: NSEvent) {
        // Two-finger double-tap toggles between 1.0x fit and 2.0x detail zoom.
        let next = zoomScale > 1.15 ? 1.0 : 2.0
        zoomScale = next
        onZoomChanged?(next)
    }

    private func updateTopEdgeHover(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let distFromTop = bounds.height - pt.y
        let inZone = lastTopEdgeState ? (distFromTop <= 72) : (distFromTop <= 28)
        if inZone != lastTopEdgeState {
            lastTopEdgeState = inZone
            onTopEdgeHover?(inZone)
        }
    }

    private func cancelPendingMove() {
        pendingMoveTask?.cancel()
        pendingMoveTask = nil
        pendingMove = nil
    }

    private func cancelPendingScroll() {
        scrollFlushTask?.cancel()
        scrollFlushTask = nil
        scrollAccumX = 0
        scrollAccumY = 0
        scrollLastPhase = 0
        scrollLastMomentum = 0
    }

    private func flushPendingScroll() {
        scrollFlushTask?.cancel()
        scrollFlushTask = nil
        let dx = scrollAccumX
        let dy = scrollAccumY
        let phase = scrollLastPhase
        let momentum = scrollLastMomentum
        scrollAccumX = 0
        scrollAccumY = 0
        scrollLastPhase = 0
        scrollLastMomentum = 0
        guard inputEnabled else { return }
        if dx != 0 || dy != 0 || phase != 0 || momentum != 0 {
            onInputEvent?(.scroll(dx: dx, dy: dy, continuous: true, phase: phase, momentumPhase: momentum))
        }
    }

    private func dispatchMoveOrDrag(x: Double, y: Double, dragButton: Int?) {
        let now = CACurrentMediaTime()
        let interval = 0.004 // 250 Hz crisp responsiveness
        let elapsed = now - lastMoveSentAt
        if elapsed >= interval {
            cancelPendingMove()
            lastMoveSentAt = now
            if let btn = dragButton {
                onInputEvent?(.mouseDrag(button: btn, x: x, y: y))
            } else {
                onInputEvent?(.mouseMove(x: x, y: y))
            }
            return
        }
        // Never drop the user's final resting coordinate: schedule one trailing flush.
        pendingMove = (x, y, dragButton)
        guard pendingMoveTask == nil else { return }
        let delay = max(0.001, interval - elapsed)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.inputEnabled, let pending = self.pendingMove else { return }
            self.pendingMoveTask = nil
            self.pendingMove = nil
            self.lastMoveSentAt = CACurrentMediaTime()
            if let btn = pending.dragButton {
                self.onInputEvent?(.mouseDrag(button: btn, x: pending.x, y: pending.y))
            } else {
                self.onInputEvent?(.mouseMove(x: pending.x, y: pending.y))
            }
        }
        pendingMoveTask = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func remappedKeyAndFlags(keyCode: UInt16, nsFlags: NSEvent.ModifierFlags) -> (UInt16, UInt64) {
        var kc = keyCode
        var fl = nsFlags
        switch modifierRemap {
        case .none:
            break
        case .swapCmdCtrl:
            let hasCmd = fl.contains(.command)
            let hasCtrl = fl.contains(.control)
            fl.remove([.command, .control])
            if hasCmd { fl.insert(.control) }
            if hasCtrl { fl.insert(.command) }
            if kc == 55 || kc == 54 { kc = 59 } // Cmd -> Ctrl
            else if kc == 59 || kc == 62 { kc = 55 } // Ctrl -> Cmd
        case .swapCmdOpt:
            let hasCmd = fl.contains(.command)
            let hasOpt = fl.contains(.option)
            fl.remove([.command, .option])
            if hasCmd { fl.insert(.option) }
            if hasOpt { fl.insert(.command) }
            if kc == 55 || kc == 54 { kc = 58 } // Cmd -> Opt
            else if kc == 58 || kc == 61 { kc = 55 } // Opt -> Cmd
        }
        return (kc, InputModifierSanitizer.cgFlags(from: fl))
    }

    override func mouseMoved(with event: NSEvent) {
        updateTopEdgeHover(with: event)
        if laserAnnotateMode {
            let now = CACurrentMediaTime()
            if now - lastLaserSentAt >= 0.016, let (x, y) = normalizedPoint(for: event) {
                lastLaserSentAt = now
                onLaserAnnotate?("laser", x, y)
            }
            return
        }
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            let dx = Double(event.deltaX) * mouseSensitivity
            let dy = Double(event.deltaY) * mouseSensitivity
            if dx != 0 || dy != 0 {
                onInputEvent?(.mouseMoveDelta(dx: dx, dy: dy))
            }
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        updatePanForEdgeCursor(at: pt)
        guard let (x, y) = normalizedPoint(for: event) else { return }
        dispatchMoveOrDrag(x: x, y: y, dragButton: nil)
    }

    private func sendDrag(button: Int, with event: NSEvent) {
        updateTopEdgeHover(with: event)
        if laserAnnotateMode && button == 0 {
            let now = CACurrentMediaTime()
            if now - lastLaserSentAt >= 0.016, let (x, y) = normalizedPoint(for: event, clamp: true) {
                lastLaserSentAt = now
                onLaserAnnotate?("draw", x, y)
            }
            return
        }
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            let dx = Double(event.deltaX) * mouseSensitivity
            let dy = Double(event.deltaY) * mouseSensitivity
            if dx != 0 || dy != 0 {
                onInputEvent?(.mouseMoveDelta(dx: dx, dy: dy))
            }
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        updatePanForEdgeCursor(at: pt)
        guard let (x, y) = normalizedPoint(for: event, clamp: true) else { return }
        dispatchMoveOrDrag(x: x, y: y, dragButton: button)
    }

    override func mouseDragged(with event: NSEvent) { sendDrag(button: 0, with: event) }
    override func rightMouseDragged(with event: NSEvent) { sendDrag(button: 1, with: event) }
    override func otherMouseDragged(with event: NSEvent) { sendDrag(button: max(2, event.buttonNumber), with: event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if laserAnnotateMode {
            if let (x, y) = normalizedPoint(for: event) {
                onLaserAnnotate?("begin", x, y)
            }
            return
        }
        if relativeMouseMode && inputEnabled && !isRelativeCursorLocked {
            setRelativeMouseLocked(true)
        }
        cancelPendingMove()
        flushPendingScroll()
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            onInputEvent?(.mouseDown(button: 0, x: 0, y: 0, clickCount: event.clickCount, relative: true))
            return
        }
        guard let (x, y) = normalizedPoint(for: event, clamp: false) else { return }
        onInputEvent?(.mouseDown(button: 0, x: x, y: y, clickCount: event.clickCount))
    }

    override func mouseUp(with event: NSEvent) {
        if laserAnnotateMode {
            if let (x, y) = normalizedPoint(for: event, clamp: true) {
                onLaserAnnotate?("end", x, y)
            }
            return
        }
        cancelPendingMove()
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            onInputEvent?(.mouseUp(button: 0, x: 0, y: 0, clickCount: event.clickCount, relative: true))
            return
        }
        guard let (x, y) = normalizedPoint(for: event, clamp: false) else { return }
        onInputEvent?(.mouseUp(button: 0, x: x, y: y, clickCount: event.clickCount))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        cancelPendingMove()
        flushPendingScroll()
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            onInputEvent?(.mouseDown(button: 1, x: 0, y: 0, clickCount: event.clickCount, relative: true))
            return
        }
        guard let (x, y) = normalizedPoint(for: event, clamp: false) else { return }
        onInputEvent?(.mouseDown(button: 1, x: x, y: y, clickCount: event.clickCount))
    }

    override func rightMouseUp(with event: NSEvent) {
        cancelPendingMove()
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            onInputEvent?(.mouseUp(button: 1, x: 0, y: 0, clickCount: event.clickCount, relative: true))
            return
        }
        guard let (x, y) = normalizedPoint(for: event, clamp: false) else { return }
        onInputEvent?(.mouseUp(button: 1, x: x, y: y, clickCount: event.clickCount))
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        cancelPendingMove()
        flushPendingScroll()
        let btn = max(2, event.buttonNumber)
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            onInputEvent?(.mouseDown(button: btn, x: 0, y: 0, clickCount: event.clickCount, relative: true))
            return
        }
        guard let (x, y) = normalizedPoint(for: event, clamp: false) else { return }
        onInputEvent?(.mouseDown(button: btn, x: x, y: y, clickCount: event.clickCount))
    }

    override func otherMouseUp(with event: NSEvent) {
        cancelPendingMove()
        let btn = max(2, event.buttonNumber)
        guard inputEnabled else { return }
        if relativeMouseMode && isRelativeCursorLocked {
            onInputEvent?(.mouseUp(button: btn, x: 0, y: 0, clickCount: event.clickCount, relative: true))
            return
        }
        guard let (x, y) = normalizedPoint(for: event, clamp: false) else { return }
        onInputEvent?(.mouseUp(button: btn, x: x, y: y, clickCount: event.clickCount))
    }

    override func scrollWheel(with event: NSEvent) {
        // Option + scroll zooms the local viewport smoothly when desired.
        if event.modifierFlags.contains(.option) && event.modifierFlags.contains(.control) {
            let next = max(1.0, min(4.0, zoomScale + Double(event.scrollingDeltaY) * 0.01))
            zoomScale = next
            onZoomChanged?(next)
            return
        }
        guard inputEnabled else { return }
        let continuous = event.hasPreciseScrollingDeltas
        let dx = Double(event.scrollingDeltaX)
        let dy = Double(event.scrollingDeltaY)
        let phase = UInt32(event.phase.rawValue)
        let momentum = UInt32(event.momentumPhase.rawValue)
        guard dx != 0 || dy != 0 || phase != 0 || momentum != 0 else { return }
        if !continuous {
            flushPendingScroll()
            // For discrete mouse wheels, `scrollingDeltaY` can be fractional (±0.1 per notch),
            // whereas the underlying CGEvent carries the exact integer line delta (±1, ±2, ...).
            let rawY = event.cgEvent?.getIntegerValueField(.scrollWheelEventDeltaAxis1) ?? 0
            let rawX = event.cgEvent?.getIntegerValueField(.scrollWheelEventDeltaAxis2) ?? 0
            let lineX = rawX != 0 ? Double(rawX) : dx
            let lineY = rawY != 0 ? Double(rawY) : dy
            guard lineX != 0 || lineY != 0 || phase != 0 || momentum != 0 else { return }
            onInputEvent?(.scroll(dx: lineX, dy: lineY, continuous: false, phase: phase, momentumPhase: momentum))
            return
        }
        // Coalesce high-frequency trackpad scroll deltas over 4ms (250 Hz) with zero lost pixels.
        scrollAccumX += dx
        scrollAccumY += dy
        if phase != 0 { scrollLastPhase = phase }
        if momentum != 0 { scrollLastMomentum = momentum }
        if scrollFlushTask == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.flushPendingScroll()
            }
            scrollFlushTask = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.004, execute: work)
        }
    }

    override func keyDown(with event: NSEvent) {
        // Ctrl+Option+Esc always exits relative mouse & shortcut capture safely.
        let mod = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 && mod == [.control, .option] {
            if relativeMouseMode {
                setRelativeMouseLocked(false)
                onExitRelativeMouse?()
            }
            if captureShortcuts {
                onEscapeShortcuts?()
            }
            return
        }
        if let idx = Self.displayHotkeyIndex(for: event) {
            onSelectDisplayIndex?(idx)
            return
        }
        if tryHandlePasteFiles(event) {
            return
        }
        guard inputEnabled else { return }
        let (kc, flags) = remappedKeyAndFlags(keyCode: event.keyCode, nsFlags: event.modifierFlags)
        onInputEvent?(.keyDown(keyCode: kc, flags: flags))
    }

    private func tryHandlePasteFiles(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Cmd+V (keyCode 9)
        guard event.keyCode == 9 && flags == [.command] else { return false }
        let pb = NSPasteboard.general
        guard let types = pb.types, types.contains(.fileURL),
              let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        onFileDrop?(urls)
        return true
    }

    private static func displayHotkeyIndex(for event: NSEvent) -> Int? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == [.control, .option] else { return nil }
        // ANSI number key codes 1..9
        let map: [UInt16: Int] = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4, 22: 5, 26: 6, 28: 7, 25: 8]
        return map[event.keyCode]
    }

    override func keyUp(with event: NSEvent) {
        guard inputEnabled else { return }
        let (kc, flags) = remappedKeyAndFlags(keyCode: event.keyCode, nsFlags: event.modifierFlags)
        onInputEvent?(.keyUp(keyCode: kc, flags: flags))
    }

    override func flagsChanged(with event: NSEvent) {
        guard inputEnabled else { return }
        let (kc, flags) = remappedKeyAndFlags(keyCode: event.keyCode, nsFlags: event.modifierFlags)
        onInputEvent?(.flagsChanged(keyCode: kc, flags: flags))
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: nil) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL],
              !urls.isEmpty else { return false }
        onFileDrop?(urls)
        return true
    }
}

struct MetalVideoView: NSViewRepresentable {
    var frameRelay: FrameRelay
    var inputEnabled: Bool
    var localCursorEnabled: Bool
    var remoteCursorShape: RemoteCursorShape
    var captureShortcuts: Bool
    var relativeMouseMode: Bool = false
    var laserAnnotateMode: Bool = false
    var modifierRemap: ModifierRemapMode = .none
    var mouseSensitivity: Double = 1.0
    var sharpnessLevel: SharpnessLevel = .auto
    var scaleMode: VideoScaleMode
    var zoomScale: Double = 1.0
    var onInputEvent: (RemoteInputEvent) -> Void
    var onFileDrop: ([URL]) -> Void
    var onTopEdgeHover: (Bool) -> Void
    var onSelectDisplayIndex: (Int) -> Void
    var onZoomChanged: ((Double) -> Void)? = nil
    var onEscapeShortcuts: (() -> Void)? = nil
    var onShortcutTapPermissionNeeded: (() -> Void)? = nil
    var onExitRelativeMouse: (() -> Void)? = nil
    var onLaserAnnotate: ((String, Double, Double) -> Void)? = nil

    func makeNSView(context: Context) -> MetalRemoteCanvasView {
        let view = MetalRemoteCanvasView(frame: .zero)
        view.inputEnabled = inputEnabled
        view.localCursorEnabled = localCursorEnabled
        view.remoteCursorShape = remoteCursorShape
        view.captureShortcuts = captureShortcuts
        view.relativeMouseMode = relativeMouseMode
        view.laserAnnotateMode = laserAnnotateMode
        view.modifierRemap = modifierRemap
        view.mouseSensitivity = mouseSensitivity
        view.sharpnessLevel = sharpnessLevel
        view.scaleMode = scaleMode
        view.zoomScale = zoomScale
        view.onInputEvent = onInputEvent
        view.onFileDrop = onFileDrop
        view.onTopEdgeHover = onTopEdgeHover
        view.onSelectDisplayIndex = onSelectDisplayIndex
        view.onZoomChanged = onZoomChanged
        view.onEscapeShortcuts = onEscapeShortcuts
        view.onShortcutTapPermissionNeeded = onShortcutTapPermissionNeeded
        view.onExitRelativeMouse = onExitRelativeMouse
        view.onLaserAnnotate = onLaserAnnotate
        view.onNeedsRedraw = { [frameRelay] in frameRelay.rerenderLatest() }
        frameRelay.attach(view)
        return view
    }

    func updateNSView(_ nsView: MetalRemoteCanvasView, context: Context) {
        nsView.inputEnabled = inputEnabled
        nsView.localCursorEnabled = localCursorEnabled
        nsView.remoteCursorShape = remoteCursorShape
        nsView.captureShortcuts = captureShortcuts
        nsView.relativeMouseMode = relativeMouseMode
        nsView.laserAnnotateMode = laserAnnotateMode
        nsView.modifierRemap = modifierRemap
        nsView.mouseSensitivity = mouseSensitivity
        nsView.sharpnessLevel = sharpnessLevel
        nsView.scaleMode = scaleMode
        if abs(nsView.zoomScale - zoomScale) > 0.005 {
            nsView.zoomScale = zoomScale
        }
        nsView.onInputEvent = onInputEvent
        nsView.onFileDrop = onFileDrop
        nsView.onTopEdgeHover = onTopEdgeHover
        nsView.onSelectDisplayIndex = onSelectDisplayIndex
        nsView.onZoomChanged = onZoomChanged
        nsView.onEscapeShortcuts = onEscapeShortcuts
        nsView.onShortcutTapPermissionNeeded = onShortcutTapPermissionNeeded
        nsView.onExitRelativeMouse = onExitRelativeMouse
        nsView.onLaserAnnotate = onLaserAnnotate
        nsView.onNeedsRedraw = { [frameRelay] in frameRelay.rerenderLatest() }
    }
}

/// Bounded render relay keeping Metal backpressure off the decoder thread.
/// Uses 1 replaceable slot on LAN (zero added delay) and a strictly bounded 2-slot
/// queue on jittery WAN/Tailscale links (`AdaptiveRenderPacing`) so burst arrivals
/// pace smoothly onto consecutive VSync ticks instead of dropping decoded frames.
final class FrameRelay: @unchecked Sendable {
    private struct FrameSlot {
        let buffer: CVPixelBuffer
        let ptsUs: UInt64?
        let timing: FrameStageTimestamps?
        let collector: BenchMetricsCollector?
    }

    private weak var view: MetalRemoteCanvasView?
    private let renderQueue = DispatchQueue(label: "com.taildesk.metal.render", qos: .userInteractive)
    private let lock = NSLock()
    private var pendingSlot: FrameSlot?
    private var queuedSlot: FrameSlot?
    private var lastDeliveredBuffer: CVPixelBuffer?
    private var renderPacing = AdaptiveRenderPacing()
    private var wifiPacingEnabled = false
    private var renderScheduled = false
    private var metrics: BenchMetricsCollector?
    private var _onPresentedTiming: (@Sendable (FrameStageTimestamps) -> Void)?
    private var _onFrameTap: (@Sendable (CVPixelBuffer) -> Void)?

    func setOnPresentedTiming(_ handler: (@Sendable (FrameStageTimestamps) -> Void)?) {
        lock.withLock { _onPresentedTiming = handler }
    }

    func setOnFrameTap(_ handler: (@Sendable (CVPixelBuffer) -> Void)?) {
        lock.withLock { _onFrameTap = handler }
    }

    func latestPixelBuffer() -> CVPixelBuffer? {
        lock.withLock { lastDeliveredBuffer }
    }

    func rerenderLatest() {
        lock.lock()
        guard let pb = lastDeliveredBuffer else {
            lock.unlock()
            return
        }
        if pendingSlot == nil {
            pendingSlot = FrameSlot(buffer: pb, ptsUs: nil, timing: nil, collector: nil)
        }
        let shouldSchedule = !renderScheduled
        renderScheduled = true
        lock.unlock()
        guard shouldSchedule else { return }
        renderQueue.async { [weak self] in
            self?.drainLatest()
        }
    }

    func measure(with collector: BenchMetricsCollector?) {
        lock.withLock { metrics = collector }
    }

    func setWiFiPacing(_ enabled: Bool) {
        lock.withLock { wifiPacingEnabled = enabled }
    }

    func updateNetworkConditions(rttMs: Double, jitterMs: Double) {
        lock.withLock {
            renderPacing.updateNetwork(rttMs: rttMs, jitterMs: jitterMs)
            if renderPacing.maxQueueDepth < 2, let newer = queuedSlot {
                pendingSlot = newer
                queuedSlot = nil
            }
        }
    }

    func attach(_ view: MetalRemoteCanvasView) {
        lock.lock()
        self.view = view
        renderPacing.submitted(ptsUs: nil, at: 0)
        lock.unlock()
    }

    func render(_ pixelBuffer: CVPixelBuffer, ptsUs: UInt64, timing: FrameStageTimestamps? = nil) {
        lock.lock()
        metrics?.recordDecoded(hasTiming: timing != nil)
        // Keep warm-up frames out of the measured window even if Metal
        // only acquires their drawable after collection starts.
        let slot = FrameSlot(buffer: pixelBuffer, ptsUs: ptsUs, timing: timing, collector: metrics)
        if renderPacing.maxQueueDepth >= 2 && pendingSlot != nil {
            // Bounded 2-slot WAN jitter queue: preserve front frame waiting on its VSync deadline;
            // if a 3rd frame arrives during a burst, replace the back slot so latency never exceeds 1 frame.
            queuedSlot = slot
        } else {
            pendingSlot = slot
            queuedSlot = nil
        }
        lastDeliveredBuffer = pixelBuffer
        let frameTap = _onFrameTap
        let shouldSchedule = !renderScheduled
        renderScheduled = true
        lock.unlock()

        frameTap?(pixelBuffer)
        guard shouldSchedule else { return }
        renderQueue.async { [weak self] in
            self?.drainLatest()
        }
    }

    private func drainLatest() {
        while autoreleasepool(invoking: renderOne) {}
    }

    private func renderOne() -> Bool {
        lock.lock()
        guard let current = pendingSlot else {
            renderScheduled = false
            lock.unlock()
            return false
        }
        let queuedCount = queuedSlot != nil ? 1 : 0
        if let deadline = renderPacing.deadline(
            ptsUs: current.ptsUs,
            now: DispatchTime.now().uptimeNanoseconds,
            queuedCount: queuedCount,
            wifiPacing: wifiPacingEnabled
        ) {
            // Leave renderScheduled set: new frames update the bounded queue
            // rather than enqueuing extra timers. No drawable is held while waiting.
            lock.unlock()
            renderQueue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: deadline)) { [weak self] in
                self?.drainLatest()
            }
            return false
        }
        let target = view
        lock.unlock()

        // Ensure NSView (`target`) is never deallocated on background `renderQueue` if the window closes mid-render.
        defer {
            if let target {
                DispatchQueue.main.async {
                    withExtendedLifetime(target) {}
                }
            }
        }

        let drawable = target?.acquireDrawable()
        lock.lock()
        // If the canvas was replaced while waiting, keep the slot intact
        // for the next iteration. Never wait for Metal while holding lock.
        guard target === view else { lock.unlock(); return true }
        let slotToDraw = pendingSlot
        if drawable != nil {
            renderPacing.submitted(ptsUs: slotToDraw?.ptsUs, at: DispatchTime.now().uptimeNanoseconds)
        }
        // Promote queued WAN frame (if any) into the front slot for the next VSync tick.
        pendingSlot = queuedSlot
        queuedSlot = nil
        let presentedCB = _onPresentedTiming
        lock.unlock()

        if let slotToDraw, let target, let drawable {
            let collector = slotToDraw.collector
            let hz = target.displayRefreshHz()
            let submitted = target.display(pixelBuffer: slotToDraw.buffer, drawable: drawable, timing: slotToDraw.timing) { [weak self] st in
                if st.presentedNs > 0 {
                    self?.recordVSync(presentedNs: st.presentedNs, refreshHz: hz)
                }
                collector?.recordPresented(st)
                presentedCB?(st)
            }
            collector?.recordRender(hasView: true, submitted: submitted)
        } else {
            slotToDraw?.collector?.recordRender(hasView: target != nil, submitted: false)
        }
        return true
    }

    private func recordVSync(presentedNs: UInt64, refreshHz: Double) {
        lock.withLock {
            renderPacing.recordVSync(presentedNs: presentedNs, refreshHz: refreshHz)
        }
    }
}
