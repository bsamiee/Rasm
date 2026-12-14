using System.Collections.Generic;
using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MassSource {
    public sealed record Shape(GeometryBase Geometry) : MassSource;
    public sealed record Limit(SubD Subdivision, SubDToBrepOptions Options) : MassSource;
}

public sealed record MassSubject {
    private MassSubject(MassSource source, double density, Seq<Transform> placements) => (Source, Density, Placements) = (source, density, placements);

    public MassSource Source { get; }

    public double Density { get; }

    public Seq<Transform> Placements { get; }

    public static Fin<MassSubject> Validated(MassSource source, double density, Seq<Transform> placements)
        => Fault.Unless(double.IsFinite(density) && density >= 0d, RhinoReason.OutOfRange, density).Map(_ => new MassSubject(source, density, placements));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Measurements {
    public static IO<(Seq<Seq<AreaMassProperties>> Parts, AreaMassProperties Total)> Area(Tolerances tolerances, Seq<MassSubject> subjects, bool firstMoments, bool secondMoments, bool productMoments)
        => new Measure<AreaMassProperties>((geometry, index) => geometry switch {
            Brep brep => Products.Of(() => AreaMassProperties.Compute(brep, area: true, firstMoments, secondMoments, productMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Products.Of(() => AreaMassProperties.Compute(mesh, area: true, firstMoments, secondMoments, productMoments)),
            Hatch hatch => Products.Of(() => AreaMassProperties.Compute(hatch)),
            Curve curve => Products.Of(() => AreaMassProperties.Compute(curve, tolerances.Absolute)),
            _ => IO.fail<AreaMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        }, AreaMassProperties.WeightedSum, None).Of(subjects);

    public static IO<(Seq<Seq<VolumeMassProperties>> Parts, VolumeMassProperties Total)> Volume(Tolerances tolerances, Seq<MassSubject> subjects, bool firstMoments, bool secondMoments, bool productMoments)
        => new Measure<VolumeMassProperties>((geometry, index) => geometry switch {
            Brep brep => Products.Of(() => VolumeMassProperties.Compute(brep, volume: true, firstMoments, secondMoments, productMoments, tolerances.Relative, tolerances.Absolute)),
            Mesh mesh => Products.Of(() => VolumeMassProperties.Compute(mesh, volume: true, firstMoments, secondMoments, productMoments)),
            _ => IO.fail<VolumeMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)),
        }, VolumeMassProperties.WeightedSum,
            Some(fun(static (VolumeMassProperties part, Transform xform) => Fault.Unless(part.Transform(xform), RhinoReason.Declined, xform).Map(_ => part)))).Of(subjects);

    public static IO<(Seq<Seq<LengthMassProperties>> Parts, LengthMassProperties Total)> Length(Seq<MassSubject> subjects, bool firstMoments, bool secondMoments, bool productMoments)
        => new Measure<LengthMassProperties>((geometry, index) => geometry is Curve curve
            ? Products.Of(() => LengthMassProperties.Compute(curve, length: true, firstMoments, secondMoments, productMoments))
            : IO.fail<LengthMassProperties>(Fault.Of(RhinoReason.Mismatched, geometry.ObjectType, index)), LengthMassProperties.WeightedSum, None).Of(subjects);

    private sealed record Measure<T>(
        Func<GeometryBase, int, IO<T>> Compute,
        Func<IEnumerable<T>, IEnumerable<double>, T> Weighted,
        Option<Func<T, Transform, Fin<T>>> Moved) where T : class, IDisposable {
        public IO<(Seq<Seq<T>> Parts, T Total)> Of(Seq<MassSubject> subjects)
            => (from parts in Products.Transfer(subjects.Map(Placed))
                let measured = parts.Flatten().Strict()
                from held in Products.Acquired(IO.pure(measured))
                from total in Products.Of(() => Weighted(measured, from row in subjects.Zip(parts) from _ in row.Second select row.First.Density))
                select (parts, total)).BracketFail();

        private IO<Seq<T>> Placed(MassSubject subject, int index)
            => subject.Source.Switch(
                shape: static shape => shape.Geometry switch {
                    BrepFace face => use(Products.Of<GeometryBase>(() => face.DuplicateFace(duplicateMeshes: false))),
                    Extrusion extrusion => use(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false))),
                    Surface surface => use(Products.Of<GeometryBase>(surface.ToBrep)),
                    var geometry => IO.pure(geometry),
                },
                limit: static limit => use(Products.Of<GeometryBase>(() => limit.Subdivision.ToBrep(limit.Options))))
               .Bind(source => Placed(source, subject.Placements, index))
               .Bracket();

        private IO<Seq<T>> Placed(GeometryBase source, Seq<Transform> placements, int index)
            => placements.IsEmpty
                ? Compute(source, index).Map(static part => Seq(part))
                : Moved.Filter(_ => placements.Exists(Similar)).Match(
                        Some: move => from computed in use(Compute(source, index))
                                      select fun((Transform xform) => Similar(xform)
                                          ? MovedCopy(computed, move, xform)
                                          : Recomputed(source, xform, index)),
                        None: () => IO.pure(fun((Transform xform) => Recomputed(source, xform, index))))
                    .Bind(place => Products.Transfer(placements.Map(place)));

        private IO<T> MovedCopy(T computed, Func<T, Transform, Fin<T>> move, Transform xform)
            => Products.Acquired(Products.Of(() => Weighted([computed], [1d]))).Bind(copy => IO.lift(move(copy, xform))).BracketFail();

        private IO<T> Recomputed(GeometryBase source, Transform xform, int index)
            => use(Edits.Transformed(source, xform)).Bind(placed => Compute(placed, index)).Bracket();

        private static bool Similar(Transform xform) => xform.SimilarityType is not TransformSimilarityType.NotSimilarity;
    }
}
