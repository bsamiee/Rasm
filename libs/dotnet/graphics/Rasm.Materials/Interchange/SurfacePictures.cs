using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LaneFit { Unit, Peak, Span }

internal sealed record SurfacePicture(string Suffix, Seq<material_property> Sources, Func<material_exchange, Vector4> Pack) {
    internal static Seq<material_property> Coated { get; } = [material_property.coat, material_property.coat_ior, material_property.coat_darkening];
    internal static Seq<material_property> Substrate { get; } = [
        material_property.@base, material_property.conductor, material_property.conductor_weight, material_property.subsurface, material_property.subsurface_scatter_anisotropy,
        material_property.geometry_thin_walled, material_property.transmission, material_property.transmission_depth, material_property.haze, material_property.haze_within, .. Coated,
    ];
    internal static Seq<material_property> Highlight { get; } = [
        material_property.specular_roughness, material_property.slope_variance, material_property.anisotropy, material_property.slope_covariance, material_property.haze,
        material_property.haze_roughness, material_property.haze_anisotropy, material_property.haze_within, material_property.coat, material_property.coat_roughness, material_property.coat_slope_variance,
    ];

    internal bool Color { get; init; }
    internal bool Wide { get; init; }
    internal bool Whole { get; init; }
    internal LaneFit Colors { get; init; }
    internal LaneFit Second { get; init; }

    internal static SurfacePicture Normal { get; } = new("normal", [material_property.slope], static point => Facing(point.slope)) { Whole = true };

    internal static Vector4 Facing(Vector2 slope) => new((material_slope_normal(slope) * 0.5f) + new Vector3(0.5f), 1f);

    internal MeasuredPicture Measured(MaterialMaps maps) => new(this, maps, maps.Range(Sources[0], Sources.Tail, (texel, _) => Pack(material_exchanged(texel))));
}

internal sealed record MeasuredPicture(SurfacePicture Picture, MaterialMaps Maps, LaneRange Range) {
    internal Vector4 Offset { get; } = new(0f, Picture.Second is LaneFit.Span ? Range.Least.Y : 0f, 0f, 0f);

    internal Vector4 Scale { get; } = Fitted(Picture, Range);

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

    internal string FileName(string stem) => MaterialPictures.FileName(stem, Picture.Suffix);

    internal IO<Unit> Write(Stream stream)
        => Maps.Write(Picture.Sources, texel => Stored(Picture.Pack(material_exchanged(texel))), Picture.Color, Picture.Wide ? OutputDepth.UInt16 : OutputDepth.UInt8, Range.Varies(3), FileMetadata.Empty, stream);

    internal IO<byte[]> Bytes => MaterialPictures.Held(Write);

    private Vector4 Stored(Vector4 value) {
        Vector4 fitted = (value - Offset) / Scale;
        Vector3 color = Picture.Color ? ColorVaries ? fitted.AsVector3() : Vector3.One : new Vector3(Lane(0), Lane(1), Lane(2));
        return Picture.Whole ? value : new Vector4(color, Lane(3));

        float Lane(int index) => Range.Varies(index) ? fitted[index] : 1f;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MaterialPictures {
    internal static string FileName(string stem, string suffix) => $"{stem}_{suffix}{ImageFormat.Png.Extension}";

    internal static IO<byte[]> Held(Func<Stream, IO<Unit>> write) => IO.lift(static () => new MemoryStream()).Bind(stream => write(stream).Map(_ => stream.ToArray()));

    extension(MaterialMaps maps) {
        internal IO<Unit> Write(Seq<material_property> sources, Func<material_texel, Vector4> lanes, bool color, OutputDepth depth, bool alpha, FileMetadata metadata, Stream stream) {
            PixelContent content = color ? new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb) : new PixelContent.Values();
            Func<Vector4, Vector4> encode = content.Encoding.Map(ColorEncoding.LinearSrgb.Transform).IfNone(identity);
            return new PictureFile.Raster(maps.Stream(content, sources[0], sources.Tail, (texel, _) => encode(Vector4.Clamp(lanes(texel), Vector4.Zero, Vector4.One))), ImageFormat.Png, depth) { Alpha = alpha }
                .Write(metadata with { Density = maps.Pitch.Map(static pitch => 1d / (double)pitch.Inches) }, stream);
        }
    }
}
