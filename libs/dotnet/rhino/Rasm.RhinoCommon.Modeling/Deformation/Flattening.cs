using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FlatteningSubject(GeometryBase Source) {
    public Seq<GeometryBase> Marks { get; init; }
}

public sealed record FlatShapes(params Seq<GeometryBase> Values) : Shapes<GeometryBase>(Values) {
    public Seq<(GeometryBase Mark, Option<int> Source)> Marks { get; init; }

    public Option<(Mesh Flat, Mesh Source)> Meshes { get; init; }

    public Seq<Option<double>> Strain
        => toSeq(Findings.OfType<Finding.Strain>()).Bind(static strain => strain.Lengths).Map(static pair => pair.Source.Length switch {
            > 0d and var length => Some(pair.Flat.Length / length - 1d),
            _ => None,
        }).Strict();

    public override Seq<GeometryBase> Geometry
        => [.. Values, .. Marks.Map(static mark => mark.Mark), .. Meshes.ToSeq().Bind(static meshes => Seq<GeometryBase>(meshes.Flat, meshes.Source))];
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SquishSprings {
    public sealed record Preset(SquishDeformation Deformation, bool PreserveBoundary) : SquishSprings;

    public sealed record Biased([property: Range(0d, 1d)] double Boundary, [property: Range(-1d, 1d)] double Deformation) : SquishSprings;

    public sealed record Constants(double BoundaryStretch, double BoundaryCompress, double InteriorStretch, double InteriorCompress) : SquishSprings;

    internal Action<SquishParameters> Applied
        => this switch {
            Preset { Deformation: var deformation, PreserveBoundary: var boundary } => held => held.SetDeformation(deformation, boundary,
                held.BoundaryStretchConstant, held.BoundaryCompressConstant, held.InteriorStretchConstant, held.InteriorCompressConstant),
            Biased { Boundary: var boundary, Deformation: var deformation } => held => held.SetSpringConstants(boundary, deformation),
            Constants constants => held => (held.BoundaryStretchConstant, held.BoundaryCompressConstant, held.InteriorStretchConstant, held.InteriorCompressConstant) =
                (constants.BoundaryStretch, constants.BoundaryCompress, constants.InteriorStretch, constants.InteriorCompress),
        };
}

public sealed record Squishing {
    public Option<SquishFlatteningAlgorithm> Algorithm { get; init; }

    public Option<bool> PreserveTopology { get; init; }

    public Option<bool> SaveMapping { get; init; }

    public Option<double> AbsoluteLimit { get; init; }

    public Option<SquishSprings> Springs { get; init; }

    internal IO<SquishParameters> Parameters
        => from parameters in Products.Acquired(IO.lift(static () => SquishParameters.Default))
           from applied in IO.lift(() => Seq(
                   Algorithm.Map<Action<SquishParameters>>(static value => held => held.Algorithm = value),
                   PreserveTopology.Map<Action<SquishParameters>>(static value => held => held.PreserveTopology = value),
                   SaveMapping.Map<Action<SquishParameters>>(static value => held => held.SaveMapping = value),
                   AbsoluteLimit.Map<Action<SquishParameters>>(static value => held => held.AbsoluteLimit = value),
                   Springs.Map(static springs => springs.Applied))
               .Somes()
               .Iter(set => set(parameters)))
           select parameters;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Flattening : IOperation<FlatteningSubject, FlatShapes> {
    public sealed record Unrolled : Flattening {
        public Option<double> Explode { get; init; }
    }

    public sealed record Squished(Squishing Settings) : Flattening;

    public sealed record Restored : Flattening;

    // --- [OPERATIONS]

    public IO<FlatShapes> Run(Conditions conditions, FlatteningSubject subject)
        => Products.OnGeometry([subject.Source, .. subject.Marks], this switch {
            Unrolled { Explode: var explode } => explode.Match(
                Some: gap => IO.lift(Fault.Unless(gap is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, gap)).Bind(_ => Unrolls(conditions.Tolerances, subject, explode)),
                None: () => IO.lift(static () => Fault.Unless(RhinoDoc.ActiveDoc is not null, RhinoReason.Missing, nameof(RhinoDoc.ActiveDoc)))
                    .Bind(_ => Unrolls(conditions.Tolerances, subject, explode)).OnMainThread),
            Squished { Settings: var settings } => Squishes(settings, subject),
            Restored => Restores(subject),
        });

    private static IO<FlatShapes> Unrolls(Tolerances tolerances, FlatteningSubject subject, Option<double> explode)
        => (from unroller in IO.lift(() => subject.Source switch {
            Brep brep => Fin.Succ(new Unroller(brep)),
            Surface surface => new Unroller(surface),
            var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType),
        })
            from accepted in IO.lift(() => Marked(subject.Marks, static mark => mark is Curve or Point or TextDot))
            from configured in IO.lift(() => {
                (unroller.AbsoluteTolerance, unroller.RelativeTolerance, unroller.ExplodeOutput, unroller.ExplodeSpacing) =
                    (tolerances.Absolute, tolerances.Relative, explode.IsSome, explode.IfNone(unroller.ExplodeSpacing));
                unroller.AddFollowingGeometry(subject.Marks.OfType<Curve>());
                unroller.AddFollowingGeometry(subject.Marks.OfType<Point>().Select(static point => point.Location));
                unroller.AddFollowingGeometry(subject.Marks.OfType<TextDot>());
            })
            from unrolled in IO.lift(() => (Flat: unroller.PerformUnroll(out Curve[] laidCurves, out Point3d[] laidPoints, out TextDot[] laidDots), Curves: laidCurves, Points: laidPoints, Dots: laidDots))
            from curves in Products.Acquired(Products.Many(() => unrolled.Curves, required: false))
            from dots in Products.Acquired(Products.Many(() => unrolled.Dots, required: false))
            from points in Products.Acquired(IO.lift(() => Conversions.Rows(unrolled.Points).Map(static point => new Point(point)).Strict()))
            from flat in Products.Acquired(explode.IsSome ? Products.Many(() => unrolled.Flat) : Rejoined(tolerances, unrolled.Flat))
            let sources = (Curves: Indices<Curve>(subject.Marks), Dots: Indices<TextDot>(subject.Marks))
            select new FlatShapes([.. flat]) {
                Marks = [
                    .. curves.Map(curve => ((GeometryBase)curve, Conversions.Present(unroller.FollowingGeometryIndex(curve)).Bind(index => sources.Curves.At(index)))),
                    .. dots.Map(dot => ((GeometryBase)dot, Conversions.Present(unroller.FollowingGeometryIndex(dot)).Bind(index => sources.Dots.At(index)))),
                    .. points.Map(static point => ((GeometryBase)point, Option<int>.None)),
                ],
            }).BracketFail();

