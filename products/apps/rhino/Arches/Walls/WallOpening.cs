using System.Runtime.InteropServices;
using Arches.Viewport.Drawing;
using Rasm.Editing.Properties;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rhino;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Walls;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;

    public static DictionaryCodec<Seq<Placed<MasonryOpening>>> Openings { get; } = DictionaryCodec.Placed<MasonryOpening>(nameof(MasonryOpening), version: 1);

    public static CutSolids<Arch> Cuts { get; } = new(ArchObjects.Definition, "CutWall", version: 2) {
        Solids = Lens<Arch, Seq<Guid>>.New(static arch => arch.Walls, static walls => arch => arch with { Walls = walls }),
        Cut = static (wall, arches, tolerances) => new PartwiseDifference(leaf => Scopes.Transfer(arches.Map(arch =>
            from accepted in IO.lift(() => (arch with { Wall = None, Walls = [] }).Accepted(tolerances.Absolute))
            from through in IO.lift(() => ArchWall.Cutters(leaf, accepted, tolerances))
            from shapes in ArchGeometry.Voids(tolerances, accepted, through)
            select shapes.Values)).Map(static voids => voids.Flatten().Strict())).Run(tolerances, wall),
        Meets = static (wall, arch) => ArchWall.Around(wall, arch).IsSome,
        Coincides = static (one, other, tolerance) => one.Coincides(other, tolerance),
        Title = "Wall opening",
        Told = static notice => Notice.Tell(notice switch {
            CutNotice.SolidGone => "A wall is gone or became part of another solid, so its arches cut nothing until they are given a wall",
            CutNotice.SolidReshaped => "The wall was reshaped, so its openings stay as they are and no longer follow the arches",
            CutNotice.CutterClear => "An arch stands clear of its wall and cuts nothing until it is back",
            CutNotice.CutterStayed { Reason: var reason } => LocalText.Of("The arch stays where it was as its wall changes. {0}", ArchReason.Said(reason)).Local,
            CutNotice.CutRefused { Reason: var reason } => LocalText.Of("The wall keeps its last opening. {0}", ArchReason.Said(reason)).Local,
        }),
        Stated = Some<Func<RhinoDoc, Option<(GeometryBase Whole, Seq<(Guid Id, Arch State)> Cutters)>, Fin<Step<ObjectAttributes>>>>(static (doc, cut) =>
            cut.Traverse(held => Lined(doc, held.Whole, held.Cutters)).As().Map(static rows => Openings.Edit<ObjectAttributes>(_ => rows))),
    };

    private static Fin<Seq<Placed<MasonryOpening>>> Lined(RhinoDoc doc, GeometryBase wall, Seq<(Guid Id, Arch State)> arches)
        => Tolerances.Validated(doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians).Bind(tolerances => {
            double metres = LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters);
            return arches.Traverse(arch => {
                Option<ArchWall> fit = ArchWall.Around(wall, arch.State, tolerances);
                uint work = MemoryMarshal.Read<uint>(arch.Id.ToByteArray());
                return from bays in ArchGeometry.Bays(arch.State)
                       from laid in arch.State.Ring.IsSome ? ArchGeometry.Laid(tolerances, arch.State) : Fin.Succ(Seq<(int Row, ArchStone Stone)>())
                       let stones = laid.ToLookup(static row => row.Row, static row => row.Stone)
                       from lined in bays.Map((bay, row) => (Bay: bay, Row: row)).Filter(held => fit.Exists(around => around.AtBay(held.Row).IsSome))
                           .Traverse(held => ArchGeometry.Lining(tolerances, held.Bay, toSeq(stones[held.Row]), new UnitAddress(held.Row, 0).Element(work), metres)).As()
                       select lined;
            }).As().Map(static rows => rows.Flatten().Strict());
        });

    // --- [READS]

    private static IO<RhinoObject> Found(RhinoDoc doc, Guid id) => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id));

    private static IO<RhinoObject> Owner(RhinoDoc doc, Guid id)
        => Found(doc, id).Bind(found => IO.lift(() => ArchObjects.Definition.OwnerOf(found).ToFin(Fault.Of(RhinoReason.Unsupported, id))));

    public static Arch Current(RhinoDoc doc, Guid owner, Arch arch) {
        Option<ArchWall> wall = ArchWall.Along(Cuts.CutBy(doc, owner, arch).Choose(found => ArchWall.Around(found, arch)).Strict());
        return arch.Wall == wall ? arch : arch with { Wall = wall };
    }

    public static IO<Arch> Check(RhinoDoc doc, RhinoObject wall, Arch arch)
        => IO.lift(() => ArchWall.Around(wall, arch).ToFin(Fault.Of(ArchReason.WallMissed, wall.Id))
            .Bind(fit => (arch with { Wall = Some(fit), Ring = arch.Ring.Map(ring => ring with { Depth = fit.Depth }) })
                .Accepted(doc.ModelAbsoluteTolerance))).OnMainThread;

    public static IO<Func<Arch, Widget>> Preview(RhinoDoc doc, RhinoObject wall)
        => from trial in Cuts.Trial(doc, wall)
           let hidden = Seq(new ObjectLook(new ObjectScope { Objects = [wall.Id] }) { Hidden = true })
           from shown in atomIO(Option<Brep>.None)
           from looks in atomIO(Seq<ObjectLook>())
           from enabled in new ViewConduit(doc) { Presence = ConduitPresence.LiveOnly, Looks = looks }.Enable()
           let cut = fun((Arch arch) =>
               from made in trial(arch).Map(static piece => Some(piece))
                   | @catch(static error => error.IsExpected && !error.IsCancellation, static _ => IO.pure(Option<Brep>.None))
               from held in shown.SwapIO(_ => made)
               from looked in looks.SwapIO(_ => made.IsSome ? hidden : [])
               select made)
           select fun((Arch arch) => GuideDrawing.Opening(arch) + Widget.Deferred(arch with { Wall = None, Walls = [] }, cut(arch), Drawn,
               waiting: () => Drawn(shown.Value), requiredForPresentation: false));

    private static Widget Drawn(Option<Brep> wall)
        => wall.Map(static piece => (ArchPreview.Relief with { Edges = WireframeEdges.All }).Of(piece)).IfNone(Widget.Empty);

    // --- [EDITS]

    public static IO<Unit> Open(RhinoDoc doc, Guid wall, Seq<Guid> arches)
        => Cuts.Open(doc, wall, arches).Bind(opened => IO.lift(() => Fault.Unless(opened > 0, ArchReason.WallMissed, wall)));

    private static IO<Unit> Removed(RhinoDoc doc, Guid arch)
        => from owner in Owner(doc, arch)
           from state in IO.lift(() => ArchObjects.Definition.State(owner))
           from removed in ObjectEdits.Remove(doc, new ObjectTarget.Ids(ArchObjects.Definition.ObjectIds(owner)), Prune.Delete, ObjectModes.Ignored)
           from whole in Cuts.Update(doc, state.Walls)
           select unit;

    // --- [COMMAND]

    private const string RestoreWall = "Restore";
    private const string CommandName = "ArchOpening";

    public static CommandDefinition Definition { get; } = new(CommandName, static run =>
        Pick("Wall to open", Walls, IsWall, wall => Opened(run, wall, ArchObjects.Definition.States(run.Document).Read.Map(static rows => rows.Map(static row => row.Owner.Id).Strict())))
            .Offering(
                (nameof(Arch), doc => Pick("Arch to cut the wall with", ObjectType.Curve | Walls, IsArch, arch => CutWith(run, arch)).Ask(doc)),
                (RestoreWall, doc => Pick("Arch or cut wall to restore", ObjectType.Curve | Walls,
                    static found => IsArch(found) || Cuts.Whole(found).IsSome, id => run.Commit("Restore wall", Cuts.Close(doc, id))).Ask(doc)),
                ("RemoveArch", doc => Pick("Arch to remove", ObjectType.Curve | Walls, IsArch,
                    id => run.Commit("Remove arch", Removed(doc, id))).Ask(doc)),
                ("Update", doc => Pick("Cut wall to update", Walls, static found => Cuts.Whole(found).IsSome,
                    id => run.Commit("Update wall", Cuts.Update(doc, [id], again: true))).Ask(doc)))
            .Ask(run.Document).Flatten()) {
        Presentation = new(CommandName) { Caption = "Opening", Help = "Cut or restore a wall around its arches", Icon = ArchesPlugIn.Icon("Opening") },
    };

    public static IO<Unit> For(RhinoDoc document, Guid arch, bool restore = false)
        => (Macro.Of(Definition, MacroStep.Word(restore ? RestoreWall : nameof(Arch)), MacroStep.Of(arch)) with { Scripted = true }).Run(document, fromMenu: true);

    private static bool IsArch(RhinoObject found) => ArchObjects.Definition.OwnerOf(found).IsSome;

    private static bool IsWall(RhinoObject found) => !found.IsReference && ArchWall.Material(found).IsSucc;

    private static Prompt<IO<T>> Pick<T>(string prompt, ObjectType types, Func<RhinoObject, bool> offered, Func<Guid, IO<T>> then)
        => Prompt.Of(prompt, new ObjectRequest(types) { Filter = Some<GetObjectGeometryFilter>((found, _, _) => offered(found)) },
            picks => IO.pure(then(picks[0].ObjectId)))
            .OnTyped(new Domain<string>.Any(), entered => IO.lift(() => Conversions.Present(Guid.TryParse(entered, out Guid id), id)
                .ToFin(Fault.Of(RhinoReason.Unreadable, entered))).Map(then));

    public static IO<ObjectRevision> AskWall(RhinoDoc doc)
        => Pick("Wall to place the arch in", Walls, IsWall, id => Found(doc, id).Bind(wall =>
            IO.lift(() => Fault.Unless(IsWall(wall), RhinoReason.Unsupported, id).Map(_ => new ObjectRevision(wall.Id, wall.RuntimeSerialNumber))))).Ask(doc).Flatten();

    private static IO<Unit> Opened(CommandRun run, Guid wall, IO<Seq<Guid>> arches)
        => arches.Bind(ids => run.Commit("Opening", Open(run.Document, wall, ids))).OnMainThread;

    private static IO<Unit> CutWith(CommandRun run, Guid arch)
        => from owner in Owner(run.Document, arch)
           from state in IO.lift(() => ArchObjects.Definition.State(owner))
           from walls in Around(run.Document, state)
           from cut in walls is [var only] ? Opened(run, only, IO.pure(Seq(owner.Id)))
               : Pick("Wall to open", Walls, IsWall, wall => Opened(run, wall, IO.pure(Seq(owner.Id)))).Ask(run.Document).Flatten()
           select cut;

    private static IO<Seq<Guid>> Around(RhinoDoc doc, Arch arch) {
        BoundingBox region = new(arch.Stood.Bind(static bay => bay.Contour));
        region.Inflate(doc.ModelAbsoluteTolerance);
        return ObjectTarget.InRegion(new ObjectEnumeratorSettings { ObjectTypeFilter = Walls }, region).In(doc)
            .Map(found => found.Filter(wall => !wall.IsReference && wall.IsNormal && ArchWall.Around(wall, arch).IsSome).Map(static wall => wall.Id).Strict());
    }
}
