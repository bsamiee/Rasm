using System.ComponentModel;
using System.IO.Hashing;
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
        CommandScope scope, (imaging_sky_role Role, MPSImage Image) written, imaging_sky asked, Picture input, Seq<(imaging_sky_role Role, PlannedSource Source)> beside)
        => from extent in scope.Extent(input)
           from found in scope.Record(nameof(Planners.imaging_sky_plan), _ => asked, written, [(imaging_sky_role.picture, input), .. beside], size: extent)
           select found;
}

internal static class Atmospheres {
    private static readonly Matrix4x4 s_upright = new(1f, 0f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f);

    // --- [PICTURES]

    internal static Work Encode(ProceduralField.SkyView sky, PixelExtent extent)
        => Work.Draw(sky, extent, static (scope, held, destination) =>
            from size in IO.lift(destination.Dimensions)
            from curtains in held.Settings.Aurora.Traverse(aurora => scope.Record(nameof(Planners.effect_aurora_plan), pins => Curtained(aurora, held, pins), size,
                [(effect_aurora_role.light, new PlannedSource(Option<IMTLTexture>.None))], [(effect_aurora_role.current, held.Electrons), (effect_aurora_role.energy, held.Energy)])).As()
            from interval in held.Drawing.HalfLife > NodaTime.Duration.Zero ? scope.Elapsed(nameof(effect_cloud_drawing), held.Time) : IO.pure(0d)
            from drawn in scope.Record(nameof(NativeMethods.effect_sky_plan), pins => Scene(held, interval, pins, destination), (effect_sky_role.picture, destination), [
                (effect_sky_role.scene, held.Scene), (effect_sky_role.depth, held.Depth), (effect_sky_role.galaxy, held.Galaxy),
                .. curtains.Bind(static made => made.Find(effect_aurora_role.light)).Map(static light => (effect_sky_role.aurora, new PlannedSource(light))).ToSeq(),
                .. held.Faces.Map(static (face, body) => (effect_sky_role.faces + (uint)body, new PlannedSource(face))),
                .. held.Volumes.Map(static (volume, number) => (effect_sky_role.cloud_textures + (uint)number, new PlannedSource(volume))),
                .. held.Settings.Night.Map(static night => night.Catalog).Filter(static catalog => !catalog.IsEmpty).Map(static catalog => (effect_sky_role.stars, new PlannedSource(Cataloged(catalog)))).ToSeq(),
            ], keeps: held.Drawing.HalfLife > NodaTime.Duration.Zero)
            select drawn, stable: sky.Drawing.HalfLife == NodaTime.Duration.Zero);

