using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Arches.Viewport.Drawing;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing.Properties;
using Rasm.Masonry;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Walls;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CutArch(Guid Id, Arch State);

internal sealed record WallCuts(Guid Wall, Seq<CutArch> Arches, Seq<Point3d> Corners);

internal sealed record CutWall(WallCuts Cuts, GeometryBase Whole) {
    private static readonly DictionaryCodec<WallCuts> s_cuts = DictionaryCodec.Json<WallCuts>(nameof(WallCuts), version: 1);

    private static readonly ICache<uint, Option<CutWall>> s_walls = new ConcurrentLruBuilder<uint, Option<CutWall>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static DictionaryCodec<CutWall> Codec { get; } = new(nameof(CutWall), 1,
        static wall => s_cuts.Encode(wall.Cuts).Bind(stored =>
            Fault.Unless(stored.Set(nameof(Whole), wall.Whole), RhinoReason.Unwritable, wall.Cuts.Wall).Map(_ => stored)),
        static stored => from cuts in s_cuts.Decode(stored)
                         from whole in stored.Required<GeometryBase>(nameof(Whole))
                         select new CutWall(cuts, whole)) {
        Transformed = Some<Func<CutWall, Transform, Fin<CutWall>>>(static (wall, motion) => wall.Moved(motion)),
    };

    public static DictionaryCodec<Seq<Placed<MasonryOpening>>> Openings { get; } = DictionaryCodec.Placed<MasonryOpening>(nameof(MasonryOpening), version: 1);

    public Transform Motion { get; private init; } = Transform.Identity;

    public static Option<CutWall> Of(RhinoObject wall)
        => wall.Geometry is Brep { HasUserData: true } or Extrusion { HasUserData: true }
            ? s_walls.GetOrAdd(wall.RuntimeSerialNumber, _ => Codec.Read(wall.Geometry).ToOption().Flatten()) : None;

    public static Seq<Point3d> CornersOf(GeometryBase wall)
        => wall switch {
            Brep brep => toSeq(brep.Vertices.Select(static vertex => vertex.Location)).Strict(),
            Extrusion extrusion => WallFit.Solid(extrusion).ToOption().Map(static solid => {
                using Brep owned = solid;
                return CornersOf(owned);
            }).IfNone([]),
            _ => [],
        };

    public bool Shapes(GeometryBase wall, double tolerance) {
        Seq<Point3d> corners = CornersOf(wall);
        return corners.Count == Cuts.Corners.Count
            && corners.Zip(Cuts.Corners).ForAll(pair => pair.First.DistanceTo(Motion * pair.Second) <= tolerance);
    }

    public bool Holds(Seq<CutArch> arches)
        => Motion == Transform.Identity && Cuts.Arches.Count == arches.Count
            && arches.ForAll(arch => Cuts.Arches.Exists(known => known.Id == arch.Id && known.State.Coincides(arch.State, 0d)));

    private Fin<CutWall> Moved(Transform motion) {
        GeometryBase whole = Whole.Duplicate();
        return Fault.Unless(whole.Transform(motion), RhinoReason.Declined, motion).Map(_ => this with { Whole = whole, Motion = motion });
    }
}

internal sealed record WallChanges {
    private static readonly ConditionalWeakTable<RhinoDoc, Atom<WallChanges>> s_documents = [];

    public HashSet<Guid> Touched { get; private init; }
    public HashSet<Guid> Unsettled { get; private init; }

    public static Atom<WallChanges> In(RhinoDoc doc) => s_documents.GetValue(doc, static _ => Atom(new WallChanges()));

    public Option<WallChanges> Changed(Seq<Guid> walls)
        => walls.IsEmpty && Unsettled.IsEmpty ? None : Some(this with { Touched = Touched.TryAddRange(walls).TryAddRange(Unsettled), Unsettled = [] });

    public Option<WallChanges> Reverted(Seq<Guid> walls)
        => walls.IsEmpty ? None : Some(this with { Unsettled = Unsettled.TryAddRange(walls) });

