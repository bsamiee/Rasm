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
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.Input.Custom;

namespace Arches.Masonry;

internal static class WallOpening {
    private const ObjectType Walls = ObjectType.Brep | ObjectType.Extrusion;

    public static Option<double> Thickness(RhinoObject found, Plane face) => WallFit.Thickness(found, face);

    public static bool Walled(RhinoObject found, Option<Plane> face)
        => face.Exists(static plane => double.Abs(plane.ZAxis.Z) < Vector3d.CrossProduct(Vector3d.ZAxis, plane.ZAxis).Length)
            && WallFit.Material(found).IsSucc;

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

    private const string ParentKey = "WallOpeningSource";

    private static Option<RhinoObject> Live(RhinoDoc doc, Guid id)
        => Optional(doc.Objects.FindId(id)).Filter(static found => !found.IsDeleted);

    private static IO<RhinoObject> Found(RhinoDoc doc, Guid id)
        => IO.lift(() => Live(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id)));

    private static Option<Guid> Parent(RhinoObject wall)
        => wall.Attributes.AttachedDictionary.Find<Guid>(ParentKey).ToOption().Bind(identity);

    private static Fin<RhinoObject> Original(RhinoDoc doc, RhinoObject wall)
        => Parent(wall).Match<Fin<RhinoObject>>(
            Some: id => Live(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(source => Opening.Read(source)
                .Map(link => link.Exists(active => active.Result == wall.Id) ? source : wall)),
            None: () => wall);

    private static Seq<(RhinoObject Source, Opening Link)> Openings(RhinoDoc doc, Guid owner, Arch arch)
        => arch.OpeningSources.Choose(id => Live(doc, id).Bind(source => Opening.Of(source).Filter(link => link.Owners.Contains(owner))
            .Map(link => (source, link)))).Strict();

    private static Seq<(RhinoObject Source, Seq<RhinoObject> Pieces)> Legacy(RhinoDoc doc, Guid owner, Arch arch) {
        Seq<RhinoObject> sources = (arch.OpeningSources.IsEmpty
            ? arch.Wall.Map(static wall => wall.Source).Filter(static id => id != Guid.Empty).ToSeq() : arch.OpeningSources)
            .Choose(id => Live(doc, id)).Filter(source => Opening.Of(source).IsNone).Strict();
        return sources.IsEmpty ? [] : Live(doc, owner).Map(parent => {
            HashSet<Guid> children = toHashSet(parent.HistoryChildren());
            return sources
                .Map(source => (Source: source, Pieces: toSeq(source.HistoryChildren()).Filter(children.Contains)
                    .Choose(id => Live(doc, id)).Strict()))
                .Filter(static branch => !branch.Pieces.IsEmpty).Strict();
        }).IfNone([]);
    }

    public static bool CutExists(RhinoDoc doc, Guid owner, Arch arch)
        => !Openings(doc, owner, arch).IsEmpty || !Legacy(doc, owner, arch).IsEmpty;

    private static Seq<RhinoObject> Sources(RhinoDoc doc, Guid owner, Arch arch)
        => Openings(doc, owner, arch).Map(static branch => branch.Source) + Legacy(doc, owner, arch).Map(static branch => branch.Source);

    public static Arch Current(RhinoDoc doc, Guid owner, Arch arch) {
        Seq<RhinoObject> sources = Sources(doc, owner, arch);
        return arch with {
            Wall = sources.Choose(source => WallFit.Around(source, arch)).Head || arch.Wall.Filter(static fit => fit.Source == Guid.Empty),
            OpeningSources = sources.Map(static source => source.Id).Distinct().Strict(),
        };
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

    private static IO<Seq<Brep>> Carved(Brep wall, Seq<Arch> arches, Tolerances tolerances)
        => (from voids in Scopes.Acquired(Scopes.Transfer(arches.Map(arch =>
                IO.lift(() => WallFit.Cutters(wall, arch, tolerances))
                    .Bind(through => ArchGeometry.Voids(tolerances, arch, through)).Map(static shapes => shapes.Values))))
            let cutters = voids.Flatten().Strict()
            from pieces in cutters.IsEmpty
                ? Calls.Of(wall.DuplicateBrep).Map(static whole => Seq(whole))
                : new SolidBoolean(SetOperation.Difference) { Prepare = true }.Run(tolerances, new Operands<Brep>([wall], cutters))
                    .Map(static cut => cut.Values)
            select pieces).Bracket();

    private static IO<Brep> Carved(Either<Brep, Extrusion> source, Seq<Arch> arches, Tolerances tolerances)
        => (from wall in WallFit.Solid(source)
            from components in Scopes.Acquired(Calls.Many(wall.GetConnectedComponents, minimum: 0))
            from cuts in Scopes.Acquired(Scopes.Transfer(components.IsEmpty
                ? Seq(Carved(wall, arches, tolerances)) : components.Map(piece => Carved(piece, arches, tolerances))))
            let pieces = cuts.Flatten().Strict()
            from valid in IO.lift(() => Fault.Unless(!pieces.IsEmpty && pieces.ForAll(static piece => piece.IsSolid && piece.IsValid),
                RhinoReason.Declined, nameof(WallOpening)))
            from whole in new BrepCombination.Appended().Run(tolerances, pieces).Bind(static made => made.Only)
            select whole).Bracket();

    // --- [RHINO HISTORY]

    private sealed record Earlier((PickCapture Target, Either<Brep, Extrusion> Held) Wall, (PickCapture Target, Arch Held) Arch, Tolerances Tolerances) {
        public static HistoryKey<Earlier> Key { get; } = HistoryKey.Object(WallFit.Material).Zip(HistoryKey.Object(Arches.Arch.Definition.State)).Zip(HistoryKey.Doubles)
            .Map(static held => held.Second switch {
                [var absolute, var relative, var angle] => Tolerances.Validated(absolute, relative, angle)
                    .Map(tolerances => new Earlier(held.First.First, held.First.Second, tolerances)),
                var values => Fault.Of(RhinoReason.Mismatched, values),
            }, static opened => ((opened.Wall, opened.Arch), Seq(opened.Tolerances.Absolute, opened.Tolerances.Relative, opened.Tolerances.Angle)));
    }

    private sealed record OpeningHistory() : HistoryReplay(2) {
        private const int Wall = 0;
        private const int Owners = 1;
        private const int Tolerance = 2;
        private const int References = 3;

        private static readonly HistoryDefinition<Earlier> s_earlier = new(1, Earlier.Key, static opened =>
            (from wall in WallFit.Solid(opened.Wall.Held)
             from pieces in Carved(wall, [opened.Arch.Held], opened.Tolerances)
             select pieces.Map(static piece => new GeometryPair(piece, None)).Strict()).Bracket());

        public IO<Unit> Record(RhinoDoc doc, HistoryRecord record, Guid wall, Seq<Guid> owners, Tolerances tolerances)
            => from parent in Reference(doc, record, Wall, wall)
               from count in Calls.Accepted(() => record.SetInt(Owners, owners.Count))
               from units in Calls.Accepted(() => record.SetDoubles(Tolerance, [tolerances.Absolute, tolerances.Relative, tolerances.Angle]))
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
                from tolerances in IO.lift(() => data.TryGetDoubles(Tolerance, out double[] values)
                    && values is [var absolute, var relative, var angle]
                        ? Tolerances.Validated(absolute, relative, angle)
                        : Fault.Of(RhinoReason.Unreadable, data.RecordId))
                from count in IO.lift(() => Conversions.Present(data.TryGetInt(Owners, out int value) && value > 0, value)
                    .ToFin(Fault.Of(RhinoReason.Unreadable, data.RecordId)))
                from rows in toSeq(Enumerable.Range(References, count)).MapM(slot => ReadArch(data, slot))
                let arches = rows.Choose(identity).Strict()
                from result in Scopes.Acquired(Carved(source, arches, tolerances))
                from updated in IO.lift(() => Fault.Unless(data.Results is [var held] && held.UpdateToBrep(result, attributes: null),
                    RhinoReason.Declined, data.RecordId))
                select unit).Bracket().OnMainThread;

        private static IO<Option<Arch>> ReadArch(ReplayHistoryData data, int slot)
            => (from reference in Scopes.Acquired(Calls.Maybe(() => data.GetRhinoObjRef(slot)))
                from arch in IO.lift(() => reference.Bind(static held => Optional(held.Object()))
                    .Filter(static found => !found.IsDeleted && !Arch.Definition.IsDetached(found)).Traverse(Arch.Definition.State).As())
                select arch).Bracket();
    }

    private static readonly OpeningHistory s_history = new();

    public static HistoryReplay History => s_history;

    private static Seq<RhinoObject> EditableOwners(RhinoDoc doc, Seq<Guid> owners)
        => owners.Choose(id => Live(doc, id)).Filter(static owner => !Arch.Definition.IsDetached(owner)).Strict();

    // --- [EDITS]

    public static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches)
        => EditTransaction.Run(transaction => Open(run, wall, arches, transaction));

    internal static IO<Unit> Open(CommandRun run, Guid wall, Seq<Guid> arches, EditTransaction transaction)
        => (from picked in Found(run.Document, wall)
            from source in IO.lift(() => Original(run.Document, picked))
            from prior in IO.lift(() => Opening.Read(source))
            from editable in IO.lift(() => Fault.Unless(!source.IsReference && !source.IsLocked, RhinoReason.Unwritable, source.Id))
            let oldOwners = prior.Map(static held => held.Owners).IfNone([])
            from targets in arches.Distinct().Filter(id => !oldOwners.Contains(id)).MapM(id => Found(run.Document, id)
                .Bind(found => IO.lift(() => Arch.Definition.State(found)).Map(arch => (Object: found, Arch: arch))))
            let additions = targets.Choose(row => WallFit.Around(source, row.Arch).Map(fit => (row.Object, row.Arch, Fit: fit))).Strict()
            let recovering = prior.Exists(link => Live(run.Document, link.Result).IsNone) && arches.Exists(oldOwners.Contains)
            let attach = additions.MapM(row => Arch.Definition.Edit(run.Document, row.Object, _ => row.Arch with {
                Wall = Some(row.Fit), OpeningSources = Sources(run.Document, row.Object.Id, row.Arch)
                    .Map(static parent => parent.Id).Add(source.Id).Distinct().Strict(),
            }, transaction)).Map(unit).As()
            let owners = oldOwners.Filter(id => Live(run.Document, id).IsSome) + additions.Map(static row => row.Object.Id)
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
                        >> IO.lift(() => Fault.Unless(attach.IsNone || piece.HasHistoryRecord(), RhinoReason.Unwritable, piece.Id))
                        >> Independent(doc, piece)).As()
                from committed in owners.IsEmpty
                    ? (from removed in result.Traverse(piece => Delete(doc, transaction, piece)).As()
                       from detached in Associate(doc, source.Id, None, transaction)
                       from shown in Visibility(doc, transaction, source, hidden: false)
                       select unit)
                    : (from wall in IO.lift(() => WallFit.Material(source))
                       from tolerances in Tolerances.Read(doc, Space.Model)
                       from arches in IO.lift(() => owners.Traverse(Arch.Definition.State).As())
                       let ids = owners.Map(static owner => owner.Id).Strict()
                       from cut in Scopes.Acquired(Carved(wall, arches, tolerances))
                       from geometry in WallFit.Solid(wall)
                       from opened in IO.lift(() => Fault.Unless(previous.IsSome
                           || geometry.GetVolume() - cut.GetVolume() > double.Pow(tolerances.Absolute, 3d), ArchReason.WallMissed, source.Id))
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
            from record in use(() => new HistoryRecord(run.Command, s_history.Version))
            from recorded in s_history.Record(run.Document, record, source, owners, tolerances)
            from id in transaction.Apply(
                IO.lift(() => Conversions.Present(run.Document.Objects.AddBrep(cut, attributes, record, false))
                    .ToFin(Fault.Of(RhinoReason.Declined, source))),
                placed => Calls.Accepted(() => run.Document.Objects.Delete(placed, quiet: true)))
            from result in Found(run.Document, id)
            from history in unless(result.HasHistoryRecord(), Calls.Accepted(() => result.SetHistory(record))).As()
            select id).Bracket();

    private static IO<Unit> Unlink(CommandRun run, EditTransaction transaction, RhinoObject owner, Arch arch)
        => from openings in Openings(run.Document, owner.Id, arch).MapM(branch =>
               Publish(run, transaction, branch.Source, Some(branch.Link), branch.Link.Owners
                   .Filter(id => id != owner.Id && Live(run.Document, id).IsSome).Strict()))
           from earlier in Legacy(run.Document, owner.Id, arch).MapM(branch =>
               from checkedPieces in branch.Pieces.MapM(piece => Independent(run.Document, piece))
               from removed in branch.Pieces.MapM(piece => Delete(run.Document, transaction, piece))
               from shown in Visibility(run.Document, transaction, branch.Source, hidden: false)
               select unit)
           select unit;

    private static IO<Unit> Restored(CommandRun run, Guid target, bool remove = false)
        => run.Commit(remove ? "Remove arch and restore wall" : "Restore wall", EditTransaction.Run(transaction =>
            from found in Found(run.Document, target)
            from restored in Arch.Definition.OwnerOf(found).Filter(Arch.Definition.HasState).Match(
                Some: owner => RestoreArch(run, transaction, owner, remove),
                None: () => remove ? IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, target)) : RestoreWall(run, transaction, found, keepArches: false))
            select unit));

    private static IO<Unit> RestoreArch(CommandRun run, EditTransaction transaction, RhinoObject owner, bool remove)
        => from arch in IO.lift(() => Arch.Definition.State(owner))
           from restored in CutExists(run.Document, owner.Id, arch) switch {
               true => Unlink(run, transaction, owner, arch),
               false when remove => unitIO,
               _ => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, owner.Id)),
           }
           from changed in remove
               ? Arch.Definition.ObjectIds(owner).MapM(id => Found(run.Document, id)
                   .Bind(piece => Delete(run.Document, transaction, piece))).Map(unit).As()
               : Arch.Definition.Edit(run.Document, owner, static state => state with { Wall = None, OpeningSources = [] }, transaction)
           select unit;

    private static IO<Unit> RestoreWall(CommandRun run, EditTransaction transaction, RhinoObject picked, bool keepArches)
        => from source in IO.lift(() => Original(run.Document, picked))
           from link in IO.lift(() => Opening.Read(source).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, picked.Id))))
           let present = EditableOwners(run.Document, link.Owners)
           from restored in Publish(run, transaction, source, Some(link), keepArches ? present.Map(static owner => owner.Id).Strict() : [])
           from detached in unless(keepArches, present.MapM(owner => Arch.Definition.Edit(run.Document, owner, state => state with {
                   Wall = state.Wall.Filter(fit => fit.Source != source.Id),
                   OpeningSources = state.OpeningSources.Filter(id => id != source.Id).Strict(),
               }, transaction)).Map(unit)).As()
           select unit;

    // --- [COMMAND]

    private const string Restore = nameof(Restore);
    private const string Id = nameof(Id);

    public static IO<Unit> For(RhinoDoc document, Guid arch, bool restore = false) {
        Macro macro = restore
            ? Macro.Of(Definition, new MacroStep.Literal(new ScriptValue.Named(Restore)), new MacroStep.Literal(new ScriptValue.Named(Id)),
                new MacroStep.Literal(ScriptValue.Of(arch)))
            : Macro.Of(Definition, new MacroStep.Literal(new ScriptValue.Named(nameof(Arch))), new MacroStep.Literal(ScriptValue.Of(arch)));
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

    private static IO<IO<Unit>> PickFor(CommandRun run)
        => from id in PickId(run.Document)
           from owner in Found(run.Document, id)
           from arch in IO.lift(() => Arch.Definition.State(owner))
           from cut in arch.Wall.Bind(held => Live(run.Document, held.Source)).Filter(static held => !held.IsReference && !held.IsLocked)
               .Bind(source => Opening.Of(source).Bind(link => Live(run.Document, link.Result)) || Some(source))
               .Filter(held => !held.IsHidden || Opening.Of(held).Exists(link => Live(run.Document, link.Result).IsNone))
               .Match(picked => IO.pure(CutPicked(run, picked.Id, Some(id))), () => PickWall(run, Some(id)).Ask(run.Document))
           select cut;

    private static IO<IO<Unit>> PickRestore(CommandRun run, bool remove) {
        Prompt<IO<Unit>> pick = Picked(remove ? "Arch to remove" : "Arch or cut wall to restore", ObjectType.Curve | Walls,
            found => Arch.Definition.OwnerOf(found).Exists(Arch.Definition.HasState) || (!remove && Opened(run.Document, found)),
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
           from arches in Arch.Found(doc, owner => Arch.Definition.ObjectIds(owner).Exists(id =>
               Live(doc, id).Exists(part => BoundingBox.Intersection(vicinity, part.Geometry.GetBoundingBox(accurate: false)).IsValid)))
           select arches.Map(static row => row.Object.Id).Strict();

    private static bool Opened(RhinoDoc doc, RhinoObject found) => Original(doc, found).ToOption().Exists(source => Opening.Of(source).IsSome);

    private static IO<IO<Unit>> PickUpdate(CommandRun run)
        => Picked("Opened wall to update", Walls, found => Opened(run.Document, found),
            id => run.Commit("Update wall", EditTransaction.Run(transaction =>
                Found(run.Document, id).Bind(wall => RestoreWall(run, transaction, wall, keepArches: true))))).Ask(run.Document);

    public static CommandDefinition Definition { get; } = new("ArchOpening", new CommandInput.Document(static run =>
        (PickWall(run) with {
            Options = PromptOptions.Choose<IO<Unit>>([
                (nameof(Arch), _ => PickFor(run)),
                (Restore, _ => PickRestore(run, remove: false)),
                ("Remove", _ => PickRestore(run, remove: true)),
                ("Update", _ => PickUpdate(run)),
            ]),
        }).Ask(run.Document).Flatten())) {
        Presentation = new("ArchOpening") { Caption = "Opening", Help = "Cut or restore a wall around its arches", Icon = ArchesPlugIn.Icon("Opening") },
        History = Some(History),
    };
}
