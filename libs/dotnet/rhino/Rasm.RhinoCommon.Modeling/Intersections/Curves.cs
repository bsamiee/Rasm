using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Document.Units;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CurveCrossings {

    // --- [EVENTS]

    public static IO<Seq<IntersectionEvent>> Of(Func<CurveIntersections?> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from events in Products.Maybe(host, member, line)
            from rows in events.Traverse(static found => use(IO.pure(found)).Map(static held => Conversions.Rows(held))).As()
            select rows.IfNone(Seq<IntersectionEvent>())).Bracket();

    public static IO<(Seq<IntersectionEvent> Events, Seq<int> Invalid, string Log)> Validated(
        Func<(CurveIntersections? Events, int[] Invalid, TextLog Log)> host, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => (from answer in IO.lift(host)
            from log in use(() => answer.Log)
            from events in Of(() => answer.Events, member, line)
            select (Events: events, Invalid: toSeq(answer.Invalid), Log: log.ToString())).Bracket();

    // --- [SOLIDS]

    public static IO<(Seq<Curve> Overlaps, Seq<(double Parameter, Point3d Point)> Hits)> CurveBrep(Tolerances tolerances, Curve curve, Brep brep)
        => from found in Products.Accepted(() => (Intersection.CurveBrep(curve, brep, tolerances.Absolute, out Curve[] overlaps, out Point3d[] points, out double[] parameters), (Overlaps: overlaps, Points: points, Parameters: parameters)))
           from overlaps in Products.Many(() => found.Overlaps, required: false)
           select (Overlaps: overlaps, Hits: toSeq(found.Parameters).Zip(toSeq(found.Points), static (t, point) => (Parameter: t, Point: point)).Strict());

    public static IO<(Seq<Curve> Curves, Seq<Point3d> Points)> Curves(Func<(bool Accepted, Curve[]? Curves, Point3d[]? Points)> call, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => from answered in IO.lift(call)
           from accepted in Products.Accepted(() => answered.Accepted, member, line)
           from curves in Products.Many(() => answered.Curves, required: false, member, line)
           select (curves, Conversions.Rows(answered.Points));
}
