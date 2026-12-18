using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Input.Gumballs;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union GumballShape(Line, Plane, Arc, Circle, Ellipse, Curve, Extrusion, Light, Hatch, BoundingBox, Box);

public closed record GumballSource {
    public sealed record Shape(GumballShape Of) : GumballSource;

    public sealed record Geometry(GeometryBase Of) : GumballSource {
        public Plane Plane { get; init; } = Plane.WorldXY;
    }

    public sealed record Objects(RhinoDoc Document, Seq<Guid> Ids) : GumballSource {
        public Option<Plane> Plane { get; init; }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GumballFrames {
    public static IO<GumballFrame> Of(GumballSource source)
        => (source switch {
            GumballSource.Shape { Of: var shape } => use(static () => new GumballObject()).Bind(gumball => Calls.Accepted(() => shape switch {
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
            }).Map(_ => gumball.Frame)).Bracket(),
            GumballSource.Geometry held => IO.lift(() => Bounded(held.Plane, Seq(held.Of))),
            GumballSource.Objects objects => IO.lift(() => Read(objects)),
        }).OnMainThread;

    internal static GumballFrame Raised(rhino_gumball_frame frame) => new() { Plane = frame.plane, ScaleGripDistance = frame.scale_grip_distance, ScaleMode = frame.scale_mode };

    internal static rhino_gumball_frame Lowered(GumballFrame frame) => new() { plane = frame.Plane, scale_grip_distance = frame.ScaleGripDistance, scale_mode = frame.ScaleMode };

    private static Fin<GumballFrame> Read(GumballSource.Objects objects)
        => (objects.Plane.IsNone && objects.Ids.Count is 1
                ? Optional(objects.Document.Objects.FindId(objects.Ids[0])).Bind(static held => held.AlignedGumballFrame)
                : None)
            .Match(Some: static aligned => aligned, None: () =>
                ReadNative(objects).BindFail(error => error.Only(RhinoReason.Unavailable) ? ReadManaged(objects) : error));

    private static Fin<GumballFrame> ReadManaged(GumballSource.Objects objects)
        => from found in Calls.Each(objects.Ids, (id, index) => Conversions.Required(objects.Document.Objects.FindId(id), subject: (id, index)))
           from frame in Bounded(objects.Plane.IfNone(Plane.WorldXY), found.Map(static item => item.Geometry))
           select frame;

    private static Fin<GumballFrame> Bounded(Plane plane, Seq<GeometryBase> geometry) {
        BoundingBox bounds = geometry.Map(shape => shape.GetBoundingBox(plane)).Fold(BoundingBox.Empty,
            static (result, box) => BoundingBox.Union(result, box));
        using GumballObject gumball = new();
        return !bounds.IsValid ? Fault.Of(RhinoReason.Invalid, bounds)
            : gumball.SetFromBoundingBox(plane, bounds) ? gumball.Frame
            : Fault.Of(RhinoReason.Declined, bounds);
    }

    private static unsafe Fin<GumballFrame> ReadNative(GumballSource.Objects objects)
        => Native.Available
            ? Native.Value<rhino_gumball_frame>((objects.Document.RuntimeSerialNumber, objects.Ids), frame => Native.Sent(objects.Plane, plane => {
                ReadOnlySpan<Guid> ids = objects.Ids.AsSpan();
                fixed (Guid* pinned = ids)
                    return HostNative.rhino_gumball_frame_read(objects.Document.RuntimeSerialNumber, pinned, (nuint)ids.Length, plane, frame);
            }), objects.Document).Map(Raised)
            : Fault.Of(RhinoReason.Unavailable, objects.Document.RuntimeSerialNumber);
}
