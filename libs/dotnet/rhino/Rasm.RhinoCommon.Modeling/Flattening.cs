using System.Collections.Generic;
using System.Runtime.CompilerServices;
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
    public Seq<double> Strain => LengthConstrainedLines.Map(static pair => (pair.Flat.Length / pair.Source.Length) - 1d);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Flattening {

    // --- [UNROLLING]

    public static IO<UnrollResult> Unroll(Tolerances tolerances, UnrollSource source, Option<double> explode, Seq<Curve> curves, Seq<Point3d> points, Seq<TextDot> dots) {
        IO<UnrollResult> unroll = from unroller in IO.lift(() => {
            Unroller created = source.Switch(surface: static surface => new Unroller(surface), brep: static brep => new Unroller(brep));
            (created.AbsoluteTolerance, created.RelativeTolerance, created.ExplodeOutput) = (tolerances.Absolute, tolerances.Relative, explode.IsSome);
            explode.Iter(spacing => created.ExplodeSpacing = spacing);
            created.AddFollowingGeometry(curves);
            created.AddFollowingGeometry(points);
            created.AddFollowingGeometry(dots);
            return created;
        })
                                  from unrolled in Products.Many(() => (unroller.PerformUnroll(out Curve[] curves, out Point3d[] points, out TextDot[] dots), (Curves: curves, Points: points, Dots: dots)))
                                  from flatCurves in Products.Many(() => unrolled.Out.Curves, required: false)
                                  from flatDots in Products.Many(() => unrolled.Out.Dots, required: false)
                                  select new UnrollResult(
                                      unrolled.Values,
                                      flatCurves.Map(curve => (Curve: curve, Source: Conversions.Present(unroller.FollowingGeometryIndex(curve)))).Strict(),
                                      Conversions.Rows(unrolled.Out.Points),
                                      flatDots.Map(dot => (Dot: dot, Source: Conversions.Present(unroller.FollowingGeometryIndex(dot)))).Strict());
        // Rhino joins flat panels with the active document's tolerance, independently of Unroller.AbsoluteTolerance.
        return explode.Match(
            Some: gap => IO.lift(Fault.Unless(gap is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, gap)) >> unroll,
            None: () => (IO.lift(static () => Fault.Unless(RhinoDoc.ActiveDoc is not null, RhinoReason.Missing, nameof(RhinoDoc.ActiveDoc))) >> unroll).OnUiThread());
    }

    // --- [SQUISHING]

    public static IO<SquishResult> Squish(SquishSource source, SquishParameters parameters, Seq<GeometryBase> marks)
        => from squisher in use(static () => new Squisher())
           from squished in source.Switch(
               (Squisher: squisher, Parameters: parameters, Marks: marks),
               surface: static (run, surface) => Marked(flatMarks => run.Squisher.SquishSurface(run.Parameters, surface, run.Marks, flatMarks)),
               mesh: static (run, mesh) => Marked(flatMarks => run.Squisher.SquishMesh(run.Parameters, mesh, run.Marks, flatMarks)))
           from mesh2d in Products.Of(squisher.Get2dMesh)
           from mesh3d in Products.Of(squisher.Get3dMesh)
           select new SquishResult(
               squished.Flat, marks.Zip(squished.Marks), mesh2d, mesh3d,
               Conversions.Rows(squisher.GetLengthConstrained2dLines()).Zip(Conversions.Rows(squisher.GetLengthConstrained3dLines())),
               Conversions.Rows(squisher.GetAreaConstrainedTrianglesIndices()));

    public static IO<Seq<(GeometryBase Flat, Option<GeometryBase> Source)>> SquishBack(GeometryBase squished, Seq<GeometryBase> marks)
        => from back in IO.lift(() => Conversions.Required(Squisher.SquishBack2dMarks(squished, marks)))
           from slots in Slots(back)
           select marks.Zip(slots);

    private static IO<(GeometryBase Flat, Seq<Option<GeometryBase>> Marks)> Marked(Func<List<GeometryBase>, GeometryBase?> squish, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => from flatMarks in IO.lift(static () => new List<GeometryBase>())
           from flat in Products.Of(() => squish(flatMarks), member, line)
           from slots in Slots(flatMarks)
           select (Flat: flat, Marks: slots);

    private static IO<Seq<Option<GeometryBase>>> Slots(IEnumerable<GeometryBase?> marks) => Products.Each(toSeq(marks).Map(static mark => Products.Maybe(() => mark)));

    // --- [UNWRAPPING]

    public static IO<Seq<Mesh>> Unwrap(Seq<Mesh> meshes, MeshUnwrapMethod method, Option<Plane> symmetry)
        => Products.Each(meshes.Map(static mesh => Products.Acquired(Products.Copied(mesh)))).Bind(copies =>
            (from unwrapper in use(() => new MeshUnwrapper(copies))
             from configured in IO.lift(() => symmetry.Iter(plane => unwrapper.SymmetryPlane = plane))
             from applied in Products.Accepted(() => unwrapper.Unwrap(method))
             select copies).Bracket()).BracketFail();
}
