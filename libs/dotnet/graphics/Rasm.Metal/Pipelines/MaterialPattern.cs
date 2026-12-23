using System.Collections;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Metal.Frames;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialPlanes<T>(T BaseColor, T Properties, T Direction, T Features) {
    public Option<T> Coating { get; init; }
    public Option<T> CoatTransmission { get; init; }
    public float ClearCoat { get; init; } = 1f;
    public MaterialOptics Optics { get; init; } = new();
    public Point DisplayOrigin { get; init; }

    internal Seq<T> Primary => [BaseColor, Properties, Direction, Features];
    internal Seq<Option<T>> Additional => [Coating, CoatTransmission];
}

[Flags]
public enum MaterialOutputs { None = 0, Coating = 1 << 0, CoatTransmission = 1 << 1, Optics = Coating | CoatTransmission }

public enum MaterialFeatures { Pattern, ThinFilm }

public readonly record struct MaterialFilm(float ThicknessMicrometers, float RefractiveIndex, float SubstrateIndex, float Weight);

public sealed record MaterialOptics {
    public Option<float> DielectricF0 { get; init; }
    public Option<float> DiffuseRoughness { get; init; }
    public Option<float> CoatRoughness { get; init; }
    public Option<float> CoatIor { get; init; }
    public Option<float> CoatDarkening { get; init; }
    public Option<MaterialFilm> Film { get; init; }
    public MaterialFeatures Features { get; init; }
    public Option<(Vector3 Tint, float ExteriorIor)> Specular { get; init; }
    public Option<(Vector3 Tint, float Anisotropy, Vector2 Axis)> Coat { get; init; }
    public Option<(Vector3 Tint, float Roughness)> Fuzz { get; init; }

    public MaterialOptics WithStudio(shader_finish_studio studio) => this with {
        Specular = Some((studio.specular.AsVector3(), studio.specular.W)),
        Coat = Some((studio.coat.AsVector3(), studio.coat.W, studio.coat_rotation)),
        Fuzz = Some((studio.fuzz.AsVector3(), studio.fuzz.W)),
    };

    internal static MaterialOptics From(shader_surface_finish finish, bool variedCoat, MaterialFeatures features) => new() {
        DielectricF0 = finish.dielectric_f0,
        DiffuseRoughness = finish.diffuse_roughness,
        CoatRoughness = variedCoat ? None : Some(finish.coat_roughness),
        CoatIor = finish.coat_ior > 0f ? Some(finish.coat_ior) : None,
        CoatDarkening = finish.coat_darkening,
        Film = finish.film is { refractive_index: > 0f, substrate_index: > 0f } film
            ? Some(new MaterialFilm(film.thickness, film.refractive_index, film.substrate_index, film.strength)) : None,
        Features = features,
    };
}

public readonly record struct MaterialCoatSample(float Weight, float Roughness, float HeightMeters, float ThicknessMeters, Vector3 Transmission, Vector3 Color) {
    public Option<float> Ior { get; init; }
    public Option<float> Darkening { get; init; }
    public Option<(float Anisotropy, Vector2 Axis)> Direction { get; init; }
}

public sealed record OpenPbrSample(
    Vector3 BaseColor, float Opacity, float ChartCoverage, float HeightMeters, float ExteriorHeightMeters, float Metalness,
    float SpecularRoughness, float SpecularAnisotropy, Option<Vector2> Tangent, Option<float> SpecularIor, float FuzzWeight,
    Option<MaterialFilm> Film, Option<MaterialCoatSample> Coat, MaterialOptics Optics) {
    public Option<(Vector3 Tint, float ThicknessMeters)> CoatTransmission { get; init; }
}

public sealed class MaterialPattern {
    private readonly KernelDispatch _dispatch;
    private readonly (float Planar, float Projected) _scale;
    private readonly bool _requiresSource;
    private readonly bool _glazed;

    public float ClearCoat { get; }
    public MaterialOptics Optics { get; }

    private MaterialPattern(KernelDispatch dispatch, (float Planar, float Projected) scale, bool source, bool glazed, float clearCoat, MaterialOptics optics)
        => (_dispatch, _scale, _requiresSource, _glazed, ClearCoat, Optics) = (dispatch, scale, source, glazed, clearCoat, optics);

