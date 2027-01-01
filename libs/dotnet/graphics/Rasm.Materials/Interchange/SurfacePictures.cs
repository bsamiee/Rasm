using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Materials.Maps;
using Rasm.Traversals;
using static Rasm.Imaging.Shading.ShadingTypes;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PackedPicture(string Suffix, Either<Vector4, MaterialMaps> Source, Seq<MaterialProperty> Sources, Func<material_texel, Vector4> Value, Vector4 Gain, Vector4 Offset) {
    internal bool Color { get; init; }
    internal bool Alpha { get; init; }
    internal OutputDepth Depth { get; init; } = OutputDepth.UInt8;
    internal FileMetadata Metadata { get; init; } = FileMetadata.Empty;
    internal bool AllowsJpeg => Source.IsRight && !Alpha && ImageFormat.Jpeg.Depths.Exists(depth => depth == Depth);

    internal static string FileName(string stem, string suffix) => $"{stem}_{suffix}{ImageFormat.Png.Extension}";

    internal IO<Unit> Write(Stream stream) => Write(stream, divisor: 1, quality: None);

    internal IO<Unit> Write(Stream stream, int divisor, Option<int> quality) {
        PixelContent content = Color ? new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb) : new PixelContent.Values();
        Func<Vector4, Vector4> encode = content.Encoding.Map(ColorEncoding.LinearSrgb.Transform).IfNone(identity);
        (Fin<PixelReader> image, Option<UnitsNet.Length> pitch) = Source.Match(
            Left: value => (Fin.Succ<PixelReader>(new PixelFrame(default, PixelExtent.Single, PixelExtent.Single, content, _ => Encoded(value))), Option<UnitsNet.Length>.None),
            Right: maps => (PixelExtent.Validated(int.Max(1, maps.Extent.Width / divisor), int.Max(1, maps.Extent.Height / divisor))
                .Bind(size => maps.Stream(content, Sources[0], Sources.Tail, (texel, _) => Encoded(Value(texel))).Reduced(size)), maps.Pitch));
        return from pixels in IO.lift(image)
               let lossless = new PictureFile.Raster(pixels, ImageFormat.Png, Depth) { Alpha = Alpha }
               from written in quality.Filter(_ => AllowsJpeg).Fold(lossless, static (file, stated) => file with { Format = ImageFormat.Jpeg, Quality = stated, Color = JpegColor.Ycbcr444 })
                   .Write(Metadata with { Density = pitch.Map(length => 1d / (divisor * (double)length.Inches)) }, stream)
               select written;

        Vector4 Encoded(Vector4 value) => encode(Vector4.Clamp(value * Gain + Offset, Vector4.Zero, Vector4.One));
    }

    internal static IO<ArraySegment<byte>> Held(Func<Stream, IO<Unit>> write)
        => IO.lift(static () => new MemoryStream()).Using(stream => write(stream).Map(_ => new ArraySegment<byte>(stream.GetBuffer(), 0, checked((int)stream.Length))));
}

internal enum LaneFit { Unit, Peak, Span }

internal sealed record SurfacePicture(string Suffix, Seq<MaterialProperty> Sources, Func<material_exchange, Vector4> Pack) {
    internal static Seq<MaterialProperty> Coated { get; } = [MaterialProperty.Coat, MaterialProperty.CoatIor, MaterialProperty.CoatDarkening];

    internal static Seq<MaterialProperty> Clear { get; } = [
        MaterialProperty.Transmission, MaterialProperty.TransmissionDepth, MaterialProperty.Scattering, MaterialProperty.TransmissionScatterAnisotropy, MaterialProperty.Thickness,
        MaterialProperty.GeometryThinWalled,
    ];

    internal static Seq<MaterialProperty> Glow { get; } = [MaterialProperty.Fluorescence, MaterialProperty.FluorescenceBand];
    internal static Seq<MaterialProperty> Returned { get; } = [MaterialProperty.Haze, MaterialProperty.HazeWithin, .. Glow];

    internal static Seq<MaterialProperty> Substrate { get; } = [
        MaterialProperty.Base, MaterialProperty.Conductor, MaterialProperty.ConductorWeight, MaterialProperty.Subsurface, MaterialProperty.SubsurfaceScatterAnisotropy,
        .. Clear, .. Returned, .. Coated,
    ];

