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
        vertex VertexOut vs_main(uint vid [[vertex_id]], constant float2 *scale [[buffer(0)]]) {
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
            VertexOut out;
            out.position = float4(positions[vid] * (*scale), 0.0, 1.0);
            out.uv = uvs[vid];
            return out;
        }
        // Zero-copy BT.709 / BT.601 bi-planar YUV (NV12 / P010) -> RGB on GPU.
        // flags: bit 0 = fullRange, bit 1 = bt601, bit 2 = 10-bit (P010)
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
            return tex.sample(samp, in.uv);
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

    var inputEnabled: Bool = true {
        didSet {
            if oldValue && !inputEnabled {
                onInputEvent?(.releaseAll)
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
                if localCursorEnabled && inputEnabled, let window, window.isKeyWindow {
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

    var scaleMode: VideoScaleMode = .fit {
        didSet {
            videoSizeLock.lock()
            renderScaleMode = scaleMode
            videoSizeLock.unlock()
        }
    }

    nonisolated(unsafe) private let metalLayer = CAMetalLayer()
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    nonisolated(unsafe) private var textureCache: CVMetalTextureCache?
    nonisolated(unsafe) private var yuvPipeline: MTLRenderPipelineState?
    nonisolated(unsafe) private var bgraPipeline: MTLRenderPipelineState?
    nonisolated(unsafe) private var samplerState: MTLSamplerState?
    nonisolated(unsafe) private var currentVideoSize: CGSize = .zero
    nonisolated(unsafe) private var renderScaleMode: VideoScaleMode = .fit
    private let videoSizeLock = NSLock()
    private var trackingArea: NSTrackingArea?
    private var lastMoveSentAt: CFTimeInterval = 0
    private var lastTopEdgeState = false
    nonisolated(unsafe) private var keyMonitor: Any?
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
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        for obs in resignObservers {
            NotificationCenter.default.removeObserver(obs)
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
                        self?.releaseAllInput()
                    }
                }
            )
            resignObservers.append(
                nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.releaseAllInput()
                    }
                }
            )
        } else {
            releaseAllInput()
        }
        updateKeyMonitor()
    }

    override func resignFirstResponder() -> Bool {
        releaseAllInput()
        return super.resignFirstResponder()
    }

    private func releaseAllInput() {
        guard inputEnabled else { return }
        onInputEvent?(.releaseAll)
    }

    private func updateKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        guard captureShortcuts, window != nil else { return }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            guard self.inputEnabled,
                  self.captureShortcuts,
                  let win = self.window,
                  win.isKeyWindow,
                  event.window == win else {
                return event
            }

            let flags = event.modifierFlags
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
                let cgFlags = InputModifierSanitizer.cgFlags(from: flags)
                if event.type == .keyDown {
                    self.onInputEvent?(.keyDown(keyCode: event.keyCode, flags: cgFlags))
                } else {
                    self.onInputEvent?(.keyUp(keyCode: event.keyCode, flags: cgFlags))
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
        // Disable swapchain displaySync back-pressure (macOS WindowServer composites desktop windows tear-free);
        // measured across 4 modes to deliver the lowest consistent presentation latency (~10-13ms @ 60Hz, ~5-7ms @ 120Hz)
        // vs 52-61ms with CAMetalDisplayLink / displaySyncEnabled=true!
        metalLayer.displaySyncEnabled = false
        metalLayer.maximumDrawableCount = 2
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 1).cgColor

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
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
        videoSizeLock.unlock()

        if prevSize != CGSize(width: w, height: h) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.invalidateCursorRects(for: self)
            }
        }

        let pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        let isNV12OrP010 = (pixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                            pixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                            pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                            pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let isBiPlanar = planeCount == 2 && isNV12OrP010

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
        var scale = SIMD2<Float>(1.0, 1.0)
        switch mode {
        case .fit:
            if videoAspect > viewAspect {
                scale.y = Float(viewAspect / videoAspect)
            } else {
                scale.x = Float(videoAspect / viewAspect)
            }
        case .actual:
            scale.x = Float(Double(w) / max(1.0, drawW))
            scale.y = Float(Double(h) / max(1.0, drawH))
        }

        if isBiPlanar, let pipeline = yuvPipeline {
            let is10Bit = (pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                           pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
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
            enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(uvTex, index: 1)
            enc.setFragmentSamplerState(sampler, index: 0)
            let isFullRange = (pixFmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                               pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
            var isBT601 = false
            if let mat = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) {
                isBT601 = CFEqual(mat, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
            }
            var yuvFlags: UInt32 = (isFullRange ? 1 : 0) | (isBT601 ? 2 : 0) | (is10Bit ? 4 : 0)
            enc.setFragmentBytes(&yuvFlags, length: MemoryLayout<UInt32>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()

            // Keep CVMetalTexture wrappers alive until GPU completes sampling.
            let hold = SendableTextureHold(textures: [yCV, uvCV])
            cmdBuf.addCompletedHandler { _ in
                withExtendedLifetime(hold) {}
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
            enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.setFragmentSamplerState(sampler, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            let hold = SendableTextureHold(textures: [cv])
            cmdBuf.addCompletedHandler { _ in
                withExtendedLifetime(hold) {}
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

    private func videoContentRect() -> CGRect {
        videoSizeLock.lock()
        let size = currentVideoSize
        let mode = renderScaleMode
        videoSizeLock.unlock()
        guard size.width > 0 && size.height > 0 else { return bounds }
        switch mode {
        case .fit:
            let videoAspect = size.width / size.height
            let viewAspect = bounds.width / max(1, bounds.height)
            if videoAspect > viewAspect {
                let h = bounds.width / videoAspect
                return CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
            } else {
                let w = bounds.height * videoAspect
                return CGRect(x: (bounds.width - w) / 2, y: 0, width: w, height: bounds.height)
            }
        case .actual:
            let backing = window?.backingScaleFactor ?? 2.0
            let ptW = size.width / max(1.0, backing)
            let ptH = size.height / max(1.0, backing)
            return CGRect(
                x: (bounds.width - ptW) / 2,
                y: (bounds.height - ptH) / 2,
                width: ptW,
                height: ptH
            )
        }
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

    override func mouseMoved(with event: NSEvent) {
        updateTopEdgeHover(with: event)
        guard inputEnabled else { return }
        let now = CACurrentMediaTime()
        guard now - lastMoveSentAt >= 0.008 else { return }
        guard let (x, y) = normalizedPoint(for: event) else { return }
        lastMoveSentAt = now
        onInputEvent?(.mouseMove(x: x, y: y))
    }

    private func sendDrag(button: Int, with event: NSEvent) {
        updateTopEdgeHover(with: event)
        guard inputEnabled else { return }
        let now = CACurrentMediaTime()
        guard now - lastMoveSentAt >= 0.006 else { return }
        guard let (x, y) = normalizedPoint(for: event, clamp: true) else { return }
        lastMoveSentAt = now
        onInputEvent?(.mouseDrag(button: button, x: x, y: y))
    }

    override func mouseDragged(with event: NSEvent) { sendDrag(button: 0, with: event) }
    override func rightMouseDragged(with event: NSEvent) { sendDrag(button: 1, with: event) }
    override func otherMouseDragged(with event: NSEvent) { sendDrag(button: 2, with: event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseDown(button: 0, x: x, y: y, clickCount: event.clickCount))
    }

    override func mouseUp(with event: NSEvent) {
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseUp(button: 0, x: x, y: y, clickCount: event.clickCount))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseDown(button: 1, x: x, y: y, clickCount: event.clickCount))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseUp(button: 1, x: x, y: y, clickCount: event.clickCount))
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseDown(button: 2, x: x, y: y, clickCount: event.clickCount))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseUp(button: 2, x: x, y: y, clickCount: event.clickCount))
    }

    override func scrollWheel(with event: NSEvent) {
        guard inputEnabled else { return }
        let continuous = event.hasPreciseScrollingDeltas
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        guard dx != 0 || dy != 0 else { return }
        onInputEvent?(.scroll(dx: Double(dx), dy: Double(dy), continuous: continuous))
    }

    override func keyDown(with event: NSEvent) {
        if let idx = Self.displayHotkeyIndex(for: event) {
            onSelectDisplayIndex?(idx)
            return
        }
        if tryHandlePasteFiles(event) {
            return
        }
        guard inputEnabled else { return }
        let flags = InputModifierSanitizer.cgFlags(from: event.modifierFlags)
        onInputEvent?(.keyDown(keyCode: event.keyCode, flags: flags))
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
        let flags = InputModifierSanitizer.cgFlags(from: event.modifierFlags)
        onInputEvent?(.keyUp(keyCode: event.keyCode, flags: flags))
    }

    override func flagsChanged(with event: NSEvent) {
        guard inputEnabled else { return }
        let flags = InputModifierSanitizer.cgFlags(from: event.modifierFlags)
        onInputEvent?(.flagsChanged(keyCode: event.keyCode, flags: flags))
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
    var scaleMode: VideoScaleMode
    var onInputEvent: (RemoteInputEvent) -> Void
    var onFileDrop: ([URL]) -> Void
    var onTopEdgeHover: (Bool) -> Void
    var onSelectDisplayIndex: (Int) -> Void

    func makeNSView(context: Context) -> MetalRemoteCanvasView {
        let view = MetalRemoteCanvasView(frame: .zero)
        view.inputEnabled = inputEnabled
        view.localCursorEnabled = localCursorEnabled
        view.remoteCursorShape = remoteCursorShape
        view.captureShortcuts = captureShortcuts
        view.scaleMode = scaleMode
        view.onInputEvent = onInputEvent
        view.onFileDrop = onFileDrop
        view.onTopEdgeHover = onTopEdgeHover
        view.onSelectDisplayIndex = onSelectDisplayIndex
        frameRelay.attach(view)
        return view
    }

    func updateNSView(_ nsView: MetalRemoteCanvasView, context: Context) {
        nsView.inputEnabled = inputEnabled
        nsView.localCursorEnabled = localCursorEnabled
        nsView.remoteCursorShape = remoteCursorShape
        nsView.captureShortcuts = captureShortcuts
        nsView.scaleMode = scaleMode
        nsView.onInputEvent = onInputEvent
        nsView.onFileDrop = onFileDrop
        nsView.onTopEdgeHover = onTopEdgeHover
        nsView.onSelectDisplayIndex = onSelectDisplayIndex
    }
}

/// A single replaceable slot keeps Metal backpressure off the decoder thread.
final class FrameRelay: @unchecked Sendable {
    private weak var view: MetalRemoteCanvasView?
    private let renderQueue = DispatchQueue(label: "com.taildesk.metal.render", qos: .userInteractive)
    private let lock = NSLock()
    private var pendingBuffer: CVPixelBuffer?
    private var pendingTiming: FrameStageTimestamps?
    private var pendingCollector: BenchMetricsCollector?
    private var renderScheduled = false
    private var metrics: BenchMetricsCollector?

    func measure(with collector: BenchMetricsCollector?) {
        lock.withLock { metrics = collector }
    }

    func attach(_ view: MetalRemoteCanvasView) {
        lock.lock()
        self.view = view
        lock.unlock()
    }

    func render(_ pixelBuffer: CVPixelBuffer, timing: FrameStageTimestamps? = nil) {
        lock.lock()
        // Latest-frame-only slot: drop stale unrendered frame instead of piling up latency.
        metrics?.recordDecoded(hasTiming: timing != nil)
        pendingBuffer = pixelBuffer
        pendingTiming = timing
        // Keep warm-up frames out of the measured window even if Metal
        // only acquires their drawable after collection starts.
        pendingCollector = metrics
        let shouldSchedule = !renderScheduled
        renderScheduled = true
        lock.unlock()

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
        guard pendingBuffer != nil else {
            renderScheduled = false
            lock.unlock()
            return false
        }
        let target = view
        lock.unlock()

        let drawable = target?.acquireDrawable()
        lock.lock()
        // If the canvas was replaced while waiting, keep the slot intact
        // for the next iteration. Never wait for Metal while holding lock.
        guard target === view else { lock.unlock(); return true }
        let pb = pendingBuffer
        let timing = pendingTiming
        let collector = pendingCollector
        pendingCollector = nil
        pendingBuffer = nil
        pendingTiming = nil
        lock.unlock()

        if let pb, let target, let drawable {
            let submitted = target.display(pixelBuffer: pb, drawable: drawable, timing: timing) { st in
                collector?.recordPresented(st)
            }
            collector?.recordRender(hasView: true, submitted: submitted)
        } else {
            collector?.recordRender(hasView: target != nil, submitted: false)
        }
        return true
    }
}
