using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Skies {
    internal static Work Encode(ProceduralField.SkyProfile profile, PixelExtent extent)
        => Work.Draw(profile, extent, static (scope, held, destination)
            => Found(scope, (imaging_sky_role.profile, destination), new imaging_sky { band = held.Band }, held.Input, [(imaging_sky_role.matte, held.Matte)]));

    internal static Work Encode(ProceduralField.SkyKey sky, PixelExtent extent)
        => Work.Draw(sky, extent, static (scope, held, destination)
            => Found(scope, (imaging_sky_role.sky, destination), new imaging_sky { band = 1f, retention = held.ReachRetention }, held.Input, [
                (imaging_sky_role.matte, held.Matte), (imaging_sky_role.profile, Some(held.Profile)),
            ]));

    private static IO<Unit> Found(
        CommandScope scope, (imaging_sky_role Role, MPSImage Image) written, imaging_sky asked, Picture input, Seq<(imaging_sky_role Role, Option<Picture> Picture)> beside)
        => from picture in scope.Image(input)
           from extent in picture.Colored
           from read in beside.MapM(row => row.Picture.Traverse(scope.Image).As().Map(image => ((uint)row.Role, image)))
           from found in scope.Record(nameof(Planners.imaging_sky_plan), _ => asked, extent, ((uint)written.Role, written.Image), ((uint)imaging_sky_role.picture, Some(picture)).Cons(read))
           select found;
}

internal static class Atmospheres {
    private static readonly Matrix4x4 s_upright = new(1f, 0f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f);

    // --- [PICTURES]

    internal static Work Encode(ProceduralField.SkyView sky, PixelExtent extent)
        => Work.Draw(sky, extent, static (scope, held, destination) =>
            from pictures in (Seq((Role: (uint)effect_sky_role.scene, Picture: held.Scene), ((uint)effect_sky_role.depth, held.Depth), ((uint)effect_sky_role.galaxy, held.Galaxy))
                + held.Faces.Map(static (face, body) => (Role: (uint)effect_sky_role.faces + (uint)body, Picture: face))).MapM(row => row.Picture.Traverse(scope.Image).As().Map(image => (row.Role, Image: image)))
            from volumes in held.Volumes.Map(static (volume, number) => (Volume: volume, Number: (uint)number)).MapM(row => scope.Volume(row.Volume).Map(texture => Given((uint)effect_sky_role.cloud_textures + row.Number, texture)))
            from stars in held.Settings.Night.Map(static night => night.Catalog).Filter(static catalog => !catalog.IsEmpty).Traverse(catalog => Cataloged(scope, catalog)).As()
            from stream in held.Drawing.HalfLife > NodaTime.Duration.Zero ? scope.Kept(typeof(ProceduralField.SkyView)).Map(static kept => Some(kept)) : IO.pure(Option<GraphicsStream>.None)
            from drawn in Drawn(scope, pins => Scene(held, pins, destination), destination,
                pictures.Choose(static row => row.Image.Map(image => Given(row.Role, image.Texture))) + volumes + stars.ToSeq(), stream)
            select drawn, stable: sky.Drawing.HalfLife == NodaTime.Duration.Zero);

