using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Input.Gumballs;

// --- [MODELS] --------------------------------------------------------------------------

public union GumballShape(Line, Plane, Arc, Circle, Ellipse, Curve, Extrusion, Light, Hatch, BoundingBox, Box);

public closed record GumballSource {
    public sealed record Shape(GumballShape Of) : GumballSource;

    public sealed record Objects(RhinoDoc Document, Seq<Guid> Ids) : GumballSource {
        public Option<Plane> Plane { get; init; }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GumballFrames {
    public static IO<GumballFrame> Of(GumballSource source)
        => source switch {
            GumballSource.Shape { Of: var shape } => use(static () => new GumballObject()).Bind(gumball => Products.Accepted(() => Set(gumball, shape)).Map(_ => gumball.Frame)).Bracket(),
            GumballSource.Objects objects => IO.lift(() => Read(objects)).OnMainThread,
        };

    internal static GumballFrame Raised(rasm_rhino_gumball_frame frame) => new() { Plane = frame.plane, ScaleGripDistance = frame.scale_grip_distance, ScaleMode = frame.scale_mode };

    internal static rasm_rhino_gumball_frame Lowered(GumballFrame frame) => new() { plane = frame.Plane, scale_grip_distance = frame.ScaleGripDistance, scale_mode = frame.ScaleMode };

    private static bool Set(GumballObject gumball, GumballShape shape)
        => shape switch {
            Line line => gumball.SetFromLine(line),
            Plane plane => gumball.SetFromPlane(plane),
            Arc arc => gumball.SetFromArc(arc),
            Circle circle => gumball.SetFromCircle(circle),
            Ellipse ellipse => gumball.SetFromEllipse(ellipse),
            Curve curve => gumball.SetFromCurve(curve),
            Extrusion extrusion => gumball.SetFromExtrusion(extrusion),
            Light light => gumball.SetFromLight(light),
            Hatch hatch => gumball.SetFromHatch(hatch),
            BoundingBox box => gumball.SetFromBoundingBox(box),
            Box box => gumball.SetFromBoundingBox(box.Plane, new BoundingBox(box.X.Min, box.Y.Min, box.Z.Min, box.X.Max, box.Y.Max, box.Z.Max)),
        };

    private static unsafe Fin<GumballFrame> Read(GumballSource.Objects objects)
        => Native.Value<rasm_rhino_gumball_frame>((objects.Document.RuntimeSerialNumber, objects.Ids), frame => Framed(objects, frame), objects.Document).Map(Raised);

    private static unsafe rasm_rhino_status Framed(GumballSource.Objects objects, rasm_rhino_gumball_frame* frame) {
        Plane stated = objects.Plane.IfNone(Plane.Unset);
        fixed (Guid* ids = objects.Ids.AsSpan()) {
            return HostNative.rasm_rhino_gumball_frame_read(objects.Document.RuntimeSerialNumber, ids, (nuint)objects.Ids.Count, objects.Plane.IsSome ? &stated : null, frame);
        }
    }
}
