using System.Collections.Generic;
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

    public override Seq<GeometryBase> Geometry => [.. Values, .. Marks.Map(static mark => mark.Mark), .. Meshes.ToSeq().Bind(static meshes => Seq<GeometryBase>(meshes.Flat, meshes.Source))];
}

public closed record Flattening : IOperation<FlatteningSubject, FlatShapes> {
    public sealed record Unrolled : Flattening {
        public Option<double> Explode { get; init; }
    }

    public sealed record Squished(SquishParameters Settings) : Flattening;

    public sealed record Restored : Flattening;

    // --- [OPERATIONS]

    public IO<FlatShapes> Run(Conditions conditions, FlatteningSubject subject)
        => Calls.OnGeometry([subject.Source, .. subject.Marks], this switch {
            Unrolled { Explode: var explode } => explode.Match(
                Some: gap => IO.lift(Fault.Unless(gap is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, gap))
                    .Bind(_ => Unrolls(conditions.Tolerances, subject, explode)),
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
            let curvesAt = Indexed<Curve>(subject.Marks)
            let dotsAt = Indexed<TextDot>(subject.Marks)
            from configured in IO.lift(() => {
                (unroller.AbsoluteTolerance, unroller.RelativeTolerance, unroller.ExplodeOutput) = (tolerances.Absolute, tolerances.Relative, explode.IsSome);
                explode.Iter(gap => unroller.ExplodeSpacing = gap);
                unroller.AddFollowingGeometry(curvesAt.Map(static row => row.Mark));
                unroller.AddFollowingGeometry(subject.Marks.OfType<Point>().Select(static point => point.Location));
                unroller.AddFollowingGeometry(dotsAt.Map(static row => row.Mark));
            })
            from unrolled in IO.lift(() => (Flat: unroller.PerformUnroll(out Curve[] laidCurves, out Point3d[] laidPoints, out TextDot[] laidDots),
                Curves: laidCurves, Points: laidPoints, Dots: laidDots))
            from curves in Scopes.Acquired(Calls.Many(() => Conversions.Rows(unrolled.Curves), minimum: 0))
            from dots in Scopes.Acquired(Calls.Many(() => Conversions.Rows(unrolled.Dots), minimum: 0))
            from points in Scopes.Acquired(IO.lift(() => Conversions.Rows(unrolled.Points).Map(static point => new Point(point)).Strict()))
            from flat in Scopes.Acquired(explode.IsSome ? Calls.Many(() => unrolled.Flat) : Rejoined(tolerances, unrolled.Flat))
            select new FlatShapes([.. flat]) {
                Marks = [
                    .. curves.Map(curve => ((GeometryBase)curve,
                        Conversions.Present(unroller.FollowingGeometryIndex(curve)).Bind(index => curvesAt.At(index).Map(static row => row.Index)))),
                    .. dots.Map(dot => ((GeometryBase)dot, Conversions.Present(unroller.FollowingGeometryIndex(dot)).Bind(index => dotsAt.At(index).Map(static row => row.Index)))),
                    .. points.Map(static point => ((GeometryBase)point, Option<int>.None)),
                ],
            }).BracketFail();

    private static IO<Seq<Brep>> Rejoined(Tolerances tolerances, Brep[] laid)
        => (from flat in Scopes.Acquired(Calls.Many(() => laid))
            from faces in Scopes.Acquired(Calls.Many(() => flat.Bind(static brep => toSeq(brep.Faces)).Map(static face => face.DuplicateFace(duplicateMeshes: false))))
            from joined in Calls.Many(() => Brep.JoinBreps(faces, tolerances.Absolute, tolerances.Angle))
            select joined).Bracket();

    private static IO<FlatShapes> Squishes(SquishParameters parameters, FlatteningSubject subject)
        => (from source in IO.lift(() => Fault.Unless(subject.Source is Mesh or Surface or Brep { Faces.Count: 1 }, RhinoReason.Mismatched, subject.Source.ObjectType))
            from accepted in IO.lift(() => Marked(subject.Marks, static mark => mark is Curve or Point or PointCloud or TextDot))
            from algorithm in IO.lift(() => Conversions.Known(parameters.Algorithm))
            from limits in IO.lift(() => Fault.Unless(parameters.AbsoluteLimit is >= -1d and <= 1d
                && Seq(parameters.BoundaryStretchConstant, parameters.BoundaryCompressConstant, parameters.InteriorStretchConstant, parameters.InteriorCompressConstant)
                    .ForAll(static spring => spring is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, parameters))
            from squisher in Scopes.Acquired(IO.lift(static () => new Squisher()))
            from shapes in (from marked in IO.lift(static () => new List<GeometryBase>())
                            from registered in Scopes.Released(() => marked.ForEach(static mark => mark?.Dispose()))
                            from flat in Scopes.Acquired(Calls.Of<GeometryBase>(() => subject.Source switch {
                                Mesh mesh => squisher.SquishMesh(parameters, mesh, subject.Marks, marked),
                                Brep brep => squisher.SquishSurface(parameters, brep.Faces[0], subject.Marks, marked),
                                Surface surface => squisher.SquishSurface(parameters, surface, subject.Marks, marked),
                                _ => null,
                            }))
                            from flatMesh in Scopes.Acquired(Calls.Of(() => {
                                Mesh mesh = squisher.Get2dMesh();
                                mesh?.Vertices.UseDoublePrecisionVertices = false;
                                return mesh;
                            }))
                            from sourceMesh in Scopes.Acquired(Calls.Of(squisher.Get3dMesh))
                            let flatLines = Conversions.Rows(squisher.GetLengthConstrained2dLines())
                            let sourceLines = Conversions.Rows(squisher.GetLengthConstrained3dLines())
                            from paired in IO.lift(Fault.Unless(flatLines.Count == sourceLines.Count, RhinoReason.Mismatched, (flatLines.Count, sourceLines.Count)))
                            from marks in Calls.Many(() => marked, minimum: 0)
                            select new FlatShapes(flat) {
                                Marks = Kept(marks),
                                Meshes = (flatMesh, sourceMesh),
                                Findings = [
                                    new Finding.Strain(flatLines.Zip(sourceLines, static (flatLine, sourceLine) => (flatLine, sourceLine)).Strict(),
                                        Conversions.Rows(squisher.GetAreaConstrainedTrianglesIndices())),
                                ],
                            }).BracketFail()
            select shapes).Bracket();

    private static IO<FlatShapes> Restores(FlatteningSubject subject)
        => from source in IO.lift(() => Fault.Unless(subject.Source is Brep or Mesh && Squisher.Is2dPatternSquished(subject.Source),
               RhinoReason.Mismatched, subject.Source.ObjectType))
           from accepted in IO.lift(() => Marked(subject.Marks, static mark => mark is Curve or Point or TextDot))
           from restored in Calls.Many(() => Squisher.SquishBack2dMarks(subject.Source, subject.Marks), minimum: 0)
           select new FlatShapes { Marks = Kept(restored) };

    private static Fin<Unit> Marked(Seq<GeometryBase> marks, Func<GeometryBase, bool> accepts)
        => Calls.Each(marks, (mark, index) => Fault.Unless(accepts(mark), RhinoReason.Mismatched, mark.ObjectType, index)).Map(static _ => unit);

    private static Seq<(T Mark, int Index)> Indexed<T>(Seq<GeometryBase> marks) where T : GeometryBase
        => marks.Map(static (mark, index) => mark is T held ? Some((Mark: held, Index: index)) : None).Somes().Strict();

    private static Seq<(GeometryBase Mark, Option<int> Source)> Kept(Seq<GeometryBase> marks) => marks.Map(static (mark, index) => (Mark: mark, Source: Some(index))).Strict();
}
