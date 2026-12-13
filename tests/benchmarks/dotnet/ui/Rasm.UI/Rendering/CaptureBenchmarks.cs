using System.Xml;
using System.Xml.Linq;
using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.UI.Hosting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rendering")]
public class CaptureBenchmarks {
    private static readonly SKDocumentPdfMetadata s_pdf = new() { Creation = DateTime.UnixEpoch, Modified = DateTime.UnixEpoch };
    private readonly RecyclableMemoryStream _stream = ProceduralFixtures.Streams.GetStream();
    private Host? _host;
    private View? _view;
    private Mount? _mount;
    private (ulong Image, ulong Pdf, ulong Svg) _expected;

    [Params(40, 400)]
    public int Rows { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (_host, _view, _mount) = (MountFixtures.Host(Rows, MountFixtures.Persian), MountFixtures.List(Rows, TextCorpus.MixedBidi), MountFixtures.Mounted(Rows, TextCorpus.MixedBidi));
        _expected = Digests();
    }

    [Benchmark]
    public SKImageInfo Image() {
        using SKImage image = Captured();
        return image.Info;
    }

    [Benchmark]
    public long Pdf() => _stream.Rewritten(stream => Capture.Pdf(ProceduralFixtures.Required(_mount), stream, s_pdf, scale: 1f));

    [Benchmark]
    public long Svg() => _stream.Rewritten(stream => Capture.Svg(ProceduralFixtures.Required(_mount), stream));

    [GlobalCleanup]
    public void Verify() {
        using RecyclableMemoryStream released = _stream;
        DigestValidator.RequireEqual(nameof(CaptureBenchmarks), _expected, Digests());
    }

    private SKImage Captured()
        => Capture.Image(ProceduralFixtures.Required(_host), StyleSheet.Base, ProceduralFixtures.Required(_view), scale: 1f, MountFixtures.Shaping, MountFixtures.Format).ThrowIfFail();

    private (ulong Image, ulong Pdf, ulong Svg) Digests() {
        using SKImage image = Captured();
        using SKPixmap pixels = image.PeekPixels();
        ulong raster = MountFixtures.Digest(nameof(Image), pixels);
        Pdf();
        ulong pdf = _stream.Digest(nameof(Pdf));
        Svg();
        return (raster, pdf, SvgDigest(_stream));
    }

    private static ulong SvgDigest(Stream stream) {
        stream.Position = 0;
        XElement svg = XElement.Load(stream);
        DigestValidator.Require(nameof(Svg), svg.Name.LocalName is "svg" && svg.HasElements);
        XAttribute[] definitions = [.. svg.Descendants(svg.Name.Namespace + "clipPath").Attributes("id")];
        FrozenDictionary<string, (string Id, string Reference)> clips = definitions.Select(static clip => clip.Value).Distinct(StringComparer.Ordinal).Index()
            .ToFrozenDictionary(static clip => $"url(#{clip.Item})", static clip => {
                string id = "cl_" + XmlConvert.ToString(clip.Index);
                return (id, $"url(#{id})");
            }, StringComparer.Ordinal);
        toSeq(definitions).Iter(clip => clip.Value = clips[$"url(#{clip.Value})"].Id);
        toSeq(svg.DescendantsAndSelf().Attributes("clip-path")).Iter(clip => clip.Value = clips[clip.Value].Reference);
        return DigestValidator.RequireNonZeroDigest(nameof(Svg), DigestValidator.HashSpan<char>(svg.ToString(SaveOptions.DisableFormatting)));
    }
}
