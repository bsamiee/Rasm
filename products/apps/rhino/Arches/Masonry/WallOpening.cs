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

    public static ArchWall Around(Brep wall, Arch arch)
        => Extent(wall, arch) switch { var box => new ArchWall(double.Max(box.Max.Y - (arch.Stilt + double.Abs(arch.Rise)), 0d), box.Max.Z - box.Min.Z) };

    private static BoundingBox Extent(Brep wall, Arch arch) => wall.GetBoundingBox(new Plane(arch.Span.Frame.Origin, Vector3d.CrossProduct(arch.Up, arch.Inward), arch.Up));

    private static bool Holds(Brep wall, Arch arch, double tolerance)
        => Extent(wall, arch) switch {
            var box => wall.IsPointInside(arch.Facing.PointAt(0d, double.Abs(arch.Rise) / 2d) + arch.Inward * ((box.Min.Z + box.Max.Z) / 2d), tolerance, strictlyIn: false),
        };

    // --- [CUTS]

    public static HistoryDefinition<(((PickCapture Target, Brep Held) First, (PickCapture Target, Arch Held) Second) First, Tolerances Second)> History { get; } = new(
        Version: 1,
        HistoryKey.Object(Solid).Zip(HistoryKey.Object(Arch.Definition.State)).Zip(HistoryKey.Doubles.Map(
            static held => Tolerances.Validated(held[0], held[1], held[2]).ThrowIfFail(),
            static tolerances => Seq(tolerances.Absolute, tolerances.Relative, tolerances.Angle))),
        static inputs => Cut(inputs.Second, inputs.First.First.Held, inputs.First.Second.Held).Map(static pieces => pieces.Map(static GeometryBase (piece) => piece)));

    private static IO<Seq<Brep>> Cut(Tolerances tolerances, Brep wall, Arch arch)
        => Extent(wall, arch) switch {
            var box => (from voids in Products.Acquired(ArchGeometry.Voids(tolerances, arch, new Interval(box.Min.Z - box.Diagonal.Length / 100d, box.Max.Z + box.Diagonal.Length / 100d)))
                        from cut in new SolidBoolean(SetOperation.Difference).Run(tolerances, new Operands<Brep>([wall], voids.Values))
                        select cut.Values).Bracket(),
        };

    public static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches)
        => from tolerances in Tolerances.Read(run.Document, Space.Model)
           from cut in arches.FoldM(Seq(wall), (pieces, arch) => Opened(run, tolerances, pieces, arch)).As()
           select unit;

    private static IO<Seq<Guid>> Opened(CommandRun run, Tolerances tolerances, Seq<Guid> pieces, Guid arch)
        => from opening in Found(run.Document, arch, Arch.Definition.State)
           from solids in pieces.MapM(piece => Found(run.Document, piece, Solid).Map(found => (Id: piece, found.Capture, found.Held)))
           from opened in solids.Find(solid => Holds(solid.Held, opening.Held, tolerances.Absolute)).Match(
               Some: solid => from stood in Arch.Definition.Edit(run.Document, opening.Object, held => held with { Wall = Around(solid.Held, held) })
                              from moved in Found(run.Document, arch, Arch.Definition.State)
                              from attributes in IO.lift(() => Conversions.Required(run.Document.Objects.FindId(solid.Id), subject: solid.Id).Map(static found => found.Attributes))
                              from cut in History.Run(run.Document, run.Command, (((solid.Capture, solid.Held), (moved.Capture, moved.Held)), tolerances), attributes)
                              from hidden in Products.Accepted(() => run.Document.Objects.Hide(solid.Id, ignoreLayerMode: true))
                              select pieces.Filter(piece => piece != solid.Id) + cut,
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
        from all in new ObjectTarget.All(new ObjectEnumeratorSettings { ObjectTypeFilter = ObjectType.Curve | ObjectType.Brep }).In(run.Document)
        let standing = all.Filter(found => Arch.Definition.State(found).Exists(arch => Holds(wall.Held, arch, tolerances.Absolute))).Map(static found => found.Id).Strict()
        from opened in standing.IsEmpty
            ? IO.fail<Unit>(Fault.Of(ArchReason.WallMissed, subject: null))
            : Commits.Commit(run.Document, "Opening", Open(run, picked, standing), Some<Redraw>(new Redraw.AllViews(Deferred: true))).Map(static _ => unit)
        select opened)) { History = Some<HistoryReplay>(History) };
}
