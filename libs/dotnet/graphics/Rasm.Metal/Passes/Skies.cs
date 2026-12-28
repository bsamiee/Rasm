using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Atmospheres {
    private static readonly Matrix4x4 s_upright = new(1f, 0f, 0f, 0f, 0f, 0f, -1f, 0f, 0f, 1f, 0f, 0f, 0f, 0f, 0f, 1f);

    // --- [PICTURES]

    internal static Work Encode(SkyView sky, PixelExtent extent)
        => Work.Draw((Sky: sky, Extent: extent), extent, static (scope, held, destination) =>
            from curtains in held.Sky.Settings.Aurora.Traverse(aurora => scope.Record(Curtains(held.Sky, aurora, effect_aurora_role.light), held.Extent)).As()
            from interval in Remembers(held.Sky) ? scope.Elapsed(nameof(effect_cloud_drawing), held.Sky.Time) : IO.pure(0d)
            from drawn in scope.Record(Stated(held.Sky, interval, curtains.Bind(static made => made.Find((uint)effect_aurora_role.light)).Bind(static light => light.As<IMTLTexture>())), held.Extent, destination)
            select unit, stable: !Remembers(sky));

    private static PlannedOperation Curtains(SkyView sky, Aurora aurora, effect_aurora_role role)
        => PlannedOperation.Of(nameof(Planners.effect_aurora_plan), pins => Curtained(aurora, sky, pins), role, [(effect_aurora_role.current, sky.Electrons), (effect_aurora_role.energy, sky.Energy)]);

    internal static Quaternion SkyTurn => Quaternion.CreateFromRotationMatrix(s_upright);

    internal static KernelRun Radiance(SkyView sky, TextureLease map)
        => Stated(sky, 0d, effect_sky_role.radiance, sky.Settings.Aurora.Map(aurora =>
            Curtains(sky, aurora, effect_aurora_role.sphere).Run(map.Shape.Extent, version: None, new KernelOutput.Picture()).Values()))
            .Run(map.Shape.Extent, version: None, new KernelOutput.Updated(new KernelVolume.Held(map)));

    private static bool Remembers(SkyView sky) => !sky.Settings.Clouds.IsEmpty && sky.Drawing.HalfLife > NodaTime.Duration.Zero;

    [Description("A sky with the time since it was drawn last and the light of its curtains")]
    internal static PlannedOperation Stated(SkyView sky, double interval = 0d, Option<IMTLTexture> aurora = default)
        => Stated(sky, interval, effect_sky_role.picture, aurora);

    private static PlannedOperation Stated(SkyView sky, double interval, effect_sky_role role, PlannedSource curtains)
        => PlannedOperation.Of(nameof(NativeMethods.effect_sky_plan), pins => Scene(sky, interval, pins), role, [
            (effect_sky_role.scene, sky.Scene), (effect_sky_role.depth, sky.Depth), (effect_sky_role.galaxy, sky.Galaxy), (role == effect_sky_role.radiance ? effect_sky_role.curtains : effect_sky_role.aurora, curtains),
            .. sky.Faces.Map(static (face, body) => (effect_sky_role.faces + (uint)body, new PlannedSource(face))),
            .. Shaped(sky),
            .. sky.Settings.Night.Map(static night => night.Catalog).Filter(static catalog => !catalog.IsEmpty).Map(static catalog => (effect_sky_role.stars, new PlannedSource(Cataloged(catalog)))).ToSeq(),
        ]).Following(role == effect_sky_role.picture && Remembers(sky));

    internal static PlannedOperation Stated(Sunlight sunlight)
        => PlannedOperation.Of(nameof(NativeMethods.effect_sky_plan), pins => Scene(sunlight.Above, interval: 0d, pins) with { level = (float)sunlight.Level.Meters }, effect_sky_role.sunlight,
            [(effect_sky_role.depth, sunlight.Above.Depth), .. Shaped(sunlight.Above)]);

    internal static KernelRows Lamps(SkyView sky)
        => PlannedOperation.Of(nameof(NativeMethods.effect_sky_plan), pins => Scene(sky, interval: 0d, pins), effect_sky_role.lights, Shaped(sky))
            .Run(sky.Camera.Lens.Extent, version: None, KernelOutput.Rows.Of<shading_light>(sky.Settings.Lights.Count)).Rows();

    [Description("Depth drawn from a body and volumes the clouds take their shape from")]
    private static Seq<(effect_sky_role Role, PlannedSource Source)> Shaped(SkyView sky)
        => [
            (effect_sky_role.shade, sky.Shade.Map(static shade => shade.Depth)),
            .. sky.CloudMaps.Map((map, index) => (effect_sky_role.cloud_textures + (uint)(sky.CloudGrids.Count + index), new PlannedSource(map.Map))),
            .. sky.Settings.Clouds.Choose(static deck => deck.Grid).Distinct().Choose(number =>
                Grid(sky, number).Map(grid => (effect_sky_role.cloud_textures + (number - 1u), new PlannedSource(grid.Cells)))),
        ];

    private static Option<VolumeGrid> Grid(SkyView sky, uint number)
        => number is > 0u and <= InternalMetalTypes.effect_cloud_most_textures ? sky.CloudGrids.At((int)number - 1) : None;

    internal static Fin<Work> Encode(FogLayer fog, PixelExtent extent) => Painted(fog).Map(painted => Work.Operation(painted, extent, static (held, _, _) => Veiled(held)));

    internal static Fin<PlannedOperation> Stated(FogLayer fog) => Painted(fog).Map(Veiled);

    internal static Work Encode(TableSlice slice, PixelExtent extent)
        => Work.Draw((slice.Table, slice.Index, extent), extent, static (scope, state, destination) =>
            scope.Image(state.Table).Bind(scope.Slices).Bind(slices => scope.Copy(slices[state.Index], destination, state.extent)).Bracket());

    // --- [SKY]

    private static unsafe effect_sky_scene Scene(SkyView sky, double interval, PinnedMemory pins)
        => Lit(sky.Settings, sky.Camera) with {
            time = (float)sky.Time,
            shade = pins.Of(sky.Shade.Map(shade => new effect_volume_shade { view = Upright(shade.Camera), lamp = (uint)shade.Lamp, bias = (float)sky.Settings.ShadowBias.Meters })),
            clouds = pins.Of(Some(sky.Settings.Clouds).Filter(static decks => !decks.IsEmpty).Map(decks => sky.Drawing.Parameters(
                    count: (uint)decks.Count, lamp_count: (uint)sky.Settings.Lamps.Count, frame: unchecked((uint)long.CreateTruncating(double.Round(240d * sky.Time, MidpointRounding.ToEven))), interval: (float)interval) with {
                lamps = pins.Of<shading_light>(sky.Settings.Lamps.Map(Upright).ToArray()),
                decks = pins.Of<effect_cloud_deck>(decks.Map(deck => {
                    Option<VolumeGrid> grid = deck.Grid.Bind(number => Grid(sky, number));
                    field_picture reading = grid.Map(static held => held.Reading).IfNone(default(field_picture));
                    uint world = deck.WorldMap.Bind(path => sky.CloudMaps.Map((map, index) => (map.Path, Slot: (uint)(sky.CloudGrids.Count + index + 1)))
                        .Find(map => map.Path == path).Map(static map => map.Slot)).IfNone(0u);
                    return deck.Parameters(world: world, working: Gamut.StandardRgb, pins: pins, volume_lane: reading.first, volume_scale: reading.scale, volume_z_up: grid.Exists(static held => held.Up.Z > 0.5f) ? 1u : 0u, paint_look_colors: default, paint_look_glow: default);
                }).ToArray()),
            })),
            night = pins.Of(sky.Settings.Night.Map(night => night.Parameters(
                turn: (Matrix4x4.CreateFromQuaternion(night.Turn) * s_upright).Packed(), count: (uint)night.Catalog.Count, time: (float)sky.Time, seed: Seeded(sky, night.Seed)))),
        };

    private static unsafe effect_aurora Curtained(Aurora aurora, SkyView sky, PinnedMemory pins) {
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

    private static shading_random_seed Seeded(SkyView sky, int seed) => new HashSeed(seed, 0u, sky.Stream).Parameters();

    internal static Vector3 Upright(Vector3 direction) => Vector3.TransformNormal(direction, s_upright);

    [Description("The lamp as a plan reads it in a world with y up")]
    internal static shading_light Upright(EffectLamp lamp) => lamp.Placed(s_upright).Parameters();

    internal static shading_light_mask Upright(LampMask mask) => mask.Placed(s_upright).Parameters();

    [Description("The same camera in a world with y up")]
    internal static shading_camera_view Upright(Camera camera) => (camera with { ViewToWorld = camera.ViewToWorld * s_upright }).Metric();

    [Description("Camera of the larger picture this one is a part of, in a world with y up. One without a size where it is whole")]
    internal static shading_camera_view Whole(Camera camera, Option<(PixelExtent Extent, System.Drawing.Point Origin)> window)
        => window.Whole(Upright(camera));

    [Description("The light around a scene for a plan with y up, which takes its map apart from it")]
    internal static shading_light_environment Around(Option<shading_light_environment> given)
        => given.Map(static held => held with {
            radiance = default,
            filtered = default,
            turn = Quaternion.Concatenate(Quaternion.CreateFromRotationMatrix(Matrix4x4.Transpose(s_upright)), held.turn),
        }).IfNone(new shading_light_environment { turn = Quaternion.Identity });

    [Description("Turn from the axes of a sky, y up, to those of the world")]
    internal static Vector3 Level(Vector3 direction) => Vector3.TransformNormal(direction, Matrix4x4.Transpose(s_upright));

    [Description("A matrix that takes places of the world, as one that takes those of a world with y up")]
    internal static Matrix4x4 Level(Matrix4x4 taken) => Matrix4x4.Transpose(s_upright) * taken;

    private static KernelRows Cataloged(Seq<SkyStar> stars)
        => KernelRows.Of<effect_sky_star>([.. stars.Map(static star => new effect_sky_star { direction = star.Direction, magnitude = star.Magnitude, temperature = (float)star.Temperature.Kelvins })]);

    // --- [FOG]

    [Description("A fog with the fields its thickness follows and its colors as a table")]
    private static Fin<(FogLayer Fog, FieldChain Chain, Picture Colors)> Painted(FogLayer fog) {
        float extinction = fog.Density.Value / fog.Extinction.AttenuationLength;
        ReadOnlyMemory<byte> record = MemoryMarshal.AsBytes<effect_sky_fog>([
            new() {
                travel = -Upright(fog.Camera.ViewToWorld.Translation), toward = Upright(fog.Sun), extinction = extinction,
                height = fog.Rise.IsSome ? 0f : float.PositiveInfinity, thickness = fog.Rise.IfNone(1f), profile = effect_sky_profile.falling,
                start = fog.Extinction.Start, cutoff = fog.Extinction.Cutoff.IfNone(0f), samples = (uint)fog.Samples, colors = 1u, pictures = 2u, time = (float)fog.Time,
            },
        ]).ToArray();
        Option<Field> bank = fog.Density.Coverage.Filter(_ => fog.Density.IsVarying)
            .Map(picture => Field.Of(Some(picture), scale: extinction * (1f - fog.Density.Least), offset: extinction * fog.Density.Least, area: UnitRect.Unit).X);
        Option<Field> thickness = fog.Variation is 0f ? bank
            : Field.Max(Field.Of(fog.Source.Field(fog.Width, fog.Seed)) * fog.Variation + 1f, 0f) * bank.IfNone(() => extinction);
        return new FieldGraph {
            Time = (float)fog.Time, Controls = thickness.Map(static field => FieldControl.Of(static (ref effect_sky_fog held) => ref held.extinction, field)).ToSeq(),
        }.Lowered(record).Map(chain => (fog, chain, ColorKernels.Table(fog.Colors.Samples.AsSpan(), fog.Encoding.Transfer)));
    }

    private static unsafe PlannedOperation Veiled((FogLayer Fog, FieldChain Chain, Picture Colors) held)
        => PlannedOperation.Of(nameof(NativeMethods.effect_sky_plan), pins => Lit(Sky.Default with { Air = SkyAir.Earth with { Matter = [] }, Lights = [] },
            held.Fog.Camera with { ViewToWorld = held.Fog.Camera.ViewToWorld with { Translation = Vector3.Zero } }) with {
            fog_count = 1u,
            fogs = pins.Of(Some(MemoryMarshal.Read<effect_sky_fog>(held.Chain.Record.Span) with {
                fields = pins.Of(held.Chain.Bytes),
                paint = new imaging_density_transfer { extinction = -Vector3.One, absorbed = 1f, forward = held.Fog.Glow, lean = held.Fog.Forward },
            })),
        }, effect_sky_role.picture, [
                (effect_sky_role.depth, held.Fog.Depth), .. held.Colors.Cons(held.Chain.Pictures).Map(static (picture, number) => (effect_sky_role.cloud_textures + (uint)number, new PlannedSource(picture))),
            ]);
}

internal static class Starfields {
    private static readonly Vector2 s_down = new(1f, -1f);

    [Description("The stars before black, for a layer that adds its light")]
    internal static Fin<Work> Encode(StarfieldLayer field, PixelExtent extent)
        => DrawnEffect.Of(
            nameof(Planners.effect_star_field_plan), (effect_star_field_role.picture, effect_star_field_role.followed), BoundRecord.Of<effect_star_field>(bind => Record(field, extent, source => bind(source))),
            Followed(field, extent), DrawnEffect.Inks([.. field.StarColors.Samples, .. field.NebulaColors.Samples]), extent,
            static (effect_star_field drawn, nint _, effect_canvas canvas) => new effect_star_field_scene { field = drawn, canvas = canvas });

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
            glass = new imaging_lens_glass { vanes = (uint)telescope.Vanes, vane_width = (float)(telescope.VaneWidth.Meters.ToDouble() / aperture), vane_turn = (float)telescope.VaneAngle.Radians },
            radius = (float)(telescope.Airy / telescope.Resolution), scale = telescope.Resolution, dispersion = 1f, bands = 1e-3f * telescope.Bands, bandwidth = telescope.Bandwidth, samples = (uint)telescope.Samples, gamut = Gamut.StandardRgb.Parameters(),
        };
        return PlannedOperation.Of(nameof(Planners.imaging_diffraction_plan), _ => star, [imaging_diffraction_role.picture, imaging_diffraction_role.reach])
            .Run(tile, Some(XxHash128.HashToUInt128(MemoryMarshal.AsBytes<imaging_diffraction>([star]))), new KernelOutput.Picture(tile), new KernelOutput.Picture(rings, Channels: 1));
    }

    private static effect_star_field Record(StarfieldLayer field, PixelExtent extent, Func<Picture, shading_texture_table> bind) {
        Starfield sky = field.Settings;
        Option<KernelRun> opened = sky.Instrument.Map(Opened);
        float shutter = (float)sky.Shutter.TotalSeconds;
        effect_population_scatter population = Populations.Downward(
            field.Stars.Parameters(bind), Vector2.Transform(Center(sky, extent), Matrix3x2.CreateRotation((float)sky.Placement.Rotation.Radians)) * s_down);
        return new() {
            stars = population.elements, clusters = population.clusters, cluster = population.cluster,
            spread = new effect_star_spread {
                instrument = opened.Map(run => bind(run.Picture())).IfNone(default(shading_texture_table)), reach = opened.Map(run => bind(run.Picture(1))).IfNone(default(shading_texture_table)), instrument_radius = sky.Instrument.Map(held => (float)(held.Field / sky.View)).IfNone(0f),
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

    private static FieldGraph Followed(StarfieldLayer field, PixelExtent extent) {
        Starfield sky = field.Settings;
        PointScatter stars = field.Stars.Elements;
        FieldGraph places = field.Stars.Clusters.Fold(
            Populations.Followed(new FieldGraph { Time = (float)stars.Time }, stars, Field.Offset(static (ref effect_star_field held) => ref held.stars)),
            static (graph, clusters) => Populations.Followed(graph, clusters.Places, Field.Offset(static (ref effect_star_field held) => ref held.clusters)));
        Field gas = sky.Nebula.Drawn(stars.Seed.Use(3u), sky.Placement, extent);
        return places with {
            Controls = places.Controls
                + (Gas(sky) is 0f ? [] : Seq(FieldControl.Of(static (ref effect_star_field held) => ref held.gas_color, gas.Y),
                    Clouded(gas, new Vector2(1f - sky.NebulaDensity, 1f), sky.NebulaAlignment, sky.NebulaPower, field.NebulaMask, Gas(sky), static (ref effect_star_field held) => ref held.gas)))
                + (sky.Dust is 0f ? [] : Seq(Clouded(
                    sky.DustNoise.IfNone(sky.Nebula).Drawn(stars.Seed.Use(4u), sky.Placement, extent), sky.DustBand, sky.DustAlignment, 1f, field.DustMask, sky.Dust, static (ref effect_star_field held) => ref held.dust))),
        };

        FieldControl Clouded(Field noise, Vector2 band, float alignment, float power, Option<Picture> mask, float strength, FieldMember<effect_star_field, float> number) {
            Field level = Field.Above(noise.Y, (band.X + band.Y) / 2f, band.Y - band.X);
            float least = 1f - alignment * (1f - stars.Density.Least);
            Field gathered = stars.Density.Coverage.Filter(_ => stars.Density.IsVarying && alignment > 0f)
                .Map(body => level * Field.Pow(Field.Of(Some(body), scale: 1f - least, offset: least).X, power)).IfNone(level);
            return FieldControl.Of(number, mask.Map(plane => gathered * plane).IfNone(gathered).Through((0f, 0f), (1f, strength)));
        }
    }
}

internal static class Bolts {
    internal static PlannedOperation Stated(LightningBolt bolt)
        => PlannedOperation.Of(nameof(NativeMethods.effect_lightning_plan), pins => Parameters(bolt, pins), effect_lightning_role.picture, [(effect_lightning_role.scene, bolt.Scene), (effect_lightning_role.depth, bolt.Depth)]);

    internal static unsafe effect_lightning Parameters(LightningBolt bolt, PinnedMemory pins) {
        Lightning lightning = bolt.Settings;
        return new() {
            way = pins.Of<field_branch_station>(bolt.Places.Map(static (place, before) => new field_branch_station { position = place, parent = (uint)before }).ToArray()), way_count = (nuint)bolt.Places.Count,
            channel = lightning.Channel.Parameters(bends_seed: bolt.Seed.Parameters()), flash = lightning.Flash.Parameters(), gas = lightning.Gas.Parameters(working: Gamut.StandardRgb),
            light = float.Exp2(lightning.Radiance), glow = lightning.Glow.Map(float.Exp2).IfNone(0f), air = (float)lightning.Air.Meters, brightening = lightning.SceneFlash,
            seconds = (float)bolt.Elapsed, shutter = (float)lightning.Shutter.TotalSeconds, view = bolt.Camera.Metric(),
        };
    }
}
