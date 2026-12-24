import SwiftUI
import MetalKit
import OmniKit

/// The folder map's ground, drawn by the GPU: the land (`FolderMap.field`, whose shore is 1), and a dot for each
/// file on it. Positions and field are uploaded once a map; a pan or a zoom is one uniform, so 250,000 files
/// follow the pointer. It redraws when something in it changed, never on a timer.
struct MapSurface: NSViewRepresentable {
    let map: FolderMap
    /// Bumps with each new map.
    let version: Int
    let camera: MapCamera
    let dotRadius: CGFloat
    let ink: Ink

    /// The colors, resolved for the appearance the map is drawn in.
    struct Ink: Equatable {
        var land, rise, shore, dot: SIMD4<Float>

        /// `quiet`: the dots step back while one file and its neighbors are looked at.
        static func of(_ scheme: ColorScheme, dots: Int, quiet: Bool) -> Ink {
            let dark = scheme == .dark, tone: Float = dark ? 1 : 0
            // Where files are many their dots cover each other, and each is fainter.
            let dot: Float = quiet ? 0.10 : dots > 20_000 ? (dark ? 0.24 : 0.20) : (dark ? 0.38 : 0.28)
            func ink(_ a: Float) -> SIMD4<Float> { SIMD4(tone, tone, tone, a) }
            return dark ? Ink(land: ink(0.055), rise: ink(0.030), shore: ink(0.10), dot: ink(dot))
                        : Ink(land: ink(0.036), rise: ink(0.024), shore: ink(0.075), dot: ink(dot))
        }
    }

    func makeCoordinator() -> Renderer { Renderer() }

    func makeNSView(context: Context) -> MTKView {
        let v = MTKView()
        v.device = MapPipeline.shared?.device
        v.colorPixelFormat = .bgra8Unorm
        v.framebufferOnly = true
        v.isPaused = true                 // no display link: a redraw is asked for
        v.enableSetNeedsDisplay = true
        v.layer?.isOpaque = false
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        v.delegate = context.coordinator
        context.coordinator.sync(v, self)
        return v
    }

    func updateNSView(_ v: MTKView, context: Context) { context.coordinator.sync(v, self) }

    final class Renderer: NSObject, MTKViewDelegate {
        private var shown: (version: Int, camera: MapCamera, radius: CGFloat, ink: Ink)?
        private var points: MTLBuffer?, field: MTLTexture?, count = 0
        private var origin = SIMD2<Float>.zero, extent: Float = 1

        /// SwiftUI updates this on every change around it (a hover); only a change of its own redraws.
        func sync(_ view: MTKView, _ s: MapSurface) {
            if shown?.version != s.version { upload(s.map) }
            let now = (s.version, s.camera, s.dotRadius, s.ink)
            if let shown, shown == now { return }
            shown = now
            view.setNeedsDisplay(view.bounds)
        }

        private func upload(_ m: FolderMap) {
            points = nil; field = nil; count = 0
            guard let device = MapPipeline.shared?.device, !m.positions.isEmpty else { return }
            count = m.positions.count; origin = m.origin; extent = m.extent
            points = m.positions.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: m.side, height: m.side, mipmapped: false)
            field = device.makeTexture(descriptor: d)
            let half = m.field.map { Float16(min($0, 1_000)) }
            half.withUnsafeBytes { field?.replace(region: MTLRegionMake2D(0, 0, m.side, m.side), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: m.side * 2) }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { view.setNeedsDisplay(view.bounds) }

        func draw(in view: MTKView) {
            // Drawn even with nothing on it, so the drawable is cleared: one never drawn to shows garbage.
            guard let p = MapPipeline.shared, let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let cmd = p.queue.makeCommandBuffer(), let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
            if let shown, let points, let field, count > 0 {
                let px = Float(view.drawableSize.width) / Float(max(view.bounds.width, 1))
                var u = Uniforms(center: shown.camera.center, viewport: SIMD2(Float(view.drawableSize.width), Float(view.drawableSize.height)),
                                 origin: origin, extent: extent, scale: Float(shown.camera.scale) * px, dot: max(Float(shown.radius) * 2 * px, 1), pad: 0,
                                 land: shown.ink.land, rise: shown.ink.rise, shore: shown.ink.shore, ink: shown.ink.dot)
                enc.setRenderPipelineState(p.land)
                enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
                enc.setFragmentTexture(field, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.setRenderPipelineState(p.dots)
                enc.setVertexBuffer(points, offset: 0, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
                enc.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count)
            }
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
        }
    }

