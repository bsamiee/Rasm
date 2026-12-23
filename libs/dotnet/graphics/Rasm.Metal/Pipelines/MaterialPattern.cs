using System.Collections;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum MaterialOutputs { None = 0, Coating = 1 << 0, CoatTransmission = 1 << 1, Optics = Coating | CoatTransmission }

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

    private static bool Positive(Vector64<float> size)
        => Vector64.GreaterThanAll(size, Vector64<float>.Zero) && Vector64.LessThanOrEqualAll(size, Vector64.Create(float.MaxValue));

    private static bool Positive(float value) => value is > 0 and <= float.MaxValue;

    private static Fin<MaterialPattern> Packed<T>(
        T record, shader_surface_finish finish, bool valid, ReadOnlySpan<byte> payload = default, long work = 1, bool source = false, bool glazed = false,
        MaterialFeatures features = MaterialFeatures.Pattern, [CallerMemberName] string name = "")
        where T : unmanaged
        => valid && finish is { opacity: >= 0 and <= 1, roughness: >= 0 and <= 1, metalness: >= 0 and <= 1, anisotropy: >= -1 and <= 1, sheen: >= 0 and <= 1 }
            && Vector128.AllWhereAllBitsSet(Vector128.IsFinite(finish.origin) & Vector128.IsFinite(finish.projection))
            ? new MaterialPattern(Parameters.Of(record, payload: payload).Called($"bake_{JsonNamingPolicy.SnakeCaseLower.ConvertName(name)}", work),
                (finish.scale, finish.projected_scale), source, glazed, finish.clear_coat, new MaterialOptics {
                    DielectricF0 = finish.dielectric_f0,
                    DiffuseRoughness = finish.diffuse_roughness,
                    CoatRoughness = glazed ? None : Some(finish.coat_roughness),
                    CoatIor = finish.coat_ior > 0f ? Some(finish.coat_ior) : None,
                    CoatDarkening = finish.coat_darkening,
                    Film = finish.film is { refractive_index: > 0f, substrate_index: > 0f } film
                        ? Some(new MaterialFilm(film.thickness, film.refractive_index, film.substrate_index, film.strength)) : None,
                    Features = features,
                })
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialFinishes {
    extension(MaterialOptics optics) {
        public MaterialOptics WithStudio(shader_finish_studio studio) => optics with {
            Specular = Some((studio.specular.AsVector3(), studio.specular[3])),
            Coat = Some((studio.coat.AsVector3(), studio.coat[3], studio.coat_rotation.ToVector128().AsVector2())),
            Fuzz = Some((studio.fuzz.AsVector3(), studio.fuzz[3])),
        };
    }
}