    private static IO<Seq<Brep>> Rejoined(Tolerances tolerances, Brep[] laid)
        => (from flat in Products.Acquired(Products.Many(() => laid))
            from faces in Products.Acquired(Products.Many(() => flat.Bind(static brep => toSeq(brep.Faces)).Map(static face => face.DuplicateFace(duplicateMeshes: false))))
            from joined in Products.Many(() => Brep.JoinBreps(faces, tolerances.Absolute, tolerances.Angle))
            select joined).Bracket();

    private static IO<FlatShapes> Squishes(Squishing settings, FlatteningSubject subject)
        => (from source in IO.lift(() => Fault.Unless(subject.Source is Mesh or Surface or Brep { Faces.Count: 1 }, RhinoReason.Mismatched, subject.Source.ObjectType))
            from accepted in IO.lift(() => Marked(subject.Marks, static mark => mark is Curve or Point or PointCloud or TextDot))
            from parameters in settings.Parameters
            from squisher in Products.Acquired(IO.lift(static () => new Squisher()))
            from shapes in (from marked in IO.lift(static () => new List<GeometryBase>())
                            from registered in Products.Released(() => marked.ForEach(static mark => mark?.Dispose()))
                            from flat in Products.Acquired(Products.Of<GeometryBase>(() => subject.Source switch {
                                Mesh mesh => squisher.SquishMesh(parameters, mesh, subject.Marks, marked),
                                Brep brep => squisher.SquishSurface(parameters, brep.Faces[0], subject.Marks, marked),
                                Surface surface => squisher.SquishSurface(parameters, surface, subject.Marks, marked),
                                _ => null,
                            }))
                            from flatMesh in Products.Acquired(Products.Of(squisher.Get2dMesh))
                            from sourceMesh in Products.Acquired(Products.Of(squisher.Get3dMesh))
                            select new FlatShapes(flat) {
                                Marks = Kept(marked),
                                Meshes = (flatMesh, sourceMesh),
                                Findings = [
                                    new Finding.Strain(
                                        Conversions.Rows(squisher.GetLengthConstrained2dLines()).Zip(Conversions.Rows(squisher.GetLengthConstrained3dLines()))
                                            .Map(static pair => (Flat: pair.First, Source: pair.Second)).Strict(),
                                        Conversions.Rows(squisher.GetAreaConstrainedTrianglesIndices())),
                                ],
                            }).BracketFail()
            select shapes).Bracket();

    private static IO<FlatShapes> Restores(FlatteningSubject subject)
        => from source in IO.lift(() => Fault.Unless(subject.Source is Brep or Mesh && Squisher.Is2dPatternSquished(subject.Source), RhinoReason.Mismatched, subject.Source.ObjectType))
           from accepted in IO.lift(() => Marked(subject.Marks, static mark => mark is Curve or Point or TextDot))
           from restored in IO.lift(() => Conversions.Required(Squisher.SquishBack2dMarks(subject.Source, subject.Marks)))
           select new FlatShapes { Marks = Kept(restored) };

    private static Fin<Unit> Marked(Seq<GeometryBase> marks, Func<GeometryBase, bool> accepts)
        => Products.Each(marks, (mark, index) => Fault.Unless(accepts(mark), RhinoReason.Mismatched, mark.ObjectType, index)).Map(static _ => unit);

    private static Seq<int> Indices<T>(Seq<GeometryBase> marks) where T : GeometryBase
        => marks.Map(static (mark, index) => (Mark: mark, Index: index)).Filter(static row => row.Mark is T).Map(static row => row.Index).Strict();

    private static Seq<(GeometryBase Mark, Option<int> Source)> Kept(IEnumerable<GeometryBase?> marks)
        => toSeq(marks).Map(static (mark, index) => Optional(mark).Map(held => (Mark: held, Source: Some(index)))).Somes().Strict();
}
