using System.Diagnostics;
using System.Numerics;
using System.Reflection;
using System.Runtime.InteropServices;
using CoreFoundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using UnitsNet;

namespace Rasm.Metal.Tests;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct VectorTileUniformsAbi(Vector4 BackgroundColor, uint ViewportWidth, uint ViewportHeight, uint TileSize, uint PrimitiveCount);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct VectorPrimitiveAbi(Vector4 Bounds, Vector4 FillColor, Vector4 StrokeColor, uint PointOffset, uint PointCount, float StrokeWidth, uint FillRule);

// --- [OPERATIONS] -----------------------------------------------------------------------

public sealed partial class MetalTests {

    // --- [ACES]

    [TestMethod]
    [DataRow(100d)]
    [DataRow(1000d)]
    [DataRow(10_000d)]
    public void AcesViewTransformRendersFinitePixelsAcrossPeakLuminances(double peakNits) {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        Vector4[] source = [.. Enumerable.Range(0, extent.Width * extent.Height).Select(static index => new Vector4(0.18f * (index + 1), 0.1f * (index + 1), 0.05f * (index + 1), 1f))];
        DisplayDevice device = new(new ColorEncoding(Gamut.Rec2020, new Transfer.Linear()), Luminance.FromNits(peakNits), Gamut.Rec2020);
        ViewTransform aces = ViewTransform.Aces(device).ThrowIfFail();
        ColorEncoding acescg = new(Gamut.Acescg, new Transfer.Linear());
        ColorEncoding rec2020 = new(Gamut.Rec2020, new Transfer.Linear());
        PixelPass viewed = new PixelPass.Point(Data(source, extent).Opaque, aces.Formed(acescg, rec2020));

        PixelFrame rendered = PassEncoder.Rendered(viewed, extent).Run();

        Assert.AreEqual(extent, rendered.Extent);
        Vector4[] pixels = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
        foreach (Vector4 pixel in pixels) {
            Assert.IsTrue(float.IsFinite(pixel.X) && float.IsFinite(pixel.Y) && float.IsFinite(pixel.Z));
            Assert.AreEqual(1f, pixel.W, 1e-4f);
        }
        Assert.IsGreaterThan(pixels[0].X, pixels[^1].X);
    }

    // --- [LIFETIME]

    [TestMethod]
    public void DisposingEncoderWhileCommittedCommandBuffersAreInFlightSucceeds() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(1024, 1024).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelPass pass = new PixelPass.Filtered(Data(source, extent).Opaque, new ImageFilter.Gaussian(8d, WrapMode.Clamp));

