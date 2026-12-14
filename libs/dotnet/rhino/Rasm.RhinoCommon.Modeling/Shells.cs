using Rasm.RhinoCommon.Document.Units;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record OffsetResult(Seq<Brep> Offsets, Seq<Brep> Blends, Seq<Brep> Walls);

public sealed record BlendEdge(BrepEdge Edge, BlendContinuity Continuity) {
    public Option<BrepFace> Face { get; init; }

    public Option<Interval> Domain { get; init; }

    public bool Reversed { get; init; }

    internal Fin<BrepFace> Side
        => Face.Match(
            Some: static held => Fin.Succ(held),
            None: () => toSeq(Edge.AdjacentFaces()) switch {
                [var single] => Edge.Brep.Faces[single],
                var faces => Fault.Of(RhinoReason.Mismatched, nameof(Edge.AdjacentFaces), faces.Count),
            });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Shells {

    // --- [OFFSETS]

    public static IO<OffsetResult> Offset(Tolerances tolerances, Brep brep, double distance, bool solid, bool extend, bool shrink)
        => from answered in IO.lift(() => (Offsets: Brep.CreateOffsetBrep(brep, distance, solid, extend, shrink, tolerances.Absolute, out Brep[] blends, out Brep[] walls), Blends: blends, Walls: walls))
           from parts in Products.Transfer(Seq(
               Products.Many(() => answered.Offsets), Products.Many(() => answered.Blends, required: false), Products.Many(() => answered.Walls, required: false)))
           from oriented in when(solid, IO.lift(() => parts[0].Filter(static offset => offset.SolidOrientation is BrepSolidOrientation.Inward)
               .Iter(static offset => offset.Flip()))).As()
           select new OffsetResult(parts[0], parts[1], parts[2]);

    public static IO<Seq<Brep>> Shell(Tolerances tolerances, Brep brep, Seq<int> removedFaces, double distance)
        => IO.lift(() => brep.Within(ComponentIndexType.BrepFace, removedFaces))
            .Bind(faces => Products.Many(() => Brep.CreateShell(brep, faces, distance, tolerances.Absolute)));

    // --- [BLENDS]

    public static IO<Seq<Brep>> Blend(BlendEdge first, BlendEdge second)
        => IO.lift(() => Faces(first, second)).Bind(faces => Products.Many(() => Brep.CreateBlendSurface(
            faces.First, first.Edge, first.Domain.IfNone(() => first.Edge.Domain), first.Reversed, first.Continuity,
            faces.Second, second.Edge, second.Domain.IfNone(() => second.Edge.Domain), second.Reversed, second.Continuity)));

    public static IO<Curve> BlendShape(BlendEdge first, double t0, BlendEdge second, double t1)
        => IO.lift(() => Faces(first, second)).Bind(faces => Products.Of(() => Brep.CreateBlendShape(
            faces.First, first.Edge, t0, first.Reversed, first.Continuity, faces.Second, second.Edge, t1, second.Reversed, second.Continuity)));

    private static Fin<(BrepFace First, BrepFace Second)> Faces(BlendEdge first, BlendEdge second)
        => (first.Side, second.Side).Apply(static (one, two) => (First: one, Second: two)).As();
}