    internal static Seq<MaterialProperty> Highlight { get; } = [
        MaterialProperty.SpecularRoughness, MaterialProperty.SlopeVariance, MaterialProperty.Anisotropy, MaterialProperty.SlopeCovariance, MaterialProperty.Haze,
        MaterialProperty.HazeRoughness, MaterialProperty.HazeAnisotropy, MaterialProperty.HazeWithin, MaterialProperty.Coat, MaterialProperty.CoatRoughness, MaterialProperty.CoatSlopeVariance,
    ];

    internal static SurfacePicture Normal { get; } = new("normal", [MaterialProperty.Slope], static point => Facing(point.slope)) { Whole = Vector4.One };
    internal static SurfacePicture Light { get; } = new("emissive", [MaterialProperty.Emission, MaterialProperty.Coat], static point => new Vector4(point.emission, 1f)) { Color = true, Colors = LaneFit.Peak };

    internal bool Color { get; init; }
    internal bool Wide { get; init; }
    internal Vector4 Whole { get; init; }
    internal LaneFit Colors { get; init; }
    internal LaneFit Second { get; init; }

    internal static SurfacePicture Relief(string suffix) => new(suffix, [MaterialProperty.CoatHeight, MaterialProperty.Height], static point => new Vector4(0f, point.height, 0f, 1f)) { Second = LaneFit.Span, Wide = true };

    internal static SurfacePicture Coat(float index)
        => new("clearcoat", [.. Coated, MaterialProperty.CoatRoughness, MaterialProperty.CoatSlopeVariance], point => new Vector4(shading_surface_coat_cover(point.coat, point.coat_index, index), point.coat_roughness, 0f, 1f));

    internal static Vector4 Facing(Vector2 slope) => new(material_slope_normal(slope) * 0.5f + new Vector3(0.5f), 1f);

    internal Vector4 Sample(material_texel texel) => Pack(material_exchanged(texel, MaterialLibrary.Daylight(texel.surface)));

    internal MeasuredPicture Measured(MaterialMaps maps) => new(this, maps, maps.Range(Sources[0], Sources.Tail, (texel, _) => Sample(texel)));
}

internal sealed record MeasuredPicture(SurfacePicture Picture, MaterialMaps Maps, LaneRange Range) {
    internal Vector4 Scale { get; } = Fitted(Picture, Range);
    internal Vector4 Bias { get; } = new(0f, Picture.Second is LaneFit.Span ? Range.Least.Y : 0f, 0f, 0f);

    private static Vector4 Fitted(SurfacePicture picture, LaneRange range) {
        float strongest = SurfaceModel.Largest(range.Most.AsVector3());
        Vector4 whole = picture.Colors is LaneFit.Peak && strongest > 0f ? new Vector4(new Vector3(strongest), 1f) : Vector4.One;
        return picture.Second switch {
            LaneFit.Unit => whole,
            LaneFit.Peak => whole with { Y = range.Most.Y > 0f ? range.Most.Y : 1f },
            LaneFit.Span => whole with { Y = range.Varies(1) ? range.Most.Y - range.Least.Y : 1f },
        };
    }

    internal Vector4 Value => Range.Most;
    internal Vector3 Color => Picture.Colors is LaneFit.Peak ? Value.AsVector3() : Vector3.Clamp(Value.AsVector3(), Vector3.Zero, Vector3.One);
    internal bool ColorVaries => Range.Least.AsVector3() != Range.Most.AsVector3();
    internal bool IsMap => Range.Least != Range.Most;

    internal PackedPicture Packed {
        get {
            Vector4 written = Vector4.Max(Picture.Whole, new(Lane(0), Lane(1), Lane(2), Range.Varies(3) ? 1f : 0f));
            return new(Picture.Suffix, IsMap ? Maps : Value, Picture.Sources, Picture.Sample, written / Scale, Vector4.One - written - written * Bias / Scale) {
                Color = Picture.Color, Alpha = Range.Varies(3), Depth = Picture.Wide ? OutputDepth.UInt16 : OutputDepth.UInt8,
            };

            float Lane(int index) => (Picture.Color ? ColorVaries : Range.Varies(index)) ? 1f : 0f;
        }
    }
}
