import AppKit
import CoreVideo
import Metal
import MetalKit
import QuartzCore
import SwiftUI

/// Zero-copy Metal renderer supporting native NV12 (8-bit) and P010 (10-bit) bi-planar YUV
/// directly from VideoToolbox IOSurfaces on a dedicated `.userInteractive` render queue.
private struct SendableTextureHold: @unchecked Sendable {
    let textures: [CVMetalTexture]
}

final class MetalRemoteCanvasView: NSView {
    var onInputEvent: ((RemoteInputEvent) -> Void)?
    var inputEnabled: Bool = true
    var onFileDrop: (([URL]) -> Void)?

    private let metalLayer = CAMetalLayer()
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var textureCache: CVMetalTextureCache?
    private var yuvPipeline: MTLRenderPipelineState?
    private var bgraPipeline: MTLRenderPipelineState?
    private var samplerState: MTLSamplerState?
    private var currentVideoSize: CGSize = .zero
    private let videoSizeLock = NSLock()
    private var trackingArea: NSTrackingArea?
    private var lastMoveSentAt: CFTimeInterval = 0

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = device?.makeCommandQueue()
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
        configureMetal()
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func configureMetal() {
        guard let device else { return }
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        // Double-buffered swapchain minimizes display queuing latency.
        metalLayer.maximumDrawableCount = 2
        metalLayer.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 1).cgColor

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)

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
        // Zero-copy BT.709 video-range bi-planar YUV (NV12 / P010) -> RGB on GPU.
        fragment float4 fs_yuv(
            VertexOut in [[stage_in]],
            texture2d<float> yTex [[texture(0)]],
            texture2d<float> uvTex [[texture(1)]],
            sampler samp [[sampler(0)]],
            constant uint *is10Bit [[buffer(0)]]
        ) {
            float y = yTex.sample(samp, in.uv).r;
            float2 uv = uvTex.sample(samp, in.uv).rg;
            // Video range scaling for both 8-bit NV12 and MSB-aligned 10-bit P010.
            y = clamp((y - 0.062745) * 1.164383, 0.0, 1.0);
            uv = uv - 0.5;
            float r = y + 1.792741 * uv.y;
            float g = y - 0.213249 * uv.x - 0.532909 * uv.y;
            float b = y + 2.112402 * uv.x;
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
        if let lib = try? device.makeLibrary(source: shaderSource, options: nil),
           let vs = lib.makeFunction(name: "vs_main") {
            if let fsYuv = lib.makeFunction(name: "fs_yuv") {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vs
                desc.fragmentFunction = fsYuv
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                yuvPipeline = try? device.makeRenderPipelineState(descriptor: desc)
            }
            if let fsBgra = lib.makeFunction(name: "fs_bgra") {
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = vs
                desc.fragmentFunction = fsBgra
                desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                bgraPipeline = try? device.makeRenderPipelineState(descriptor: desc)
            }
        }

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        samplerState = device.makeSamplerState(descriptor: sampDesc)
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
        let opts: NSTrackingArea.Options = [.activeInKeyWindow, .mouseMoved, .inVisibleRect]
        let ta = NSTrackingArea(rect: bounds, options: opts, owner: self, userInfo: nil)
        addTrackingArea(ta)
        trackingArea = ta
    }

    /// Thread-safe GPU render entry point called from dedicated render queue (never stalls main UI thread).
    nonisolated func display(pixelBuffer: CVPixelBuffer) {
        guard let cache = textureCache,
              let queue = commandQueue,
              let sampler = samplerState else { return }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        videoSizeLock.lock()
        currentVideoSize = CGSize(width: w, height: h)
        videoSizeLock.unlock()

        let pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)
        let isBiPlanar = planeCount >= 2

        guard let drawable = metalLayer.nextDrawable(),
              let cmdBuf = queue.makeCommandBuffer() else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.06, alpha: 1.0)
        pass.colorAttachments[0].storeAction = .store

        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: pass) else { return }

        let drawW = Double(drawable.texture.width)
        let drawH = Double(drawable.texture.height)
        let videoAspect = Double(w) / max(1.0, Double(h))
        let viewAspect = drawW / max(1.0, drawH)
        var scale = SIMD2<Float>(1.0, 1.0)
        if videoAspect > viewAspect {
            scale.y = Float(viewAspect / videoAspect)
        } else {
            scale.x = Float(videoAspect / viewAspect)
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
                return
            }

            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            enc.setFragmentTexture(yTex, index: 0)
            enc.setFragmentTexture(uvTex, index: 1)
            enc.setFragmentSamplerState(sampler, index: 0)
            var tenFlag: UInt32 = is10Bit ? 1 : 0
            enc.setFragmentBytes(&tenFlag, length: MemoryLayout<UInt32>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()

            // Keep CVMetalTexture wrappers alive until GPU completes sampling.
            let hold = SendableTextureHold(textures: [yCV, uvCV])
            cmdBuf.addCompletedHandler { _ in
                withExtendedLifetime(hold) {}
            }
        } else if let pipeline = bgraPipeline {
            var cvTex: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex) == kCVReturnSuccess,
                  let cv = cvTex,
                  let tex = CVMetalTextureGetTexture(cv) else {
                enc.endEncoding()
                return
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
            return
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func normalizedPoint(for event: NSEvent) -> (Double, Double)? {
        let pt = convert(event.locationInWindow, from: nil)
        let rect = videoContentRect()
        guard rect.width > 0 && rect.height > 0 else { return nil }
        let nx = (pt.x - rect.origin.x) / rect.width
        let ny = 1.0 - (pt.y - rect.origin.y) / rect.height
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        return (Double(nx), Double(ny))
    }

    private func videoContentRect() -> CGRect {
        videoSizeLock.lock()
        let size = currentVideoSize
        videoSizeLock.unlock()
        guard size.width > 0 && size.height > 0 else { return bounds }
        let videoAspect = size.width / size.height
        let viewAspect = bounds.width / max(1, bounds.height)
        if videoAspect > viewAspect {
            let h = bounds.width / videoAspect
            return CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
        } else {
            let w = bounds.height * videoAspect
            return CGRect(x: (bounds.width - w) / 2, y: 0, width: w, height: bounds.height)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard inputEnabled else { return }
        let now = CACurrentMediaTime()
        guard now - lastMoveSentAt >= 0.008 else { return }
        guard let (x, y) = normalizedPoint(for: event) else { return }
        lastMoveSentAt = now
        onInputEvent?(.mouseMove(x: x, y: y))
    }

    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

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
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseDown(button: 2, x: x, y: y, clickCount: event.clickCount))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard inputEnabled, let (x, y) = normalizedPoint(for: event) else { return }
        onInputEvent?(.mouseUp(button: 2, x: x, y: y, clickCount: event.clickCount))
    }

    override func scrollWheel(with event: NSEvent) {
        guard inputEnabled else { return }
        let dx = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 10
        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
        onInputEvent?(.scroll(dx: Double(dx), dy: Double(dy)))
    }

    override func keyDown(with event: NSEvent) {
        guard inputEnabled else { return }
        onInputEvent?(.keyDown(keyCode: event.keyCode, flags: UInt64(event.modifierFlags.rawValue)))
    }

    override func keyUp(with event: NSEvent) {
        guard inputEnabled else { return }
        onInputEvent?(.keyUp(keyCode: event.keyCode, flags: UInt64(event.modifierFlags.rawValue)))
    }

    override func flagsChanged(with event: NSEvent) {
        guard inputEnabled else { return }
        onInputEvent?(.flagsChanged(flags: UInt64(event.modifierFlags.rawValue)))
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
    var onInputEvent: (RemoteInputEvent) -> Void
    var onFileDrop: ([URL]) -> Void

    func makeNSView(context: Context) -> MetalRemoteCanvasView {
        let view = MetalRemoteCanvasView(frame: .zero)
        view.inputEnabled = inputEnabled
        view.onInputEvent = onInputEvent
        view.onFileDrop = onFileDrop
        frameRelay.attach(view)
        return view
    }

    func updateNSView(_ nsView: MetalRemoteCanvasView, context: Context) {
        nsView.inputEnabled = inputEnabled
        nsView.onInputEvent = onInputEvent
        nsView.onFileDrop = onFileDrop
    }
}

/// Dedicated lock-free latest-frame Metal render queue so slow UI ticks never stall video presentation.
final class FrameRelay: @unchecked Sendable {
    private weak var view: MetalRemoteCanvasView?
    private let renderQueue = DispatchQueue(label: "com.taildesk.metal.render", qos: .userInteractive)
    private let lock = NSLock()
    private var pendingBuffer: CVPixelBuffer?
    private var renderScheduled = false

    func attach(_ view: MetalRemoteCanvasView) {
        lock.lock()
        self.view = view
        lock.unlock()
    }

    func render(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        // Latest-frame-only slot: drop stale unrendered frame instead of piling up latency.
        pendingBuffer = pixelBuffer
        let shouldSchedule = !renderScheduled
        renderScheduled = true
        lock.unlock()

        guard shouldSchedule else { return }
        renderQueue.async { [weak self] in
            self?.drainLatest()
        }
    }

    private func drainLatest() {
        while true {
            lock.lock()
            let pb = pendingBuffer
            pendingBuffer = nil
            let target = view
            if pb == nil {
                renderScheduled = false
                lock.unlock()
                return
            }
            lock.unlock()

            if let pb, let target {
                target.display(pixelBuffer: pb)
            }
        }
    }
}
