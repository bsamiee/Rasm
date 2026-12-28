using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FlatShapes(params Seq<GeometryBase> Values) : Shapes<GeometryBase>(Values) {
    public Seq<(GeometryBase Mark, Option<int> Source)> Marks { get; init; }

    public Seq<(int Group, Seq<int> Sheets, Seq<int> Marks)> FaceGroups { get; init; }

    public Option<(Mesh Flat, Mesh Source)> Meshes { get; init; }

    public Seq<Option<double>> Strain
        => toSeq(Findings.OfType<Finding.Strain>()).Bind(static strain => strain.Lengths).Map(static pair => pair.Source.Length switch {
            > 0d and var length => Some(pair.Flat.Length / length - 1d),
            _ => None,
        }).Strict();

    public override Seq<GeometryBase> Geometry => [.. Values, .. Marks.Map(static mark => mark.Mark), .. Meshes.ToSeq().Bind(static meshes => Seq<GeometryBase>(meshes.Flat, meshes.Source))];
}

public closed record Flattening : IOperation<(GeometryBase Source, Seq<GeometryBase> Marks), FlatShapes> {
    public sealed record Unrolled : Flattening {
        public Option<double> Explode { get; init; }
    }

    public sealed record Squished(SquishParameters Settings) : Flattening;

    public static Flattening Restored { get; } = new Plain();

    private sealed record Plain : Flattening { public override string ToString() => nameof(Restored); }

    public IO<FlatShapes> Run(Conditions conditions, (GeometryBase Source, Seq<GeometryBase> Marks) subject)
        => Calls.OnGeometry([subject.Source, .. subject.Marks], this switch {
            Unrolled { Explode: var explode } => Unrolls(conditions.Tolerances, subject.Source, subject.Marks, explode),
            Squished { Settings: var settings } => Squishes(settings, subject.Source, subject.Marks),
            Plain => Restores(subject.Source, subject.Marks),
        });

    private static IO<FlatShapes> Unrolls(Tolerances tolerances, GeometryBase source, Seq<GeometryBase> marks, Option<double> explode)
        => (from token in cancelToken
            from active in token.Active
            from gap in IO.lift(Fault.Unless(explode.ForAll(static distance => distance is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, explode))
            from accepted in IO.lift(() => Marked(marks, static mark => mark is Curve or Point or TextDot))
            from own in source is BrepFace face
                ? Scopes.Acquired(Calls.Of<GeometryBase>(() => face.DuplicateFace(duplicateMeshes: false)))
                : IO.pure(source)
            from shapes in explode.IsNone && Native.Available ? Connected(tolerances, own, marks) : ManagedUnroll(tolerances, own, marks, explode)
            select shapes).Bracket();

    private static IO<FlatShapes> ManagedUnroll(Tolerances tolerances, GeometryBase source, Seq<GeometryBase> marks, Option<double> explode)
        => from markers in marks.MapM(static mark => mark is Point pin
               ? Scopes.Acquired(Calls.Of<GeometryBase>(() => new TextDot(nameof(Point), pin.Location)))
               : IO.pure(mark))
           let unroll = Perform(tolerances, source, marks, explode, markers)
           from shapes in explode.IsSome
               ? unroll
               : IO.lift(static () => Fault.Unless(RhinoDoc.ActiveDoc is not null, RhinoReason.Unavailable, nameof(RhinoDoc.ActiveDoc))).Bind(_ => unroll).OnMainThread
           select shapes;

    private static IO<FlatShapes> Perform(Tolerances tolerances, GeometryBase source, Seq<GeometryBase> inputs, Option<double> explode, Seq<GeometryBase> markers)
        => (from token in cancelToken
            from unroller in IO.lift(() => source switch {
                Brep brep when brep.IsValidTopology(out _) && brep.IsValidGeometry(out _) => Fin.Succ(new Unroller(brep)),
                Surface { IsValid: true } surface => new Unroller(surface),
                Brep or Surface => Fault.Of(RhinoReason.Invalid, source.ObjectType),
                var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType),
            })
            let curvesAt = Indexed<Curve>(markers)
            let dotsAt = Indexed<TextDot>(markers)
            from configured in IO.lift(() => {
                (unroller.AbsoluteTolerance, unroller.RelativeTolerance, unroller.ExplodeOutput) = (tolerances.Absolute, tolerances.Relative, explode.IsSome);
                explode.Iter(gap => unroller.ExplodeSpacing = gap);
                unroller.AddFollowingGeometry(curvesAt.Map(static row => row.Mark));
                unroller.AddFollowingGeometry(dotsAt.Map(static row => row.Mark));
            })
            from ready in token.Active
            from unrolled in Scopes.Captured(() => (Flat: unroller.PerformUnroll(out Curve[] laidCurves, out _, out TextDot[] laidDots),
                Curves: laidCurves, Dots: laidDots), static made => [.. made.Flat ?? [], .. made.Curves ?? [], .. made.Dots ?? []])
            from active in token.Active
            from curves in Calls.Many(() => unrolled.Curves ?? [], minimum: 0)
            from dots in Calls.Many(() => unrolled.Dots ?? [], minimum: 0)
            from marks in dots.MapM(dot => Mark(inputs, dot, Conversions.Present(unroller.FollowingGeometryIndex(dot)).Bind(index => dotsAt.At(index).Map(static row => row.Index))))
            from flat in explode.IsSome || unrolled.Flat is [{ Faces.Count: 1 }] ? Calls.Many(() => unrolled.Flat) : Scopes.Acquired(Rejoined(tolerances, unrolled.Flat))
            let result = new FlatShapes([.. flat]) {
                Marks = [
                    .. curves.Map(curve => ((GeometryBase)curve,
                        Conversions.Present(unroller.FollowingGeometryIndex(curve)).Bind(index => curvesAt.At(index).Map(static row => row.Index)))),
                    .. marks,
                ],
            }
            from complete in token.Active
            select result).BracketFail();

    private static IO<(GeometryBase Mark, Option<int> Source)> Mark(Seq<GeometryBase> inputs, TextDot dot, Option<int> source)
        => source.Bind(index => inputs.At(index)).Exists(static input => input is Point)
            ? Scopes.Acquired(Calls.Of<GeometryBase>(() => new Point(dot.Point))).Bind(point => IO.lift(dot.Dispose).Map(_ => (point, source)))
            : IO.pure<(GeometryBase, Option<int>)>((dot, source));

    private static unsafe IO<FlatShapes> Connected(Tolerances tolerances, GeometryBase source, Seq<GeometryBase> marks)
        => (from token in cancelToken
            let inputs = marks.Map(static mark => Interop.NativeGeometryConstPointer(mark)).ToArray()
            from ready in token.Active
            from rows in Scopes.Captured(IO.lift(() => Native.Refusing(refused => Native.GeometryRows<rhino_unroll_result, (GeometryBase Value, int Face, Option<int> Source)>(
                source.ObjectType,
                static (row, value) => Calls.Validated<GeometryBase>(value.ValueUnsafe(), row.face_index)
                    .Map(geometry => (geometry, row.face_index, Conversions.Present(row.source_index))),
                receiver => {
                    fixed (nint* first = inputs)
                        return ModelingNative.rhino_unroll_create((ON_Geometry*)Interop.NativeGeometryConstPointer(source), (ON_Geometry**)first, (nuint)inputs.Length,
                            tolerances.Absolute, tolerances.Relative, *receiver, refused);
                }, source, marks))), static rows => rows.AsEnumerable().Select(static row => row.Value))
            from active in token.Active
            let faces = rows.Filter(static row => row.Value is Brep).Strict()
            let followed = rows.Filter(static row => row.Value is not Brep).Strict()
            let sheets = faces.Map(static row => (Brep)row.Value).Strict()
            from joined in sheets.Count is 1
                ? IO.pure(Shapes<Brep>.Corresponding(sheets))
                : Scopes.Acquired(Join(tolerances, sheets))
            let bySheet = joined.Sources.Map((sources, output) => sources.Bind(source => faces.At(source).Map(row => (Group: row.Face, Output: output)).ToSeq()))
                .Flatten().ToLookup(static row => row.Group, static row => row.Output)
            let byMark = followed.Map(static (row, index) => (row.Face, Index: index)).ToLookup(static row => row.Face, static row => row.Index)
            let result = new FlatShapes([.. joined.Values]) {
                Marks = followed.Map(static row => (row.Value, row.Source)).Strict(),
                FaceGroups = rows.Map(static row => row.Face).Distinct().Map(face => (face, toSeq(bySheet[face]).Distinct().Strict(), toSeq(byMark[face]).Strict())).Strict(),
            }
            from complete in token.Active
            select result).BracketFail();

    private static IO<Shapes<Brep>> Join(Tolerances tolerances, Seq<Brep> pieces)
        => Scopes.Acquired(IO.pure(pieces)).Bind(sheets => Shapes<Brep>.Mapped(
            () => (Brep.JoinBreps(sheets, tolerances.Absolute, tolerances.Angle, out List<int[]> map), map), minimum: 1)).Bracket();

    private static IO<Seq<Brep>> Rejoined(Tolerances tolerances, Brep[] laid)
        => (from flat in Scopes.Acquired(Calls.Many(() => laid))
            from faces in Scopes.Acquired(Calls.Many(() => flat.Bind(static brep => toSeq(brep.Faces)).Map(static face => face.DuplicateFace(duplicateMeshes: false))))
            from joined in Calls.Many(() => Brep.JoinBreps(faces, tolerances.Absolute, tolerances.Angle))
            select joined).Bracket();

    private static IO<FlatShapes> Squishes(SquishParameters parameters, GeometryBase source, Seq<GeometryBase> marks)
        => (from flattens in IO.lift(() => Fault.Unless(source is Mesh or Surface or Brep { Faces.Count: 1 }, RhinoReason.Mismatched, source.ObjectType))
            from accepted in IO.lift(() => Marked(marks, static mark => mark is Curve or Point or PointCloud or TextDot))
            from algorithm in IO.lift(() => Conversions.Known(parameters.Algorithm))
            from limits in IO.lift(() => Fault.Unless(parameters.AbsoluteLimit is >= -1d and <= 1d
                && Seq(parameters.BoundaryStretchConstant, parameters.BoundaryCompressConstant, parameters.InteriorStretchConstant, parameters.InteriorCompressConstant)
                    .ForAll(static spring => spring is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, parameters))
            from squisher in Scopes.Acquired(IO.lift(static () => new Squisher()))
            from shapes in (from marked in Scopes.Captured(static () => new List<GeometryBase>(), static made => made)
                            from flat in Scopes.Acquired(Calls.Of<GeometryBase>(() => source switch {
                                Mesh mesh => squisher.SquishMesh(parameters, mesh, marks, marked),
                                Brep brep => squisher.SquishSurface(parameters, brep.Faces[0], marks, marked),
                                Surface surface => squisher.SquishSurface(parameters, surface, marks, marked),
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
                            from laid in Calls.Many(() => marked, minimum: 0)
                            select new FlatShapes(flat) {
                                Marks = Kept(laid),
                                Meshes = (flatMesh, sourceMesh),
                                Findings = [
                                    new Finding.Strain(flatLines.Zip(sourceLines, static (flatLine, sourceLine) => (flatLine, sourceLine)).Strict(),
                                        Conversions.Rows(squisher.GetAreaConstrainedTrianglesIndices())),
                                ],
                            }).BracketFail()
            select shapes).Bracket();

    private static IO<FlatShapes> Restores(GeometryBase source, Seq<GeometryBase> marks)
        => from pattern in IO.lift(() => Fault.Unless(source is Brep or Mesh && Squisher.Is2dPatternSquished(source), RhinoReason.Mismatched, source.ObjectType))
           from accepted in IO.lift(() => Marked(marks, static mark => mark is Curve or Point or TextDot))
           from restored in Calls.Many(() => Squisher.SquishBack2dMarks(source, marks), minimum: 0)
           select new FlatShapes { Marks = Kept(restored) };

    private static Fin<Unit> Marked(Seq<GeometryBase> marks, Func<GeometryBase, bool> accepts)
        => Calls.Each(marks, (mark, index) => Fault.Unless(accepts(mark), RhinoReason.Mismatched, mark.ObjectType, index)).Map(static _ => unit);

    private static Seq<(T Mark, int Index)> Indexed<T>(Seq<GeometryBase> marks) where T : GeometryBase
        => marks.Map(static (mark, index) => mark is T held ? Some((Mark: held, Index: index)) : None).Somes().Strict();

    private static Seq<(GeometryBase Mark, Option<int> Source)> Kept(Seq<GeometryBase> marks) => marks.Map(static (mark, index) => (Mark: mark, Source: Some(index))).Strict();
}