    // --- [PATTERNS]

    public MaterialPattern WithStudio(shader_finish_studio studio) => new(_dispatch, _scale, _requiresSource, _glazed, ClearCoat, Optics.WithStudio(studio));

    public static Fin<MaterialPattern> Paper(shader_paper pattern, params ReadOnlySpan<shader_paper_fold> folds)
        => Packed(pattern with { folds = (uint)folds.Length }, pattern.finish, Positive(pattern.scale) && Positive(pattern.laid),
            MemoryMarshal.AsBytes(folds), work: 1L + folds.Length);

    public static Fin<MaterialPattern> Timber(shader_timber pattern)
        => Packed(pattern, pattern.finish, Positive(pattern.board) && Positive(pattern.ring_spacing) && pattern.latewood_fraction is > 0 and <= 1);

    public static Fin<MaterialPattern> Stone(shader_stone pattern)
        => Packed(pattern, pattern.finish, Positive(pattern.slab) && Positive(pattern.vein_scale) && Positive(pattern.sharpness));

    public static Fin<MaterialPattern> Concrete(shader_concrete pattern)
        => Packed(pattern, pattern.finish, Positive(pattern.panel));

    public static Fin<MaterialPattern> Running(shader_masonry pattern) => Bond(pattern, []);

    public static Fin<MaterialPattern> Flemish(shader_masonry pattern) => Bond(pattern, []);

    public static Fin<MaterialPattern> Herringbone(shader_masonry pattern) => Bond(pattern, []);

    public static Fin<MaterialPattern> Patterned(shader_masonry pattern, shader_masonry_course first, params ReadOnlySpan<shader_masonry_course> rest)
        => Bond(pattern, [first, .. rest]);

    private static Fin<MaterialPattern> Bond(shader_masonry pattern, shader_masonry_course[] courses, [CallerMemberName] string bond = "")
        => Packed(pattern with { courses = (uint)courses.Length }, pattern.finish,
            Positive(pattern.module) && Positive(pattern.mortar_width) && courses.All(static course => Positive(course.brick_width) && float.IsFinite(course.offset)),
            MemoryMarshal.AsBytes(courses.AsSpan()), work: 1L + courses.Length, name: $"Masonry{bond}");

    public static Fin<MaterialPattern> Fabric(shader_fabric pattern, ReadOnlySpan2D<bool> warpOnTop)
        => warpOnTop.IsEmpty || warpOnTop.Length > MetalTypes.shader_weave_words * sizeof(uint) * 8
            ? Fault.Of(ImagingReason.Range, (warpOnTop.Width, warpOnTop.Height))
            : Woven(pattern, warpOnTop);

    private static Fin<MaterialPattern> Woven(shader_fabric pattern, ReadOnlySpan2D<bool> weave) {
        bool[] cells = new bool[weave.Length];
        weave.CopyTo(cells);
        Span<uint> words = pattern.warp_on_top;
        words.Clear();
        CollectionsMarshal.AsBytes(new BitArray(cells)).CopyTo(MemoryMarshal.AsBytes(words));
        int warp = cells.AsSpan().Count(value: true);
        return Packed(pattern with {
            columns = (uint)weave.Width,
            rows = (uint)weave.Height,
            warp_share = (float)warp / cells.Length,
        }, pattern.finish, Positive(pattern.threads), name: nameof(Fabric));
    }

    public static Fin<MaterialPattern> LiquidMetal(shader_liquid_metal pattern)
        => Packed(pattern, pattern.finish, Positive(pattern.flow_scale) && (pattern.masked != 0 || Positive(pattern.half_extent)), source: pattern.masked != 0);

    public static Fin<MaterialPattern> MetalFlake(shader_metal_flake pattern)
        => Packed(pattern, pattern.finish, Positive(pattern.pitch) && pattern.density is >= 0 and <= 1 && pattern.flake_radius is >= 0 and <= float.MaxValue);

    public static Fin<MaterialPattern> Ceramic(shader_ceramic pattern)
        => Packed(pattern, pattern.finish, Positive(pattern.tile) && Positive(pattern.depth) && Positive(pattern.crackle_scale), glazed: true);

