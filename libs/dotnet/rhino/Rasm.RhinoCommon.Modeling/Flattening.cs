using System.Collections.Generic;
using Rasm.RhinoCommon.Document.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[AdHocUnion<Surface, Brep>(SkipToString = true, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class UnrollSource;

public sealed record UnrollResult(Seq<Brep> Flat, Seq<(Curve Curve, Option<int> Source)> Curves, Seq<Point3d> Points, Seq<(TextDot Dot, Option<int> Source)> Dots);

[AdHocUnion<Surface, Mesh>(SkipToString = true, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SquishSource;

public sealed record SquishResult(
    GeometryBase Flat,
    Seq<(GeometryBase Source, Option<GeometryBase> Flat)> Marks,
    Mesh Mesh2d,
    Mesh Mesh3d,
    Seq<(Line Flat, Line Source)> LengthConstrainedLines,
    Seq<MeshFace> AreaConstrainedTriangles) {
    public Seq<Option<double>> Strain => LengthConstrainedLines.Map(static pair => (Flat: pair.Flat.Length, Source: pair.Source.Length))
        .Map(static pair => Conversions.Present(pair.Source > 0d, pair.Flat / pair.Source - 1d)).Strict();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Flattening {

    // --- [UNROLLING]

    public static IO<UnrollResult> Unroll(Tolerances tolerances, UnrollSource source, Option<double> explode, Seq<Curve> curves, Seq<Point3d> points, Seq<TextDot> dots)
        => explode.Match(
            Some: gap => IO.lift(Fault.Unless(gap is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, gap)) >> Unrolled(tolerances, source, explode, curves, points, dots),
            None: () => (IO.lift(static () => Fault.Unless(RhinoDoc.ActiveDoc is not null, RhinoReason.Missing, nameof(RhinoDoc.ActiveDoc))) >> Unrolled(tolerances, source, explode, curves, points, dots)).OnUiThread());

    private static IO<UnrollResult> Unrolled(Tolerances tolerances, UnrollSource source, Option<double> explode, Seq<Curve> curves, Seq<Point3d> points, Seq<TextDot> dots)
        => (from unroller in IO.lift(() => {
            Unroller created = source.Switch(surface: static surface => new Unroller(surface), brep: static brep => new Unroller(brep));
            (created.AbsoluteTolerance, created.RelativeTolerance, created.ExplodeOutput, created.ExplodeSpacing) = (tolerances.Absolute, tolerances.Relative, explode.IsSome, explode.IfNone(created.ExplodeSpacing));
            created.AddFollowingGeometry(curves);
            created.AddFollowingGeometry(points);
            created.AddFollowingGeometry(dots);
            return created;
        })
            from unrolled in IO.lift(() => (Flat: unroller.PerformUnroll(out Curve[] curves, out Point3d[] points, out TextDot[] dots), Curves: curves, Points: points, Dots: dots))
            from flatCurves in Products.Acquired(Products.Many(() => unrolled.Curves, required: false))
            from flatDots in Products.Acquired(Products.Many(() => unrolled.Dots, required: false))
            from flat in Products.Acquired(explode.IsSome ? Products.Many(() => unrolled.Flat) : Rejoined(tolerances, Products.Many(() => unrolled.Flat)))
            select new UnrollResult(
                flat,
                flatCurves.Map(curve => (Curve: curve, Source: Conversions.Present(unroller.FollowingGeometryIndex(curve)))).Strict(),
                Conversions.Rows(unrolled.Points),
                flatDots.Map(dot => (Dot: dot, Source: Conversions.Present(unroller.FollowingGeometryIndex(dot)))).Strict())).BracketFail();

    private static IO<Seq<Brep>> Rejoined(Tolerances tolerances, IO<Seq<Brep>> unrolled)
        => (from laid in Products.Acquired(unrolled)
            from faces in Products.Acquired(Products.Many(() => laid.Bind(static brep => toSeq(brep.Faces)).Map(static face => face.DuplicateFace(duplicateMeshes: false))))
            from joined in Products.Many(() => Brep.JoinBreps(faces, tolerances.Absolute, tolerances.Angle))
            select joined).Bracket();

    // --- [SQUISHING]

    public static IO<SquishResult> Squish(SquishSource source, SquishParameters parameters, Seq<GeometryBase> marks)
        => use(static () => new Squisher()).Bind(squisher => Squished(squisher, source, parameters, marks)).Bracket();

    private static IO<SquishResult> Squished(Squisher squisher, SquishSource source, SquishParameters parameters, Seq<GeometryBase> marks)
        => (from flatMarks in IO.lift(static () => new List<GeometryBase>())
            from registered in Products.Released(() => flatMarks.ForEach(static mark => mark?.Dispose()))
            from flat in Products.Acquired(Products.Of(() => source.Switch<(Squisher Squisher, SquishParameters Parameters, Seq<GeometryBase> Marks, List<GeometryBase> Flat), GeometryBase?>(
                (squisher, parameters, marks, flatMarks),
                surface: static (run, surface) => run.Squisher.SquishSurface(run.Parameters, surface, run.Marks, run.Flat),
                mesh: static (run, mesh) => run.Squisher.SquishMesh(run.Parameters, mesh, run.Marks, run.Flat))))
            from slots in Slots(flatMarks)
            from mesh2d in Products.Acquired(Products.Of(squisher.Get2dMesh))
            from mesh3d in Products.Acquired(Products.Of(squisher.Get3dMesh))
            select new SquishResult(
                flat, marks.Zip(slots).Strict(), mesh2d, mesh3d,
                Conversions.Rows(squisher.GetLengthConstrained2dLines()).Zip(Conversions.Rows(squisher.GetLengthConstrained3dLines())).Strict(),
                Conversions.Rows(squisher.GetAreaConstrainedTrianglesIndices()))).BracketFail();

    public static IO<Seq<(GeometryBase Flat, Option<GeometryBase> Source)>> SquishBack(GeometryBase squished, Seq<GeometryBase> marks)
        => from back in IO.lift(() => Conversions.Required(Squisher.SquishBack2dMarks(squished, marks)))
           from slots in Slots(back)
           select marks.Zip(slots).Strict();

    private static IO<Seq<Option<GeometryBase>>> Slots(IEnumerable<GeometryBase?> marks) => Products.Transfer(toSeq(marks).Map(static mark => Products.Maybe(() => mark)));

    // --- [UNWRAPPING]

    public static IO<Seq<Mesh>> Unwrap(Seq<Mesh> meshes, MeshUnwrapMethod method, Option<Plane> symmetry)
        => Products.Acquired(Products.Transfer(meshes.Map(static mesh => Products.Copied(mesh)))).Bind(copies =>
            (from unwrapper in use(() => new MeshUnwrapper(copies))
             from configured in IO.lift(() => symmetry.Iter(plane => unwrapper.SymmetryPlane = plane))
             from applied in Products.Accepted(() => unwrapper.Unwrap(method))
             select copies).Bracket()).BracketFail();
}
