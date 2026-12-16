using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Arches.Masonry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;

    // --- [WALLS]

    public static Fin<Brep> Solid(RhinoObject found)
        => found.Geometry switch {
            Brep { IsSolid: true } brep when Arch.Definition.State(found).IsFail => brep,
            Extrusion { IsSolid: true } extrusion => extrusion.ToBrep(),
            _ => Fault.Of(RhinoReason.Unsupported, found.ObjectType),
        };

    public static ArchWall Around(Brep wall, Arch arch) {
        BoundingBox box = Extent(wall, arch);
        return new ArchWall(double.Max(box.Max.Y - (arch.Stilt + double.Abs(arch.Rise)), 0d), box.Max.Z - box.Min.Z);
    }

    private static BoundingBox Extent(Brep wall, Arch arch) => wall.GetBoundingBox(new Plane(arch.Span.Frame.Origin, Vector3d.CrossProduct(arch.Up, arch.Inward), arch.Up));

    private static bool Holds(Brep wall, Arch arch, double tolerance)
        => wall.IsPointInside(arch.Facing.PointAt(0d, double.Abs(arch.Rise) / 2d) + arch.Inward * Extent(wall, arch).Center.Z, tolerance, strictlyIn: false);

    // --- [CUTS]

    private sealed record Opened((PickCapture Target, Brep Held) Wall, (PickCapture Target, Arch Held) Arch, Tolerances Tolerances) {
        public static HistoryKey<Opened> Key { get; } = HistoryKey.Object(Solid).Zip(HistoryKey.Object(Arches.Arch.Definition.State)).Zip(HistoryKey.Doubles).Map(
            static held => new Opened(held.First.First, held.First.Second, Tolerances.Validated(held.Second[0], held.Second[1], held.Second[2]).ThrowIfFail()),
            static opened => ((opened.Wall, opened.Arch), Seq(opened.Tolerances.Absolute, opened.Tolerances.Relative, opened.Tolerances.Angle)));
    }

    private static readonly HistoryDefinition<Opened> s_history = new(Version: 1, Opened.Key, static opened => Cut(opened.Tolerances, opened.Wall.Held, opened.Arch.Held));

    public static HistoryReplay History => s_history;

    private static IO<Seq<GeometryBase>> Cut(Tolerances tolerances, Brep wall, Arch arch)
        => (from voids in Products.Acquired(ArchGeometry.Voids(tolerances, arch, Through(Extent(wall, arch))))
            from cut in new SolidBoolean(SetOperation.Difference).Run(tolerances, new Operands<Brep>([wall], voids.Values))
            select cut.Values.Map(static GeometryBase (piece) => piece).Strict()).Bracket();

    private static Interval Through(BoundingBox box) => new(box.Min.Z - box.Diagonal.Length / 100d, box.Max.Z + box.Diagonal.Length / 100d);

    public static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches)
        => from tolerances in Tolerances.Read(run.Document, Space.Model)
           from cut in arches.FoldM(Seq(wall), (pieces, arch) => Pierced(run, tolerances, pieces, arch)).As()
           select unit;

    private static IO<Seq<Guid>> Pierced(CommandRun run, Tolerances tolerances, Seq<Guid> pieces, Guid arch)
        => from opening in Found(run.Document, arch, Arch.Definition.State)
           from solids in pieces.MapM(piece => Found(run.Document, piece, Solid))
           from opened in solids.Find(solid => Holds(solid.Held, opening.Held, tolerances.Absolute)).Match(
               Some: solid => from stood in Arch.Definition.Edit(run.Document, opening.Object, held => held with { Wall = Around(solid.Held, held) })
                              from moved in Found(run.Document, arch, Arch.Definition.State)
                              from cut in s_history.Run(run.Document, run.Command, new Opened((solid.Capture, solid.Held), (moved.Capture, moved.Held), tolerances), solid.Object.Attributes)
                              from hidden in Products.Accepted(() => run.Document.Objects.Hide(solid.Object.Id, ignoreLayerMode: true))
                              select pieces.Filter(piece => piece != solid.Object.Id) + cut,
               None: () => IO.pure(pieces))
           select opened;

    private static IO<(RhinoObject Object, PickCapture Capture, T Held)> Found<T>(RhinoDoc doc, Guid id, Func<RhinoObject, Fin<T>> read)
        => (from reference in use(() => new ObjRef(doc, id))
            from capture in PickCapture.Of(reference)
            from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from held in IO.lift(() => read(found))
            select (found, capture, held)).Bracket();

    // --- [COMMAND]

    public static CommandDefinition Definition { get; } = new("ArchOpening", new CommandInput.Document(static run =>
        from picked in Prompt.Of("Wall to open", new ObjectRequest(Walls) { Filter = Some<Func<RhinoObject, GeometryBase, ComponentIndex, bool>>(static (found, _, _) => Solid(found).IsSucc) }, static picks => IO.pure(picks[0].ObjectId)).Ask(run.Document)
        from wall in Found(run.Document, picked, Solid)
        from tolerances in Tolerances.Read(run.Document, Space.Model)
        from all in Arch.Found(run.Document)
        let standing = all.Filter(row => Holds(wall.Held, row.Arch, tolerances.Absolute)).Map(static row => row.Object.Id).Strict()
        from opened in standing.IsEmpty
            ? IO.fail<Unit>(Fault.Of(ArchReason.WallMissed, subject: null))
            : Commits.Commit(run.Document, "Opening", Open(run, picked, standing), Some<Redraw>(new Redraw.AllViews(Deferred: true))).Map(static _ => unit)
        select opened)) { History = Some(History) };
}
