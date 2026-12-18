using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DocumentDepth {
    UInt16,
    Float32,
}

// --- [SERVICES] ------------------------------------------------------------------------

public class DocumentBenchmarks : CodecBenchmarks {

    // --- [INPUT]

    [Params(PictureSize.Proxy480, PictureSize.FullHd)]
    public PictureSize Size { get; init; }

    [Params(2, 8)]
    public int Layers { get; init; }

    [ParamsAllValues]
    public DocumentDepth Depth { get; init; }

    private protected override ImageFile.Document Image {
        get {
            PixelExtent extent = Plates.Extent(Size);
            (OutputDepth depth, ColorEncoding encoding) = Depth switch {
                DocumentDepth.UInt16 => (OutputDepth.UInt16, ColorEncoding.Srgb),
                DocumentDepth.Float32 => (OutputDepth.Float32, new ColorEncoding(Gamut.Acescg, new Transfer.Linear())),
            };
            PixelContent.Colors content = new(AlphaConvention.Straight, encoding);
            Seq<PixelFrame> plates = toSeq(Range(0, Layers)).Map(index => Plates.Frame(extent, content, DeterministicLcg.DefaultSeed + (uint)index)).Strict();
            Seq<DocumentLayer> layers = plates.Map(DocumentLayer (plate, index) => new DocumentLayer.Raster(
                string.Create(CultureInfo.InvariantCulture, $"layer-{index:D2}"), plate, BlendingMode.Normal, Opacity: 1f, Visible: index is 0) {
                Mask = index > 0 ? Some(plates[index - 1]) : None,
            }).Strict();
            return ImageFile.Document.From(depth, layers, (_, _) => IO.pure(plates[0])).Run();
        }
    }

    // --- [WRITING]

    [GlobalSetup(Target = nameof(Write))]
    public void PrepareWrite() => PrepareStream(nameof(Write));

    [Benchmark]
    public long Write() => WriteStream();

    [GlobalCleanup(Target = nameof(Write))]
    public void VerifyWrite() => VerifyStream(nameof(Write));

    // --- [READING]

    private ulong _expected;

    [GlobalSetup(Target = nameof(Read))]
    public void PrepareRead() {
        ImageFile.Document document = Image;
        try {
            Save(document, string.Create(CultureInfo.InvariantCulture, $"layered-{Depth}-{Layers}.tif"));
            ImageFile.Document loaded = Read();
            DigestValidator.RequireEqual(nameof(Read), document.Depth, loaded.Depth);
            DigestValidator.RequireEqual(nameof(Read), Layers, loaded.Layers.Count);
            DigestValidator.RequireEqual(nameof(Read), Plates.Extent(Size), loaded.Merged.Size);
            DigestValidator.Require(nameof(Read),
                loaded.Layers.Index().All(static entry => entry.Item is DocumentLayer.Raster raster && raster.Mask.IsSome == (entry.Index > 0)));
            _expected = DocumentDigest(loaded);
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public ImageFile.Document Read() => ImageFile.Document.Read(SavedPath).Run();

    [GlobalCleanup(Target = nameof(Read))]
    public void VerifyRead() {
        try {
            DigestValidator.RequireEqual(nameof(Read), _expected, DocumentDigest(Read()));
        } finally {
            Dispose();
        }
    }

    private static ulong DocumentDigest(ImageFile.Document document)
        => DigestValidator.RequireNonZeroDigest(nameof(Read), DigestValidator.HashSpan<ulong>([
            DigestValidator.HashSpan(document.Merged.Block),
            .. toSeq(document.Layers.OfType<DocumentLayer.Raster>()).Bind(static raster =>
                DigestValidator.HashSpan(raster.Frame.Block).Cons(raster.Mask.Map(static mask => DigestValidator.HashSpan(mask.Block)).ToSeq())),
        ]));
}
