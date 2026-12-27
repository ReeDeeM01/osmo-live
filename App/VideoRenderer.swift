import CoreVideo
import MetalKit
import SwiftUI

struct ViewOptions: Equatable {
    var turns = 0          // clockwise quarter turns
    var crop = false       // 9:16 cut from an unturned 16:9 picture
    var zebra: Float = 0   // threshold 0...1, 0 = off
    var falseColor = false
    var lut = ""
}

/// Draws the newest decoded picture: crop, rotation, LUT, zebra, false colour.
/// The shader is compiled at run time, so the build needs no Metal toolchain.
final class VideoRenderer: NSObject, MTKViewDelegate {
    private struct Uniforms {
        var col0: SIMD2<Float>, col1: SIMD2<Float>, offset: SIMD2<Float>
        var zebra: Float, falseColor: Float, lutSize: Float, pad: Float = 0
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct U { float2 c0; float2 c1; float2 off; float zebra; float falseColor; float lutSize; float pad; };
    struct V { float4 pos [[position]]; float2 uv; };
    vertex V vmain(uint i [[vertex_id]], constant U &u [[buffer(0)]]) {
        float2 p = float2(i & 1, i >> 1);
        V o;
        o.pos = float4(p.x * 2 - 1, 1 - p.y * 2, 0, 1);
        o.uv = u.c0 * p.x + u.c1 * p.y + u.off;
        return o;
    }
    float3 heat(float y) {
        if (y < 0.03) return float3(0.45, 0.0, 0.65);
        if (y < 0.10) return float3(0.05, 0.2, 0.9);
        if (y >= 0.38 && y < 0.44) return float3(0.1, 0.75, 0.2);
        if (y >= 0.52 && y < 0.58) return float3(1.0, 0.55, 0.65);
        if (y >= 0.97) return float3(0.95, 0.05, 0.05);
        if (y >= 0.90) return float3(1.0, 0.9, 0.1);
        return float3(y);
    }
    fragment float4 fmain(V in [[stage_in]], constant U &u [[buffer(0)]],
                          texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]],
                          texture3d<float> lut [[texture(2)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float y = (luma.sample(s, in.uv).r * 255.0 - 16.0) / 219.0;
        float2 c = (chroma.sample(s, in.uv).rg * 255.0 - 128.0) / 224.0;
        float level = saturate(y);
        if (u.falseColor > 0.5) return float4(heat(level), 1);
        float3 rgb = saturate(float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x));
        if (u.lutSize > 1) rgb = lut.sample(s, rgb * (u.lutSize - 1) / u.lutSize + 0.5 / u.lutSize).rgb;
        if (u.zebra > 0 && level >= u.zebra && fmod(in.pos.x + in.pos.y, 18.0) < 7.0) rgb = float3(0.0);
        return float4(rgb, 1);
    }
    """

    let view: MTKView
    private(set) var error: String?
    private let queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var cache: CVMetalTextureCache?
    private var buffer: CVPixelBuffer?
    private var lutTexture: MTLTexture?
    private var lutSize = 0
    private var options = ViewOptions()

    override init() {
        let device = MTLCreateSystemDefaultDevice()
        view = MTKView(frame: .zero, device: device)
        queue = device?.makeCommandQueue()
        super.init()
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.colorPixelFormat = .bgra8Unorm
        view.isUserInteractionEnabled = false
        view.delegate = self
        guard let device else { error = "Metal nu e disponibil"; return }
        do {
            let library = try device.makeLibrary(source: Self.source, options: nil)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "vmain")
            d.fragmentFunction = library.makeFunction(name: "fmain")
            d.colorAttachments[0].pixelFormat = view.colorPixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: d)
        } catch { self.error = "Shader: \(error.localizedDescription)" }
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        setLut(nil)
    }

    // Main thread only from here on.
    func show(_ b: CVPixelBuffer) { buffer = b; view.draw() }

    func update(_ o: ViewOptions, lut: Lut?) {
        if o.lut != options.lut || (lut == nil) != (lutSize == 0) { setLut(lut) }
        options = o
        view.draw()
    }

    private func setLut(_ lut: Lut?) {
        lutSize = lut?.size ?? 0
        let n = lut?.size ?? 1
        let d = MTLTextureDescriptor()
        d.textureType = .type3D
        d.pixelFormat = .rgba16Unorm
        d.width = n; d.height = n; d.depth = n
        lutTexture = view.device?.makeTexture(descriptor: d)
        let data = lut?.table ?? [0, 0, 0, 65535]
        data.withUnsafeBytes {
            lutTexture?.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                                withBytes: $0.baseAddress!, bytesPerRow: n * 8, bytesPerImage: n * n * 8)
        }
    }

    private func texture(_ b: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
        guard let cache else { return nil }
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, b, nil, format, CVPixelBufferGetWidthOfPlane(b, plane),
                                                  CVPixelBufferGetHeightOfPlane(b, plane), plane, &t)
        return t
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        DispatchQueue.main.async { view.draw() }
    }

    func draw(in view: MTKView) {
        guard let buffer, let pipeline, let y = texture(buffer, 0, .r8Unorm), let c = texture(buffer, 1, .rg8Unorm),
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let commands = queue?.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        // Screen (x, y) -> source picture (u, v) = col0 * x + col1 * y + offset
        var u: Uniforms
        func make(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ o: SIMD2<Float>) -> Uniforms {
            Uniforms(col0: a, col1: b, offset: o, zebra: options.zebra, falseColor: options.falseColor ? 1 : 0,
                     lutSize: Float(lutSize))
        }
        switch options.turns & 3 {
        case 1: u = make([0, -1], [1, 0], [0, 1])
        case 2: u = make([-1, 0], [0, -1], [1, 1])
        case 3: u = make([0, 1], [-1, 0], [1, 0])
        default: u = make([1, 0], [0, 1], [0, 0])
        }
        if options.crop && options.turns & 1 == 0 {
            let w: Float = 81.0 / 256.0
            u.offset += u.col0 * ((1 - w) / 2)
            u.col0 *= w
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(y), index: 0)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(c), index: 1)
        encoder.setFragmentTexture(lutTexture, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commands.present(drawable)
        // Keep the picture's memory alive until the GPU is done with it.
        commands.addCompletedHandler { _ in withExtendedLifetime((buffer, y, c)) {} }
        commands.commit()
    }
}

struct MetalVideo: UIViewRepresentable {
    let renderer: VideoRenderer
    func makeUIView(context: Context) -> MTKView { renderer.view }
    func updateUIView(_ view: MTKView, context: Context) {}
}