        for (int round = 0; round < 8; ++round) {
            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture input = Texture(device, extent, source);
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, []);

            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            encoder.Dispose();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
        }
    }

    [TestMethod]
    public void DisposingEncodedCommandBufferWithoutCommitDoesNotFailHeapValidation() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(256, 256).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelPass pass = new PixelPass.Filtered(Data(source, extent).Opaque, new ImageFilter.Gaussian(8d, WrapMode.Clamp));

        for (int round = 0; round < 10; ++round) {
            using PassEncoder encoder = PassEncoder.For(device).Run();
            using IMTLTexture input = Texture(device, extent, source);
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, []);

            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
        }
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
    }

    [TestMethod]
    public void MidEncodeFilterFailureDoesNotCorruptSubsequentMeasurements() {
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        PixelPass input = Data(source, extent).Opaque;
        PixelPass intermediate = new PixelPass.Filtered(input, new ImageFilter.Gaussian(1.5d, WrapMode.Clamp));
        PixelPass broken = new PixelPass.Filtered(intermediate, new ImageFilter.KuwaharaQuadrants(20_000d));

        Fin<PixelFrame> failed = PassEncoder.Rendered(broken, extent).RunSafe();
        Assert.IsTrue(failed.IsFail);

        PixelFrame laplacian = PassEncoder.Rendered(new PixelPass.Filtered(input, new ImageFilter.Laplacian()), extent).Run();
        Assert.AreEqual(extent, laplacian.Extent);

        Scope.Histogram histogram = Scope.Histogram.Validated(4, 2, Gamut.StandardRgb).ThrowIfFail();
        MeasuredValue measured = PassEncoder.Measure(input, new Measurement.Scope(histogram)).Run();
        Assert.IsInstanceOfType<MeasuredValue.Counts>(measured);
    }

    [TestMethod]
    public void BakeWithOversizedDimensionReturnsFailureInsteadOfThrowingOverflowException() {
        ColorEncoding linear = new(Gamut.StandardRgb, new Transfer.Linear());
        ColorTransform passthrough = ColorTransform.Of([]);
        LutSpace space = new(linear, passthrough, passthrough);

        Fin<ColorTransform> result = PassEncoder.Bake(space, 2049, static pass => pass, Gamut.StandardRgb, linear).RunSafe();

        Assert.IsTrue(result.IsFail);
    }

    [TestMethod]
    public void ParallelStitchedPipelineCacheMissesDoNotRaceOnEmptyMetalArrays() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        Vector4[] source = Samples(extent, 1f);
        using PassEncoder encoder = PassEncoder.For(device).Run();
        using IMTLTexture input = Texture(device, extent, source);
        ColorTransform[] basis = [
            new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))),
            new ColorTransform.Affine(Matrix4x4.CreateScale(1.1f)),
            new ColorTransform.Transfer(Transfer.Gamma.Srgb),
            new ColorTransform.Transfer(Transfer.Pq.High),
            new ColorTransform.Transfer(Transfer.Hlg.High),
            new ColorTransform.NegativeDesaturation(),
            new ColorTransform.PbrNeutral(),
            new ColorTransform.Exponent(ExponentStyle.BasicFwd, Vector3.One, Vector3.Zero),
            new ColorTransform.Cdl(CdlStyle.Fwd, Vector3.One, Vector3.Zero, Vector3.One, 1f),
        ];

        _ = Parallel.For(1, 301, index => {
            Seq<ColorTransform> steps = toSeq(Enumerable.Range(0, basis.Length).Where(bit => (index & (1 << bit)) is not 0).Select(bit => basis[bit]));
            PixelPass pass = new PixelPass.Point(new PixelPass.Frame(), ColorTransform.Of(steps));
            using IMTLTexture output = Texture(device, extent, new Vector4[source.Length]);
            FrameTextures frame = new(input, output, []);
            using MPSCommandBuffer command = encoder.Encode(pass, frame).Run();
            command.Commit();
            command.WaitUntilCompleted();
            Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
        });
    }

    // --- [VECTOR]

    [TestMethod]
    public void VectorFragmentResolveMatchesComputeCoverageAtSubpixelEdge() {
        const int Size = 32;
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        using IMTLLibrary? library = CompileVectorLibrary(device);
        Assert.IsNotNull(library);

        using IMTLFunction? computeFn = library.CreateFunction("vector_resolve_compute");
        using IMTLFunction? windingVertexFn = library.CreateFunction("vector_quad_vertex");
        using IMTLFunction? windingFragmentFn = library.CreateFunction("vector_winding_fragment");
        using IMTLFunction? resolveVertexFn = library.CreateFunction("vector_resolve_vertex");
        using IMTLFunction? resolveFragmentFn = library.CreateFunction("vector_resolve_fragment");
        Assert.IsNotNull(computeFn);
        Assert.IsNotNull(windingVertexFn);
        Assert.IsNotNull(windingFragmentFn);
        Assert.IsNotNull(resolveVertexFn);
        Assert.IsNotNull(resolveFragmentFn);

        using IMTLComputePipelineState? computePipeline = device.CreateComputePipelineState(computeFn, out NSError computeErr);
        Assert.IsNull(computeErr);
        Assert.IsNotNull(computePipeline);

        using MTLRenderPipelineDescriptor windingDesc = new() { VertexFunction = windingVertexFn, FragmentFunction = windingFragmentFn };
        windingDesc.ColorAttachments[0].PixelFormat = MTLPixelFormat.RGBA16Float;
        windingDesc.ColorAttachments[1].PixelFormat = MTLPixelFormat.RG32Float;
        using IMTLRenderPipelineState? windingPipeline = device.CreateRenderPipelineState(windingDesc, out NSError windingErr);
        Assert.IsNull(windingErr);
        Assert.IsNotNull(windingPipeline);

        using MTLRenderPipelineDescriptor resolveDesc = new() { VertexFunction = resolveVertexFn, FragmentFunction = resolveFragmentFn };
        resolveDesc.ColorAttachments[0].PixelFormat = MTLPixelFormat.RGBA16Float;
        resolveDesc.ColorAttachments[1].PixelFormat = MTLPixelFormat.RG32Float;
        using IMTLRenderPipelineState? resolvePipeline = device.CreateRenderPipelineState(resolveDesc, out NSError resolveErr);
        Assert.IsNull(resolveErr);
        Assert.IsNotNull(resolvePipeline);

        using MTLTextureDescriptor rgbaDesc = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA16Float, Size, Size, mipmapped: false);
        rgbaDesc.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;
        rgbaDesc.StorageMode = MTLStorageMode.Shared;
        using MTLTextureDescriptor rgDesc = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RG32Float, Size, Size, mipmapped: false);
        rgDesc.Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;
        rgDesc.StorageMode = MTLStorageMode.Shared;

        using IMTLTexture? computeOut = device.CreateTexture(rgbaDesc);
        using IMTLTexture? renderOut = device.CreateTexture(rgbaDesc);
        using IMTLTexture? windingTex = device.CreateTexture(rgDesc);
        Assert.IsNotNull(computeOut);
        Assert.IsNotNull(renderOut);
        Assert.IsNotNull(windingTex);

        VectorTileUniformsAbi uniforms = new(Vector4.Zero, Size, Size, 16U, 1U);
        VectorPrimitiveAbi primitive = new(new Vector4(10.25f, 4f, 12f, 16f), new Vector4(1f, 0f, 0f, 1f), Vector4.Zero, 0U, 9U, 0f, 0U);
        Vector2[] points = [
            new(10.25f, 4f), new(16.25f, 4f), new(22.25f, 4f),
            new(22.25f, 12f), new(22.25f, 20f),
            new(16.25f, 20f), new(10.25f, 20f),
            new(10.25f, 12f), new(10.25f, 4f),
        ];

        using IMTLBuffer? primitiveBuffer = device.CreateBuffer((nint)(&primitive), (nuint)sizeof(VectorPrimitiveAbi), MTLResourceOptions.StorageModeShared);
        using IMTLBuffer? pointBuffer = CreateBuffer(device, points);
        using IMTLCommandQueue? queue = device.CreateCommandQueue();
        using IMTLCommandBuffer? cmd = queue?.CommandBuffer();
        Assert.IsNotNull(primitiveBuffer);
        Assert.IsNotNull(pointBuffer);
        Assert.IsNotNull(queue);
        Assert.IsNotNull(cmd);

        using (IMTLComputeCommandEncoder? compute = cmd.ComputeCommandEncoder) {
            Assert.IsNotNull(compute);
            compute.SetComputePipelineState(computePipeline);
            compute.SetTexture(computeOut, 0);
            compute.SetBytes((nint)(&uniforms), (nuint)sizeof(VectorTileUniformsAbi), 0);
            compute.SetBuffer(primitiveBuffer, 0, 1);
            compute.SetBuffer(pointBuffer, 0, 2);
            compute.DispatchThreads(new MTLSize(Size, Size, 1), new MTLSize(8, 8, 1));
            compute.EndEncoding();
        }

        using (MTLRenderPassDescriptor pass = MTLRenderPassDescriptor.CreateRenderPassDescriptor()) {
            pass.ColorAttachments[0].Texture = renderOut;
            pass.ColorAttachments[0].LoadAction = MTLLoadAction.Clear;
            pass.ColorAttachments[0].StoreAction = MTLStoreAction.Store;
            pass.ColorAttachments[0].ClearColor = new MTLClearColor(0d, 0d, 0d, 0d);
            pass.ColorAttachments[1].Texture = windingTex;
            pass.ColorAttachments[1].LoadAction = MTLLoadAction.Clear;
            pass.ColorAttachments[1].StoreAction = MTLStoreAction.Store;
            pass.ColorAttachments[1].ClearColor = new MTLClearColor(0d, 0d, 1e9d, 0d);

            using IMTLRenderCommandEncoder? render = cmd.CreateRenderCommandEncoder(pass);
            Assert.IsNotNull(render);
            render.SetRenderPipelineState(windingPipeline);
            render.SetVertexBytes((nint)(&uniforms), (nuint)sizeof(VectorTileUniformsAbi), 0);
            render.SetVertexBuffer(primitiveBuffer, 0, 1);
            render.SetVertexBuffer(pointBuffer, 0, 2);
            render.SetFragmentBytes((nint)(&uniforms), (nuint)sizeof(VectorTileUniformsAbi), 0);
            render.SetFragmentBuffer(primitiveBuffer, 0, 1);
            render.SetFragmentBuffer(pointBuffer, 0, 2);
            render.DrawPrimitives(MTLPrimitiveType.TriangleStrip, 0, 4, 1);

            render.SetRenderPipelineState(resolvePipeline);
            render.SetVertexBytes((nint)(&uniforms), (nuint)sizeof(VectorTileUniformsAbi), 0);
            render.SetVertexBuffer(primitiveBuffer, 0, 1);
            render.SetFragmentBuffer(primitiveBuffer, 0, 1);
            render.DrawPrimitives(MTLPrimitiveType.TriangleStrip, 0, 4, 1);
            render.EndEncoding();
        }

        cmd.Commit();
        cmd.WaitUntilCompleted();
        Assert.AreEqual(MTLCommandBufferStatus.Completed, cmd.Status);

        Half[] computePixels = new Half[Size * Size * 4];
        Half[] renderPixels = new Half[Size * Size * 4];
        fixed (Half* cPtr = computePixels)
            computeOut.GetBytes((nint)cPtr, (nuint)(Size * 4 * sizeof(Half)), MTLRegion.Create2D(0, 0, Size, Size), 0);
        fixed (Half* rPtr = renderPixels)
            renderOut.GetBytes((nint)rPtr, (nuint)(Size * 4 * sizeof(Half)), MTLRegion.Create2D(0, 0, Size, Size), 0);

        const int Offset = ((12 * Size) + 10) * 4;
        Assert.AreEqual(0.75f, (float)computePixels[Offset + 3], 1e-3f);
        Assert.AreEqual((float)computePixels[Offset + 3], (float)renderPixels[Offset + 3], 1e-3f);
    }

    private static IMTLLibrary? CompileVectorLibrary(IMTLDevice device) {
        string? root = typeof(MetalTests).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
            .FirstOrDefault(static metadata => metadata.Key is "RepositoryRoot")
            ?.Value;
        Assert.IsNotNull(root);
        string metallib = Path.Combine(Path.GetTempPath(), $"rasm-vector-{Guid.NewGuid():N}.metallib");
        try {
            ProcessStartInfo start = new("xcrun") { RedirectStandardError = true, UseShellExecute = false };
            start.ArgumentList.Add("-sdk");
            start.ArgumentList.Add("macosx");
            start.ArgumentList.Add("metal");
            start.ArgumentList.Add("-std=metal4.1");
            start.ArgumentList.Add("-I");
            start.ArgumentList.Add(Path.Combine(root, "libs/cpp"));
            start.ArgumentList.Add("-I");
            start.ArgumentList.Add(Path.Combine(root, "libs/swift/graphics/ShaderABI/include"));
            start.ArgumentList.Add(Path.Combine(root, "libs/cpp/metal/shaders/compute/vector/vector_winding.metal"));
            start.ArgumentList.Add(Path.Combine(root, "libs/cpp/metal/shaders/compute/vector/vector_fill.metal"));
            start.ArgumentList.Add("-o");
            start.ArgumentList.Add(metallib);
            using Process? process = Process.Start(start);
            Assert.IsNotNull(process);
            string stderr = process.StandardError.ReadToEnd();
            process.WaitForExit();
            Assert.AreEqual(0, process.ExitCode, stderr);
            byte[] bytes = File.ReadAllBytes(metallib);
            using DispatchData data = DispatchData.FromReadOnlySpan(bytes.AsSpan());
            IMTLLibrary? library = device.CreateLibrary(data, out NSError error);
            Assert.IsNull(error);
            return library;
        } finally {
            File.Delete(metallib);
        }
    }

    private static IMTLBuffer? CreateBuffer(IMTLDevice device, ReadOnlySpan<Vector2> points) {
        fixed (Vector2* ptr = points)
            return device.CreateBuffer((nint)ptr, (nuint)(points.Length * sizeof(Vector2)), MTLResourceOptions.StorageModeShared);
    }
}
