using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MassSubject(GeometryBase Source) {
    [Range(0d, double.MaxValue)]
    public double Density { get; init; } = 1d;

    public Seq<Transform> Placements { get; init; }

    public Option<SubDToBrepOptions> Limit { get; init; }
}

public sealed record MassReport<T>(Seq<Seq<T>> Parts, Option<T> Total) : IDisposable where T : class, IDisposable {
    public void Dispose() => (Parts.Flatten() + Total.ToSeq()).Iter(static part => part.Dispose());
}

public sealed record MassProperties<T> where T : class, IDisposable {
    internal MassProperties(Func<MassProperties<T>, Tolerances, GeometryBase, int, IO<T>> compute, Func<IEnumerable<T>, IEnumerable<double>, T> weighted, Option<Func<T, Transform, bool>> moved)
        => (_compute, _weighted, _moved) = (compute, weighted, moved);

    private readonly Func<MassProperties<T>, Tolerances, GeometryBase, int, IO<T>> _compute;
    private readonly Func<IEnumerable<T>, IEnumerable<double>, T> _weighted;
    private readonly Option<Func<T, Transform, bool>> _moved;

    public bool FirstMoments { get; init; } = true;

    public bool SecondMoments { get; init; }

    public bool ProductMoments { get; init; }

    // --- [RUN]

    public IO<MassReport<T>> Run(Conditions conditions, Seq<MassSubject> subjects)
        => (from accepted in IO.lift(Products.Each(subjects, static (subject, index) =>
                Fault.Unless(subject.Density is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, subject.Density, index)
                    .Bind(_ => Fault.Unless(subject.Placements.ForAll(static placement => placement.IsValid), RhinoReason.Invalid, subject.Placements, index))))
            from parts in Products.Transfer(subjects.Map((subject, index) => Products.OnGeometry([subject.Source], Placed(conditions.Tolerances, subject, index))))
            from measured in Products.Acquired(IO.pure(parts.Flatten().Strict()))
            let weights = subjects.Zip(parts).Bind(static row => row.Second.Map(_ => row.First.Density)).Strict()
            from total in weights.Exists(static weight => weight > 0d)
                ? Products.Of(() => _weighted(measured, weights)).Map(static summed => Some(summed))
                : IO.pure(Option<T>.None)
            select new MassReport<T>(parts, total)).BracketFail();

    private IO<Seq<T>> Placed(Tolerances tolerances, MassSubject subject, int index) {
        IO<GeometryBase> sourced = subject.Source switch {
            BrepFace face => Products.Acquired(Products.Of<GeometryBase>(() => face.DuplicateFace(duplicateMeshes: false))),
            Extrusion extrusion => Products.Acquired(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false))),
            Surface surface => Products.Acquired(Products.Of<GeometryBase>(surface.ToBrep)),
            SubD subd => subject.Limit.Match(Some: options => Products.Acquired(Products.Of<GeometryBase>(() => subd.ToBrep(options))), None: () => IO.pure<GeometryBase>(subd)),
            var geometry => IO.pure(geometry),
        };
        Seq<(Transform Placement, bool Affine)> instances = subject.Placements.Map(xform => (xform, _moved.IsSome && xform.IsAffine && xform.Determinant != 0d)).Strict();
        return sourced.Bind(source => instances switch {
            [] => _compute(this, tolerances, source, index).Map(static part => Seq(part)),
            _ => (from original in _moved.Filter(_ => instances.Exists(static row => row.Affine))
                      .Traverse(move => Products.Acquired(_compute(this, tolerances, source, index)).Map(part => (Part: part, Move: move))).As()
                  from parts in Products.Transfer(instances.Map(row => original.Filter(_ => row.Affine).Match(
                      Some: value => Moved(value.Part, value.Move, row.Placement),
                      None: () => Recomputed(tolerances, source, row.Placement, index))))
                  select parts),
        }).Bracket();
    }

    private IO<T> Moved(T computed, Func<T, Transform, bool> move, Transform xform)
        => (from copy in Products.Acquired(Products.Of(() => _weighted([computed], [1d])))
            from moved in IO.lift(() => Fault.Unless(xform.IsIdentity || move(copy, xform), RhinoReason.Declined, xform))
            select copy).BracketFail();

    private IO<T> Recomputed(Tolerances tolerances, GeometryBase source, Transform xform, int index)
        => Products.Acquired(EditStage.Geometry<GeometryBase>().Apply(source, [Step.Transformed<GeometryBase>(xform)]))
            .Bind(placed => _compute(this, tolerances, placed, index))
            .Bracket();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MassProperties {
    public static MassProperties<LengthMassProperties> Length { get; } = new(
        static (mass, _, geometry, index) => geometry switch {
            Curve curve => Products.Of(() => LengthMassProperties.Compute(curve, length: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            _ => IO.fail<LengthMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        },
        LengthMassProperties.WeightedSum,
        None);

    public static MassProperties<AreaMassProperties> Area { get; } = new(
        static (mass, tolerances, geometry, index) => geometry switch {
            Brep brep => Products.Of(() => AreaMassProperties.Compute(brep, area: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Products.Of(() => AreaMassProperties.Compute(mesh, area: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            SubD subd => Products.Of(() => AreaMassProperties.Compute([subd], area: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            Hatch hatch => Products.Of(() => AreaMassProperties.Compute(hatch)),
            Curve curve => Products.Of(() => AreaMassProperties.Compute(curve, tolerances.Absolute)),
            _ => IO.fail<AreaMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        },
        AreaMassProperties.WeightedSum,
        None);

    public static MassProperties<VolumeMassProperties> Volume { get; } = new(
        static (mass, tolerances, geometry, index) => geometry switch {
            Brep brep => Products.Of(() => VolumeMassProperties.Compute(brep, volume: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Products.Of(() => VolumeMassProperties.Compute(mesh, volume: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            SubD subd => Products.Of(() => VolumeMassProperties.Compute([subd], volume: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            _ => IO.fail<VolumeMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        },
        VolumeMassProperties.WeightedSum,
        Some<Func<VolumeMassProperties, Transform, bool>>(static (part, xform) => part.Transform(xform)));
}
