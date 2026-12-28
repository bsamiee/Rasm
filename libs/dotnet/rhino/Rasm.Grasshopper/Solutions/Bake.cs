using System.ComponentModel;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using SuperLinq;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BakeItem(Site Site, IPear Pear) {
    internal Option<ITypeAssistant> Assistant { get; init; }

    public Seq<ModelPart> Shapes()
        => Assistant.Map(held => held is IModelParts declared ? declared.PartsOf(Pear)
            : Conversions.Rows(held.ToGeometry(Pear)).Map(static shape => new ModelPart(shape)).Strict()).IfNone([]);
}

public sealed record BakedObject(BakeKey Key, Guid Id, BakeDataState State, Option<Site> Site, Option<Guid> PartId) {
    internal Option<BakedContent> Content { get; init; }
}

internal sealed record BakeEntry(BakeKey Key, Site Site, BakePiece Piece);

public sealed record BakeResult(Seq<Guid> Objects) {
    public Seq<Guid> Created { get; init; }
    public Seq<Guid> Changed { get; init; }
    public Seq<Guid> Removed { get; init; }

    [Description("Objects a designer changed since the last bake, which it left as they are")]
    public Seq<Guid> Edited { get; init; }

    [Description("Objects a designer deleted since the last bake, whose values it did not bake again")]
    public Seq<Guid> Deleted { get; init; }

    [Description("What the target has no place for, such as the start of a texture in a file. Everything else of those parts is baked")]
    public Seq<Error> Losses { get; init; }

    internal BakeResult With(BakeResult next)
        => new(Objects + next.Objects) {
            Created = Created + next.Created, Changed = Changed + next.Changed, Removed = Removed + next.Removed,
            Edited = Edited + next.Edited, Deleted = Deleted + next.Deleted, Losses = (Losses + next.Losses).Distinct().Strict(),
        };
}

public sealed record Bake(string Process, Option<Guid> Source, ITree Values) {
    private readonly record struct Slot(Either<(int Twig, int Item), Site> Location, Either<int, Guid> Part);

    public StashOverwriteMode Edited { get; init; } = StashOverwriteMode.Skip;
    public bool MatchByOrdinal { get; init; }
    public BakeUpdateMode Mode { get; init; } = BakeUpdateMode.Update;
    public UserPattern Pattern { get; init; }
    public MetaPattern Meta { get; init; }
    public Option<ObjectAttributes> Fallback { get; init; }
    public Func<BakeItem, Seq<ModelPart>> Parts { get; init; } = static item => item.Shapes();

    public static Bake Named(string process, ITree values) => new(process, GeometryStashObject.NameToGuid(process), values);

    public Bake Of<T>(Func<Site, Pear<T>, Seq<ModelPart>> parts) where T : notnull {
        Func<BakeItem, Seq<ModelPart>> rest = Parts;
        return this with { Parts = item => item.Pear is Pear<T> pear ? parts(item.Site, pear) : rest(item) };
    }

    // --- [ENTRIES]

    public IO<BakeResult> Into(BakeTarget target) => Into(target, Process, this);

    public static string[] Shapes(Func<Bake, Option<Bake>> rule, BakeContext context, BakeUpdateMode mode, params Seq<(Guid Source, ITree Values)> outputs)
        => outputs.Choose(output => rule(new Bake(context.ProcessName, Conversions.Present(output.Source), output.Values) {
            Mode = mode,
            Pattern = context.UserPattern,
            Meta = context.MetaPattern,
            Fallback = Optional(context.FallbackAttributes),
        })).Strict() switch {
            { IsEmpty: true } => [],
            var bakes => [.. Session.Run(IO.lift(() => Conversions.Required(
                        Optional(context.TargetDocument).Map(static document => (BakeTarget)document) | Optional(context.TargetFile3dm).Map(static file => (BakeTarget)file),
                        subject: context.ProcessName))
                    .Bind(target => Into(target, context.ProcessName, bakes)))
                .Match(Succ: static result => result.Losses.Iter(static lost => ignore(Session.Failed(lost))).Return(result.Objects), Fail: static error => Session.Failed(error).Return(Seq<Guid>()))
                .Map(static id => id.ToString())],
        };