    public static Fin<MaterialPattern> Terrazzo(shader_terrazzo pattern, params ReadOnlySpan<Vector4> chips)
        => Packed(pattern with { chips = (uint)chips.Length }, pattern.finish,
            !chips.IsEmpty && Positive(pattern.smallest_chip) && pattern.largest_chip >= pattern.smallest_chip && float.IsFinite(pattern.largest_chip)
            && pattern.density is >= 0 and <= 1, MemoryMarshal.AsBytes(chips));

    public static Fin<MaterialPattern> Linear(shader_machined pattern) => Machined(pattern);

    public static Fin<MaterialPattern> Circular(shader_machined pattern) => Machined(pattern);

    public static Fin<MaterialPattern> Crossed(shader_machined pattern) => Machined(pattern);

    private static Fin<MaterialPattern> Machined(shader_machined pattern, [CallerMemberName] string direction = "")
        => Packed(pattern, pattern.finish, Positive(pattern.groove_spacing), name: $"Machined{direction}");

    public static Fin<MaterialPattern> Lit(shader_lit pattern)
        => Packed(pattern, pattern.finish, float.IsFinite(pattern.relief), source: pattern.sourced != 0 || pattern.relief != 0);

    public static Fin<MaterialPattern> ThinFilm(shader_thin_film pattern)
        => Packed(pattern, pattern.finish,
            float.IsFinite(pattern.variation) && pattern.finish.film is {
                thickness: >= 0 and <= float.MaxValue, refractive_index: >= 1 and <= float.MaxValue,
                substrate_index: >= 1 and <= float.MaxValue, strength: >= 0 and <= 1,
            }, source: pattern.sourced != 0 || pattern.variation != 0, features: MaterialFeatures.ThinFilm);

    private static bool Positive(Vector2 size) => Positive(size.X) && Positive(size.Y);

    private static bool Positive(float value) => value is > 0 and <= float.MaxValue;

    private static Fin<MaterialPattern> Packed<T>(
        T record, shader_surface_finish finish, bool valid, ReadOnlySpan<byte> payload = default, long work = 1, bool source = false, bool glazed = false,
        MaterialFeatures features = MaterialFeatures.Pattern, [CallerMemberName] string name = "")
        where T : unmanaged
        => valid && finish is { opacity: >= 0 and <= 1, roughness: >= 0 and <= 1, metalness: >= 0 and <= 1, anisotropy: >= -1 and <= 1, sheen: >= 0 and <= 1 }
            && Vector4.AllWhereAllBitsSet(Vector4.IsFinite(finish.origin) & Vector4.IsFinite(finish.projection))
            ? new MaterialPattern(Parameters.Of(record, payload: payload).Called($"bake_{JsonNamingPolicy.SnakeCaseLower.ConvertName(name)}", work),
                (finish.scale, finish.projected_scale), source, glazed, finish.clear_coat, MaterialOptics.From(finish, glazed, features))
            : Fault.Of(ImagingReason.Range, record);

    // --- [BAKING]

    public IO<MaterialPlanes<IMTLTexture>> Bake(
        PassEncoder encoder, MaterialPlanes<IMTLTexture> destinations, Option<IMTLTexture> positionsInMeters = default, Option<IMTLTexture> charts = default,
        Option<IMTLTexture> straightLinearSrgb = default)
        => from inputs in IO.lift(() => Inputs(encoder.Device, Extent(destinations.BaseColor), positionsInMeters, charts, straightLinearSrgb))
           let primary = destinations.Primary
           let optional = destinations.Additional.Choose(identity)
           let outputs = primary + optional
           let reads = inputs.Choose(identity)
           from writable in IO.lift(Fault.Unless(primary.ForAll(FloatRgba) && optional.ForAll(static texture => texture.PixelFormat is MTLPixelFormat.RGBA32Float)
               && outputs.ForAll(texture => texture.Supports(encoder.Device, MTLTextureUsage.ShaderWrite)), ImagingReason.Unsupported, destinations))
           from matched in IO.lift(Fault.Unless(outputs.ForAll(texture => Extent(texture) == Extent(destinations.BaseColor)), MetalReason.Mismatch, destinations))
           from separate in IO.lift(Fault.Unless(outputs.Map((output, index) =>
               (reads + outputs.Take(index)).ForAll(input => !output.SharesStorage(input))).ForAll(identity), ImagingReason.Unsupported, destinations))
           from baked in Encoded(encoder, destinations, inputs)
           select baked;

