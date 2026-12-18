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

public class DocumentBenchmarks : CodecBenchmarks<ImageFile.Document, ImageFile.Document> {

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

    [Benchmark]
    public override ImageFile.Document Read() => ImageFile.Document.Read(SavedPath).Run();

    // --- [VERIFICATION]

    private protected override void Validate(ImageFile.Document image, ImageFile.Document decoded)
        => DigestValidator.Require(nameof(Read), decoded.Depth == image.Depth && Holds(image.Merged, decoded.Merged, image.Depth)
            && decoded.Layers.Count == image.Layers.Count && image.Layers.Zip(decoded.Layers).ForAll(pair =>
                pair is (DocumentLayer.Raster source, DocumentLayer.Raster stored)
                && string.Equals(source.Name, stored.Name, StringComparison.Ordinal) && source.Visible == stored.Visible
                && source.Mode == stored.Mode && source.Opacity == stored.Opacity
                && Holds(source.Frame, stored.Frame, image.Depth)
                && source.Mask.Match(Some: mask => stored.Mask.Exists(plane => Holds(mask, plane, image.Depth, mask: true)), None: () => stored.Mask.IsNone)));

    private protected override ulong Digest(ImageFile.Document document)
        => DigestValidator.RequireNonZeroDigest(nameof(Read), DigestValidator.HashSpan([
            DigestValidator.HashSpan(document.Merged.Block),
            .. toSeq(document.Layers.OfType<DocumentLayer.Raster>()).Bind(static raster =>
                DigestValidator.HashSpan(raster.Frame.Block).Cons(raster.Mask.Map(static mask => DigestValidator.HashSpan(mask.Block)).ToSeq())),
        ]));
}