    public static IO<BakeResult> Into(BakeTarget target, string process, params Seq<Bake> bakes) {
        IO<BakeResult> work = EditTransaction.Run(staging =>
            from valid in IO.lift(() => bakes.Traverse(static bake => (Conversions.Known(bake.Mode), Conversions.Known(bake.Edited))
                .Apply(static (_, _) => unit).As()).As())
            from sources in IO.lift(() => Conversions.Unique(bakes.Choose(static bake => bake.Traced).Strict(), identity))
            let existing = target.Found(toHashSet(sources)).ToLookup(static row => row.Object.Key.ProcessGuid)
            from results in bakes.MapM(bake => bake.Reconciled(target, bake.Traced.ToSeq().Bind(id => toSeq(existing[id])).Strict(), staging))
            from cleared in results.IterM(static row => row.Cleared)
            select results.Fold(new BakeResult([]), static (all, next) => all.With(next.Result)));
        return target switch {
            RhinoDoc document => Commits.Commit(document, $"{nameof(Bake)} {process}", work, Some<Redraw>(new Redraw.AllViews(Deferred: true))),
            File3dm => work,
        };
    }

    private Option<Guid> Traced => Source.Filter(id => id != Guid.Empty && Mode is BakeUpdateMode.Update);

    // --- [RECONCILIATION]

    private IO<(BakeResult Result, IO<Unit> Cleared)> Reconciled(BakeTarget target, Seq<(BakedObject Object, Func<Guid> Content)> found, EditTransaction staging)
        => (from record in BakeRecord.Read(target, Source)
            let standing = record.Standing(found)
            let gone = Traced.Filter(_ => Edited is StashOverwriteMode.Skip).ToSeq().Bind(source => record.Gone(new BakeKey(Process, source, -1, -1, -1), standing)).Strict()
            from baseline in Baseline(target, record, staging)
            from items in IO.lift(Items)
            from resources in new BakeResources(target, Edited, baseline.Record, staging).With(items.Bind(static item => item.Parts), baseline.Attributes.LayerIndex)
            from entries in items.MapM(item => Entries(item.Item, item.Twig, item.Parts, baseline.Attributes, resources)).Map(static rows => rows.Flatten().Strict())
            from unique in IO.lift(() => Conversions.Unique(resources.Sheeted(entries), entry => SlotOf(entry.Key, Some(entry.Site), entry.Piece.Part.Id)))
            let matched = Matched(unique, standing + gone)
            let fresh = matched.Pairs.Filter(static pair => pair.Held.ForAll(static held => held.Fate is BakeFate.Detached)).Map(static pair => pair.Entry).Strict()
            let written = Fated(matched.Pairs, BakeFate.Written)
            let kept = Fated(matched.Pairs, BakeFate.Kept)
            from grouped in Grouped(target, unique, fresh, written + kept, staging)
            from added in fresh.IsEmpty ? IO.pure(Seq<Guid>()) : target.Added(fresh.Map(static entry => entry.Piece).Strict(), staging)
            from changed in written.MapM(pair => target.Changed(pair.Held, pair.Entry.Piece, staging))
            let live = (fresh.Zip(added, static (entry, id) => (Entry: entry, Id: id)) + written.Zip(changed, static (pair, id) => (pair.Entry, Id: id))).Strict()
            let beside = kept.Filter(static pair => pair.Held.Content.Exists(held => held.Sheet != pair.Entry.Piece.Sheet)).Map(static pair => (pair.Entry, pair.Held.Id)).Strict()
            let owners = toHashMap((live + beside).Map(static row => (row.Entry.Key, row.Id)))
            from painted in resources.Painted(live.Map(static row => (row.Id, row.Entry.Piece)).Strict())
            from laid in resources.Laid(unique.Map(entry => (entry.Piece, owners.Find(entry.Key))).Strict())
            from keyed in (live + kept.Filter(static pair => pair.Held.Key != pair.Entry.Key).Map(static pair => (pair.Entry, pair.Held.Id))).IterM(row => target.Keyed(row.Id, row.Entry.Key))
            from recorded in (live + beside).MapM(row => target.Content(row.Id).Map(stored => (row.Entry.Key, Row: BakeRecord.Row.Of(row.Id, row.Entry, row.Entry.Piece.Held(stored)))))
            from severed in (Fated(matched.Pairs, BakeFate.Detached).Map(static pair => pair.Held)
                    + matched.Free.Filter(row => Edited is StashOverwriteMode.Sever && row.State is BakeDataState.Expired)).IterM(row => target.Severed(row.Id, staging))
            let stale = matched.Free.Filter(row => row.State is BakeDataState.Valid || Edited is StashOverwriteMode.Overwrite).Map(static row => row.Id).Strict()
            from deleted in when(!stale.IsEmpty, target.Deleted(stale, staging)).As()
            let left = Fated(matched.Pairs, BakeFate.LeftAlone)
            let absent = toHashSet(gone.Map(static row => row.Id))
            let loose = toHashSet(matched.Free.Filter(row => Edited is StashOverwriteMode.Skip && row.State is BakeDataState.Expired && !absent.Contains(row.Id)).Map(static row => row.Id))
            let rows = toHashMap((kept + left).Choose(static pair => pair.Held.Content.Map(held => (pair.Entry.Key, Row: BakeRecord.Row.Of(pair.Held.Id, pair.Entry, held))))).AddOrUpdateRange(recorded)
            let objects = (unique.Choose(entry => rows.Find(entry.Key)) + record.Objects.Filter(row => Traced.IsNone || loose.Contains(row.Id))).Strict()
            from settled in resources.Settled()
            from stored in (settled.Record with { Objects = objects }).Write(target, Source, record, staging)
            let ids = toHashMap(live.Map(static row => (row.Entry.Key, row.Id)) + kept.Map(static pair => (pair.Entry.Key, pair.Held.Id)))
            select (new BakeResult(unique.Choose(entry => ids.Find(entry.Key)).Strict()) {
                Created = added,
                Changed = changed + beside.Map(static row => row.Id),
                Removed = stale,
                Edited = left.Map(static pair => pair.Held.Id).Filter(id => !absent.Contains(id)).Strict() + toSeq(loose),
                Deleted = left.Map(static pair => pair.Held.Id).Filter(id => absent.Contains(id)).Strict(),
                Losses = resources.Losses,
            }, settled.Cleared)).Bracket();