    internal static Fin<Work> Encode(ProceduralField.Fog fog, PixelExtent extent)
        => Painted(fog).Map(chain => Work.Draw((fog, chain, Colors: ColorKernels.Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer)), extent, static (scope, held, destination) =>
            from depth in scope.Image(held.fog.Depth)
            from pictures in held.Colors.Cons(held.chain.Pictures).MapM(scope.Image)
            from drawn in Drawn(scope, pins => Veiled(held.fog, held.chain, pins, destination), destination,
                Given((uint)effect_sky_role.depth, depth.Texture).Cons(pictures.Map(static (picture, number) => Given((uint)effect_sky_role.cloud_textures + (uint)number, picture.Texture))), None)
            select drawn));

    internal static Work Encode(ProceduralField.Slice slice, PixelExtent extent)
        => Work.Draw((slice.Table, slice.Index, extent), extent, static (scope, state, destination) =>
            scope.Image(state.Table).Bind(scope.Slices).Bind(slices => scope.Copy(slices[state.Index], destination, state.extent)).Bracket());

    private static unsafe IO<Unit> Drawn(
        CommandScope scope, Func<PinnedMemory, effect_sky_scene> scene, MPSImage destination, Seq<PlannedResource> given, Option<GraphicsStream> stream)
        => from extent in IO.lift(destination.Dimensions)
           from drawn in scope.Record([
               new PlannedOperation(BundledNativeLibrary.Export(nameof(NativeMethods.effect_sky_plan)), pins => (nint)pins.Of<effect_sky_scene>(new[] { scene(pins) }), extent,
                   given.Add(new PlannedResource((uint)effect_sky_role.picture, Some<IMTLResource>(destination.Texture), Filled: false))) {
                   Wanted = 1UL << (int)effect_sky_role.picture, Stream = stream,
               },
           ], nameof(NativeMethods.effect_sky_plan))
           select unit;

    private static PlannedResource Given(uint role, IMTLResource resource) => new(role, Some(resource), Filled: true);

    // --- [SKY]

    private static unsafe effect_sky_scene Scene(ProceduralField.SkyView sky, PinnedMemory pins, MPSImage destination)
        => Lit(sky.Settings, sky.Camera) with {
            most = Most(destination),
            time = (float)sky.Time,
            clouds = (effect_cloud_drawing*)Some(sky.Settings.Clouds).Filter(static decks => !decks.IsEmpty).Map(decks => (nint)pins.Of<effect_cloud_drawing>(new[] {
                sky.Drawing.Parameters(count: (uint)decks.Count, frame: unchecked((uint)long.CreateTruncating(double.Round(240d * sky.Time)))) with {
                    decks = pins.Of<effect_cloud_deck>(decks.Map(deck => deck.Parameters(working: Gamut.StandardRgb, pins: pins,
                        noise_density_seed: Seeded(sky, unchecked((int)deck.Seed)), paint_look_colors: default, paint_look_glow: default)).ToArray()),
                },
            })).IfNone(0),
            night = (effect_sky_night*)sky.Settings.Night.Map(night => (nint)pins.Of<effect_sky_night>(new[] {
                night.Parameters(turn: (Matrix4x4.CreateFromQuaternion(night.Turn) * s_upright).Packed(), count: (uint)night.Catalog.Count, time: (float)sky.Time, seed: Seeded(sky, night.Seed)),
            })).IfNone(0),
        };

    [Description("What a sky states of its air and lights, seen from a camera in the world")]
    internal static effect_sky_scene Lit(Sky sky, Camera camera)
        => new() {
            air = sky.Air.Parameters(working: Gamut.StandardRgb),
            bodies = sky.Lights.Map(static light => light.Body.Parameters(
                direction: Upright(light.Direction), lit: light.Lit.Map(Upright).IfNone(Vector3.Zero), north: Upright(light.North))).ToArray(), count = (uint)sky.Lights.Count,
            towns = sky.Towns.Map(static town => town.Parameters()).ToArray(), town_count = (uint)sky.Towns.Count,
            discs = sky.Discs ? 1u : 0u, samples = (uint)sky.Samples, exposure = (float)(1d / sky.White.CandelasPerSquareMeter),
            view = (camera with { ViewToWorld = camera.ViewToWorld * s_upright }).Metric(), most = float.MaxValue,
        };

    private static metal_seed_parameters Seeded(ProceduralField.SkyView sky, int seed) => new HashSeed(seed, 0u, sky.Stream).Parameters();

    private static Vector3 Upright(Vector3 direction) => Vector3.TransformNormal(direction, s_upright);

    [Description("Turn from the axes of a sky, y up, to those of the world")]
    internal static Vector3 Level(Vector3 direction) => Vector3.TransformNormal(direction, Matrix4x4.Transpose(s_upright));

    private static float Most(MPSImage image) => image.PixelFormat is MTLPixelFormat.RGBA16Float ? (float)Half.MaxValue : float.MaxValue;

    private static IO<PlannedResource> Cataloged(CommandScope scope, Seq<SkyStar> stars)
        => IO.lift(() => Optional(scope.Renderer.Device.CreateBuffer<effect_sky_star>(
                [.. stars.Select(static star => new effect_sky_star { direction = star.Direction, magnitude = star.Magnitude, temperature = (float)star.Temperature.Kelvins })],
                MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, stars.Count)))
            .Map(buffer => Given((uint)effect_sky_role.stars, scope.Stream.Resources.Hold(buffer)));

    // --- [FOG]

    private static Fin<FieldChain<Picture>> Painted(ProceduralField.Fog fog) {
        float extinction = fog.Density.Value / fog.Extinction.AttenuationLength;
        ReadOnlyMemory<byte> record = MemoryMarshal.AsBytes<effect_sky_fog>([
            new() {
                travel = -Upright(fog.Camera.ViewToWorld.Translation), toward = Upright(fog.Sun), extinction = extinction,
                height = fog.Rise.IsSome ? 0f : float.PositiveInfinity, thickness = fog.Rise.IfNone(1f), profile = effect_sky_profile.falling,
                start = fog.Extinction.Start, cutoff = fog.Extinction.Cutoff.IfNone(0f), samples = (uint)fog.Samples, colors = 1u, pictures = 2u, time = (float)fog.Time,
            },
        ]).ToArray();
        Seq<FieldNode<Picture>> cover = fog.Density.Coverage.Filter(_ => fog.Density.IsVarying).Map(picture => FieldNode<Picture>.Over(Some(picture), basis: field_basis.frame)).ToSeq();
        Seq<FieldNode<Picture>> banks = cover.IsEmpty ? [] : [
            .. cover, Selections.Combined(field_operation.product, 1u, other: extinction * (1f - fog.Density.Least)), Selections.Combined(field_operation.sum, 2u, other: extinction * fog.Density.Least),
        ];
        uint noise = (uint)banks.Count + 1u;
        Seq<FieldNode<Picture>> fields = fog.Variation is 0f ? banks : [
            .. banks, FieldNode<Picture>.Of(field_kind.noise, fog.Source.Field(fog.Width, fog.Seed)),
            Selections.Combined(field_operation.product, noise, other: fog.Variation), Selections.Combined(field_operation.sum, noise + 1u, other: 1f),
            Selections.Combined(field_operation.greatest, noise + 2u), Selections.Combined(field_operation.product, noise + 3u, second: (uint)banks.Count, other: extinction),
        ];
        return fields.IsEmpty
            ? new FieldChain<Picture>(record, default, [])
            : new FieldGraph<Picture>(fields) {
                Time = (float)fog.Time,
                Followers = [new FieldFollower(new field_control {
                    field = (uint)fields.Count, lane = field_lane.x, lanes = 1u, scalar = parameter_scalar.float32, offset = (uint)Marshal.OffsetOf<effect_sky_fog>(nameof(effect_sky_fog.extinction)),
                })],
            }.Lowered(record);
    }

    private static unsafe effect_sky_scene Veiled(ProceduralField.Fog fog, FieldChain<Picture> chain, PinnedMemory pins, MPSImage destination)
        => Lit(Sky.Default with { Air = SkyAir.Earth with { Matter = [] }, Lights = [] },
            fog.Camera with { ViewToWorld = fog.Camera.ViewToWorld with { Translation = Vector3.Zero } }) with {
            most = Most(destination),
            fog_count = 1u,
            fogs = pins.Of<effect_sky_fog>(new[] {
                MemoryMarshal.Read<effect_sky_fog>(chain.Record.Span) with {
                    fields = chain.Bytes.IsEmpty ? null : pins.Of(chain.Bytes),
                    paint = new imaging_density_transfer { extinction = -Vector3.One, absorbed = 1f, forward = fog.Glow, lean = fog.Forward },
                },
            }),
        };
}
