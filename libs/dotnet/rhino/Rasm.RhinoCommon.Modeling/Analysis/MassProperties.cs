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
    internal MassProperties(Func<MassProperties<T>, Tolerances, GeometryBase, int, IO<T>> compute, Func<IEnumerable<T>, IEnumerable<double>, T> weighted,
        Option<Func<T, Transform, bool>> moved) => (_compute, _weighted, _moved) = (compute, weighted, moved);

    private readonly Func<MassProperties<T>, Tolerances, GeometryBase, int, IO<T>> _compute;
    private readonly Func<IEnumerable<T>, IEnumerable<double>, T> _weighted;
    private readonly Option<Func<T, Transform, bool>> _moved;

    public bool FirstMoments { get; init; } = true;

    public bool SecondMoments { get; init; }

    public bool ProductMoments { get; init; }

    // --- [RUN]

    public IO<Seq<TResult>> Measure<TResult>(Conditions conditions, Seq<GeometryBase> sources, Func<T, TResult> read)
        => Calls.OnGeometry(sources, Calls.Each(sources.Map((source, index) =>
            (from geometry in Prepared(source, None)
             from measured in Scopes.Acquired(_compute(this, conditions.Tolerances, geometry, index))
             select read(measured)).Bracket())));

    public IO<MassReport<T>> Run(Conditions conditions, Seq<MassSubject> subjects)
        => (from accepted in IO.lift(Calls.Each(subjects, static (subject, index) =>
                Fault.Unless(subject.Density is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, subject.Density, index)
                    .Bind(_ => Fault.Unless(subject.Placements.ForAll(static placement => placement.IsValid), RhinoReason.Invalid, subject.Placements, index))))
            from parts in Scopes.Transfer(subjects.Map((subject, index) => Calls.OnGeometry([subject.Source], Placed(conditions.Tolerances, subject, index))))
            from measured in Scopes.Acquired(IO.pure(parts.Flatten().Strict()))
            let weights = subjects.Zip(parts).Bind(static row => row.Second.Map(_ => row.First.Density)).Strict()
            from total in weights.Exists(static weight => weight > 0d)
                ? Calls.Of(() => _weighted(measured, weights)).Map(static summed => Some(summed))
                : IO.pure(Option<T>.None)
            select new MassReport<T>(parts, total)).BracketFail();

    private IO<Seq<T>> Placed(Tolerances tolerances, MassSubject subject, int index)
        => (from source in Prepared(subject.Source, subject.Limit)
            let instances = subject.Placements.Map(xform => (Placement: xform, ReusesMass: _moved.IsSome && xform.IsAffine && xform.TryGetInverse(out _))).Strict()
            from original in _moved.Filter(_ => instances.Exists(static row => row.ReusesMass))
                .Traverse(move => Scopes.Acquired(_compute(this, tolerances, source, index)).Map(part => (Part: part, Move: move))).As()
            from parts in instances.IsEmpty
                ? _compute(this, tolerances, source, index).Map(static part => Seq(part))
                : Scopes.Transfer(instances.Map(row => original.Filter(_ => row.ReusesMass).Match(
                    Some: held => Scopes.Transfer(Calls.Of(() => _weighted([held.Part], [1d])), copy =>
                        IO.lift(() => Fault.Unless(row.Placement.IsIdentity || held.Move(copy, row.Placement), RhinoReason.Declined, row.Placement).Map(_ => copy))),
                    None: () => Scopes.Acquired(EditStage.Geometry<GeometryBase>().Apply(source, [Step.Transformed<GeometryBase>(row.Placement)]))
                        .Bind(placed => _compute(this, tolerances, placed, index)).Bracket())))
            select parts).Bracket();

    private static IO<GeometryBase> Prepared(GeometryBase source, Option<SubDToBrepOptions> limit)
        => source switch {
            BrepFace face => Scopes.Acquired(Calls.Of<GeometryBase>(() => face.DuplicateFace(duplicateMeshes: false))),
            Extrusion extrusion => Scopes.Acquired(Calls.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false))),
            Surface surface => Scopes.Acquired(Calls.Of<GeometryBase>(surface.ToBrep)),
            SubD subd => limit.Match(Some: options => Scopes.Acquired(Calls.Of<GeometryBase>(() => subd.ToBrep(options))), None: () => IO.pure<GeometryBase>(subd)),
            var geometry => IO.pure(geometry),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MassProperties {
    public static MassProperties<LengthMassProperties> Length { get; } = new(
        static (mass, _, geometry, index) => geometry switch {
            Curve curve => Calls.Of(() => LengthMassProperties.Compute(curve, length: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            _ => IO.fail<LengthMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        },
        LengthMassProperties.WeightedSum,
        None);

    public static MassProperties<AreaMassProperties> Area { get; } = new(
        static (mass, tolerances, geometry, index) => geometry switch {
            Brep brep => Calls.Of(() => AreaMassProperties.Compute(brep, area: true,
                mass.FirstMoments, mass.SecondMoments, mass.ProductMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Calls.Of(() => AreaMassProperties.Compute(mesh, area: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            SubD subd => Calls.Of(() => AreaMassProperties.Compute([subd], area: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            Hatch hatch => Calls.Of(() => AreaMassProperties.Compute(hatch)),
            Curve curve => Calls.Of(() => AreaMassProperties.Compute(curve, tolerances.Absolute)),
            _ => IO.fail<AreaMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        },
        AreaMassProperties.WeightedSum,
        None);

    public static MassProperties<VolumeMassProperties> Volume { get; } = new(
        static (mass, tolerances, geometry, index) => geometry switch {
            Brep brep => Calls.Of(() => VolumeMassProperties.Compute(brep, volume: true,
                mass.FirstMoments, mass.SecondMoments, mass.ProductMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Calls.Of(() => VolumeMassProperties.Compute(mesh, volume: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            SubD subd => Calls.Of(() => VolumeMassProperties.Compute([subd], volume: true, mass.FirstMoments, mass.SecondMoments, mass.ProductMoments)),
            _ => IO.fail<VolumeMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        },
        VolumeMassProperties.WeightedSum,
        Some<Func<VolumeMassProperties, Transform, bool>>(static (part, xform) => part.Transform(xform)));
}