    private static Seq<(BakeEntry Entry, BakedObject Held)> Fated(Seq<(BakeEntry Entry, Option<(BakedObject Row, BakeFate Fate)> Held)> pairs, BakeFate fate)
        => pairs.Choose(pair => pair.Held.Filter(held => held.Fate == fate).Map(held => (pair.Entry, held.Row))).Strict();

    private static IO<Unit> Grouped(BakeTarget target, Seq<BakeEntry> entries, Seq<BakeEntry> fresh, Seq<(BakeEntry Entry, BakedObject Held)> earlier, EditTransaction staging) {
        ILookup<(int, int), Guid> siblings = earlier.ToLookup(static pair => Value(pair.Entry), static pair => pair.Held.Id);
        FrozenSet<(int, int)> several = entries.GroupBy(Value).Where(static parts => parts.Skip(1).Any()).Select(static parts => parts.Key).ToFrozenSet();
        return fresh.Filter(entry => several.Contains(Value(entry))).GroupBy(Value).IterM(parts =>
            toSeq(siblings[parts.Key]).Head.Match(Some: target.Groups, None: () => target.NewGroup(staging).Map(static index => Seq(index)))
                .Map(groups => toSeq(parts).Iter(entry => groups.Iter(entry.Piece.Attributes.AddToGroup))));

        static (int, int) Value(BakeEntry entry) => (entry.Key.TwigIndex, entry.Key.ItemIndex);
    }

    // --- [MATCHING]

    private Slot SlotOf(BakeKey key, Option<Site> site, Option<Guid> part)
        => new(site.Filter(_ => !MatchByOrdinal).ToEither((key.TwigIndex, key.ItemIndex)), part.Filter(_ => !MatchByOrdinal).ToEither(key.PartIndex));