    public WallChanges Settled(Seq<Guid> walls) => this with { Touched = Touched.RemoveRange(walls), Unsettled = Unsettled.RemoveRange(walls) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;

    // --- [READS]

    private static Option<RhinoObject> Live(RhinoDoc doc, Guid id)
        => Optional(doc.Objects.FindId(id)).Filter(static found => !found.IsDeleted);

    private static IO<RhinoObject> Found(RhinoDoc doc, Guid id)
        => IO.lift(() => Live(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id)));

    private static IO<RhinoObject> Owner(RhinoDoc doc, Guid id)
        => Found(doc, id).Bind(found => IO.lift(() => ArchObjects.Definition.OwnerOf(found).ToFin(Fault.Of(RhinoReason.Unsupported, id))));

    private static IO<Seq<(RhinoObject Owner, Arch State)>> Listing(RhinoDoc doc, Guid wall)
        => ArchObjects.Definition.States(doc).Read.Map(rows => rows.Filter(row => row.State.Walls.Exists(wall.Equals)).Strict());

    private static bool Broken(RhinoDoc doc, Guid arch)
        => Live(doc, arch).Exists(static owner => ArchObjects.Definition.HasState(owner) && ArchObjects.Definition.State(owner).IsFail);

    private static Seq<RhinoObject> CutBy(RhinoDoc doc, Guid owner, Arch arch)
        => arch.Walls.Choose(id => Live(doc, id)).Filter(wall => CutWall.Of(wall).Exists(cut =>
            cut.Cuts.Wall == wall.Id && cut.Cuts.Arches.Exists(held => held.Id == owner))).Strict();

    public static bool CutExists(RhinoDoc doc, Guid owner, Arch arch) => !CutBy(doc, owner, arch).IsEmpty;

    public static Arch Current(RhinoDoc doc, Guid owner, Arch arch) {
        Option<ArchWall> wall = ArchWall.Along(CutBy(doc, owner, arch).Choose(found => WallFit.Around(found, arch)).Strict())
            || arch.Wall.Filter(static held => held.Source == Guid.Empty);
        return arch.Wall == wall ? arch : arch with { Wall = wall };
    }

    public static IO<Arch> Check(RhinoDoc doc, RhinoObject wall, Arch arch)
        => IO.lift(() => WallFit.Around(wall, arch).ToFin(Fault.Of(ArchReason.WallMissed, wall.Id))
            .Bind(fit => (arch with { Wall = Some(fit), Ring = arch.Ring.Map(ring => ring with { Depth = fit.Depth }) })
                .Accepted(doc.ModelAbsoluteTolerance))).OnMainThread;

    // --- [GEOMETRY]

    private static IO<Seq<Brep>> CutComponent(Interior.Solid wall, Seq<Arch> arches, Tolerances tolerances)
        => Scopes.Acquired(Scopes.Transfer(arches.Map(arch =>
                from accepted in IO.lift(() => (arch with { Wall = None, Walls = [] }).Accepted(tolerances.Absolute))
                from through in IO.lift(() => WallFit.Cutters(wall, accepted, tolerances))
                from shapes in ArchGeometry.Voids(tolerances, accepted, through)
                select shapes.Values))
                .Map(static voids => voids.Flatten().Strict()))
            .Bind(cutters => cutters.IsEmpty
                ? Calls.Of(wall.Brep.DuplicateBrep).Map(static whole => Seq(whole))
                : new SolidBoolean(SetOperation.Difference) { Prepare = true }.Run(tolerances, new Operands<Brep>([wall.Brep], cutters))
                    .Map(static cut => cut.Values)).Bracket();

    private static IO<Brep> Carved(Interior.Solid wall, Seq<Arch> arches, Tolerances tolerances)
        => (from components in Scopes.Acquired(BrepCut.Disjoint.Run(tolerances, wall.Brep))
            from pieces in Scopes.Acquired(Scopes.Transfer(components.Values.Map(piece => IO.lift(() => Interior.Solid.Validated(piece))
                    .Bind(solid => CutComponent(solid, arches, tolerances))))
                .Map(static cuts => cuts.Flatten().Strict()))
            from valid in IO.lift(() => Fault.Unless(!pieces.IsEmpty && pieces.ForAll(static piece => piece.IsSolid && piece.IsValid),
                RhinoReason.Declined, nameof(WallOpening)))
            from whole in BrepCombination.Appended.Single(tolerances, pieces)
            select whole).Bracket();

