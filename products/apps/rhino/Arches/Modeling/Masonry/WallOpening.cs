using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Skia.Editing.Properties;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Modeling.Masonry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;

    public static IO<Arch> Check(RhinoDoc doc, RhinoObject wall, Arch arch)
        => IO.lift(() => Original(doc, wall).Bind(source => WallFit.Around(source, arch).ToFin(Fault.Of(ArchReason.WallMissed, wall.Id)))
            .Bind(fit => (arch with { Wall = Some(fit), Ring = arch.Ring.Map(ring => ring with { Depth = fit.Depth }) })
                .Accepted(doc.ModelAbsoluteTolerance))).OnMainThread;

    // --- [OWNERSHIP]

    private sealed record Opening(Guid Source, Guid Result, Seq<Guid> Owners) {
        public static readonly DictionaryCodec<Opening> Codec = DictionaryCodec.Json<Opening>(nameof(WallOpening), version: 1);

        public static Fin<Option<Opening>> Read(RhinoObject source)
            => source.Attributes.AttachedDictionary.Find<ArchivableDictionary>(Codec.Name).Bind(found => found
                .Traverse(stored => Codec.FromDictionary(stored).Bind(held => held.Present.ToFin(Codec.Refusal(stored)))).As())
                .Bind(found => found.Filter(link => link.Source == source.Id)
                    .Traverse(link => Fault.Unless(link.Result != Guid.Empty && link.Result != source.Id && !link.Owners.IsEmpty,
                        RhinoReason.Unreadable, source.Id).Map(_ => link)).As());

        public static Option<Opening> Of(RhinoObject source) => Read(source).ToOption().Bind(identity);
    }

    private closed record WallCut(RhinoObject Source) {
        internal sealed record Recorded(RhinoObject Source, Opening Link) : WallCut(Source);
        internal sealed record Earlier(RhinoObject Source, Seq<RhinoObject> Pieces) : WallCut(Source);
    }

    private const string ParentKey = "WallOpeningSource";

    private static Option<RhinoObject> Live(RhinoDoc doc, Guid id)
        => Optional(doc.Objects.FindId(id)).Filter(static found => !found.IsDeleted);

    private static IO<RhinoObject> Found(RhinoDoc doc, Guid id)
        => IO.lift(() => Live(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id)));

    private static Option<Guid> Parent(RhinoObject wall)
        => wall.Attributes.AttachedDictionary.Find<Guid>(ParentKey).ToOption().Bind(identity);

    private static Fin<RhinoObject> Original(RhinoDoc doc, RhinoObject wall)
        => Parent(wall).Match<Fin<RhinoObject>>(
            Some: id => Live(doc, id).Match<Fin<RhinoObject>>(
                Some: source => Opening.Read(source).Map(link => link.Exists(active => active.Result == wall.Id) ? source : wall),
                None: () => wall.HistoryParents().Contains(id) ? Fault.Of(RhinoReason.Missing, id) : wall),
            None: () => wall);

    private static Seq<(Guid Source, Fin<Option<WallCut>> Cut)> Links(RhinoDoc doc, Guid owner, Arch arch) {
        Seq<Guid> sources = arch.OpeningSources.IsEmpty ? arch.Wall.Map(static wall => wall.Source).ToSeq() : arch.OpeningSources;
        Lazy<HashSet<Guid>> children = new(() => Live(doc, owner).Map(static parent => toHashSet(parent.HistoryChildren())).IfNone([]));
        return sources.Distinct().Choose(id => Live(doc, id)).Map(source => (source.Id,
            Opening.Read(source).Map(opening => opening.Match<Option<WallCut>>(
                Some: link => Conversions.Present<WallCut>(link.Owners.Exists(owner.Equals), new WallCut.Recorded(source, link)),
                None: () => {
                    Seq<RhinoObject> pieces = toSeq(source.HistoryChildren()).Filter(children.Value.Contains).Choose(id => Live(doc, id)).Strict();
                    return Conversions.Present<WallCut>(!pieces.IsEmpty, new WallCut.Earlier(source, pieces));
                })))).Strict();
    }

    private static Fin<Seq<WallCut>> Linked(RhinoDoc doc, Guid owner, Arch arch)
        => Links(doc, owner, arch).TraverseM(static row => row.Cut).As().Map(static linked => linked.Somes().Strict());

    private static bool Published(RhinoDoc doc, WallCut cut)
        => cut switch {
            WallCut.Recorded recorded => Live(doc, recorded.Link.Result).Exists(result => Parent(result).Exists(recorded.Source.Id.Equals)),
            WallCut.Earlier => true,
        };

    public static bool CutExists(RhinoDoc doc, Guid owner, Arch arch)
        => Links(doc, owner, arch).Exists(static row => row.Cut.Match(Succ: static cut => cut.IsSome, Fail: static _ => true));

    public static Arch Current(RhinoDoc doc, Guid owner, Arch arch) {
        Seq<(Guid Source, Fin<Option<WallCut>> Cut)> links = Live(doc, owner).Filter(static held => !ArchObjects.Definition.IsDetached(held))
            .Map(_ => Links(doc, owner, arch)).IfNone([]);
        Seq<WallCut> published = links.Choose(static row => row.Cut.ToOption().Bind(identity)).Filter(cut => Published(doc, cut));
        return Fitted(arch, published.Map(static cut => cut.Source), links.Choose(static row =>
            Conversions.Present(row.Cut.Match(Succ: static cut => cut.IsSome, Fail: static _ => true), row.Source)));
    }

    private static Arch Fitted(Arch arch, Seq<RhinoObject> sources, Seq<Guid> markers) {
        Option<ArchWall> wall = ArchWall.Along(sources.Choose(source => WallFit.Around(source, arch)).Strict())
            || arch.Wall.Filter(static held => held.Source == Guid.Empty);
        Seq<Guid> attached = markers.Distinct().Strict();
        return (arch.Wall, arch.OpeningSources) == (wall, attached) ? arch : arch with { Wall = wall, OpeningSources = attached };
    }

    private static IO<Unit> Stored(RhinoDoc doc, Guid id, Option<Opening> link)
        => (from wall in Found(doc, id)
            from attributes in use(Calls.Of(wall.Attributes.Duplicate))
            let owner = DictionaryOwner.Of(IO.pure(attributes),
                Some<Func<ObjectAttributes, IO<Unit>>>(held => Calls.Accepted(() => doc.Objects.ModifyAttributes(id, held, quiet: true))))
            from written in link.Match(held => owner.Save(Opening.Codec, held), () => owner.Remove(Opening.Codec))
            select unit).Bracket();

    private static IO<Unit> Associate(RhinoDoc doc, Guid id, Option<Opening> link, EditTransaction transaction)
        => from wall in Found(doc, id)
           from prior in IO.lift(() => Opening.Read(wall))
           from written in transaction.Apply(Stored(doc, id, link), _ => Stored(doc, id, prior))
           select unit;

    private static IO<Unit> Delete(RhinoDoc doc, EditTransaction transaction, RhinoObject piece)
        => transaction.Apply(Calls.Accepted(() => doc.Objects.Delete(piece, quiet: true, ignoreModes: true)),
            _ => Calls.Accepted(() => doc.Objects.Undelete(piece)));

    private static IO<Unit> Visibility(RhinoDoc doc, EditTransaction transaction, RhinoObject source, bool hidden)
        => source.IsHidden == hidden ? unitIO : transaction.Apply(
            Calls.Accepted(() => hidden ? doc.Objects.Hide(source.Id, ignoreLayerMode: true) : doc.Objects.Show(source.Id, ignoreLayerMode: true)),
            _ => Calls.Accepted(() => hidden ? doc.Objects.Show(source.Id, ignoreLayerMode: true) : doc.Objects.Hide(source.Id, ignoreLayerMode: true)));

    private static IO<Unit> Independent(RhinoDoc doc, RhinoObject piece)
        => IO.lift(() => Fault.Unless(piece.HistoryChildren().All(id => Live(doc, id).IsNone), ArchReason.WallLaterOpenings, piece.Id));

    // --- [GEOMETRY]

    private static IO<Seq<Brep>> CutComponent(Interior.Solid wall, Seq<Arch> arches, Tolerances tolerances)
        => Scopes.Acquired(Scopes.Transfer(arches.Map(arch =>
                from accepted in IO.lift(() => (arch with { Wall = None, OpeningSources = [] }).Accepted(tolerances.Absolute))
                from through in IO.lift(() => WallFit.Cutters(wall, accepted, tolerances))
                from shapes in ArchGeometry.Voids(tolerances, accepted, through)
                select shapes.Values))
                .Map(static voids => voids.Flatten().Strict()))
            .Bind(cutters => cutters.IsEmpty
                ? Calls.Of(wall.Brep.DuplicateBrep).Map(static whole => Seq(whole))
                : new SolidBoolean(SetOperation.Difference) { Prepare = true }.Run(tolerances, new Operands<Brep>([wall.Brep], cutters))
                    .Map(static cut => cut.Values)).Bracket();

    private static IO<Brep> Carved(Interior.Solid wall, Seq<Arch> arches, Tolerances tolerances)
        => (from components in Scopes.Acquired(Calls.Many(wall.Brep.GetConnectedComponents, minimum: 0))
            from pieces in Scopes.Acquired(Scopes.Transfer(components.IsEmpty
                ? Seq(CutComponent(wall, arches, tolerances)) : components.Map(piece => IO.lift(() => Interior.Solid.Validated(piece))
                    .Bind(solid => CutComponent(solid, arches, tolerances))))
                .Map(static cuts => cuts.Flatten().Strict()))
            from valid in IO.lift(() => Fault.Unless(!pieces.IsEmpty && pieces.ForAll(static piece => piece.IsSolid && piece.IsValid),
                RhinoReason.Declined, nameof(WallOpening)))
            from whole in new BrepCombination.Appended().Single(tolerances, pieces)
            select whole).Bracket();

    // --- [RHINO_HISTORY]

    private static readonly HistoryKey<Tolerances> s_tolerance = HistoryKey.Doubles.Map(static values => values switch {
        [var absolute, var relative, var angle] => Tolerances.Validated(absolute, relative, angle),
        _ => Fault.Of(RhinoReason.Mismatched, values),
    }, static tolerance => Seq(tolerance.Absolute, tolerance.Relative, tolerance.Angle));

    private sealed record Earlier((PickCapture Target, Either<Interior.Solid, Extrusion> Held) Wall, (PickCapture Target, Arch Held) Owner, Tolerances Tolerances) {
        public static HistoryKey<Earlier> Key { get; } = HistoryKey.Object(WallFit.Material).Zip(HistoryKey.Object(ArchObjects.Definition.State)).Zip(s_tolerance)
            .Map(static held => Fin.Succ(new Earlier(held.First.First, held.First.Second, held.Second)),
                static opened => ((opened.Wall, opened.Owner), opened.Tolerances));
    }

    private sealed record OpeningHistory() : HistoryReplay(2) {
        private const int Wall = 0;
        private const int References = 3;
        private static readonly HistoryKey<(int First, Tolerances Second)> s_layout = HistoryKey.Int.Zip(s_tolerance).At(1);

        private static readonly HistoryDefinition<Earlier> s_earlier = new(1, Earlier.Key, static opened =>
            (from wall in WallFit.Solid(opened.Wall.Held)
             from pieces in CutComponent(wall, [opened.Owner.Held], opened.Tolerances)
             select pieces.Map(static piece => new GeometryPair(piece, None)).Strict()).Bracket());

        public static IO<Unit> Record(RhinoDoc doc, HistoryRecord record, Guid wall, Seq<Guid> owners, Tolerances tolerances)
            => from parent in Reference(doc, record, Wall, wall)
               from layout in s_layout.Write(doc, record, (owners.Count, tolerances))
               from references in owners.Map(static (id, index) => (id, index)).MapM(row => Reference(doc, record, References + row.index, row.id))
               select unit;

        private static IO<Unit> Reference(RhinoDoc doc, HistoryRecord record, int slot, Guid id)
            => (from target in use(() => new ObjRef(doc, id))
                from written in Calls.Accepted(() => record.SetObjRef(slot, target))
                select unit).Bracket();

        public override IO<Unit> Replay(ReplayHistoryData data)
            => data.HistoryVersion switch {
                1 => s_earlier.Replay(data),
                var version when version == Version => ReplayOpening(data),
                var version => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, (version, Version))),
            };

        private static IO<Unit> ReplayOpening(ReplayHistoryData data)
            => (from reference in use(Calls.Of(() => data.GetRhinoObjRef(Wall)))
                from source in IO.lift(() => Conversions.Required(reference.Object(), subject: reference.ObjectId).Bind(WallFit.Material))
                from layout in s_layout.Read(data)
                from count in IO.lift(Fault.Unless(layout.First > 0, RhinoReason.Unreadable, data.RecordId))
                from rows in toSeq(Range(References, layout.First)).MapM(slot => ReadArch(data, slot))
                let arches = rows.Choose(identity).Strict()
                from wall in WallFit.Solid(source)
                from result in Scopes.Acquired(Carved(wall, arches, layout.Second))
                from updated in IO.lift(() => Fault.Unless(data.Results is [var held] && held.UpdateToBrep(result, attributes: null),
                    RhinoReason.Declined, data.RecordId))
                select unit).Bracket().OnMainThread;

        private static IO<Option<Arch>> ReadArch(ReplayHistoryData data, int slot)
            => Scopes.Acquired(Calls.Maybe(() => data.GetRhinoObjRef(slot))).Bind(reference => IO.lift(() =>
                reference.Bind(static held => Optional(held.Object())).Filter(static found => !found.IsDeleted && !ArchObjects.Definition.IsDetached(found))
                    .Traverse(ArchObjects.Definition.State).As())).Bracket();
    }

    public static HistoryReplay History { get; } = new OpeningHistory();

    private static Seq<RhinoObject> EditableOwners(RhinoDoc doc, Seq<Guid> owners)
        => owners.Distinct().Choose(id => Live(doc, id)).Filter(static owner => !ArchObjects.Definition.IsDetached(owner)).Strict();

    private static IO<RhinoObject> Target(RhinoDoc doc, Guid id)
        => Found(doc, id).Bind(found => IO.lift(() => ArchObjects.Definition.OwnerOf(found).ToFin(Fault.Of(RhinoReason.Unsupported, id))));

    // --- [EDITS]

    public static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches)
        => EditTransaction.Run(transaction => Open(run, wall, arches, transaction));

    internal static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches, EditTransaction transaction)
        => (from picked in Found(run.Document, wall)
            from source in IO.lift(() => Original(run.Document, picked))
            from prior in IO.lift(() => Opening.Read(source))
            from editable in IO.lift(() => Fault.Unless(!source.IsReference && !source.IsLocked, RhinoReason.Unwritable, source.Id))
            let oldOwners = EditableOwners(run.Document, prior.Map(static held => held.Owners).IfNone([])).Map(static owner => owner.Id)
            from found in arches.Distinct().MapM(id => Target(run.Document, id))
            let targets = toSeq(found.DistinctBy(static owner => owner.Id)).Strict()
            from additions in IO.lift(() => targets.Filter(owner => !oldOwners.Exists(owner.Id.Equals)).TraverseM(owner =>
                ArchObjects.Definition.State(owner).Map(arch => Conversions.Present(WallFit.Around(source, arch).IsSome, owner))).As()
                .Map(static rows => rows.Somes().Strict()))
            let recovering = prior.Exists(link => Live(run.Document, link.Result).IsNone) && targets.Exists(owner => oldOwners.Exists(owner.Id.Equals))
            let attach = additions.MapM(owner => ArchObjects.Definition.Edit(run.Document, owner, arch =>
                Linked(run.Document, owner.Id, arch).Map(cuts => Fitted(arch,
                    cuts.Filter(cut => Published(run.Document, cut)).Map(static cut => cut.Source).Add(source),
                    cuts.Map(static cut => cut.Source.Id).Add(source.Id))), transaction)).Map(unit)
            let owners = oldOwners + additions.Map(static owner => owner.Id)
            from touched in IO.lift(() => Fault.Unless(!additions.IsEmpty || (recovering && !owners.IsEmpty), ArchReason.WallMissed, source.Id))
            from committed in Publish(run, transaction, source, prior, owners.Strict(), Some(attach))
            select unit).Bracket().OnMainThread;

    private static IO<Unit> Publish(CommandRun run, EditTransaction transaction, RhinoObject source, Option<Opening> previous, Seq<Guid> requestedOwners,
        Option<IO<Unit>> attach = default) {
        RhinoDoc doc = run.Document;
        return (from result in IO.lift(() => previous.Bind(link => Live(doc, link.Result)))
                from owners in IO.lift(() => EditableOwners(doc, requestedOwners))
                from independent in result.Traverse(piece =>
                    IO.lift(() => Fault.Unless(Parent(piece).Exists(source.Id.Equals), RhinoReason.Mismatched, piece.Id))
                        >> Independent(doc, piece)).As()
                from committed in owners.IsEmpty
                    ? (from removed in result.Traverse(piece => Delete(doc, transaction, piece)).As()
                       from detached in Associate(doc, source.Id, None, transaction)
                       from shown in Visibility(doc, transaction, source, hidden: false)
                       select unit)
                    : (from wall in IO.lift(() => WallFit.Material(source))
                       from tolerances in Tolerances.Read(doc, Space.Model)
                       from arches in IO.lift(() => owners.Traverse(ArchObjects.Definition.State).As())
                       let ids = owners.Map(static owner => owner.Id).Strict()
                       from geometry in WallFit.Solid(wall)
                       from cut in Scopes.Acquired(Carved(geometry, arches, tolerances))
                       from opened in IO.lift(() => Fault.Unless(previous.IsSome
                           || geometry.Brep.GetVolume() - cut.GetVolume() > double.Pow(tolerances.Absolute, 3d), ArchReason.WallMissed, source.Id))
                       from fitted in attach.IfNone(unitIO)
                       let style = result.IfNone(source).Attributes
                       from placed in AddResult(run, transaction, cut, style, source.Id, ids, tolerances)
                       from removed in result.Traverse(piece => Delete(doc, transaction, piece)).As()
                       from hidden in Visibility(doc, transaction, source, hidden: true)
                       from attached in Associate(doc, source.Id, Some(new Opening(source.Id, placed, ids)), transaction)
                       select unit)
                select committed).Bracket();
    }

    private static IO<Guid> AddResult(CommandRun run, EditTransaction transaction, Brep cut, ObjectAttributes style, Guid source,
        Seq<Guid> owners, Tolerances tolerances)
        => (from attributes in use(Calls.Of(style.Duplicate))
            from mode in IO.lift(() => (attributes.ObjectId, attributes.Mode) = (Guid.Empty, ObjectMode.Normal))
            from cleared in IO.lift(() => attributes.UserDictionary.Remove(Opening.Codec.Name))
            from marked in Calls.Accepted(() => attributes.UserDictionary.Set(ParentKey, source))
            from record in use(() => new HistoryRecord(run.Command, History.Version))
            from recorded in OpeningHistory.Record(run.Document, record, source, owners, tolerances)
            from id in transaction.Apply(
                IO.lift(() => Conversions.Present(run.Document.Objects.AddBrep(cut, attributes, record, reference: false))
                    .ToFin(Fault.Of(RhinoReason.Declined, source))),
                placed => Calls.Accepted(() => run.Document.Objects.Delete(placed, quiet: true)))
            from result in Found(run.Document, id)
            from history in unless(result.HasHistoryRecord(), Calls.Accepted(() => result.SetHistory(record))).As()
            select id).Bracket();

    private static IO<Unit> Unlink(CommandRun run, EditTransaction transaction, Guid owner, WallCut cut)
        => cut switch {
            WallCut.Recorded recorded => Publish(run, transaction, recorded.Source, Some(recorded.Link), recorded.Link.Owners.Filter(id => id != owner).Strict()),
            WallCut.Earlier earlier => from checkedPieces in earlier.Pieces.MapM(piece => Independent(run.Document, piece))
                                       from removed in earlier.Pieces.MapM(piece => Delete(run.Document, transaction, piece))
                                       from shown in Visibility(run.Document, transaction, earlier.Source, hidden: false)
                                       select unit,
        };

    private static IO<Unit> Restored(CommandRun run, Guid target, bool remove = false)
        => run.Commit(remove ? "Remove arch and restore wall" : "Restore wall", EditTransaction.Run(transaction =>
            from found in Found(run.Document, target)
            from restored in ArchObjects.Definition.OwnerOf(found).Filter(ArchObjects.Definition.HasState).Match(
                Some: owner => RestoreArch(run, transaction, owner, remove),
                None: () => remove ? IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, target)) : RestoreWall(run, transaction, found, keepArches: false))
            select unit));

    private static IO<Unit> RestoreArch(CommandRun run, EditTransaction transaction, RhinoObject owner, bool remove)
        => from arch in IO.lift(() => ArchObjects.Definition.State(owner))
           from links in IO.lift(() => Linked(run.Document, owner.Id, arch))
           from attached in IO.lift(() => Fault.Unless(remove || !links.IsEmpty, RhinoReason.Missing, owner.Id))
           from restored in links.MapM(cut => Unlink(run, transaction, owner.Id, cut))
           from changed in remove
               ? ArchObjects.Definition.ObjectIds(owner).IterM(id => Found(run.Document, id)
                   .Bind(piece => Delete(run.Document, transaction, piece)))
               : ArchObjects.Definition.Edit(run.Document, owner, static state => Fitted(state, [], []), transaction)
           select unit;

    private static IO<Unit> RestoreWall(CommandRun run, EditTransaction transaction, RhinoObject picked, bool keepArches)
        => from source in IO.lift(() => Original(run.Document, picked))
           from link in IO.lift(() => Opening.Read(source).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, picked.Id))))
           let present = EditableOwners(run.Document, link.Owners)
           from restored in Publish(run, transaction, source, Some(link), keepArches ? present.Map(static owner => owner.Id).Strict() : [])
           from detached in unless(keepArches, present.MapM(owner => ArchObjects.Definition.Edit(run.Document, owner,
               state => Current(run.Document, owner.Id, state), transaction)).Map(unit)).As()
           select unit;

    // --- [COMMAND]

    private const string Restore = nameof(Restore);
    private const string Id = nameof(Id);
    private const string CommandName = "ArchOpening";

    public static IO<Unit> For(RhinoDoc document, Guid arch, bool restore = false) {
        Seq<string> options = restore ? [Restore, Id] : [nameof(Arch)];
        Macro macro = Macro.Of(Definition, [.. options.Map(static option => new MacroStep.Literal(new ScriptValue.Named(option))),
            new MacroStep.Literal(ScriptValue.Of(arch))]);
        return (macro with { FromMenu = true, Scripted = true }).Run(document);
    }

    private static Prompt<IO<Unit>> Picked(string prompt, ObjectType types, Func<RhinoObject, bool> offered, Func<Guid, IO<Unit>> apply, bool preselect = true)
        => Prompt.Of(prompt, new ObjectRequest(types) {
            PreSelect = preselect,
            Filter = Some<GetObjectGeometryFilter>((found, _, _) => offered(found)),
        }, picks => IO.pure(apply(picks[0].ObjectId)));

    private static Prompt<IO<Unit>> PickWall(CommandRun run, Option<Guid> target = default)
        => Picked("Wall to open", Walls, static found => !found.IsReference && WallFit.Material(found).IsSucc,
            id => CutPicked(run, id, target));

    private static IO<Guid> PickId(RhinoDoc doc)
        => Prompt.Of("Object ID", new ValueRequest<string>(new Domain<string>.Any()), static entered =>
            IO.lift(() => Conversions.Present(Guid.TryParse(entered.Value, out Guid parsed), parsed)
                .ToFin(Fault.Of(RhinoReason.Unreadable, entered.Value)))).Ask(doc);

    private static IO<IO<Unit>> PickRestore(CommandRun run, bool remove) {
        Prompt<IO<Unit>> pick = Picked(remove ? "Arch to remove" : "Arch or cut wall to restore", ObjectType.Curve | Walls,
            found => ArchObjects.Definition.OwnerOf(found).Exists(ArchObjects.Definition.HasState) || (!remove && Opened(run.Document, found)),
            id => Restored(run, id, remove), preselect: false);
        return (remove ? pick : pick with {
            Options = PromptOptions.Choose(Id, document => PickId(document).Map(id => Restored(run, id))),
        }).Ask(run.Document);
    }

    private static IO<Unit> CutPicked(CommandRun run, Guid wall, Option<Guid> picked)
        => (from targets in picked.Match(static id => IO.pure(Seq(id)), () => Candidates(run.Document, wall))
            from cut in run.Commit("Opening", Open(run, wall, targets))
            select unit).OnMainThread;

    private static IO<Seq<Guid>> Candidates(RhinoDoc doc, Guid wall)
        => from picked in Found(doc, wall)
           from source in IO.lift(() => Original(doc, picked))
           from bounds in IO.lift(() => source.Geometry.GetBoundingBox(accurate: false))
           let margin = new Vector3d(doc.ModelAbsoluteTolerance, doc.ModelAbsoluteTolerance, doc.ModelAbsoluteTolerance)
           let vicinity = new BoundingBox(bounds.Min - margin, bounds.Max + margin)
           from arches in ArchObjects.Definition.States(doc).Read
           select arches.Filter(row => ArchObjects.Definition.ObjectIds(row.Owner).Exists(id =>
                   Live(doc, id).Exists(part => BoundingBox.Intersection(vicinity, part.Geometry.GetBoundingBox(accurate: false)).IsValid)))
               .Map(static row => row.Owner.Id).Strict();

    private static bool Opened(RhinoDoc doc, RhinoObject found)
        => Original(doc, found).Match(
            Succ: source => Opening.Read(source).Match(Succ: static link => link.IsSome, Fail: static _ => true),
            Fail: _ => Parent(found).IsSome);

    public static CommandDefinition Definition { get; } = new(CommandName, new CommandInput.Document(static run =>
        (PickWall(run) with {
            Options = PromptOptions.Choose<IO<Unit>>([
                (nameof(Arch), _ =>
                    from id in PickId(run.Document)
                    from owner in Target(run.Document, id)
                    from arch in IO.lift(() => ArchObjects.Definition.State(owner))
                    let sources = Links(run.Document, owner.Id, arch).Choose(static row => row.Cut.ToOption().Bind(identity)).Map(static cut => cut.Source)
                        + arch.Wall.Bind(wall => Live(run.Document, wall.Source)).ToSeq()
                    let source = sources.Find(static wall => !wall.IsReference && !wall.IsLocked)
                    let picked = source.Bind(wall => Opening.Of(wall).Match(
                        Some: opening => Live(run.Document, opening.Result).Match(
                            Some: result => Conversions.Present(!result.IsHidden, result), None: () => Some(wall)),
                        None: () => Conversions.Present(!wall.IsHidden, wall)))
                    from selected in picked.Match(wall => IO.pure(CutPicked(run, wall.Id, Some(owner.Id))), () => PickWall(run, Some(owner.Id)).Ask(run.Document))
                    select selected),
                (Restore, _ => PickRestore(run, remove: false)),
                ("Remove", _ => PickRestore(run, remove: true)),
                ("Update", _ => Picked("Opened wall to update", Walls, found => Opened(run.Document, found),
                    id => run.Commit("Update wall", EditTransaction.Run(transaction =>
                        Found(run.Document, id).Bind(wall => RestoreWall(run, transaction, wall, keepArches: true))))).Ask(run.Document)),
            ]),
        }).Ask(run.Document).Flatten())) {
        Presentation = new(CommandName) { Caption = "Opening", Help = "Cut or restore a wall around its arches", Icon = ArchesPlugIn.Icon("Opening") },
        History = Some(History),
    };
}
