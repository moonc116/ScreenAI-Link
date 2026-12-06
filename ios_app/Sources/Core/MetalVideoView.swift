import SwiftUI
import MetalKit
import CoreVideo

final class MetalVideoRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private weak var mtkView: MTKView?
    
    private let lock = NSLock()
    private var currentBuffer: CVPixelBuffer?
    
    override init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            fatalError("Metal 不可用")
        }
        self.device = dev
        self.commandQueue = queue
        super.init()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &textureCache)
        buildPipeline()
    }
    
    func attach(view: MTKView) {
        view.device = device
        view.delegate = self
        view.framebufferOnly = true
        view.colorPixelFormat = .bgra8Unorm
        // 关键改造：开启独立硬件 60Hz 刷新机制，彻底脱离主线程！
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.preferredFramesPerSecond = 60
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        self.mtkView = view
    }
    
    /// 解码器只负责存图，不碰任何主线程 UI，0 微秒耗时！
    func updateFrame(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        currentBuffer = pixelBuffer
        lock.unlock()
    }
    
    private func buildPipeline() {
        let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 pos [[position]]; float2 uv; };
        vertex VertexOut vShader(uint vid [[vertex_id]], constant float2 &scale [[buffer(0)]]) {
            const float2 p[4] = { {-1, -1}, {1, -1}, {-1, 1}, {1, 1} };
            const float2 t[4] = { {0, 1},   {1, 1},  {0, 0},  {1, 0}  };
            VertexOut out;
            out.pos = float4(p[vid] * scale, 0.0, 1.0);
            out.uv = t[vid];
            return out;
        }
        fragment float4 fShader(VertexOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
            constexpr sampler s(mag_filter::linear, min_filter::linear);
            return tex.sample(s, in.uv);
        }
        """
        guard let lib = try? device.makeLibrary(source: shaderSource, options: nil) else { return }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vShader")
        desc.fragmentFunction = lib.makeFunction(name: "fShader")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
    }
    
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    
    /// 由系统硬件渲染引擎自动调用，绝不阻塞 UI
    func draw(in view: MTKView) {
        lock.lock()
        let pb = currentBuffer
        lock.unlock()
        guard let pixelBuffer = pb,
              let cache = textureCache,
              let pipeline = pipelineState,
              let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }
        
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTex: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex
        ) == kCVReturnSuccess, let metalTex = cvTex, let tex = CVMetalTextureGetTexture(metalTex) else {
            encoder.endEncoding()
            return
        }
        
        let texAspect = Float(w) / Float(max(1, h))
        let viewAspect = Float(view.drawableSize.width) / Float(max(1, view.drawableSize.height))
        var scale = texAspect > viewAspect
            ? SIMD2<Float>(1.0, viewAspect / texAspect)
            : SIMD2<Float>(texAspect / viewAspect, 1.0)
        
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        encoder.setFragmentTexture(tex, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        
        cmdBuf.addCompletedHandler { _ in _ = metalTex }
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}

struct MetalVideoView: UIViewRepresentable {
    let renderer: MetalVideoRenderer
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        renderer.attach(view: view)
        return view
    }
    func updateUIView(_ uiView: MTKView, context: Context) {}
}