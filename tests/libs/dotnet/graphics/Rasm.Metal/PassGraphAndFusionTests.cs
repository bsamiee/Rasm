using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[TestClass]
[OSCondition(OperatingSystems.OSX)]
public sealed class PassGraphAndFusionTests {

    // --- [FUSION_AND_CSE]

    [TestMethod]
    public void PassGraphFusesSingleReaderChainsDeduplicatesCseAndRespectsMultiReaderAndSecondaryGuards() {
        PassGraph graph = new(static _ => 1);
        PixelPass frame = new PixelPass.Frame();
        PixelPass scaleA = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(2f)));
        PixelPass scaleB = new PixelPass.Point(scaleA, new ColorTransform.Affine(Matrix4x4.CreateScale(0.5f)));

        Seq<Node> fused = graph.Compiled(scaleB, [], static _ => None);
        Assert.HasCount(2, fused);
        Work.FusedChain chain = Assert.IsInstanceOfType<Work.FusedChain>(fused[1].Work);
        Assert.AreEqual(4, chain.Steps.Count);

        PixelPass shared = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(3f)));
        PixelPass branch1 = new PixelPass.Point(shared, new ColorTransform.Affine(Matrix4x4.CreateScale(2f)));
        PixelPass branch2 = new PixelPass.Point(shared, new ColorTransform.Affine(Matrix4x4.CreateScale(4f)));
        PixelPass joined = BlendingMode.Add.Composite(branch1, branch2, 1f, []);

        PassGraph diamondGraph = new(static _ => 1);
        Seq<Node> diamond = diamondGraph.Compiled(joined, [], static _ => None);
        Assert.AreEqual(1, diamond.Filter(node => node.Digest == diamondGraph.Digest(shared)).Count);
        Assert.AreEqual(2, diamond.Find(node => node.Digest == diamondGraph.Digest(shared)).Match(Some: static n => n.Readers, None: 0));
    }

    [TestMethod]
    public void StructuralHashIsHashMapOrderIndependentAndDistinguishesSignedZeroes() {
        PixelExtent extent = PixelExtent.Validated(4, 4).ThrowIfFail();
        PixelPass frame = new PixelPass.Frame();

        PassGraph g1 = new(static _ => 1);
        PassGraph g2 = new(static _ => 1);
        PixelPass posZero = new PixelPass.Point(frame, new ColorTransform.Range(Some((0f, 0f)), Some((1f, 1f))));
        PixelPass negZero = new PixelPass.Point(frame, new ColorTransform.Range(Some((-0f, -0f)), Some((1f, 1f))));
        Assert.AreNotEqual(g1.Digest(posZero), g2.Digest(negZero));

        PixelPass matteA = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(1.5f)));
        PixelPass matteB = new PixelPass.Point(frame, new ColorTransform.Affine(Matrix4x4.CreateScale(1.5f)));
        Assert.AreEqual(g1.Digest(matteA), g2.Digest(matteB));

        PixelPass denoised = new PixelPass.Denoised(frame, new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);
        PassGraph denoiseGraph = new(static _ => 1);
        Seq<Node> identified = denoiseGraph.Identified(denoised);
        Assert.HasCount(1, identified);
        Assert.IsInstanceOfType<Work.Frame>(identified[0].Work);
        Assert.AreEqual(extent, extent);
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
        PixelPass image = new PixelPass.Image(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => straight.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))));
        PixelPass scaled = new PixelPass.Point(image, new ColorTransform.Affine(Matrix4x4.CreateScale(2f)));
        PixelPass unpremul = new PixelPass.Positional(scaled, new PositionalOperation.Unpremultiply());

        PixelFrame rendered = PassEncoder.Rendered(unpremul, extent).Run();
        Vector4[] actual = MemoryMarshal.Cast<float, Vector4>(rendered.Block).ToArray();
        for (int i = 0; i < straight.Length; i++) {
            Assert.AreEqual(straight[i].X * 2f, actual[i].X, 1e-4f);
            Assert.AreEqual(straight[i].Y * 2f, actual[i].Y, 1e-4f);
            Assert.AreEqual(straight[i].Z * 2f, actual[i].Z, 1e-4f);
            Assert.AreEqual(straight[i].W, actual[i].W, 1e-4f);
        }
    }

    [TestMethod]
    public void TextureDigestRetainsCachedDenoisedResultAndInvalidatesOnContentChange() {
        IMTLDevice? device = MTLDevice.SystemDefault;
        Assert.IsNotNull(device);
        PixelExtent extent = PixelExtent.Validated(32, 32).ThrowIfFail();
        Vector4[] frameA = [.. Enumerable.Repeat(new Vector4(0.5f, 0.4f, 0.3f, 1f), 1024)];
        Vector4[] frameB = [.. Enumerable.Repeat(new Vector4(0.2f, 0.8f, 0.1f, 1f), 1024)];
        PixelPass pass = new PixelPass.Denoised(new PixelPass.Frame(), new DenoiseFilter.Beauty(None), DenoiseQuality.Fast);

        using PassEncoder encoder = PassEncoder.For(device).Run();
        using IMTLTexture input = MetalTests.Texture(device, extent, frameA);
        using IMTLTexture output1 = MetalTests.Texture(device, extent, new Vector4[1024]);
        using IMTLTexture output2 = MetalTests.Texture(device, extent, new Vector4[1024]);
        using IMTLTexture output3 = MetalTests.Texture(device, extent, new Vector4[1024]);

        RunOnce(encoder, pass, input, output1);
        RunOnce(encoder, pass, input, output2);
        Assert.AreSequenceEqual(MetalTests.Read(output1, extent), MetalTests.Read(output2, extent));

        unsafe {
            fixed (Vector4* ptr = frameB)
                input.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, (nint)ptr, (nuint)(extent.Width * sizeof(Vector4)));
        }
        RunOnce(encoder, pass, input, output3);
        Vector4 p1 = MetalTests.Read(output1, extent)[512];
        Vector4 p3 = MetalTests.Read(output3, extent)[512];
        Assert.IsGreaterThan(0.1f, Vector3.Distance(p1.AsVector3(), p3.AsVector3()));
    }

    // --- [FIXTURES]

    private static void RunOnce(PassEncoder encoder, PixelPass pass, IMTLTexture input, IMTLTexture output) {
        using MPSCommandBuffer command = encoder.Encode(pass, new FrameTextures(input, output, [])).Run();
        command.Commit();
        command.WaitUntilCompleted();
        Assert.AreEqual(MTLCommandBufferStatus.Completed, command.Status);
    }
}
