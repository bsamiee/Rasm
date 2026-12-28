using Rasm.RhinoCommon.Documents.Host;
using Rhino.Geometry.Intersect;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CurveSpans {
    extension(Curve curve) {
        internal Seq<Interval> SpansWhere(Seq<Plane> planes, double tolerance, Func<Point3d, bool> kept) {
            Seq<double> cuts = planes.Bind(plane => {
                using CurveIntersections? events = Intersection.CurvePlane(curve, plane, tolerance);
                return Conversions.Rows(events).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA)).Strict();
            });
            Seq<double> interior = toSeq(cuts.Filter(parameter => curve.Domain.IncludesParameter(parameter, strict: true)).Distinct().Order()).Strict();
            return curve.Domain.T0.Cons(interior).Zip(interior.Add(curve.Domain.T1), static (a, b) => new Interval(a, b))
                .Map(span => (Span: span, Kept: kept(curve.PointAt(span.Mid)))).Strict()
                .Runs(static (prior, next) => prior.Kept == next.Kept)
                .Filter(static run => run[0].Kept).Map(static run => new Interval(run[0].Span.T0, run[^1].Span.T1))
                .Filter(span => curve.GetLength(span) > tolerance).Strict();
        }
    }

    extension<T>(Seq<T> rows) {
        internal Seq<Seq<T>> Runs(Func<T, T, bool> continues)
            => toSeq(rows.AsEnumerable().Segment((next, prior, _) => !continues(prior, next))).Map(static run => toSeq(run).Strict()).Strict();
    }
}