    private (Seq<(BakeEntry Entry, Option<(BakedObject Row, BakeFate Fate)> Held)> Pairs, Seq<BakedObject> Free) Matched(Seq<BakeEntry> entries, Seq<BakedObject> earlier) {
        BakeDataState first = Edited is StashOverwriteMode.Skip ? BakeDataState.Expired : BakeDataState.Valid;
        Seq<Func<Slot, Slot, bool, Option<(Guid, Guid)>, Option<(Option<Slot>, Option<(Guid, Guid)>)>>> passes = [
            static (slot, _, _, content) => content.Map(pair => (Some(slot), Some(pair))),
            static (_, _, named, content) => named ? None : content.Map(static pair => (Option<Slot>.None, Some(pair))),
            static (slot, _, _, _) => Some((Some(slot), Option<(Guid, Guid)>.None)),
            static (_, ordinal, _, _) => Some((Some(ordinal), Option<(Guid, Guid)>.None)),
        ];
        (Seq<BakeEntry> _, Seq<BakedObject> free, HashMap<BakeKey, BakedObject> found) = passes.Fold(
            (Open: entries, Free: toSeq(earlier.OrderBy(row => row.State != first)).Strict(), Found: HashMap<BakeKey, BakedObject>()), (state, pass) => {
                HashMap<((Option<Slot>, Option<(Guid, Guid)>), int), BakedObject> rows = toHashMap(
                    toSeq(state.Free.Choose(row => {
                        Slot slot = SlotOf(row.Key, row.Site, row.PartId);
                        return pass(slot, slot, row.PartId.IsSome, row.Content.Map(static held => (held.Shape, held.Dress))).Map(key => (Key: key, Row: row));
                    }).IndexBy(static row => row.Key)).Map(static row => ((row.item.Key, row.index), row.item.Row)));
                Seq<(BakeKey Key, BakedObject Row)> pairs = toSeq(state.Open.Choose(entry =>
                    pass(SlotOf(entry.Key, Some(entry.Site), entry.Piece.Part.Id), SlotOf(entry.Key, None, None), entry.Piece.Part.Id.IsSome,
                        Some((entry.Piece.Shape, entry.Piece.Dress))).Map(key => (Key: key, Entry: entry))).IndexBy(static entry => entry.Key))
                    .Choose(entry => rows.Find((entry.item.Key, entry.index)).Map(row => (entry.item.Entry.Key, row))).Strict();
                HashMap<BakeKey, BakedObject> held = state.Found.AddRange(pairs);
                HashSet<Guid> claimed = toHashSet(pairs.Map(static pair => pair.Row.Id));
                return (state.Open.Filter(entry => !held.ContainsKey(entry.Key)).Strict(), state.Free.Filter(row => !claimed.Contains(row.Id)).Strict(), held);
            });
        return (entries.Map(entry => (entry, found.Find(entry.Key).Map(row => (row, Fate: BakeResources.Fate(Edited, edited: row.State is BakeDataState.Expired,
            same: row.Content.Exists(held => held.Shape == entry.Piece.Shape && held.Dress == entry.Piece.Dress)))))).Strict(), free);
    }

    // --- [VALUES]

    private Seq<(BakeItem Item, int Twig, Seq<ModelPart> Parts)> Items() {
        Func<Type, Option<ITypeAssistant>> assistants = memoUnsafe(static (Type type) => Optional(TypeAssistantServer.FindByType(type)).Filter(static assistant => assistant.ZupportsBake));
        return toSeq(from twig in Values.AllTwigs.Index()
                     from leaf in twig.Item.Pears.Index()
                     where leaf.Item is not null
                     let item = new BakeItem(new Site(Values.Paths[twig.Index], leaf.Index), leaf.Item) { Assistant = assistants(leaf.Item.Type) }
                     let parts = Parts(item).Strict()
                     where !parts.IsEmpty
                     select (item, twig.Index, parts)).Strict();
    }

