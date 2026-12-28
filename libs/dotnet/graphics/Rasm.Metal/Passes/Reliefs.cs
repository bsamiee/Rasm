using System.ComponentModel;
using System.Numerics;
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

    internal static Fin<PixelExtent> Halved(PixelExtent source, int halvings)
        => Fault.Unless(halvings >= 0 && halvings <= int.Log2(int.Max(source.Width, source.Height)), ImagingReason.Range, (source, halvings))
            .Bind(_ => PixelExtent.Validated(int.Max(source.Width >> halvings, 1), int.Max(source.Height >> halvings, 1)));

    internal static Fin<PlannedOperation> Stated(ImageFilter.ReliefMap relief, Picture input) {
        (imaging_relief_role role, imaging_relief asked, Seq<(imaging_relief_role Role, Option<Picture> Picture)> beside) = Asked(relief);
        imaging_relief_role source = relief.Source is ReliefSource.Normals ? imaging_relief_role.normals : imaging_relief_role.heights;
        return Fault.Unless(role != source, ImagingReason.Unsupported, relief.Measure)
            .Map(_ => PlannedOperation.Of(nameof(Planners.imaging_relief_plan), asked, role, [(source, input), .. beside.Map(static row => (row.Role, new PlannedSource(row.Picture)))]));
    }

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

    // --- [RECORDS]

    private static (imaging_relief_role Role, imaging_relief Asked, Seq<(imaging_relief_role Role, Option<Picture> Picture)> Beside) Asked(ImageFilter.ReliefMap relief) {
        Seq<(imaging_relief_role Role, Option<Picture> Picture)> mesh = relief.Mesh.ToSeq().Bind(static held => Seq<(imaging_relief_role Role, Option<Picture> Picture)>(
            (imaging_relief_role.mesh_positions, held.Positions), (imaging_relief_role.mesh_charts, held.Charts),
            (imaging_relief_role.mesh_normals, held.Normals), (imaging_relief_role.mesh_tangents, held.Tangents)));
        imaging_relief asked = new() {
            domain = new Relief_domain {
                texel_size = new Vector2((float)relief.Grid.Width.Meters, (float)relief.Grid.Height.Meters), across = relief.Grid.Across, down = relief.Grid.Down,
            },
            relaxation = relief.Source is ReliefSource.Normals normals ? new Relief_relaxation { relaxation = normals.Relaxation, passes = (uint)normals.Passes } : default,
            channel = relief.Source is ReliefSource.Heights heights ? (uint)heights.Channel : 0u,
        };
        return relief.Measure switch {
            ReliefMeasure.Heights => (imaging_relief_role.heights, asked, []),
            ReliefMeasure.Normals { Halvings: 0 } => (imaging_relief_role.normals, asked, mesh),
            ReliefMeasure.Normals => (imaging_relief_role.normal_levels, asked, mesh),
            ReliefMeasure.Variance => (imaging_relief_role.spread_levels, asked, mesh),
            ReliefMeasure.Sky sky => (imaging_relief_role.sky, asked with {
                sky_view = new Relief_sky_view { radius = (float)sky.Radius.Meters, slices = (uint)sky.Directions.IfNone(0), steps = (uint)sky.Steps.IfNone(0) },
            }, []),
            ReliefMeasure.Curvature curvature => (imaging_relief_role.curvature, asked with { curvature = new Relief_curvature { radius = (float)curvature.Radius.Meters } }, []),
            ReliefMeasure.Downhill way => (imaging_relief_role.flow, asked with { downslope = Downslope(way) }, []),
            ReliefMeasure.Carried carried => Moved(carried, asked),
        };
    }

    private static Relief_downslope Downslope(ReliefMeasure.Downhill way) => new() { drift = way.Surface, radius = (float)way.Radius.Meters, steepness = way.Steepness };

    private static (imaging_relief_role Role, imaging_relief Asked, Seq<(imaging_relief_role Role, Option<Picture> Picture)> Beside) Moved(ReliefMeasure.Carried carried, imaging_relief asked) {
        uint place = carried.Extreme.IsSome ? 1u : 0u;
        return ((imaging_relief_role)((uint)imaging_relief_role.carried + place), asked with {
            downslope = Downslope(carried.Way),
            transport = new Relief_transport {
                angle = (float)carried.Turn.Radians, distance = (float)carried.Distance.Meters, decay = carried.Decay.Map(static held => (float)held.Meters).IfNone(Unlimited),
                steps = (uint)carried.Steps, channel = (uint)carried.Extreme.Map(static held => held.Channel).IfNone(0),
                carried = carried.Extreme.Map(static held => held.Highest ? Transport_code.highest : Transport_code.lowest).IfNone(Transport_code.average),
            },
        }, [
            .. carried.Extreme.ToSeq().Map(static held => (imaging_relief_role.planes, Some(held.Rank))),
            ((imaging_relief_role)((uint)imaging_relief_role.planes + place), carried.Load), (imaging_relief_role.flow, carried.Flow), (imaging_relief_role.controls, carried.Paths),
        ]);
    }
}
