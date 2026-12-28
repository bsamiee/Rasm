using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reliefs {
    private const float Unlimited = 1e6f;

    // --- [MEASURES]

    internal static Fin<PixelExtent> Halved(PixelExtent source, int halvings)
        => Fault.Unless(halvings >= 0 && halvings <= int.Log2(int.Max(source.Width, source.Height)), ImagingReason.Range, (source, halvings))
            .Bind(_ => PixelExtent.Validated(int.Max(source.Width >> halvings, 1), int.Max(source.Height >> halvings, 1)));

    internal static Fin<PlannedOperation> Stated(ImageFilter.ReliefMap relief, Picture input) {
        imaging_relief_role source = relief.Source is ReliefSource.Normals ? imaging_relief_role.normals : imaging_relief_role.heights;
        imaging_relief asked = Asked(relief.Grid, relief.Source is ReliefSource.Heights heights ? heights.Channel : 0, relief.Source is ReliefSource.Heights && Complete(input)) with {
            relaxation = relief.Source is ReliefSource.Normals normals ? new Relief_relaxation { relaxation = normals.Relaxation, passes = (uint)normals.Passes } : default,
        };
        return relief.Measure switch {
            ReliefMeasure.Heights => Measured(imaging_relief_role.heights, asked),
            ReliefMeasure.Normals { Halvings: 0 } => Measured(imaging_relief_role.normals, asked, Framed(relief.Mesh)),
            ReliefMeasure.Normals => Measured(imaging_relief_role.normal_levels, asked, Framed(relief.Mesh)),
            ReliefMeasure.Variance => Measured(imaging_relief_role.spread_levels, asked, Framed(relief.Mesh)),
            ReliefMeasure.Sky sky => Measured(imaging_relief_role.sky, asked with {
                sky_view = new Relief_sky_view { radius = (float)sky.Radius.Meters, slices = (uint)sky.Directions.IfNone(0), steps = (uint)sky.Steps.IfNone(0) },
            }),
            ReliefMeasure.Curvature curvature => Measured(imaging_relief_role.curvature, asked with { curvature = new Relief_curvature { radius = (float)curvature.Radius.Meters } }),
            ReliefMeasure.Downhill way => Measured(imaging_relief_role.flow, asked with { downslope = Downslope(way) }),
            ReliefMeasure.Carried carried => Carried(carried),
            ReliefMeasure.Distance distance => PlannedOperation.Of(nameof(Planners.imaging_distance_plan), new imaging_distance_transform {
                threshold = distance.Level, first = 1u << (int)asked.channel, second = 1u << (int)asked.channel, complement = 1, across = asked.domain.across, down = asked.domain.down,
                texel_size = asked.domain.texel_size, antialiased = 1, continuations = Rows(relief.Mesh),
            }, imaging_distance_role.field, [
                (imaging_distance_role.mask, input), (imaging_distance_role.positions, relief.Mesh.Map(static mesh => mesh.Positions)), (imaging_distance_role.charts, relief.Mesh.Map(static mesh => mesh.Charts)),
                .. Continued(relief.Mesh, imaging_distance_role.continuations),
            ]),
        };

        Fin<PlannedOperation> Measured(imaging_relief_role role, imaging_relief stated, Seq<(imaging_relief_role Role, PlannedSource Source)> beside = default)
            => Fault.Unless(role != source, ImagingReason.Unsupported, relief.Measure)
                .Map(_ => PlannedOperation.Of(nameof(Planners.imaging_relief_plan), stated, role, [(source, input), .. beside]));

        Fin<PlannedOperation> Carried(ReliefMeasure.Carried carried) {
            uint place = carried.Extreme.IsSome ? 1u : 0u;
            return Measured((imaging_relief_role)((uint)imaging_relief_role.carried + place), asked with {
                downslope = Downslope(carried.Way),
                transport = new Relief_transport {
                    angle = (float)carried.Turn.Radians, distance = (float)carried.Distance.Meters, decay = carried.Decay.Map(static held => (float)held.Meters).IfNone(Unlimited),
                    steps = (uint)carried.Steps, channel = (uint)carried.Extreme.Map(static held => held.Channel).IfNone(0),
                    carried = carried.Extreme.Map(static held => held.Highest ? Transport_code.highest : Transport_code.lowest).IfNone(Transport_code.average),
                },
            }, [
                .. carried.Extreme.ToSeq().Map(static held => (imaging_relief_role.planes, new PlannedSource(held.Rank))),
                ((imaging_relief_role)((uint)imaging_relief_role.planes + place), carried.Load), (imaging_relief_role.flow, carried.Flow), (imaging_relief_role.controls, carried.Paths),
            ]);
        }

        static Relief_downslope Downslope(ReliefMeasure.Downhill way) => new() { drift = way.Surface, radius = (float)way.Radius.Meters, steepness = way.Steepness };

        static Seq<(imaging_relief_role Role, PlannedSource Source)> Framed(Option<ReliefMesh> mesh) => [
            (imaging_relief_role.mesh_positions, mesh.Map(static held => held.Positions)), (imaging_relief_role.mesh_charts, mesh.Map(static held => held.Charts)),
            (imaging_relief_role.mesh_normals, mesh.Bind(static held => held.Axes).Map(static axes => axes.Normals)), (imaging_relief_role.mesh_tangents, mesh.Bind(static held => held.Axes).Map(static axes => axes.Tangents)),
        ];
    }

    private static imaging_relief Asked(ReliefGrid grid, int channel, bool complete) => new() { domain = Domain(grid), channel = (uint)channel, complete = complete.Flag };

    private static bool Complete(Picture heights)
        => heights switch {
            Picture.Image { Source: PixelSource.Frame { Data.Complete: var complete } } => complete,
            Picture.Retained { Input: var input } => Complete(input),
            _ => false,
        };

    private static Relief_domain Domain(ReliefGrid grid)
        => new() { texel_size = new Vector2((float)grid.Width.Meters, (float)grid.Height.Meters), across = grid.Across, down = grid.Down };

    [Description("One of the smaller copies of a map, which the library makes together")]
    internal static Work Leveled(Picture input, ImageFilter.ReliefMap relief)
        => Work.Transform(input, (Input: input, Relief: relief), static (scope, held, source, destination) =>
            (from size in IO.lift(source.Dimensions)
             from operation in IO.lift(Stated(held.Relief, held.Input))
             from made in scope.Record(operation, size)
             from level in use(IO.lift(() => made.Find(operation.Written[0]).Bind(static resource => resource.As<IMTLTexture>())
                 .Bind(levels => Optional(levels.CreateTextureView(levels.PixelFormat, MTLTextureType.k2D, new NSRange(held.Relief.Measure.Halved, 1), new NSRange(0, 1))))
                 .ToFin(Fault.Of(MetalReason.Refused, (nameof(imaging_relief), held.Relief.Measure.Halved)))))
             from image in scope.Wrap(level)
             from copied in scope.Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), destination, [image])
             select copied).Bracket(), static (held, source) => Halved(source, held.Relief.Measure.Halved));

    // --- [CHARTS]

    internal static PlannedOperation Stated(ImageFilter.Padded padded, Picture input) {
        return PlannedOperation.Of(nameof(Planners.imaging_padding_plan), new imaging_padding {
            channel = 3u, reach = (uint)padded.Reach, continuations = Rows(padded.Mesh), beyond = padded.Tile.Map(static tile => tile.Corner).IfNone(Vector2.Zero), lanes = padded.Role.Map(Turned).IfNone([]),
        }, imaging_padding_role.padded, [
            (imaging_padding_role.mask, padded.Mesh.Positions), (imaging_padding_role.planes, input), .. Continued(padded.Mesh, imaging_padding_role.continuations),
            (imaging_padding_role.far_mask, padded.Tile.Map(static tile => tile.Positions)), (imaging_padding_role.far_planes, padded.Tile.Map(static tile => tile.Painted)),
        ]);

        static imaging_carried_lane[] Turned(PlaneRole role)
            => role == PlaneRole.Normal ? Vector(imaging_turn.vector_up)
                : role == PlaneRole.Motion ? Vector(imaging_turn.vector_down)
                : role == PlaneRole.ObjectId || role == PlaneRole.MaterialId ? [.. Enumerable.Repeat(new imaging_carried_lane { turn = imaging_turn.name }, 4)]
                : [];

        static imaging_carried_lane[] Vector(imaging_turn turn) => [.. Enumerable.Repeat(new imaging_carried_lane { turn = turn, lanes = new[] { 0u, 1u }, scale = 1f }, 2)];
    }

    private static uint Rows(Option<ReliefMesh> mesh) => (uint)mesh.Bind(static held => held.Continuations).Map(static rows => rows.Count).IfNone(0);

    private static Seq<(TRole Role, PlannedSource Source)> Continued<TRole>(Option<ReliefMesh> mesh, TRole role)
        => mesh.Bind(static held => held.Continuations).ToSeq().Map(rows => (role, new PlannedSource(rows)));

    // --- [RUNS]

    internal static KernelRun Searched(
        Picture values, PixelExtent extent, RegionSearch search, int capacity, Option<KernelRun> found, Seq<imaging_region_role> written, params Seq<KernelOutput> outputs) {
        imaging_region_search asked = new() {
            domain = Domain(search.Grid), stock = search.Stock, continuations = Rows(search.Mesh),
            rule = new Region_rule {
                low = search.Rule.Levels.Low, high = search.Rule.Levels.High, step = search.Rule.Step, channel = (uint)search.Rule.Channel, diagonal = search.Rule.Diagonal.Flag, capacity = (uint)capacity,
            },
        };
        return PlannedOperation.Of(nameof(Planners.imaging_regions_plan), _ => asked, written, [
            (imaging_region_role.values, values), (imaging_region_role.elements, search.Elements), (imaging_region_role.positions, search.Mesh.Map(static mesh => mesh.Positions)),
            (imaging_region_role.charts, search.Mesh.Map(static mesh => mesh.Charts)), .. Continued(search.Mesh, imaging_region_role.continuations),
            .. found.ToSeq().Bind(static run => Seq((imaging_region_role.numbers, new PlannedSource(run.Values())), (imaging_region_role.regions, new PlannedSource(run.Rows(1))))),
        ]).Run(extent, Some(Version(asked)), outputs);
    }

    internal static KernelRun Eroded(Picture heights, PixelExtent extent, Erosion erosion, Seq<imaging_erosion_role> written) {
        imaging_relief leveled = Asked(erosion.Grid, erosion.Channel, Complete(heights));
        imaging_erosion asked = new() { domain = leveled.domain, process = erosion.Process, continuations = Rows(erosion.Mesh) };
        return PlannedOperation.Of(nameof(Planners.imaging_erosion_plan), _ => asked, written, [
            (imaging_erosion_role.levels, PlannedOperation.Of(nameof(Planners.imaging_relief_plan), leveled, imaging_relief_role.levels, [(imaging_relief_role.heights, heights)])
                .Run(extent, Some(Version(leveled)), new KernelOutput.Picture(Channels: 1)).Values()),
            (imaging_erosion_role.sky, erosion.Sky), (imaging_erosion_role.supply, erosion.Supply), (imaging_erosion_role.facing, erosion.Facing), (imaging_erosion_role.hardness, erosion.Hardness),
            (imaging_erosion_role.pores, erosion.Pores), (imaging_erosion_role.damp, erosion.Damp), (imaging_erosion_role.bed, erosion.Color), (imaging_erosion_role.sources, erosion.Sources),
            (imaging_erosion_role.loose, erosion.Loose.Map(static loose => loose.Depth)), (imaging_erosion_role.grains, erosion.Loose.Bind(static loose => loose.Color)),
            (imaging_erosion_role.positions, erosion.Mesh.Map(static mesh => mesh.Positions)), (imaging_erosion_role.charts, erosion.Mesh.Map(static mesh => mesh.Charts)), .. Continued(erosion.Mesh, imaging_erosion_role.continuations),
        ]).Run(extent, Some(Version(asked)), written.Map(KernelOutput (role) => role is imaging_erosion_role.ground ? new KernelOutput.Picture(extent) : new KernelOutput.Picture(Channels: 1)).Strict());
    }

    private static UInt128 Version<T>(T asked) where T : unmanaged => XxHash128.HashToUInt128(MemoryMarshal.AsBytes<T>([asked]));
}
