using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LaneFit { Unit, Peak, Span }

internal sealed record SurfacePicture(string Suffix, Seq<material_property> Sources, Func<MetallicRoughness, Vector4> Pack) {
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

    internal static SurfacePicture Normal { get; } = new("normal", [material_property.slope], static point => Facing(point.Slope)) { Whole = true };

    internal static Vector4 Facing(Vector2 slope) => new((MetallicRoughness.NormalOf(slope) * 0.5f) + new Vector3(0.5f), 1f);

    internal MeasuredPicture Measured(MaterialMaps maps) => new(this, maps, maps.Range(Sources[0], Sources.Tail, Packed));

    internal Vector4 Packed(material_texel texel, Vector4 _) => Pack(MetallicRoughness.Of(texel));
}

internal sealed record MeasuredPicture(SurfacePicture Picture, MaterialMaps Maps, LaneRange Range) {
    internal Vector4 Offset { get; } = new(0f, Picture.Second is LaneFit.Span ? Range.Least.Y : 0f, 0f, 0f);

    internal Vector4 Scale { get; } = Fitted(Picture, Range);

    private static Vector4 Fitted(SurfacePicture picture, LaneRange range) {
        float strongest = MetallicRoughness.Largest(range.Most.AsVector3());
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

    internal string FileName(string stem) => $"{stem}_{Picture.Suffix}{ImageFormat.Png.Extension}";

    internal IO<Unit> Write(Stream stream) {
        PixelContent content = Picture.Color ? new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb) : new PixelContent.Values();
        Func<Vector4, Vector4> encode = content.Encoding.Map(ColorMetadata.LinearSrgb.Encoding.Transform).IfNone(identity);
        PixelStream pixels = Maps.Stream(content, Picture.Sources[0], Picture.Sources.Tail,
            (texel, value) => encode(Vector4.Clamp(Stored(Picture.Packed(texel, value)), Vector4.Zero, Vector4.One)));
        return new ImageFile.Png(pixels, Picture.Wide ? OutputDepth.UInt16 : OutputDepth.UInt8, Range.Varies(3))
            .Write(FileMetadata.Empty with { Density = Maps.Pitch.Map(static pitch => 1d / (double)pitch.Inches) }, stream);
    }

    internal IO<byte[]> Bytes => Held(Write);

    internal static IO<byte[]> Held(Func<Stream, IO<Unit>> write) => IO.lift(static () => new MemoryStream()).Bind(stream => write(stream).Map(_ => stream.ToArray()));

    private Vector4 Stored(Vector4 value) {
        Vector4 fitted = (value - Offset) / Scale;
        Vector3 color = Picture.Color ? ColorVaries ? fitted.AsVector3() : Vector3.One : new Vector3(Lane(0), Lane(1), Lane(2));
        return Picture.Whole ? value : new Vector4(color, Lane(3));

        float Lane(int index) => Range.Varies(index) ? fitted[index] : 1f;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SurfaceSamples {
    extension(MaterialValues values) {
        internal MaterialValues With(Seq<material_property> properties, material_texel stated)
            => properties.Fold(values, (held, property) => held.With(property, MaterialTexels.At(ref stated, property.Channel)));
    }

    internal static MapPlacement Placed(MapPlacement stated, Option<((WrapMode Across, WrapMode Down) Edges, Option<string> Chart)> read)
        => read.Map(held => (stated, held.Chart) switch {
            (MapPlacement.Unwrapped own, _) => own with { Edges = held.Edges },
            (_, { IsSome: true } chart) => new MapPlacement.Unwrapped(chart) { Edges = held.Edges },
            (var other, _) => other with { Edges = held.Edges },
        }).IfNone(stated);

    internal static Fin<MaterialMaps> Maps(FrozenDictionary<string, PixelFrame> pictures, (WrapMode Across, WrapMode Down) edges, Seq<material_property> properties, (Seq<material_property> Properties, material_texel Texel) stated,
        Func<Func<string, Vector4, Func<int, Vector4>>, Func<int, material_texel>> texel) {
        ImmutableArray<MaterialChannel> restored = [.. stated.Properties.Map(static property => property.Channel)];
        Seq<material_property> written = (properties + stated.Properties).Distinct().Strict();
        return toSeq(pictures.Values.OrderByDescending(static picture => (long)picture.Size.Width * picture.Size.Height)).Head.Match(
            None: () => MaterialMaps.Of(MaterialValues.Empty.With(written, Restored(texel(static (_, absent) => _ => absent)(0)))),
            Some: largest => {
                FrozenDictionary<string, Func<int, Vector4>> samples = pictures.ToFrozenDictionary(static row => row.Key,
                    row => MaterialMaps.Resized(row.Value, largest.Size, edges), StringComparer.Ordinal);
                Func<int, material_texel> held = texel((key, absent) => samples.TryGetValue(key, out Func<int, Vector4>? sample) ? sample : _ => absent);
                return MaterialMaps.Of(largest.Size, largest.Window, written, index => Restored(held(index)));
            });

        material_texel Restored(material_texel read) {
            material_texel source = stated.Texel;
            foreach (MaterialChannel channel in restored.AsSpan())
                MaterialTexels.At(ref source, channel).CopyTo(MaterialTexels.At(ref read, channel));
            return read;
        }
    }
}