    public static IO<Func<Arch, Widget>> Preview(RhinoDoc doc, RhinoObject wall)
        => from tolerances in Tolerances.Read(doc, Space.Model)
           from whole in Scopes.Acquired(Calls.Copied(CutWall.Of(wall).Map(static cut => cut.Whole).IfNone(() => wall.Geometry)))
           from material in IO.lift(() => WallFit.Material(whole))
           from solid in WallFit.Solid(material)
           let standing = CutWall.Of(wall).Map(static cut => cut.Cuts.Arches.Map(static held => held.State)).IfNone([])
           let hidden = Seq(new ObjectLook(new ObjectScope { Objects = [wall.Id] }) { Hidden = true })
           from shown in atomIO(Option<Brep>.None)
           from looks in atomIO(Seq<ObjectLook>())
           from enabled in new ViewConduit(doc) { Presence = ConduitPresence.LiveOnly, Looks = looks }.Enable()
           let cut = fun((Arch arch) =>
               from made in Carved(solid, standing.Add(arch), tolerances).Map(static piece => Some(piece))
                   | @catch(static error => error.IsExpected && !error.IsCancellation, static _ => IO.pure(Option<Brep>.None))
               from held in shown.SwapIO(_ => made)
               from looked in looks.SwapIO(_ => made.IsSome ? hidden : [])
               select made)
           select fun((Arch arch) => GuideDrawing.Opening(arch) + Widget.Deferred(arch with { Wall = None, Walls = [] }, cut(arch), Drawn,
               waiting: () => Drawn(shown.Value), requiredForPresentation: false));

    private static Widget Drawn(Option<Brep> wall)
        => wall.Map(static piece => (ArchPreview.Relief with { Edges = new WireframeEdges.All() }).Of(piece)).IfNone(Widget.Empty);

    // --- [UPDATES]

    public static IO<Unit> Update(RhinoDoc doc, Seq<Guid> walls, bool again = false)
        => Commits.Commit(doc, "Wall opening",
            from prior in WallChanges.In(doc).ValueIO
            from present in IO.lift(() => walls.Distinct().Choose(id => Live(doc, id)).Strict())
            from claimed in present.IterM(wall => Claimed(doc, wall))
            from followed in Followed(doc, present)
            from cut in present.IterM(wall => Recut(doc, wall, again))
            from settled in WallChanges.In(doc).SwapIO(_ => prior.Settled(walls))
            select unit, new Redraw.Silent()).OnMainThread;

    private static IO<Unit> Linked(RhinoDoc doc, RhinoObject owner, Func<Seq<Guid>, Seq<Guid>> change)
        => ArchObjects.Definition.Edit(doc, owner, state => state with { Walls = change(state.Walls).Distinct().Strict() });

    private static IO<Unit> Claimed(RhinoDoc doc, RhinoObject wall)
        => CutWall.Of(wall).Filter(cut => cut.Cuts.Wall != wall.Id).Match(
            Some: cut => Listing(doc, cut.Cuts.Wall).Bind(rows => rows
                .Filter(row => !cut.Cuts.Arches.Exists(held => held.Id == row.Owner.Id) && WallFit.Around(wall, row.State).IsSome)
                .IterM(row => Linked(doc, row.Owner, held => held.Filter(id => id != cut.Cuts.Wall).Add(wall.Id)))),
            None: static () => unitIO);

