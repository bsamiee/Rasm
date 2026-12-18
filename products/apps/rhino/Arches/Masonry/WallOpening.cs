using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Input.Custom;

namespace Arches.Masonry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;

    // --- [WALLS]

    private static Fin<Either<Brep, Extrusion>> Material(RhinoObject found)
        => found.Geometry switch {
            Brep { IsSolid: true } wall when found is not ArchSolidObject => Left<Brep, Extrusion>(wall),
            Extrusion { IsSolid: true } wall => Right<Brep, Extrusion>(wall),
            _ => Fault.Of(RhinoReason.Unsupported, found.ObjectType),
        };

    public static Fin<Brep> Solid(Extrusion wall) => Conversions.Required(wall.ToBrep(splitKinkyFaces: true), subject: wall.ObjectType);

    private static IO<Brep> Wall(Either<Brep, Extrusion> material) => material.Match(Left: static brep => IO.pure(brep), Right: static extrusion => Scopes.Acquired(IO.lift(() => Solid(extrusion))));

    public static double Thickness(RhinoObject found, Plane face) => found.Geometry.GetBoundingBox(face).Diagonal.Z;

    public static bool Walled(RhinoObject found, Option<Plane> face)
        => face.Exists(plane => plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, found.Document?.ModelAngleToleranceRadians ?? RhinoMath.DefaultAngleTolerance))
            && Material(found).IsSucc;

    public static ArchWall Around(GeometryBase wall, Arch arch) {
        BoundingBox box = Extent(wall, arch);
        return new ArchWall(box.Max.Y, box.Diagonal.Z);
    }

    private static Arch Stood(Arch arch, ArchWall wall) => arch with { Wall = Some(wall), Ring = arch.Ring.Map(ring => ring with { Depth = wall.Depth }) };

    private static BoundingBox Extent(GeometryBase wall, Arch arch) => wall.GetBoundingBox(new Plane(arch.Span.Frame.Origin, Vector3d.CrossProduct(arch.Up, arch.Inward), arch.Up));

    private static Option<Line> OpeningAxis(Arch arch)
        => (arch.Stilt + arch.Shape.Profile.Rise * arch.Length + arch.Ring.Map(static ring => ring.Crown).IfNone(0d)) is > 0d and var height
            ? Some(new Line(arch.Span.Frame.Origin + arch.Up * (height / 2d), arch.Inward))
            : None;

    private static bool Within(Arch arch, BoundingBox box, double tolerance)
        => OpeningAxis(arch).Exists(axis =>
            Intersection.LineBox(axis, box, tolerance, out Interval hit) && hit.IncludesParameter(0d));

    private static Option<Interval> Through(Brep wall, Arch bay, double absolute, double angle)
        => OpeningAxis(bay).Bind(axis => {
            BoundingBox box = Extent(wall, bay);
            Interval depths = new(box.Min.Z - absolute, box.Max.Z + absolute);
            if (!box.IsValid || !depths.IncludesParameter(0d))
                return None;

            using LineCurve ray = new(axis.PointAt(depths.T0), axis.PointAt(depths.T1));
            if (!Intersection.CurveBrep(ray, wall, absolute, angle, out double[] intersections) || intersections.Length < 2)
                return None;

            Seq<double> sorted = toSeq(intersections.Order()).Strict();
            return sorted.Zip(sorted.Tail).Exists(panel => wall.IsPointInside(ray.PointAt(double.Lerp(panel.First, panel.Second, 0.5)), absolute, strictlyIn: true))
                ? Some(depths) : None;
        });

    private static bool Holds(Brep wall, Arch arch, double absolute, double angle) {
        BoundingBox box = wall.GetBoundingBox(accurate: false);
        return arch.Stood.Exists(bay => Within(bay, box, absolute) && Through(wall, bay, absolute, angle).IsSome);
    }

    public static IO<Unit> Check(RhinoDoc doc, RhinoObject wall, Arch arch)
        => (from target in IO.lift(() => Material(wall))
            from solid in Wall(target)
            from accepted in IO.lift(() => Fault.Unless(Holds(solid, arch, doc.ModelAbsoluteTolerance, doc.ModelAngleToleranceRadians),
                ArchReason.WallMissed, wall.Id))
            select accepted).Bracket().OnMainThread;

    public static Option<string> Unavailable(RhinoDoc document, Arch arch) {
        double absolute = document.ModelAbsoluteTolerance;
        double angle = document.ModelAngleToleranceRadians;
        bool Crosses(Brep wall) => Holds(wall, arch, absolute, angle);
        bool Available(RhinoObject item)
            => !item.IsHidden && !item.IsLocked && !item.IsReference && item is not ArchSolidObject
                && item.Geometry.GetBoundingBox(accurate: false) is var box && arch.Stood.Exists(bay => Within(bay, box, absolute))
                && Material(item).ToOption().Exists(material => material.Match(
                Left: Crosses,
                Right: extrusion => Solid(extrusion).ToOption().Exists(wall => {
                    using (wall)
                        return Crosses(wall);
                })));

        return arch.Wall.Exists(wall => wall.Source != Guid.Empty && document.Objects.FindId(wall.Source) is { IsHidden: true }) ? "It cuts its wall already"
            : document.Objects.GetObjectList(Walls).Any(Available) ? None
            : "No wall passes through this arch";
    }

    // --- [CUTS]

    private sealed record Opened((PickCapture Target, Either<Brep, Extrusion> Held) Wall, (PickCapture Target, Arch Held) Arch, Tolerances Tolerances) {
        public static HistoryKey<Opened> Key { get; } = HistoryKey.Object(Material).Zip(HistoryKey.Object(Arches.Arch.Definition.State)).Zip(HistoryKey.Doubles).Map(
            static held => held.Second switch {
                [var absolute, var relative, var angle] => Tolerances.Validated(absolute, relative, angle)
                    .Map(tolerances => new Opened(held.First.First, held.First.Second, tolerances)),
                var values => Fault.Of(RhinoReason.Mismatched, values),
            },
            static opened => ((opened.Wall, opened.Arch), Seq(opened.Tolerances.Absolute, opened.Tolerances.Relative, opened.Tolerances.Angle)));
    }

    private static readonly HistoryDefinition<Opened> s_history = new(Version: 1, Opened.Key, static opened => Cut(opened.Tolerances, opened.Wall.Held, opened.Arch.Held));

    public static HistoryReplay History => s_history;

    private static IO<Seq<GeometryPair>> Cut(Tolerances tolerances, Either<Brep, Extrusion> material, Arch arch)
        => (from wall in Wall(material)
            from voids in Scopes.Acquired(ArchGeometry.Voids(tolerances, arch,
                bay => Through(wall, bay, tolerances.Absolute, tolerances.Angle)))
            from cut in voids.Values.IsEmpty
                ? Calls.Of(wall.DuplicateBrep).Map(static unchanged => new Shapes<Brep>([unchanged]))
                : new SolidBoolean(SetOperation.Difference).Run(tolerances, new Operands<Brep>([wall], voids.Values))
            select cut.Values.Map(static piece => new GeometryPair(piece, None)).Strict()).Bracket();

    public static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches)
        => from tolerances in Tolerances.Read(run.Document, Space.Model)
           from cut in arches.FoldM(Seq(wall), (pieces, arch) => Pierced(run, tolerances, pieces, arch))
           from opened in IO.lift(Fault.Unless(cut != Seq(wall), ArchReason.WallMissed, wall))
           select unit;

    private static IO<Seq<Guid>> Pierced(CommandRun run, Tolerances tolerances, Seq<Guid> pieces, Guid arch)
        => (from opening in Found(run.Document, arch, Arch.Definition.State)
            from solids in pieces.MapM(piece => from found in Found(run.Document, piece, Material)
                                                from held in Wall(found.Held)
                                                select (found.Object, found.Capture, Held: held))
            from opened in solids.Find(solid => Holds(solid.Held, opening.Held, tolerances.Absolute, tolerances.Angle)).Match(
                Some: solid => from stood in Arch.Definition.Edit(run.Document, opening.Object,
                                   held => Stood(held, Around(solid.Held, held) with { Source = solid.Object.Id }))
                               from moved in Found(run.Document, arch, Arch.Definition.State)
                               from cut in s_history.Run(run.Document, run.Command,
                                   new Opened((solid.Capture, solid.Held), (moved.Capture, moved.Held), tolerances), solid.Object.Attributes)
                               from hidden in Calls.Accepted(() => run.Document.Objects.Hide(solid.Object.Id, ignoreLayerMode: true))
                               select pieces.Filter(piece => piece != solid.Object.Id) + cut,
                None: () => IO.pure(pieces))
            select opened).Bracket();

    private static IO<(RhinoObject Object, PickCapture Capture, T Held)> Found<T>(RhinoDoc doc, Guid id, Func<RhinoObject, Fin<T>> read)
        => (from reference in use(() => new ObjRef(doc, id))
            from capture in PickCapture.Of(reference)
            from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from held in IO.lift(() => read(found))
            select (found, capture, held)).Bracket();

    // --- [COMMAND]

    public static CommandDefinition Definition { get; } = new("ArchOpening", new CommandInput.Document(static run =>
        from picked in Prompt.Of("Wall to open", new ObjectRequest(Walls) { Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Material(found).IsSucc) },
            static picks => IO.pure(picks[0].ObjectId)).Ask(run.Document)
        from found in Found(run.Document, picked, Material)
        from wall in Wall(found.Held)
        from tolerances in Tolerances.Read(run.Document, Space.Model)
        from all in Arch.Found(run.Document)
        let standing = all.Filter(row => Holds(wall, row.Arch, tolerances.Absolute, tolerances.Angle)).Map(static row => row.Object.Id).Strict()
        from stands in IO.lift(Fault.Unless(!standing.IsEmpty, ArchReason.WallMissed, picked))
        from opened in run.Commit("Opening", Open(run, picked, standing))
        select opened)) {
        Presentation = new("ArchOpening") { Caption = "Opening", Help = "Cut a wall with the arches that stand in it", Icon = ArchesPlugIn.Icon("Opening") },
        History = Some(History),
    };
}