    private IO<MaterialPlanes<IMTLTexture>> Encoded(PassEncoder encoder, MaterialPlanes<IMTLTexture> destinations, Seq<Option<IMTLTexture>> inputs)
        => encoder.Dispatch(_dispatch, destinations.Primary, inputs + destinations.Additional).Map(_ => destinations with { ClearCoat = ClearCoat, Optics = Optics });

    public IO<MaterialPlanes<PixelFrame>> ReadBack(
        PassEncoder encoder, PixelExtent extent, Option<IMTLTexture> straightLinearSrgb = default, bool includeCoating = false)
        => ReadBack(encoder, extent, Requested(includeCoating), straightLinearSrgb: straightLinearSrgb);

    public IO<MaterialPlanes<PixelFrame>> ReadBack(
        PassEncoder encoder, IMTLTexture positionsInMeters, Option<IMTLTexture> charts = default, Option<IMTLTexture> straightLinearSrgb = default,
        float gutterPixels = 0f, bool includeCoating = false)
        => IO.lift(() => PixelExtent.Validated(int.CreateChecked(positionsInMeters.Width), int.CreateChecked(positionsInMeters.Height)))
            .Bind(extent => ReadBack(encoder, extent, Requested(includeCoating), Some(positionsInMeters), charts, straightLinearSrgb, gutterPixels));

    public IO<MaterialPlanes<PixelFrame>> ReadBack(
        PassEncoder encoder, PixelFrame source, Option<IMTLTexture> positionsInMeters = default, Option<IMTLTexture> charts = default,
        float gutterPixels = 0f, bool includeCoating = false)
        => ReadBack(encoder, source, Requested(includeCoating), positionsInMeters, charts, gutterPixels);

    public IO<MaterialPlanes<PixelFrame>> ReadBack(
        PassEncoder encoder, PixelFrame source, MaterialOutputs outputs, Option<IMTLTexture> positionsInMeters = default, Option<IMTLTexture> charts = default,
        float gutterPixels = 0f)
        => use(IO.lift(() => encoder.Textures.Leased(source, ColorMetadata.LinearSrgb.Encoding)))
            .Bind(lease => ReadBack(encoder, source.Extent, outputs, positionsInMeters, charts, Some(lease.Texture), gutterPixels)).Bracket();

    private MaterialOutputs Requested(bool coating)
        => coating ? _glazed ? MaterialOutputs.Optics : MaterialOutputs.Coating : MaterialOutputs.None;

    public IO<MaterialPlanes<PixelFrame>> ReadBack(
        PassEncoder encoder, PixelExtent extent, MaterialOutputs outputs, Option<IMTLTexture> positionsInMeters = default,
        Option<IMTLTexture> charts = default, Option<IMTLTexture> straightLinearSrgb = default, float gutterPixels = 0f)
        => (from bounded in IO.lift(TexturePool.Bounded(extent))
            from gutter in IO.lift(Fault.Unless(float.IsFinite(gutterPixels) && gutterPixels >= 0f, ImagingReason.Range, gutterPixels))
            from inputs in IO.lift(() => Inputs(encoder.Device, ((nuint)bounded.Width, (nuint)bounded.Height), positionsInMeters, charts, straightLinearSrgb))
            let shape = new TextureShape(bounded, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderWrite | MTLTextureUsage.ShaderRead)
            let allocate = use(IO.lift(() => encoder.Textures.Leased(shape, MTLStorageMode.Shared))).Map(static lease => lease.Texture)
            from color in allocate
            from properties in allocate
            from direction in allocate
            from features in allocate
            from coat in outputs.HasFlag(MaterialOutputs.Coating) ? allocate.Map(Some) : IO.pure(Option<IMTLTexture>.None)
            from tint in outputs.HasFlag(MaterialOutputs.CoatTransmission) ? allocate.Map(Some) : IO.pure(Option<IMTLTexture>.None)
            from planes in Encoded(encoder, new MaterialPlanes<IMTLTexture>(color, properties, direction, features) { Coating = coat, CoatTransmission = tint }, inputs)
            from nearest in positionsInMeters.IsSome && gutterPixels >= 1f ? encoder.AtlasDonors(planes.Properties, bounded, gutterPixels).Map(Some) : IO.pure(Option<IMTLBuffer>.None)
            let donors = nearest.Fold(nint.Zero, static (_, buffer) => buffer.Contents)
            select new MaterialPlanes<PixelFrame>(
                Read(planes.BaseColor, bounded, donors, new PixelContent.Colors(AlphaConvention.Straight, ColorMetadata.LinearSrgb.Encoding)),
                Read(planes.Properties, bounded, donors, preserveCoverage: true),
                Read(planes.Direction, bounded, donors),
                Read(planes.Features, bounded, donors)) {
                ClearCoat = planes.ClearCoat,
                Optics = planes.Optics,
                Coating = planes.Coating.Map(texture => Read(texture, bounded, donors)),
                CoatTransmission = planes.CoatTransmission.Map(texture => Read(texture, bounded, donors)),
            }).Bracket();