    private static IO<Unit> Followed(RhinoDoc doc, Seq<RhinoObject> walls)
        => toSeq(walls.Bind(static wall => CutWall.Of(wall).Filter(cut => cut.Cuts.Wall == wall.Id && cut.Motion != Transform.Identity).ToSeq()
                .Bind(static cut => cut.Cuts.Arches.Map(held => (Held: held, cut.Motion))))
            .DistinctBy(static row => row.Held.Id))
            .IterM(row => (from owner in Live(doc, row.Held.Id)
                           from state in ArchObjects.Definition.State(owner).ToOption()
                           where state.Coincides(row.Held.State, doc.ModelAbsoluteTolerance)
                               && CutBy(doc, owner.Id, state).ForAll(wall => CutWall.Of(wall).Exists(cut => cut.Motion == row.Motion))
                           select ArchObjects.Definition.Edit(doc, owner, held => held.Moved(row.Motion))
                               | @catch(static error => error.HasReason(ArchReason.ShapeChanged), static _ => unitIO)).IfNone(unitIO));

    private static IO<Unit> Recut(RhinoDoc doc, RhinoObject wall, bool again) {
        Option<CutWall> stored = CutWall.Of(wall);
        Option<CutWall> cut = stored.Filter(held => held.Cuts.Wall == wall.Id);
        return from listed in Listing(doc, wall.Id)
               let held = listed.Filter(row => cut.Exists(prior => prior.Cuts.Arches.Exists(known => known.Id == row.Owner.Id))
                   || WallFit.Around(wall, row.State).IsSome).Strict()
               from freed in listed.Filter(row => !held.Exists(kept => kept.Owner.Id == row.Owner.Id))
                   .IterM(row => Linked(doc, row.Owner, ids => ids.Filter(id => id != wall.Id)))
               let broken = cut.ToSeq().Bind(prior => prior.Cuts.Arches.Filter(known => Broken(doc, known.Id))
                   .Map(known => known with { State = known.State.Moved(prior.Motion).IfFail(known.State) }))
               let arches = (held.Map(static row => new CutArch(row.Owner.Id, row.State with { Wall = None, Walls = [] })) + broken).Strict()
               from written in cut.Match(
                   Some: prior => Renewed(prior, held.Map(static row => row.Owner).Strict(), arches),
                   None: () => arches.IsEmpty ? when(stored.IsSome, Written(doc, wall, static live => live, None)).As()
                       : Cut(doc, wall, stored.Map(static copied => copied.Whole).IfNone(() => wall.Geometry), arches))
               select written;

        IO<Unit> Renewed(CutWall prior, Seq<RhinoObject> owners, Seq<CutArch> arches)
            => (prior.Shapes(wall.Geometry, doc.ModelAbsoluteTolerance), arches.IsEmpty, !again && prior.Holds(arches)) switch {
                (false, _, _) => owners.IterM(owner => Linked(doc, owner, ids => ids.Filter(id => id != wall.Id)))
                    >> Written(doc, wall, static live => live, None)
                    >> Notice.Tell("The wall was reshaped, so its openings stay as they are and no longer follow the arches"),
                (_, true, _) => Written(doc, wall, _ => prior.Whole, None),
                (_, _, true) => unitIO,
                _ => Cut(doc, wall, prior.Whole, arches),
            };
    }

    private static IO<Unit> Cut(RhinoDoc doc, RhinoObject wall, GeometryBase standing, Seq<CutArch> arches)
        => (from tolerances in Tolerances.Read(doc, Space.Model)
            from whole in Calls.Copied(standing, static copy => copy.UserData.Purge())
            from material in IO.lift(() => WallFit.Material(whole))
            from solid in WallFit.Solid(material)
            from made in Scopes.Acquired(Carved(solid, arches.Map(static arch => arch.State), tolerances))
            from openings in IO.lift(() => Lined(doc, solid.Brep, arches, tolerances))
            from written in Written(doc, wall, _ => made, Some((new CutWall(new WallCuts(wall.Id, arches, CutWall.CornersOf(made)), whole), openings)))
            select unit).Bracket();