    internal static Fin<Work> Encode(ProceduralField.Fog fog, PixelExtent extent)
        => Painted(fog).Map(chain => Work.Draw((fog, chain, Colors: ColorKernels.Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer)), extent, static (scope, held, destination) =>
            scope.Record(nameof(NativeMethods.effect_sky_plan), pins => Veiled(held.fog, held.chain, pins, destination), (effect_sky_role.picture, destination), [
                (effect_sky_role.depth, held.fog.Depth),
                .. held.Colors.Cons(held.chain.Pictures).Map(static (picture, number) => (effect_sky_role.cloud_textures + (uint)number, new PlannedSource(picture))),
            ])));

    internal static Work Encode(ProceduralField.Slice slice, PixelExtent extent)
        => Work.Draw((slice.Table, slice.Index, extent), extent, static (scope, state, destination) =>
            scope.Image(state.Table).Bind(scope.Slices).Bind(slices => scope.Copy(slices[state.Index], destination, state.extent)).Bracket());

    // --- [SKY]

    private static unsafe effect_sky_scene Scene(ProceduralField.SkyView sky, double interval, PinnedMemory pins, MPSImage destination)
        => Lit(sky.Settings, sky.Camera) with {
            most = Most(destination),
            time = (float)sky.Time,
            clouds = (effect_cloud_drawing*)Some(sky.Settings.Clouds).Filter(static decks => !decks.IsEmpty).Map(decks => (nint)pins.Of<effect_cloud_drawing>(new[] {
                sky.Drawing.Parameters(
                    count: (uint)decks.Count, lamp_count: (uint)sky.Settings.Lamps.Count, frame: unchecked((uint)long.CreateTruncating(double.Round(240d * sky.Time))), interval: (float)interval) with {
                    lamps = pins.Of<metal_light>(sky.Settings.Lamps.Map(LampRecords.Parameters).ToArray()),
                    decks = pins.Of<effect_cloud_deck>(decks.Map(deck => deck.Parameters(working: Gamut.StandardRgb, pins: pins, paint_look_colors: default, paint_look_glow: default)).ToArray()),
                },
            })).IfNone(0),
            night = (effect_sky_night*)sky.Settings.Night.Map(night => (nint)pins.Of<effect_sky_night>(new[] {
                night.Parameters(turn: (Matrix4x4.CreateFromQuaternion(night.Turn) * s_upright).Packed(), count: (uint)night.Catalog.Count, time: (float)sky.Time, seed: Seeded(sky, night.Seed)),
            })).IfNone(0),
        };

    private static unsafe effect_aurora Curtained(Aurora aurora, ProceduralField.SkyView sky, PinnedMemory pins) {
        field_waypoint[] way = aurora.Ways.Fold(Seq<field_waypoint>(), static (held, places) => held + places.Map((place, index) => new field_waypoint {
            position = new Vector3(place.X, 0f, place.Y), facing = Vector3.UnitY, pressure = 1f, from = index is 0 ? ShadingTypes.field_none : (uint)(held.Count + index - 1), smoothness = 1f,
        }).Strict()).ToArray();
        return new() {
            way = pins.Of<field_waypoint>(way), way_count = (uint)way.Length, curtains = aurora.Curtains.Parameters(), green = aurora.Green, red = aurora.Red, nitrogen = aurora.Nitrogen,
            seconds = sky.Time, seed = Seeded(sky, aurora.Seed), axis = Upright(aurora.Axis), area = aurora.Current.Map(static current => new Vector4(current.Middle, current.Half.X, current.Half.Y)).IfNone(Vector4.Zero),
            radius = (float)sky.Settings.Air.Radius.Meters, exposure = (float)(1d / sky.Settings.White.CandelasPerSquareMeter), samples = (uint)aurora.Samples, resolution = (uint)aurora.Resolution, view = Upright(sky.Camera),
        };
    }

    [Description("What a sky states of its air and lights, seen from a camera in the world")]
    internal static effect_sky_scene Lit(Sky sky, Camera camera)
        => new() {
            air = sky.Air.Parameters(working: Gamut.StandardRgb),
            bodies = sky.Lights.Map(static light => light.Body.Parameters(
                direction: Upright(light.Direction), lit: light.Lit.Map(Upright).IfNone(Vector3.Zero), north: Upright(light.North))).ToArray(), count = (uint)sky.Lights.Count,
            towns = sky.Towns.Map(static town => town.Parameters()).ToArray(), town_count = (uint)sky.Towns.Count,
            discs = sky.Discs ? 1u : 0u, samples = (uint)sky.Samples, exposure = (float)(1d / sky.White.CandelasPerSquareMeter),
            view = Upright(camera), most = float.MaxValue,
        };

    private static metal_seed_parameters Seeded(ProceduralField.SkyView sky, int seed) => new HashSeed(seed, 0u, sky.Stream).Parameters();

    internal static Vector3 Upright(Vector3 direction) => Vector3.TransformNormal(direction, s_upright);

    [Description("The same camera in a world with y up")]
    internal static shading_camera_view Upright(Camera camera) => (camera with { ViewToWorld = camera.ViewToWorld * s_upright }).Metric();

    [Description("Camera of the larger picture this one is a part of, in a world with y up. One without a size where it is whole")]
    internal static shading_camera_view Whole(Camera camera, Option<(PixelExtent Extent, System.Drawing.Point Origin)> window)
        => window.Map(held => ShadingTypes.shading_camera_part(
            Upright(camera), new Vector4(-held.Origin.X, -held.Origin.Y, held.Extent.Width, held.Extent.Height), (uint)held.Extent.Width, (uint)held.Extent.Height)).IfNone(default(shading_camera_view));

    [Description("The light around a scene for a plan with y up, which takes its map apart from it")]
    internal static metal_environment Around(Option<metal_environment> given)
        => given.Map(static held => held with {
            radiance = default,
            filtered = default,
            turn = Quaternion.Concatenate(Quaternion.CreateFromRotationMatrix(Matrix4x4.Transpose(s_upright)), held.turn),
        }).IfNone(new metal_environment { turn = Quaternion.Identity });

    [Description("Turn from the axes of a sky, y up, to those of the world")]
    internal static Vector3 Level(Vector3 direction) => Vector3.TransformNormal(direction, Matrix4x4.Transpose(s_upright));

    [Description("A matrix that takes places of the world, as one that takes those of a world with y up")]
    internal static Matrix4x4 Level(Matrix4x4 taken) => Matrix4x4.Transpose(s_upright) * taken;

    private static float Most(MPSImage image) => image.PixelFormat is MTLPixelFormat.RGBA16Float ? (float)Half.MaxValue : float.MaxValue;

    private static KernelRows Cataloged(Seq<SkyStar> stars)
        => KernelRows.Of<effect_sky_star>([.. stars.Map(static star => new effect_sky_star { direction = star.Direction, magnitude = star.Magnitude, temperature = (float)star.Temperature.Kelvins })]);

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
        Option<Field> bank = fog.Density.Coverage.Filter(_ => fog.Density.IsVarying)
            .Map(picture => Field.Of(Some(picture), basis: field_basis.frame, scale: extinction * (1f - fog.Density.Least), offset: extinction * fog.Density.Least));
        Option<Field> thickness = fog.Variation is 0f ? bank
            : (Field.Of(fog.Source.Field(fog.Width, fog.Seed)) * fog.Variation + 1f).Combined(field_operation.greatest, 0f) * bank.IfNone(() => extinction);
        return new FieldGraph {
            Time = (float)fog.Time, Controls = thickness.Map(static field => FieldControl.Of(static (ref effect_sky_fog held) => ref held.extinction, field)).ToSeq(),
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

internal static class Starfields {
    private static readonly Vector2 s_down = new(1f, -1f);

    internal static Fin<Work> Encode(ProceduralField.Starfield field, PixelExtent extent)
        => from fits in DrawnEffect.Fits(nameof(Planners.effect_star_field_fits), bind => Record(field, extent, bind) with { crowding = Populations.Crowded(field.Stars, field.Settings.Crowding) }, extent)
           from drawn in DrawnEffect.Of(ShaderFunction.EffectStarField, ShaderFunction.EffectStarFieldVaried, bind => Record(field, extent, plane => bind(plane)), Followed(field, extent),
               DrawnEffect.Inks([.. field.StarColors.Samples, .. field.NebulaColors.Samples]))
           select (Work)new Work.Kernel(drawn, []);

    [Description("Way from the middle of the picture to that of the field, in short sides and down")]
    private static Vector2 Center(Starfield sky, PixelExtent extent) => DistanceField.Point(extent, sky.Placement.Center) * s_down;

    // --- [RECORD]

    [Description("Light of one star behind a telescope, and the most of it on each ring from the middle out. It is drawn once for each telescope")]
    private static KernelRun Opened(StarInstrument telescope) {
        PixelExtent tile = PixelExtent.Validated(telescope.Resolution, telescope.Resolution).ThrowIfFail();
        PixelExtent rings = PixelExtent.Validated(telescope.Resolution / 2 + 1, 1).ThrowIfFail();
        double aperture = telescope.Aperture.Meters.ToDouble();
        imaging_diffraction star = new() {
            iris = ((telescope.Edges is 0 ? Iris.Round : Iris.Round with { Blades = telescope.Edges, Roundness = 0f, Rotation = telescope.EdgeAngle }) with { Obstruction = telescope.Obstruction }).Parameters(),
            glass = new Lens_glass { vanes = (uint)telescope.Vanes, vane_width = (float)(telescope.VaneWidth.Meters.ToDouble() / aperture), vane_turn = (float)telescope.VaneAngle.Radians },
            radius = (float)telescope.Airy, dispersion = 1f, bands = 1e-3f * telescope.Bands, bandwidth = telescope.Bandwidth, samples = (uint)telescope.Samples, gamut = Gamut.StandardRgb.Parameters(),
        };
        return new KernelRun(new KernelPlan(typeof(Starfields).Assembly, BundledNativeLibrary.Export(nameof(Planners.imaging_diffraction_plan)), tile, PlannedRun.Pinned(_ => star)) {
            Writes = [(uint)imaging_diffraction_role.picture, (uint)imaging_diffraction_role.reach],
            Version = XxHash128.HashToUInt128(MemoryMarshal.AsBytes<imaging_diffraction>([star])),
        }, new KernelOutput.Picture(tile), new KernelOutput.Picture(rings, Channels: 1));
    }

    private static effect_star_field Record(ProceduralField.Starfield field, PixelExtent extent, Func<Picture, metal_table_texture> bind) {
        Starfield sky = field.Settings;
        Option<KernelRun> opened = sky.Instrument.Map(Opened);
        float shutter = (float)sky.Shutter.TotalSeconds;
        metal_population_parameters population = Populations.Downward(
            field.Stars.Parameters(bind), Vector2.Transform(Center(sky, extent), Matrix3x2.CreateRotation((float)sky.Placement.Rotation.Radians)) * s_down);
        return new() {
            stars = population.elements, clusters = population.clusters, cluster = population.cluster,
            spread = new effect_star_spread {
                instrument = opened.Map(run => bind(run.Picture())).IfNone(default(metal_table_texture)), reach = opened.Map(run => bind(run.Picture(1))).IfNone(default(metal_table_texture)), instrument_radius = sky.Instrument.Map(held => (float)(held.Field / sky.View)).IfNone(0f),
                halo = sky.Halo, halo_radius = sky.HaloRadius, halo_falloff = sky.HaloFalloff, spikes = sky.Spikes, spike_length = sky.SpikeLength, spike_width = sky.SpikeWidth,
                spike_count = sky.Points, spike_angle = -(float)double.Ieee754Remainder(sky.SpikeRotation.Radians.ToDouble(), double.Tau), floor = sky.Floor,
            },
            streak = sky.Velocity * shutter * s_down, flight = sky.Flight * shutter, shutter = shutter, zenith = new Vector3(0f, (float)sky.View.Radians, (float)sky.Zenith.Radians),
            extinction = sky.AirOpacity, twinkle = sky.Twinkle, twinkle_rate = sky.TwinkleRate, twinkle_color = sky.TwinkleColor, crowding = sky.Crowding,
            colors = (uint)field.StarColors.Samples.Length, gas_colors = (uint)field.NebulaColors.Samples.Length, gas = Gas(sky), dust = sky.Dust, reddening = sky.Extinction, dimming = 1f,
            turn = -(float)sky.Placement.Rotation.Radians,
        };
    }

    private static float Gas(Starfield sky) => sky.NebulaDensity > 0f ? sky.NebulaExposure.Map(float.Exp2).IfNone(0f) : 0f;

    // --- [FIELDS]

    private static FieldGraph Followed(ProceduralField.Starfield field, PixelExtent extent) {
        Starfield sky = field.Settings;
        PointScatter stars = field.Stars.Elements;
        FieldGraph places = field.Stars.Clusters.Fold(
            Populations.Followed(new FieldGraph { Time = (float)stars.Time }, stars, FieldControl.Place(static (ref effect_star_field held) => ref held.stars)),
            static (graph, clusters) => Populations.Followed(graph, clusters.Places, FieldControl.Place(static (ref effect_star_field held) => ref held.clusters)));
        Field gas = Laid(sky.Nebula, 3u);
        return places with {
            Controls = places.Controls
                + (Gas(sky) is 0f ? [] : Seq(FieldControl.Of(static (ref effect_star_field held) => ref held.gas_color, gas, lane: field_lane.y),
                    Clouded(gas, new Vector2(1f - sky.NebulaDensity, 1f), sky.NebulaAlignment, sky.NebulaPower, field.NebulaMask, Gas(sky), static (ref effect_star_field held) => ref held.gas)))
                + (sky.Dust is 0f ? [] : Seq(Clouded(
                    Laid(sky.DustNoise.IfNone(sky.Nebula), 4u), sky.DustBand, sky.DustAlignment, 1f, field.DustMask, sky.Dust, static (ref effect_star_field held) => ref held.dust))),
        };

        Field Laid(NoiseSource source, uint use) {
            field_noise noise = source.Field(1f, stars.Seed.Use(use));
            return Field.Of(noise with { place = sky.Placement.Laid(extent), drift = noise.drift * new Vector3(s_down, 1f) });
        }

        FieldControl Clouded(Field noise, Vector2 band, float alignment, float power, Option<Picture> mask, float strength, FieldMember<effect_star_field, float> number) {
            Field level = noise.Combined(field_operation.above, (band.X + band.Y) / 2f, field_lane.y, softness: band.Y - band.X);
            float least = 1f - alignment * (1f - stars.Density.Least);
            Field gathered = stars.Density.Coverage.Filter(_ => stars.Density.IsVarying && alignment > 0f)
                .Map(body => level * Field.Of(Some(body), scale: 1f - least, offset: least).Combined(field_operation.power, power)).IfNone(level);
            return FieldControl.Of(number, mask.Map(plane => gathered * plane).IfNone(gathered), FieldAnswer.Straight((0f, 0f), (1f, strength)));
        }
    }
}

internal static class Bolts {
    internal static Work Encode(ProceduralField.Bolt bolt, PixelExtent extent)
        => Work.Draw(bolt, extent, static (scope, held, destination) =>
            scope.Record(nameof(NativeMethods.effect_lightning_plan), pins => Stated(held, pins), (effect_lightning_role.picture, destination), [
                (effect_lightning_role.scene, held.Scene), (effect_lightning_role.depth, held.Depth),
            ]));

    internal static unsafe effect_lightning Stated(ProceduralField.Bolt bolt, PinnedMemory pins) {
        Lightning lightning = bolt.Settings;
        return new() {
            way = pins.Of<field_branch_station>(bolt.Places.Map(static (place, before) => new field_branch_station { position = place, parent = (uint)before }).ToArray()), way_count = (nuint)bolt.Places.Count,
            channel = lightning.Channel.Parameters(bends_seed: bolt.Seed.Parameters()), flash = lightning.Flash.Parameters(), gas = lightning.Gas.Parameters(working: Gamut.StandardRgb),
            light = float.Exp2(lightning.Radiance), glow = lightning.Glow.Map(float.Exp2).IfNone(0f), air = (float)lightning.Air.Meters, brightening = lightning.SceneFlash,
            seconds = (float)bolt.Elapsed, shutter = (float)lightning.Shutter.TotalSeconds, view = bolt.Camera.Metric(),
        };
    }
}