    private Fin<Seq<Option<IMTLTexture>>> Inputs(
        IMTLDevice device, (nuint Width, nuint Height) extent, Option<IMTLTexture> positions, Option<IMTLTexture> charts, Option<IMTLTexture> source) {
        float scale = positions.IsSome ? _scale.Projected : _scale.Planar;
        Seq<Option<IMTLTexture>> inputs = [positions, charts, source];
        Seq<IMTLTexture> supplied = inputs.Choose(identity);
        return from scaled in Fault.Unless(Positive(scale), ImagingReason.Range, scale)
               from available in Fault.Unless(!_requiresSource || source.IsSome, MetalReason.Missing, nameof(source))
               from supported in Fault.Unless(
                   supplied.ForAll(texture => texture.Supports(device, MTLTextureUsage.ShaderRead))
                   && positions.ForAll(static texture => texture.PixelFormat is MTLPixelFormat.RGBA32Float)
                   && charts.ForAll(texture => positions.IsSome && texture.PixelFormat is MTLPixelFormat.R32Uint)
                   && source.ForAll(FloatRgba),
                   ImagingReason.Unsupported, (positions, charts, source))
               from matched in Fault.Unless(supplied.ForAll(texture => Extent(texture) == extent), MetalReason.Mismatch, extent)
               select inputs;
    }

    private static (nuint Width, nuint Height) Extent(IMTLTexture texture) => (texture.Width, texture.Height);

    private static bool FloatRgba(IMTLTexture texture) => texture.PixelFormat is MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA32Float;

    private static unsafe PixelFrame Read(IMTLTexture plane, PixelExtent extent, nint donors, PixelContent? content = null, bool preserveCoverage = false)
        => new(default, extent, extent, content ?? ColorMetadata.Data.Content, pixels => {
            fixed (float* start = pixels) {
                plane.GetBytes((nint)start, (nuint)ColorPixels.RowBytes(extent), MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0);
                ParallelHelper.For(0, donors == nint.Zero ? 0 : extent.Width * extent.Height, new Gutter((Vector4*)start, (uint*)donors, preserveCoverage));
            }
        });

    private readonly unsafe struct Gutter(Vector4* samples, uint* donors, bool preserveCoverage) : IAction {
        public void Invoke(int i) {
            uint donor = donors[i];
            _ = donor is not uint.MaxValue && donor != (uint)i
                ? samples[i] = preserveCoverage ? new(samples[donor].AsVector3(), samples[i].W) : samples[donor]
                : default;
        }
    }

    // --- [EXCHANGE]

    public static ImageFile.Exr Master(MaterialPlanes<PixelFrame> planes, bool multipart = false) => MaterialMaster.Write(planes, multipart);

    public static IO<MaterialPlanes<PixelFrame>> ReadMaster(string path, MaterialFeatures? features = null)
        => ImageFile.Exr.Open(path, file => MaterialMaster.Read(file, features));

