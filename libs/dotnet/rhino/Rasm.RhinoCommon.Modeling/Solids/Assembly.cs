namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record TopologyTrim {
    public sealed record Along(int Edge, bool Rev3d, Curve Curve, Option<IsoStatus> Iso) : TopologyTrim;

    public sealed record Singular(int Vertex, Curve Curve, IsoStatus Iso) : TopologyTrim;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record TopologyFace {
    public abstract int Surface { get; init; }

    public sealed record Trimmed(int Surface, bool Reversed, IterableNE<(BrepLoopType Type, IterableNE<TopologyTrim> Trims)> Loops) : TopologyFace;

    public sealed record Planar(int Surface, IterableNE<(BrepLoopType Type, IterableNE<Curve> Boundary)> Loops) : TopologyFace;
}

public sealed record BrepTopology(
    Seq<Surface> Surfaces, Seq<Curve> Curves, Seq<(Point3d Point, Option<double> Tolerance)> Vertices,
    Seq<(int Curve, int Start, int End, Option<Interval> Domain, Option<double> Tolerance)> Edges, Seq<TopologyFace> Faces);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SolidAssembly {

    // --- [TOPOLOGY]

    public static IO<Brep> Build(BrepTopology topology)
        => (from brep in use(static () => new Brep())
            from trims in IO.lift(Declared(brep, topology))
            from computed in IO.lift(brep.SetTrimIsoFlags)
            from assigned in IO.lift(() => trims.Iter(static held => held.Iso.Iter(iso => held.Trim.IsoStatus = iso)))
            from flagged in IO.lift(() => brep.SetTolerancesBoxesAndFlags(
                bLazy: true, bSetVertexTolerances: true, bSetEdgeTolerances: true, bSetTrimTolerances: true,
                bSetTrimIsoFlags: false, bSetTrimTypeFlags: true, bSetLoopTypeFlags: true, bSetTrimBoxes: true))
            from valid in IO.lift(Fault.Unless(brep.IsValidTopology(out string log), RhinoReason.Invalid, log))
            select brep).BracketFail();

    private static Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Declared(Brep brep, BrepTopology topology)
        => from surfaces in Products.Each(topology.Surfaces, (surface, at) => Conversions.Required(Conversions.Present(brep.AddSurface(surface)), at))
           from curves in Products.Each(topology.Curves, (curve, at) => Conversions.Required(Conversions.Present(brep.AddEdgeCurve(curve)), at))
           from vertices in Products.Each(topology.Vertices, (vertex, at) => Conversions.Required(brep.Vertices.Add(vertex.Point, Conversions.Unset(vertex.Tolerance)), at))
           from edges in Products.Each(topology.Edges, (edge, at) =>
               (Picked(vertices, edge.Start, at), Picked(vertices, edge.End, at), Picked(curves, edge.Curve, at))
                   .Apply((start, end, curve) => Conversions.Required(edge.Domain.Match(
                       Some: domain => brep.Edges.Add(start, end, curve, domain, Conversions.Unset(edge.Tolerance)),
                       None: () => brep.Edges.Add(start, end, curve, Conversions.Unset(edge.Tolerance))), at))
                   .As().Flatten())
           from trims in Products.Each(topology.Faces, (face, at) =>
               from surface in Picked(surfaces, face.Surface, at)
               from added in Conversions.Required(brep.Faces.Add(surface), at)
               from declared in Faced((added, vertices, edges, at), face)
               select declared)
           select trims.Flatten();

    private static Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Faced((BrepFace Face, Seq<BrepVertex> Vertices, Seq<BrepEdge> Edges, int At) of, TopologyFace face)
        => face.Switch(
            of,
            trimmed: static (of, trimmed) => {
                of.Face.OrientationIsReversed = trimmed.Reversed;
                return Products.Each(toSeq(trimmed.Loops), (loop, _) =>
                        Conversions.Required(of.Face.Brep.Loops.Add(loop.Type, of.Face), of.At).Bind(added =>
                            Products.Each(toSeq(loop.Trims), (trim, _) => Trimmed((added, of.Vertices, of.Edges, of.At), trim))))
                    .Map(static loops => loops.Flatten());
            },
            planar: static (of, planar) => Products.Each(toSeq(planar.Loops), (loop, _) =>
                    Conversions.Required(of.Face.Brep.Loops.AddPlanarFaceLoop(of.Face.FaceIndex, loop.Type, loop.Boundary), of.At))
                .Map(static _ => Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>()));

    private static Fin<(BrepTrim Trim, Option<IsoStatus> Iso)> Trimmed((BrepLoop Loop, Seq<BrepVertex> Vertices, Seq<BrepEdge> Edges, int At) of, TopologyTrim trim)
        => trim.Switch(
            of,
            along: static (of, along) =>
                from edge in Picked(of.Edges, along.Edge, of.At)
                from curve in Conversions.Required(Conversions.Present(of.Loop.Brep.AddTrimCurve(along.Curve)), of.At)
                from added in Conversions.Required(of.Loop.Brep.Trims.Add(edge, along.Rev3d, of.Loop, curve), of.At)
                select (Trim: added, along.Iso),
            singular: static (of, singular) =>
                from vertex in Picked(of.Vertices, singular.Vertex, of.At)
                from curve in Conversions.Required(Conversions.Present(of.Loop.Brep.AddTrimCurve(singular.Curve)), of.At)
                from added in Conversions.Required(of.Loop.Brep.Trims.AddSingularTrim(vertex, of.Loop, singular.Iso, curve), of.At)
                select (Trim: added, Iso: Some(singular.Iso)));

    private static Fin<T> Picked<T>(Seq<T> rows, int index, int at)
        => rows.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, (Type: typeof(T), Index: index, rows.Count), at));

    // --- [EXTRUSIONS]

    public static IO<Extrusion> ProfiledExtrusion(Plane plane, double height, Curve outerProfile, Seq<Curve> innerProfiles, bool cap)
        => (from made in use(static () => new Extrusion())
            from pathed in Products.Accepted(() => made.SetPathAndUp(plane.PointAt(0d, 0d, Math.Min(height, 0d)), plane.PointAt(0d, 0d, Math.Max(height, 0d)), plane.YAxis))
            let toProfilePlane = Transform.PlaneToPlane(plane, Plane.WorldXY)
            from bounded in use(Edits.Transformed(outerProfile, toProfilePlane)).Bind(profile => Products.Accepted(() => made.SetOuterProfile(profile, cap))).Bracket()
            from added in Products.Each(innerProfiles.Map(inner => use(Edits.Transformed(inner, toProfilePlane))
                .Bind(profile => Products.Accepted(() => made.AddInnerProfile(profile))).Bracket()))
            from valid in IO.lift(Fault.Unless(made.IsValidWithLog(out string log), RhinoReason.Invalid, log))
            select made).BracketFail();
}