    private IO<(ObjectAttributes Attributes, BakeRecord Record)> Baseline(BakeTarget target, BakeRecord record, EditTransaction staging)
        => from named in Conversions.Present(Pattern.Layer).Traverse(path => target.LayerNamed(path, staging)).As()
           from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(Fallback.Match(
               Some: static value => value.Duplicate(),
               None: target.CreateAttributes), subject: Process)))
           let options = Pattern with { Group = false, Layer = "" }
           from styled in IO.lift(() => target switch {
               RhinoDoc document => fun(() => options.AssignToAttributes(attributes, document))(),
               File3dm file => fun(() => options.AssignToAttributes(attributes, file))(),
           })
           let unstated = named.IsNone && attributes.LayerIndex == target.CurrentLayer
           from layered in IO.lift(() => (named || (unstated ? target.Index<Layer>(record.Layer) : None)).Iter(index => attributes.LayerIndex = index))
           from present in when(attributes.LayerIndex >= 0, target.LayerAt(attributes.LayerIndex, staging)).As()
           from together in Pattern.Group
               ? target.Index<Group>(record.Group).Match(Some: IO.pure, None: () => target.NewGroup(staging)).Map(Some)
               : IO.pure(Option<int>.None)
           from joined in IO.lift(() => together.Iter(index => {
               attributes.RemoveFromAllGroups();
               attributes.AddToGroup(index);
           }))
           select (attributes, record with {
               Layer = unstated ? Optional(target.Manifest.FindIndex<Layer>(attributes.LayerIndex)).Map(static layer => layer.Id) : record.Layer,
               Group = together.Bind(index => Optional(target.Manifest.FindIndex<Group>(index))).Map(static row => row.Id) || record.Group,
           });

    private IO<Seq<BakeEntry>> Entries(BakeItem item, int twig, Seq<ModelPart> parts, ObjectAttributes baseline, BakeResources resources)
        => from attributes in Prepared(item, baseline, resources.Target, resources.Staging)
           from pieces in parts.MapM(part => resources.Staged(part, attributes))
           select pieces.Map((piece, index) => new BakeEntry(new BakeKey(Process, Conversions.Unset(Source), twig, item.Site.Item, index), item.Site, piece)).Strict();

    private IO<ObjectAttributes> Prepared(BakeItem item, ObjectAttributes baseline, BakeTarget target, EditTransaction staging)
        => from metadata in IO.lift(() => Optional(item.Pear.TryMeta()))
           let index = metadata.Bind(meta => Meta.UseLayer && meta.Get(StandardNames.Rhino.Layer, out int stored) ? Conversions.Present(stored) : None)
           from layer in index.Match(
               Some: value => target.LayerAt(value, staging).Map(_ => Some(value)),
               None: () => metadata.Bind(meta => Meta.UseLayer && meta.Get(StandardNames.Rhino.Layer, out string path) ? Conversions.Present(path) : None)
                   .Traverse(path => target.LayerNamed(path, staging)).As())
           let options = Meta with { UseLayer = false }
           from attributes in Scopes.Acquired(IO.lift(() => target switch {
               RhinoDoc document => options.ModifyAttributes(baseline, document, metadata.ValueUnsafe()),
               File3dm file => options.ModifyAttributes(baseline, file, metadata.ValueUnsafe()),
           }))
           from assigned in IO.lift(() => layer.Iter(value => attributes.LayerIndex = value))
           from adjusted in Scopes.Retained(attributes, IO.lift(() => item.Assistant.Bind(assistant => Optional(target switch {
               RhinoDoc document => assistant.ModifyBakeAttributes(item.Pear, document, attributes),
               File3dm file => assistant.ModifyBakeAttributes(item.Pear, file, attributes),
           })).IfNone(attributes)))
           from text in IO.lift(() => metadata.ToSeq().Bind(meta => toSeq(meta.Names())
               .Filter(static name => !string.Equals(name[0], StandardNames.Rhino.Id[0], StringComparison.OrdinalIgnoreCase))
               .Map(name => (Name: name.ToString(), Text: meta[name].ToString())))
               .Traverse(row => Fault.Unless(adjusted.SetUserString(row.Name, row.Text), RhinoReason.Declined, row.Name)).As())
           select adjusted;
}
