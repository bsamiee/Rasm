using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class PassGraphAndFusionTests {

    // --- [FUSION_AND_CSE]

    [TestMethod]
    public void PassGraphFusesSingleReaderChainsAndDeduplicatesCse() {
        PassGraph graph = new(static _ => UInt128.One, None);
        PixelPass frame = new PixelPass.Frame();
        PixelPass scaleA = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(2f)));
        PixelPass scaleB = new PixelPass.Point(scaleA, new ColorTransform.Affine(Matrix4x4.CreateScale(0.5f)));

        Seq<Node> fused = graph.Compiled(scaleB, [], static _ => None).ThrowIfFail();
        Assert.HasCount(2, fused);
        Work.FusedChain chain = Assert.IsInstanceOfType<Work.FusedChain>(fused[1].Work);
        Assert.AreEqual(4, chain.Steps.Count);

        PixelPass shared = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(3f)));
        PixelPass branch1 = new PixelPass.Point(shared, new ColorTransform.Affine(Matrix4x4.CreateScale(2f)));
        PixelPass branch2 = new PixelPass.Point(shared, new ColorTransform.Affine(Matrix4x4.CreateScale(4f)));
        PixelPass joined = BlendingMode.Add.Composite(branch1, branch2, 1f, []);

        PassGraph diamondGraph = new(static _ => UInt128.One, None);
        Seq<Node> diamond = diamondGraph.Compiled(joined, [], static _ => None).ThrowIfFail();
        UInt128 common = diamondGraph.Digest(shared).ThrowIfFail();
        Assert.HasCount(1, diamond.Filter(node => node.Digest == common));
        Assert.AreEqual(2, diamond.Find(node => node.Digest == common).Match(Some: static node => node.Readers, None: 0));
    }

    [TestMethod]
    public void StructuralHashDistinguishesSignedZeroesAndIdentifiesDenoiseFrame() {
        PixelPass frame = new PixelPass.Frame();

        PassGraph graph = new(static _ => UInt128.One, None);
        PixelPass posZero = new PixelPass.Point(frame, new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))));
        PixelPass negZero = new PixelPass.Point(frame, new ColorTransform.Range(Some((-0f, -0f)), Some((1f, 1f))));
        Assert.AreNotEqual(graph.Digest(posZero).ThrowIfFail(), graph.Digest(negZero).ThrowIfFail());

        PixelPass matteA = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(1.5f)));
        PixelPass matteB = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(1.5f)));
        Assert.AreEqual(graph.Digest(matteA).ThrowIfFail(), graph.Digest(matteB).ThrowIfFail());

        PixelPass denoised = new PixelPass.Denoised(frame, new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);
        PassGraph denoiseGraph = new(static _ => UInt128.One, None);
        Seq<Node> identified = denoiseGraph.Identified(denoised).ThrowIfFail();
        Assert.HasCount(1, identified);
        Assert.IsInstanceOfType<Work.Frame>(identified[0].Work);
    }

    [TestMethod]
    [DataRow(false, double.NaN)]
    [DataRow(true, double.NaN)]
    public void NestedProceduralFailureReachesGraphCallersAsTheOriginalFault(bool warped, double time) {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelPass frame = new PixelPass.Frame();
        PixelPass invalid = warped
            ? new PixelPass.Warped(frame, [new WarpSample(new CoordinateMap.Displacement(
                new Displacement.Turbulence(NoiseSource.Default, Vector2.One, time, default), Vector2.Zero, Sampling.Nearest, (WrapMode.Clamp, WrapMode.Clamp)), Vector4.One)])
            : new PixelPass.Generated(extent, new ProceduralField.Noise(NoiseSource.Default, Matrix3x2.Identity, time, default));
        PixelPass composited = BlendingMode.Add.Composite(frame, invalid, 1f, []);
        PixelPass denoised = new PixelPass.Denoised(composited, new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);

        PassEncoderTests.AssertFailedReason(new PassGraph(static _ => UInt128.One, None).Identified(denoised), ImagingReason.Range);
        PassEncoderTests.AssertFailedReason(new PassGraph(static _ => UInt128.One, None).Compiled(denoised, [], static _ => None), ImagingReason.Range);
    }

    [TestMethod]
    public void PremultiplyUnpremultiplyCancellationPreservesEmissiveZeroAlphaPixelsOnGpu() {
        PixelExtent extent = PixelExtent.Validated(4, 1).ThrowIfFail();
        Vector4[] straight = [
            new(3f, 2f, 1f, 0f),
            new(2f, 4f, 6f, 0.5f),
            new(0.25f, 0.5f, 0.75f, 1f),
            new(10f, 0f, 5f, 0f),
        ];
        PixelPass image = PassEncoderTests.Data([.. straight.Select(static pixel => pixel.W is 0f ? pixel : new Vector4(pixel.AsVector3() * pixel.W, pixel.W))], extent);
        PixelPass scaled = new PixelPass.Point(image, new ColorTransform.Affine(Matrix4x4.CreateScale(2f)));
        PixelPass unpremul = new PixelPass.Positional(scaled, new PositionalOperation.Unpremultiply());

        PixelFrame rendered = PassEncoder.Rendered(unpremul, extent).Run();
        Vector4[] actual = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
        toSeq(straight).Zip(toSeq(actual)).Iter(static pair => {
            Assert.AreEqual(pair.First.X * 2f, pair.Second.X, 1e-4f);
            Assert.AreEqual(pair.First.Y * 2f, pair.Second.Y, 1e-4f);
            Assert.AreEqual(pair.First.Z * 2f, pair.Second.Z, 1e-4f);
            Assert.AreEqual(pair.First.W, pair.Second.W, 1e-4f);
        });
    }

    [TestMethod]
    public void TextureDigestInvalidatesCachedDenoisedResultOnContentChange() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        Vector4[] frameA = [.. Enumerable.Repeat(new Vector4(0.5f, 0.4f, 0.3f, 1f), extent.Width * extent.Height)];
        Vector4[] frameB = [.. Enumerable.Repeat(new Vector4(0.2f, 0.8f, 0.1f, 1f), frameA.Length)];
        PixelPass pass = new PixelPass.Denoised(new PixelPass.Frame(), new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);

        using PassEncoder encoder = PassEncoder.For(device).Run();
        using IMTLTexture input = PassEncoderTests.Texture(device, extent, frameA);
        using IMTLTexture output1 = PassEncoderTests.Texture(device, extent, new Vector4[frameA.Length]);
        using IMTLTexture output2 = PassEncoderTests.Texture(device, extent, new Vector4[frameA.Length]);

        RunOnce(encoder, pass, input, output1);
        unsafe {
            fixed (Vector4* ptr = frameB)
                input.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, (nint)ptr, (nuint)(extent.Width * sizeof(Vector4)));
        }

        RunOnce(encoder, pass, input, output2);
        Vector4 p1 = PassEncoderTests.Read(output1, extent)[frameA.Length / 2];
        Vector4 p2 = PassEncoderTests.Read(output2, extent)[frameA.Length / 2];
        Assert.IsGreaterThan(0.1f, Vector3.Distance(p1.AsVector3(), p2.AsVector3()));
    }

    // --- [FIXTURES]

    private static void RunOnce(PassEncoder encoder, PixelPass pass, IMTLTexture input, IMTLTexture output) {
        using MPSCommandBuffer command = encoder.Encode(pass, new FrameTextures(input, output, [])).Run();
        command.Commit();
        command.WaitUntilCompleted();
        Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
    }
}