    private static Fin<Seq<Placed<MasonryOpening>>> Lined(RhinoDoc doc, Brep wall, Seq<CutArch> arches, Tolerances tolerances) {
        double metres = LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters);
        return arches.Traverse(arch => {
            Option<ArchWall> fit = WallFit.Around(wall, arch.State, tolerances);
            uint work = MemoryMarshal.Read<uint>(arch.Id.ToByteArray());
            return ArchGeometry.Bays(arch.State).Bind(bays => bays.Map((bay, row) => (Bay: bay, Row: row)).Filter(held => fit.Exists(around => around.AtBay(held.Row).IsSome))
                .Traverse(held => ArchGeometry.Lining(tolerances, held.Bay, new UnitAddress(held.Row, 0).Element(work), metres)).As());
        }).As().Map(static rows => rows.Flatten().Strict());
    }

    private static IO<Unit> Written(RhinoDoc doc, RhinoObject wall, Func<GeometryBase, GeometryBase> shape, Option<(CutWall Wall, Seq<Placed<MasonryOpening>> Openings)> cut)
        => (from editable in IO.lift(() => Fault.Unless(!wall.IsReference && !wall.IsLocked, RhinoReason.Unwritable, wall.Id))
            from made in Scopes.Acquired(Calls.Copied(shape(wall.Geometry), static copy => copy.UserData.Purge()))
            from carried in AttachedData.Copy(wall.Geometry, made)
            from stored in CutWall.Codec.Edit<GeometryBase>(_ => cut.Map(static held => held.Wall)).Run(made)
            from placed in ObjectEdits.Replace(doc, wall.Id, made, ObjectModes.Ignored)
            from stated in CutWall.Openings.Edit(doc, new ObjectTarget.Ids([wall.Id]), _ => cut.Map(static held => held.Openings), ObjectModes.Ignored)
            select unit).Bracket();

    // --- [FOLLOWING]

    public static IO<T> Following<T>(RhinoDoc doc, string name, IO<T> edit, bool echo = false)
        => Commits.Commit(doc, name,
            from value in edit
            from grouped in ArchObjects.Definition.Settled(doc)
            from settled in Settled(doc)
            select value, new Redraw.AllViews(Deferred: true), echo);

    public static IO<Unit> Follow(RhinoDoc doc) {
        Atom<WallChanges> changes = WallChanges.In(doc);
        return from standing in ObjectTarget.All.InSpace(ActiveSpace.None, Walls).In(doc)
               from opened in changes.SwapMaybeIO(held => held.Reverted(standing.Filter(static wall => CutWall.Of(wall).IsSome).Map(static wall => wall.Id).Strict()))
               from shaped in (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectDeleted.In(doc) + DocumentEvents.ObjectUndeleted.In(doc)).Subscribe(change =>
                   ignore(Optional(change.TheObject).Filter(static found => !found.IsInstanceDefinitionGeometry)
                       .Iter(found => Mark(WallsOf(found), doc.UndoActive || doc.RedoActive))))
               from styled in DocumentEvents.AttributesChanged.In(doc).Subscribe(change =>
                   ignore(Conversions.Present(!change.RhinoObject.IsInstanceDefinitionGeometry, WallsOf(change.RhinoObject)).Filter(static walls => !walls.IsEmpty)
                       .Iter(walls => Mark(walls, doc.UndoActive || doc.RedoActive || doc.GetRedoRecords().Length > 0))))
               from ended in RhinoCommands.Ended.In(doc)
                   .Choose(static args => Conversions.Present(Command.GetCommandStack().All(args.CommandId.Equals), unit)).Within(_ => Settled(doc))
               from idle in HostEvent.Of(changes).PerTurn().Within(_ => IO.lift(Command.InCommand).Bind(busy => busy ? unitIO : Settled(doc)))
               select unit;

        void Mark(Seq<Guid> walls, bool reverted) => ignore(changes.SwapMaybe(held => reverted ? held.Reverted(walls) : held.Changed(walls)));
    }

    private static IO<Unit> Settled(RhinoDoc doc)
        => from held in WallChanges.In(doc).ValueIO
           let walls = toSeq(held.Touched)
           from settled in walls.IsEmpty ? unitIO : Settled(doc, walls) >> WallChanges.In(doc).SwapIO(_ => held.Settled(walls)).Map(unit)
           select settled;

    private static IO<Unit> Settled(RhinoDoc doc, Seq<Guid> walls)
        => Update(doc, walls) | @catch(static error => error.IsExpected && !error.IsCancellation, error => walls is [_]
            ? Notice.Tell($"The wall keeps its last opening. {error.Message}") : walls.IterM(wall => Settled(doc, [wall])));

    private static Seq<Guid> WallsOf(RhinoObject found)
        => !found.Geometry.HasUserData ? []
            : ArchObjects.Definition.Codec.Read(found.Geometry).ToOption().Flatten().Map(static arch => arch.Walls).IfNone([])
                + CutWall.Of(found).Map(_ => found.Id).ToSeq();

    // --- [EDITS]

    public static IO<Unit> Open(RhinoDoc doc, Guid wall, Seq<Guid> arches)
        => from found in Found(doc, wall)
           from owners in arches.Distinct().MapM(id => Owner(doc, id))
           from fresh in IO.lift(() => toSeq(owners.DistinctBy(static owner => owner.Id)).Traverse(owner => ArchObjects.Definition.State(owner).Map(state =>
               Conversions.Present(!CutBy(doc, owner.Id, state).Exists(held => held.Id == wall) && WallFit.Around(found, state).IsSome, owner))).As()
               .Map(static rows => rows.Somes().Strict()))
           from met in IO.lift(() => Fault.Unless(!fresh.IsEmpty, ArchReason.WallMissed, wall))
           from linked in fresh.IterM(owner => Linked(doc, owner, held => held.Add(wall)))
           from cut in Update(doc, [wall])
           select unit;

    private static IO<Unit> Restore(RhinoDoc doc, Guid target, bool remove = false)
        => from found in Found(doc, target)
           from restored in ArchObjects.Definition.OwnerOf(found).Match(
               Some: owner =>
                   from state in IO.lift(() => ArchObjects.Definition.State(owner))
                   from cut in IO.lift(() => Fault.Unless(remove || CutExists(doc, owner.Id, state), RhinoReason.Missing, owner.Id))
                   from freed in remove
                       ? ObjectEdits.Remove(doc, new ObjectTarget.Ids(ArchObjects.Definition.ObjectIds(owner)), Prune.Delete, ObjectModes.Ignored).Map(unit)
                       : Linked(doc, owner, static _ => [])
                   from whole in Update(doc, state.Walls)
                   select unit,
               None: () => from cut in IO.lift(() => CutWall.Of(found).ToFin(Fault.Of(RhinoReason.Missing, target)))
                           from rows in Listing(doc, target)
                           from freed in rows.IterM(row => Linked(doc, row.Owner, held => held.Filter(id => id != target)))
                           from whole in Written(doc, found, _ => cut.Whole, None)
                           select whole)
           select restored;

    // --- [COMMAND]

    private const string RestoreWall = nameof(Restore);
    private const string CommandName = "ArchOpening";

    public static CommandDefinition Definition { get; } = new(CommandName, static run =>
        (Pick("Wall to open", Walls, IsWall, wall => Opened(run, wall, Candidates(run.Document, wall))) with {
            Options = PromptOptions.Choose([
                (nameof(Arch), doc => Pick("Arch to cut the wall with", ObjectType.Curve | Walls, IsArch, arch => CutWith(run, arch)).Ask(doc)),
                (RestoreWall, doc => Pick("Arch or cut wall to restore", ObjectType.Curve | Walls,
                    static found => IsArch(found) || CutWall.Of(found).IsSome, id => run.Commit("Restore wall", Restore(doc, id))).Ask(doc)),
                ("RemoveArch", doc => Pick("Arch to remove", ObjectType.Curve | Walls, IsArch,
                    id => run.Commit("Remove arch", Restore(doc, id, remove: true))).Ask(doc)),
                ("Update", doc => Pick("Cut wall to update", Walls, static found => CutWall.Of(found).IsSome,
                    id => run.Commit("Update wall", Update(doc, [id], again: true))).Ask(doc)),
            ]),
        }).Ask(run.Document).Flatten()) {
        Presentation = new(CommandName) { Caption = "Opening", Help = "Cut or restore a wall around its arches", Icon = ArchesPlugIn.Icon("Opening") },
    };

    public static IO<Unit> For(RhinoDoc document, Guid arch, bool restore = false)
        => (Macro.Of(Definition, MacroStep.Word(restore ? RestoreWall : nameof(Arch)), MacroStep.Of(arch)) with { Scripted = true }).Run(document, fromMenu: true);

    private static bool IsArch(RhinoObject found) => ArchObjects.Definition.OwnerOf(found).IsSome;

    private static bool IsWall(RhinoObject found) => !found.IsReference && WallFit.Material(found).IsSucc;

    private static Prompt<IO<T>> Pick<T>(string prompt, ObjectType types, Func<RhinoObject, bool> offered, Func<Guid, IO<T>> then)
        => Prompt.Of(prompt, new ObjectRequest(types) { Filter = Some<GetObjectGeometryFilter>((found, _, _) => offered(found)) },
            picks => IO.pure(then(picks[0].ObjectId))) with {
            Accepts = new() {
                Values = [AcceptedValue.Of(new Domain<string>.Any(), entered => IO.lift(() => Conversions.Present(Guid.TryParse(entered, out Guid id), id)
                    .ToFin(Fault.Of(RhinoReason.Unreadable, entered))).Map(then))],
            },
        };

    public static IO<ObjectRevision> AskWall(RhinoDoc doc)
        => Pick("Wall to place the arch in", Walls, IsWall, id => Found(doc, id).Bind(wall =>
            IO.lift(() => Fault.Unless(IsWall(wall), RhinoReason.Unsupported, id).Map(_ => new ObjectRevision(wall.Id, wall.RuntimeSerialNumber))))).Ask(doc).Flatten();

    private static IO<Unit> Opened(CommandRun run, Guid wall, IO<Seq<Guid>> arches)
        => arches.Bind(ids => run.Commit("Opening", Open(run.Document, wall, ids))).OnMainThread;

    private static IO<Unit> CutWith(CommandRun run, Guid arch)
        => from owner in Owner(run.Document, arch)
           from state in IO.lift(() => ArchObjects.Definition.State(owner))
           from walls in Around(run.Document, owner, state)
           from cut in walls is [var only] ? Opened(run, only, IO.pure(Seq(owner.Id)))
               : Pick("Wall to open", Walls, IsWall, wall => Opened(run, wall, IO.pure(Seq(owner.Id)))).Ask(run.Document).Flatten()
           select cut;

    private static IO<Seq<Guid>> Around(RhinoDoc doc, RhinoObject owner, Arch arch)
        => from vicinity in IO.lift(() => Vicinity(doc, ArchObjects.Definition.ObjectIds(owner)))
           from found in ObjectTarget.All.InSpace(ActiveSpace.None, Walls).In(doc)
           select found.Filter(wall => !wall.IsReference && wall.IsNormal && Meets(vicinity, wall) && WallFit.Around(wall, arch).IsSome)
               .Map(static wall => wall.Id).Strict();

    private static IO<Seq<Guid>> Candidates(RhinoDoc doc, Guid wall)
        => from vicinity in IO.lift(() => Vicinity(doc, [wall]))
           from arches in ArchObjects.Definition.States(doc).Read
           select arches.Filter(row => ArchObjects.Definition.ObjectIds(row.Owner).Exists(id => Live(doc, id).Exists(part => Meets(vicinity, part))))
               .Map(static row => row.Owner.Id).Strict();

    private static BoundingBox Vicinity(RhinoDoc doc, Seq<Guid> ids) {
        BoundingBox bounds = ids.Choose(id => Live(doc, id)).Map(static found => found.Geometry.GetBoundingBox(accurate: false))
            .Fold(BoundingBox.Empty, static (whole, part) => BoundingBox.Union(whole, part));
        bounds.Inflate(doc.ModelAbsoluteTolerance);
        return bounds;
    }

    private static bool Meets(BoundingBox vicinity, RhinoObject found)
        => BoundingBox.Intersection(vicinity, found.Geometry.GetBoundingBox(accurate: false)).IsValid;
}