    /// As `U` in the shader.
    private struct Uniforms {
        var center, viewport, origin: SIMD2<Float>
        var extent, scale, dot, pad: Float
        var land, rise, shore, ink: SIMD4<Float>
    }
}

/// Where a map is looked at from: the point of it in the middle of the pane, and points on screen to a unit of it.
struct MapCamera: Equatable {
    var center: SIMD2<Float>
    var scale: CGFloat

    func screen(_ p: SIMD2<Float>, in size: CGSize) -> CGPoint {
        CGPoint(x: size.width / 2 + CGFloat(p.x - center.x) * scale, y: size.height / 2 + CGFloat(p.y - center.y) * scale)
    }
    func map(_ q: CGPoint, in size: CGSize) -> SIMD2<Float> {
        center + SIMD2(Float((q.x - size.width / 2) / scale), Float((q.y - size.height / 2) / scale))
    }
}

/// Device, queue and pipelines, compiled once from source (no .metal build step).
private final class MapPipeline: @unchecked Sendable {
    static let shared = MapPipeline()
    let device: MTLDevice, queue: MTLCommandQueue
    let land: MTLRenderPipelineState, dots: MTLRenderPipelineState

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct U { float2 center, viewport, origin; float extent, scale, dot, pad; float4 land, rise, shore, ink; };

    vertex float4 land_vertex(uint i [[vertex_id]]) { return float4(float2(i == 1 ? 3 : -1, i == 2 ? 3 : -1), 0, 1); }

    // A cubic B-spline in four bilinear reads: with one, the shore of a map zoomed in is a polygon of the grid.
    float height(texture2d<float> t, float2 uv) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 n = float2(t.get_width(), t.get_height()), x = uv * n - 0.5, i = floor(x), f = x - i;
        float2 w0 = (1 - f) * (1 - f) * (1 - f) / 6, w1 = (4 - 6 * f * f + 3 * f * f * f) / 6;
        float2 w3 = f * f * f / 6, w2 = 1 - w0 - w1 - w3, a = w0 + w1, b = w2 + w3;
        float2 lo = (i - 0.5 + w1 / a) / n, hi = (i + 1.5 + w3 / b) / n;
        return a.y * (a.x * t.sample(s, lo).r + b.x * t.sample(s, float2(hi.x, lo.y)).r)
             + b.y * (a.x * t.sample(s, float2(lo.x, hi.y)).r + b.x * t.sample(s, hi).r);
    }
    float4 over(float4 top, float4 under) { return top + under * (1 - top.a); }   // premultiplied

    fragment float4 land_fragment(float4 at [[position]], constant U& u [[buffer(0)]], texture2d<float> field [[texture(0)]]) {
        float2 uv = ((at.xy - u.viewport / 2) / u.scale + u.center - u.origin) / u.extent;
        float v = any(uv < 0) || any(uv > 1) ? 0 : height(field, uv);
        float w = max(fwidth(v), 1e-5);
        float4 c = float4(u.land.rgb, 1) * u.land.a * saturate((v - 1) / w + 0.5);
        // Higher ground in two steps, as a relief map has them.
        for (float level : { 3.2, 9.0 }) c = over(float4(u.rise.rgb, 1) * u.rise.a * saturate((v - level) / w + 0.5), c);
        return over(float4(u.shore.rgb, 1) * u.shore.a * saturate(1.25 - abs(v - 1) / w), c);
    }

    struct Dot { float4 position [[position]]; float size [[point_size]]; float across; };
    vertex Dot dot_vertex(uint i [[vertex_id]], const device float2* p [[buffer(0)]], constant U& u [[buffer(1)]]) {
        float2 q = (p[i] - u.center) * u.scale / u.viewport * 2;
        return { float4(q.x, -q.y, 0, 1), u.dot, u.dot };
    }
    fragment float4 dot_fragment(Dot in [[stage_in]], float2 c [[point_coord]], constant U& u [[buffer(0)]]) {
        float d = length(c - 0.5) * in.across;
        return float4(u.ink.rgb, 1) * u.ink.a * saturate((in.across / 2 - d) + 0.5);
    }
    """

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let lib = try? device.makeLibrary(source: Self.source, options: nil) else { return nil }
        func pipeline(_ v: String, _ f: String) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v); d.fragmentFunction = lib.makeFunction(name: f)
            let a = d.colorAttachments[0]!
            a.pixelFormat = .bgra8Unorm
            a.isBlendingEnabled = true          // premultiplied, one over the other
            a.sourceRGBBlendFactor = .one; a.sourceAlphaBlendFactor = .one
            a.destinationRGBBlendFactor = .oneMinusSourceAlpha; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let land = pipeline("land_vertex", "land_fragment"), let dots = pipeline("dot_vertex", "dot_fragment") else { return nil }
        self.device = device; self.queue = queue; self.land = land; self.dots = dots
    }
}