    public static Fin<OpenPbrSample> OpenPbr(MaterialPlanes<PixelFrame> maps, Point texel)
        => from values in (from color in At(maps.BaseColor, texel)
                           from properties in At(maps.Properties, texel)
                           from direction in At(maps.Direction, texel)
                           from features in At(maps.Features, texel)
                           select (Base: color, Properties: properties, Direction: direction, Features: features)).ToFin(Fault.Of(ImagingReason.NoSamples, texel))
           let color = values.Base
           let properties = values.Properties
           let direction = values.Direction
           let optics = maps.Optics
           let coating = maps.Coating.Bind(frame => At(frame, texel))
           let transmission = maps.CoatTransmission.Bind(frame => At(frame, texel)).Map(static optical => (Tint: optical.AsVector3(), ThicknessMeters: optical.W))
           let transmittance = transmission.IfNone((Vector3.One, 0f))
           let coat = (coating | optics.CoatRoughness.Map(roughness => new Vector4(maps.ClearCoat, roughness, properties.X, 0f))).Map(value => new MaterialCoatSample(
               float.Clamp(value.X, 0f, 1f), value.Y, value.Z, transmittance.ThicknessMeters, transmittance.Tint,
               transmittance.Tint * optics.Coat.Map(static studio => studio.Tint).IfNone(Vector3.One)) {
               Ior = optics.CoatIor, Darkening = optics.CoatDarkening, Direction = optics.Coat.Map(static studio => (studio.Anisotropy, studio.Axis)),
           })
           let index = (coating.Map(static top => top.W) | optics.DielectricF0).Map(DielectricIndex)
           let optical = optics.Features switch {
               MaterialFeatures.Pattern => (optics.Film, Index: index),
               MaterialFeatures.ThinFilm => FilmAt(values.Features).Match(
                   film => (Film: Some(film), Index: Some(film.SubstrateIndex)), () => (Film: Option<MaterialFilm>.None, Index: index)),
           }
           let lobe = Specular(properties.Y, direction)
           let alpha = maps.BaseColor.Content is PixelContent.Colors colors ? colors.Alpha : AlphaConvention.Straight
           let straight = alpha == AlphaConvention.Associated && color.W is not 0f ? color.AsVector3() / color.W : color.AsVector3()
           select new OpenPbrSample(straight, alpha == AlphaConvention.Opaque ? 1f : color.W, properties.W, properties.X,
               float.Lerp(properties.X, coat.Map(static top => top.HeightMeters).IfNone(properties.X), float.Clamp(maps.ClearCoat, 0f, 1f)),
               properties.Z, lobe.Roughness, lobe.Anisotropy, lobe.Tangent, optical.Index,
               direction.W, optical.Film, coat, optics) { CoatTransmission = transmission };

    private static Option<Vector4> At(PixelFrame frame, Point texel) {
        long x = (long)texel.X - frame.Origin.X;
        long y = (long)texel.Y - frame.Origin.Y;
        return x >= 0 && x < frame.Size.Width && y >= 0 && y < frame.Size.Height ? Some(frame.View.Span[(int)y, (int)x]) : None;
    }

    private static Option<MaterialFilm> FilmAt(Vector4 value)
        => value is { Y: > 0f, Z: > 0f } ? Some(new MaterialFilm(value.X, value.Y, value.Z, value.W)) : None;

    private static float DielectricIndex(float f0) {
        float reflectance = float.Clamp(f0, 0f, float.BitDecrement(1f));
        float numerator = 1f + float.Sqrt(reflectance);
        return numerator * numerator / (1f - reflectance);
    }

