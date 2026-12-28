using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CameraPath {
    public sealed record FromCurve(Guid CurveId) : CameraPath {
        public bool Reversed { get; init; }

        public Fin<CurveObject> Find(RhinoDoc doc)
            => Optional(doc.Objects.FindId(CurveId) as CurveObject)
                .Filter(static curve => curve.Attributes.Space is ActiveSpace.ModelSpace)
                .ToFin(Fault.Of(RhinoReason.Missing, CurveId));
    }

    public sealed record FromPoints(Seq<Point3d> Points) : CameraPath {
        public bool Smooth { get; init; }
        public bool Closed { get; init; }

        public bool IsClosed => Closed || (Points.Count > 2 && Points[0] == Points[^1]);

        public Seq<Point3d> Vertices => Points.Count > 2 && Points[0] == Points[^1] ? Points.Take(Points.Count - 1).Strict() : Points;

        public Fin<FromPoints> Moved(int index, Point3d destination, double tolerance)
            => from present in Conversions.Within(index, Vertices.Count)
               let changed = this with { Points = Vertices.Map((point, at) => at == index ? destination : point).Strict(), Closed = IsClosed }
               let passed = changed.Closed ? changed.Points + changed.Points.Head.ToSeq() : changed.Points
               from valid in Fault.Unless(destination.IsValid && tolerance is >= 0d and < double.PositiveInfinity && passed.Zip(passed.Skip(1))
                   .ForAll(pair => pair.First.DistanceTo(pair.Second) > tolerance), RhinoReason.Invalid, destination)
               select changed;
    }

    public sealed record FromSamples(Seq<Point3d> Positions) : CameraPath {
        public bool Closed { get; init; }
    }

    public sealed record AboveGround(CameraPath Plan, Seq<Guid> Ground, double Height, double Stride) : CameraPath;

    public CameraPath ReversedPath()
        => this switch {
            FromCurve curve => curve with { Reversed = !curve.Reversed },
            FromPoints points => points with { Points = points.Vertices.Rev().Strict(), Closed = points.IsClosed },
            FromSamples samples => samples with { Positions = samples.Positions.Rev().Strict() },
            AboveGround walk => walk with { Plan = walk.Plan.ReversedPath() },
        };

    public Fin<CameraRail> Rail(RhinoDoc doc)
        => this switch {
            FromCurve curve => curve.Find(doc).Bind(static found => CameraRail.Of(found.CurveGeometry)).Map(rail => curve.Reversed ? rail.Reversed() : rail),
            FromPoints points => CameraRail.Through(points.Vertices, points.Smooth, points.IsClosed),
            FromSamples samples => CameraRail.Recorded(samples.Positions, samples.Closed, doc.ModelAbsoluteTolerance),
            AboveGround walk => from plan in walk.Plan.Rail(doc)
                                from ground in walk.Ground.Traverse(id => Conversions.Required(doc.Objects.FindId(id)?.Geometry, subject: id)).As()
                                from rail in plan.Above(ground, walk.Height, walk.Stride, doc.ModelAbsoluteTolerance)
                                select rail,
        };
}
