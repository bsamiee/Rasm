using System.Numerics;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Input.Custom;
using SuperLinq;

namespace Arches.Masonry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;
    private static readonly ICache<(uint Wall, ArchShape Shape, ArchSpan Span, ArchRow Row, double Pier, double Stilt,
        double Crown, double Absolute, double Angle), Seq<(int Bay, Interval Depth)>> s_crossings = new ConcurrentLruBuilder<
            (uint Wall, ArchShape Shape, ArchSpan Span, ArchRow Row, double Pier, double Stilt, double Crown, double Absolute, double Angle),
            Seq<(int Bay, Interval Depth)>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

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
        BoundingBox world = wall.GetBoundingBox(accurate: true);
        return new ArchWall(box.Max.Y, box.Diagonal.Z) { CrestElevation = world.IsValid ? Some(world.Max.Z) : None };
    }

    private static Arch Stood(Arch arch, ArchWall wall) => arch with { Wall = Some(wall), Ring = arch.Ring.Map(ring => ring with { Depth = wall.Depth }) };

    private static BoundingBox Extent(GeometryBase wall, Arch arch) => wall.GetBoundingBox(new Plane(arch.Span.Frame.Origin, Vector3d.CrossProduct(arch.Up, arch.Inward), arch.Up));

    private static Seq<Line> OpeningAxes(Arch arch, double crown) {
        ProfileLine profile = arch.Ring.IsSome ? arch.Shape.Profile.Bedding : arch.Shape.Profile.Line;
        double floor = -arch.Stilt / arch.Length;
        return Seq(1d, 0.5, 1.5, 0.15, 1.85, 0d, 2d).Map(profile.At)
            .Choose(roof => roof.Imaginary + crown > floor
                ? Some(new Line(arch.At(new Complex(roof.Real, double.Lerp(floor, roof.Imaginary + crown, 0.5))), arch.Inward))
                : None);
    }

    private static bool Within(Arch arch, BoundingBox box, double tolerance)
        => box.IsValid && OpeningAxes(arch, arch.Ring.Map(ring => ring.Crown / arch.Length).IfNone(0d)).Exists(axis =>
            Intersection.LineBox(axis, box, tolerance, out Interval hit) && hit.IncludesParameter(0d));

    private static Option<Interval> Through(Brep wall, Arch bay, double absolute, double angle) {
        BoundingBox box = Extent(wall, bay);
        Interval depths = new(box.Min.Z - 2d * absolute, box.Max.Z + 2d * absolute);
        double crown = bay.Ring.Map(ring => ring.Crown / bay.Length).IfNone(0d);
        return box.IsValid && depths.IncludesParameter(0d) && OpeningAxes(bay, crown).Exists(axis => {
            using LineCurve ray = new(axis.PointAt(depths.T0), axis.PointAt(depths.T1));
            if (!Intersection.CurveBrep(ray, wall, absolute, angle, out double[] intersections) || intersections.Length < 2)
                return false;

            return intersections.Order().Window(2, panel => panel.Length == 2
                && wall.IsPointInside(ray.PointAt(double.Lerp(panel[0], panel[1], 0.5)), absolute, strictlyIn: true)).Any(static inside => inside);
        }) ? Some(depths) : None;
    }

    private static Seq<(int Bay, Interval Depth)> Crossings(Brep wall, Arch arch, double absolute, double angle)
        => arch.Bays.ToOption().Map(bays => {
            BoundingBox box = wall.GetBoundingBox(accurate: false);
            return bays.Map(static (bay, index) => (Bay: bay, Index: index))
                .Filter(row => Within(row.Bay, box, absolute))
                .Choose(row => Through(wall, row.Bay, absolute, angle).Map(depth => (row.Index, depth))).Strict();
        }).IfNone([]);

    private static Seq<(int Bay, Interval Depth)> Crossings(RhinoObject source, Brep wall, Arch arch, double absolute, double angle)
        => s_crossings.GetOrAdd((source.RuntimeSerialNumber, arch.Shape, arch.Span, arch.Row, arch.Pier, arch.Stilt,
            arch.Ring.Map(static ring => ring.Crown).IfNone(0d), absolute, angle), _ => Crossings(wall, arch, absolute, angle));

    public static IO<Arch> Check(RhinoDoc doc, RhinoObject wall, Arch arch)
        => (from target in IO.lift(() => Material(wall))
            from solid in Wall(target)
            from accepted in IO.lift(() => Fault.Unless(!Crossings(wall, solid, arch, doc.ModelAbsoluteTolerance, doc.ModelAngleToleranceRadians).IsEmpty,
                ArchReason.WallMissed, wall.Id))
            from fitted in IO.lift(() => Stood(arch, Around(solid, arch) with { Source = wall.Id }).Accepted(doc.ModelAbsoluteTolerance))
            select fitted).Bracket().OnMainThread;

    public static Option<string> Unavailable(RhinoDoc document, Arch arch) {
        double absolute = document.ModelAbsoluteTolerance;
        double angle = document.ModelAngleToleranceRadians;
        bool Available(RhinoObject item)
            => !item.IsHidden && !item.IsLocked && !item.IsReference && item is not ArchSolidObject
                && item.Geometry.GetBoundingBox(accurate: false) is var box && arch.Bays.ToOption().Exists(bays => bays.Exists(bay => Within(bay, box, absolute)))
                && Material(item).ToOption().Exists(material => material.Match(
                Left: wall => !Crossings(item, wall, arch, absolute, angle).IsEmpty,
                Right: extrusion => Solid(extrusion).ToOption().Exists(wall => {
                    using (wall)
                        return !Crossings(item, wall, arch, absolute, angle).IsEmpty;
                })));

        return arch.Wall.Exists(wall => wall.Source != Guid.Empty && document.Objects.FindId(wall.Source) is { IsHidden: true }) ? "It cuts its wall already"
            : document.Objects.GetObjectList(Walls).Any(Available) ? None
            : "No wall passes through this arch";
    }

    // --- [CUTS]

    private sealed record Opened((PickCapture Target, Either<Brep, Extrusion> Held) Wall, (PickCapture Target, Arch Held) Arch, Tolerances Tolerances) {
        public Option<Seq<(int Bay, Interval Depth)>> Through { get; init; }

        public static HistoryKey<Opened> Key { get; } = HistoryKey.Object(Material).Zip(HistoryKey.Object(Arches.Arch.Definition.State)).Zip(HistoryKey.Doubles).Map(
            static held => held.Second switch {
                [var absolute, var relative, var angle] => Tolerances.Validated(absolute, relative, angle)
                    .Map(tolerances => new Opened(held.First.First, held.First.Second, tolerances)),
                var values => Fault.Of(RhinoReason.Mismatched, values),
            },
            static opened => ((opened.Wall, opened.Arch), Seq(opened.Tolerances.Absolute, opened.Tolerances.Relative, opened.Tolerances.Angle)));
    }

    private static readonly HistoryDefinition<Opened> s_history = new(Version: 1, Opened.Key, static opened => Cut(opened));

    public static HistoryReplay History => s_history;

    private static IO<Seq<GeometryPair>> Cut(Opened opened)
        => (from wall in Wall(opened.Wall.Held)
            let tolerances = opened.Tolerances
            let arch = opened.Arch.Held
            let through = opened.Through.IfNone(() => Crossings(wall, arch, tolerances.Absolute, tolerances.Angle))
            from voids in Scopes.Acquired(ArchGeometry.Voids(tolerances, arch, through))
            from cut in voids.Values.IsEmpty
                ? Calls.Of(wall.DuplicateBrep).Map(static unchanged => new Shapes<Brep>([unchanged]))
                : new SolidBoolean(SetOperation.Difference).Run(tolerances, new Operands<Brep>([wall], voids.Values))
            select cut.Values.Map(static piece => new GeometryPair(piece, None)).Strict()).Bracket();

    public static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches)
        => EditTransaction.Run(transaction => Open(run, wall, arches, transaction));

    internal static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches, EditTransaction transaction)
        => from tolerances in Tolerances.Read(run.Document, Space.Model)
           from cut in arches.FoldM(Seq(wall), (pieces, arch) => Pierced(run, transaction, tolerances, pieces, arch))
           from opened in IO.lift(Fault.Unless(cut != Seq(wall), ArchReason.WallMissed, wall))
           select unit;

    private static IO<Seq<Guid>> Pierced(CommandRun run, EditTransaction transaction, Tolerances tolerances, Seq<Guid> pieces, Guid arch)
        => (from opening in Found(run.Document, arch, Arch.Definition.State)
            from solids in pieces.MapM(piece => from found in Found(run.Document, piece, Material)
                                                from held in Wall(found.Held)
                                                select (found.Object, found.Capture, Held: held))
            let targets = solids.Map(solid => (solid.Object, solid.Capture, solid.Held,
                    Through: Crossings(solid.Object, solid.Held, opening.Held, tolerances.Absolute, tolerances.Angle)))
                .Filter(static solid => !solid.Through.IsEmpty).Strict()
            from opened in targets.Head.Match(
                Some: primary => from extents in IO.lift(() => targets.Map(solid => Around(solid.Held, opening.Held)).Strict())
                               let next = Stood(opening.Held, new ArchWall(extents.Max(static wall => wall.Top), extents.Max(static wall => wall.Depth)) {
                                   Source = primary.Object.Id,
                                   CrestElevation = toSeq(extents.Choose(static wall => wall.CrestElevation).OrderDescending()).Head,
                               })
                               from moved in next == opening.Held ? IO.pure(opening)
                                   : Arch.Definition.Edit(run.Document, opening.Object, _ => next, transaction) >> Found(run.Document, arch, Arch.Definition.State)
                               from cuts in targets.MapM(solid => from cut in transaction.Apply(
                                        s_history.Run(run.Document, run.Command,
                                            new Opened((solid.Capture, solid.Held), (moved.Capture, moved.Held), tolerances) { Through = Some(solid.Through) }, solid.Object.Attributes),
                                        ids => Calls.Each(ids.Map(id => Calls.Accepted(() => run.Document.Objects.Delete(id, quiet: true)))).Map(unit))
                                    from hidden in transaction.Apply(Calls.Accepted(() => run.Document.Objects.Hide(solid.Object.Id, ignoreLayerMode: true)),
                                        _ => Calls.Accepted(() => run.Document.Objects.Show(solid.Object.Id, ignoreLayerMode: true)))
                                    select cut)
                               let consumed = targets.Map(static solid => solid.Object.Id).ToFrozenSet()
                               select pieces.Filter(piece => !consumed.Contains(piece)) + cuts.Flatten().Strict(),
                None: () => IO.pure(pieces))
            select opened).Bracket();

    private static IO<(RhinoObject Object, PickCapture Capture, T Held)> Found<T>(RhinoDoc doc, Guid id, Func<RhinoObject, Fin<T>> read)
        => (from reference in use(() => new ObjRef(doc, id))
            from capture in PickCapture.Of(reference)
            from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from held in IO.lift(() => read(found))
            select (found, capture, held)).Bracket();

    // --- [COMMAND]

    public static IO<Unit> For(RhinoDoc document, Guid arch)
        => (Macro.Of(Definition, new MacroStep.Literal(new ScriptValue.Named(nameof(Arch))), new MacroStep.Literal(ScriptValue.Of(arch)))
            with { FromMenu = true, Scripted = true }).Run(document);

    private static Prompt<(Guid Wall, Option<Guid> Target)> PickWall(Option<Guid> target = default)
        => Prompt.Of("Wall to open", new ObjectRequest(Walls) {
            Filter = Some<GetObjectGeometryFilter>(static (found, _, _) => Material(found).IsSucc),
        }, picks => IO.pure((picks[0].ObjectId, target)));

    public static CommandDefinition Definition { get; } = new("ArchOpening", new CommandInput.Document(static run =>
        (from picked in (PickWall() with {
            Options = PromptOptions.Choose(nameof(Arch), static doc =>
                from id in Prompt.Of("Arch ID", new ValueRequest<string>(new Domain<string>.Any()), static entered =>
                    IO.lift(() => Conversions.Present(Guid.TryParse(entered.Value, out Guid parsed), parsed)
                        .ToFin(Fault.Of(RhinoReason.Unreadable, entered.Value)))).Ask(doc)
                from wall in PickWall(Some(id)).Ask(doc)
                select wall),
        }).Ask(run.Document)
        from target in Found(run.Document, picked.Wall, Material)
        from wall in Wall(target.Held)
        from tolerances in Tolerances.Read(run.Document, Space.Model)
        from arches in picked.Target.Match(
            Some: id => Found(run.Document, id, Arch.Definition.State).Map(static arch => Seq((arch.Object, Arch: arch.Held))),
            None: () => Arch.Found(run.Document))
        let crossing = arches.Filter(row => !Crossings(target.Object, wall, row.Arch, tolerances.Absolute, tolerances.Angle).IsEmpty)
            .Map(static row => row.Object.Id).Strict()
        from exists in IO.lift(Fault.Unless(!crossing.IsEmpty, ArchReason.WallMissed, picked.Wall))
        from opened in run.Commit("Opening", Open(run, picked.Wall, crossing))
        select opened).Bracket())) {
        Presentation = new("ArchOpening") { Caption = "Opening", Help = "Cut a wall with the arches that stand in it", Icon = ArchesPlugIn.Icon("Opening") },
        History = Some(History),
    };
}