    private static (float Roughness, float Anisotropy, Option<Vector2> Tangent) Specular(float roughness, Vector4 direction) {
        Vector2 moment = new Vector2(direction.X, direction.Y) * direction.Z;
        float magnitude = moment.Length();
        float aspect = 1f - 0.9f * float.Clamp(magnitude, 0f, 1f);
        float squared = roughness * roughness;
        float variance = squared * squared;
        float major = float.Min(variance / aspect, 1f);
        float minor = float.Min(variance * aspect, 1f);
        Vector2 axis = moment.X >= 0f ? new(magnitude + moment.X, moment.Y) : new(moment.Y, magnitude - moment.X);
        return (float.Sqrt(float.Sqrt(0.5f * (major + minor))), major > 0f ? 1f - float.Sqrt(minor / major) : 0f,
            magnitude > 0f ? Some(Vector2.Normalize(axis)) : None);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class MaterialMaster {
    private static readonly Seq<(string Name, ExrChannels Layout, bool Required)> s_layers = [
        (nameof(MaterialPlanes<>.BaseColor), ExrChannels.RgbOpacity, true),
        (nameof(MaterialPlanes<>.Properties), ExrChannels.Xyzw, true),
        (nameof(MaterialPlanes<>.Direction), ExrChannels.Xyzw, true),
        (nameof(MaterialPlanes<>.Features), ExrChannels.Xyzw, true),
        (nameof(MaterialPlanes<>.Coating), ExrChannels.Xyzw, false),
        (nameof(MaterialPlanes<>.CoatTransmission), ExrChannels.Xyzw, false),
    ];

    internal static ImageFile.Exr Write(MaterialPlanes<PixelFrame> planes, bool multipart)
        => new(s_layers.Zip(planes.Primary.Map(Some) + planes.Additional,
                static (layer, frame) => frame.Map(pixels => new ExrLayer<PixelFrame>(layer.Name, pixels, layer.Layout))).Choose(identity),
            OutputDepth.Float32, ExrCompression.Zip, multipart) { DisplayOrigin = planes.DisplayOrigin, Fields = Fields(planes) };

    internal static IO<MaterialPlanes<PixelFrame>> Read(ExrSource file, MaterialFeatures? features)
        => from requests in IO.lift(() => Selected(file.Planes))
           from optical in IO.lift(Optics(file.Metadata.Fields))
           from frames in file.Read(requests.Map(static request => (request.Plane, request.Layout)))
           let matched = toMap(requests.Zip(frames, static (request, frame) => (request.Name, frame)))
           let display = file.Parts[0].DisplayWindow
           select new MaterialPlanes<PixelFrame>(frames[0], frames[1], frames[2], frames[3]) {
               Coating = matched.Find(nameof(MaterialPlanes<>.Coating)), CoatTransmission = matched.Find(nameof(MaterialPlanes<>.CoatTransmission)),
               ClearCoat = optical.ClearCoat,
               Optics = optical.Optics with { Features = features ?? optical.Optics.Features }, DisplayOrigin = new(display.MinX, display.MinY),
           };

    private static Fin<Seq<(string Name, ExrPlane Plane, ExrChannels Layout)>> Selected(Seq<ExrPlane> planes) {
        return s_layers.Traverse<Fin, Option<(string Name, ExrPlane Plane, ExrChannels Layout)>>(Select)
            .As().Map(static selection => selection.Choose(identity).Strict());

        Fin<Option<(string Name, ExrPlane Plane, ExrChannels Layout)>> Select((string Name, ExrChannels Layout, bool Required) layer) {
            Seq<ExrPlane> named = planes.Filter(plane => plane.Name == Some(layer.Name)).Strict();
            Seq<ExrPlane> matches = named.IsEmpty && layer.Name is nameof(MaterialPlanes<>.BaseColor)
                ? planes.Filter(plane => plane.Layer.IsNone
                    && layer.Layout.Names.ForAll(name => plane.Channels.Exists(channel => string.Equals(channel, name, StringComparison.Ordinal)))).Strict()
                : named;
            return matches switch {
                [var plane] => Some((layer.Name, plane, layer.Layout)),
                [] when !layer.Required => Option<(string Name, ExrPlane Plane, ExrChannels Layout)>.None,
                [] => Fault.Of(ImagingReason.NoSamples, layer.Name),
                _ => Fault.Of(ImagingReason.Mismatch, layer.Name),
            };
        }
    }

    private static Map<string, string> Fields(MaterialPlanes<PixelFrame> planes) {
        MaterialOptics optics = planes.Optics;
        return toMap(Seq<(string Name, Option<string> Value)>(
                (nameof(planes.ClearCoat), Some(Text(planes.ClearCoat))),
                (nameof(optics.DielectricF0), optics.DielectricF0.Map(static value => Text(value))),
                (nameof(optics.DiffuseRoughness), optics.DiffuseRoughness.Map(static value => Text(value))),
                (nameof(optics.CoatRoughness), optics.CoatRoughness.Map(static value => Text(value))),
                (nameof(optics.CoatIor), optics.CoatIor.Map(static value => Text(value))),
                (nameof(optics.CoatDarkening), optics.CoatDarkening.Map(static value => Text(value))),
                (nameof(optics.Film), optics.Film.Map(static film => Text(film.ThicknessMicrometers, film.RefractiveIndex, film.SubstrateIndex, film.Weight))),
                (nameof(optics.Features), Some(JsonNamingPolicy.SnakeCaseLower.ConvertName(optics.Features.ToString()))),
                (nameof(optics.Specular), optics.Specular.Map(static value => Text(value.Tint.X, value.Tint.Y, value.Tint.Z, value.ExteriorIor))),
                (nameof(optics.Coat), optics.Coat.Map(static value => Text(value.Tint.X, value.Tint.Y, value.Tint.Z, value.Anisotropy, value.Axis.X, value.Axis.Y))),
                (nameof(optics.Fuzz), optics.Fuzz.Map(static value => Text(value.Tint.X, value.Tint.Y, value.Tint.Z, value.Roughness))))
            .Choose(row => row.Value.Map(value => (Key(row.Name), value))));
    }

    private static Fin<(float ClearCoat, MaterialOptics Optics)> Optics(Map<string, string> fields) {
        return from amount in Scalar(nameof(MaterialPlanes<>.ClearCoat))
               from reflectance in Scalar(nameof(MaterialOptics.DielectricF0))
               from diffuse in Scalar(nameof(MaterialOptics.DiffuseRoughness))
               from roughness in Scalar(nameof(MaterialOptics.CoatRoughness))
               from index in Scalar(nameof(MaterialOptics.CoatIor))
               from darkening in Scalar(nameof(MaterialOptics.CoatDarkening))
               from film in Field(nameof(MaterialOptics.Film), static values => values is [var thickness, var filmIndex, var substrateIndex, var weight]
                   ? Some(new MaterialFilm(thickness, filmIndex, substrateIndex, weight)) : None)
               from feature in fields.Find(Key(nameof(MaterialOptics.Features))).Traverse(text => toSeq(Enum.GetValues<MaterialFeatures>())
                   .Find(value => string.Equals(JsonNamingPolicy.SnakeCaseLower.ConvertName(value.ToString()), text, StringComparison.Ordinal))
                   .ToFin(Fault.Of(ImagingReason.Malformed, text))).As()
               from specular in Field(nameof(MaterialOptics.Specular), static values => values is [var r, var g, var b, var exterior]
                   ? Some((new Vector3(r, g, b), exterior)) : None)
               from coat in Field(nameof(MaterialOptics.Coat), static values => values is [var r, var g, var b, var anisotropy, var x, var y]
                   ? Some((new Vector3(r, g, b), anisotropy, new Vector2(x, y))) : None)
               from fuzz in Field(nameof(MaterialOptics.Fuzz), static values => values is [var r, var g, var b, var fuzzRoughness]
                   ? Some((new Vector3(r, g, b), fuzzRoughness)) : None)
               select (amount.IfNone(1f), new MaterialOptics {
                   DielectricF0 = reflectance, DiffuseRoughness = diffuse, CoatRoughness = roughness, CoatIor = index, CoatDarkening = darkening,
                   Film = film, Features = feature.IfNone(MaterialFeatures.Pattern), Specular = specular, Coat = coat, Fuzz = fuzz,
               });

        Fin<Option<float>> Scalar(string name) => Field(name, static values => values is [var value] ? Some(value) : None);

        Fin<Option<T>> Field<T>(string name, Func<Seq<float>, Option<T>> parse)
            => fields.Find(Key(name)).Traverse(text => toSeq(text.Split(' ', StringSplitOptions.RemoveEmptyEntries)).Traverse(value =>
                    float.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out float parsed) && float.IsFinite(parsed)
                        ? Fin.Succ(parsed) : Fault.Of(ImagingReason.Malformed, (name, text))).As()
                .Bind(values => parse(values).ToFin(Fault.Of(ImagingReason.Malformed, (name, text))))).As();
    }

    private static string Key(string name) => $"material:{JsonNamingPolicy.SnakeCaseLower.ConvertName(name)}";

    private static string Text(params float[] values) => string.Join(' ', values.Select(static value => value.ToString("R", CultureInfo.InvariantCulture)));
}
