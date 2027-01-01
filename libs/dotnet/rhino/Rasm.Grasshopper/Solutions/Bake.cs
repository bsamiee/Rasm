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
    public Seq<Guid> Edited { get; init; }
    public Seq<Guid> Deleted { get; init; }
    public Seq<Error> Losses { get; init; }
}

public sealed record Bake(string Process, Option<Guid> Source, ITree Values) {
    public StashOverwriteMode Edited { get; init; } = StashOverwriteMode.Skip;
    public bool MatchByOrdinal { get; init; }
    public BakeUpdateMode Mode { get; init; } = BakeUpdateMode.Update;
    public UserPattern Pattern { get; init; }
    public MetaPattern Meta { get; init; }
    public Option<ObjectAttributes> Fallback { get; init; }
    public Func<BakeItem, Seq<ModelPart>> Parts { get; init; } = static item => item.Shapes();

    private Option<Guid> Traced => Source.Filter(id => id != Guid.Empty && Mode is BakeUpdateMode.Update);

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
            let shared = bakes.Choose(static bake => bake.Source).CountBy(identity).Where(static pair => pair.Value > 1).Select(static pair => pair.Key).ToFrozenSet()
            from results in bakes.MapM(bake => bake.Reconciled(target, bake.Traced.ToSeq().Bind(id => toSeq(existing[id])).Strict(), staging)
                .Bind(row => bake.Source.Exists(shared.Contains) ? row.Save.Map(clear => (row.Result, Save: IO.pure(clear))) : IO.pure(row)))
            from saved in results.MapM(static row => row.Save)
            from cleared in saved.IterM(identity).Uninterrupted
            select new BakeResult(results.Bind(static row => row.Result.Objects).Strict()) {
                Created = results.Bind(static row => row.Result.Created).Strict(),
                Changed = results.Bind(static row => row.Result.Changed).Strict(),
                Removed = results.Bind(static row => row.Result.Removed).Strict(),
                Edited = results.Bind(static row => row.Result.Edited).Strict(),
                Deleted = results.Bind(static row => row.Result.Deleted).Strict(),
                Losses = results.Bind(static row => row.Result.Losses).Distinct().Strict(),
            });
        return target switch {
            RhinoDoc document => Commits.Commit(document, $"{nameof(Bake)} {process}", work, Some<Redraw>(new Redraw.AllViews(Deferred: true))),
            File3dm => work,
        };
    }

    // --- [RECONCILIATION]

    private IO<(BakeResult Result, IO<IO<Unit>> Save)> Reconciled(BakeTarget target, Seq<(BakedObject Object, Func<Guid> Content)> found, EditTransaction staging)
        => (from record in BakeRecord.Read(target, Source)
            let standing = record.Standing(found)
            let gone = Traced.Filter(_ => Edited is StashOverwriteMode.Skip).ToSeq().Bind(source => record.Gone(new BakeKey(Process, source, -1, -1, -1), standing)).Strict()
            from baseline in Baseline(target, record, staging)
            from items in IO.lift(Items)
            from resources in new BakeResources(target, Edited, baseline.Record, staging).With(items.Bind(static item => item.Parts), baseline.Attributes.LayerIndex)
            from entries in items.MapM(item => Entries(item.Item, item.Twig, item.Parts, baseline.Attributes, resources)).Map(static rows => rows.Flatten().Strict())
            from unique in IO.lift(() => Conversions.Unique(target is File3dm ? entries : BakeResources.Sheeted(entries), Slot))
            let matched = Matched(unique, standing + gone)
            let fresh = matched.Fresh
            let written = toSeq(matched.Pairs[BakeFate.Written])
            let kept = toSeq(matched.Pairs[BakeFate.Kept])
            from added in fresh.IsEmpty ? IO.pure(Seq<Guid>()) : Grouped(target, unique, fresh, written + kept, staging)
                .Bind(_ => target.Added(fresh.Map(static entry => entry.Piece).Strict(), staging))
            from changed in written.MapM(pair => target.Changed(pair.Held, pair.Entry.Piece, staging))
            let live = (fresh.Zip(added, static (entry, id) => (Entry: entry, Id: id)) + written.Zip(changed, static (pair, id) => (pair.Entry, Id: id))).Strict()
            let beside = kept.Filter(static pair => pair.Held.Content.Exists(held => held.Sheet != pair.Entry.Piece.Sheet)).Map(static pair => (pair.Entry, pair.Held.Id)).Strict()
            let placed = (live + beside).Strict()
            let owners = toHashMap(placed.Map(static row => (row.Entry.Key, row.Id)))
            from painted in resources.Painted(live.Map(static row => (row.Id, row.Entry.Piece)).Strict())
            from laid in resources.Laid(unique.Map(entry => (entry.Piece, owners.Find(entry.Key))).Strict())
            from keyed in (live + kept.Filter(static pair => pair.Held.Key != pair.Entry.Key).Map(static pair => (pair.Entry, pair.Held.Id)))
                .IterM(row => target.Keyed(row.Id, Some(row.Entry.Key), staging))
            from recorded in placed.MapM(row => target.Content(row.Id).Map(stored => {
                BakePiece piece = row.Entry.Piece;
                return (row.Entry.Key, Row: BakeRecord.Row.Of(row.Id, row.Entry, new(piece.Shape, piece.Dress, piece.Sheet, stored, piece.Mode)));
            }))
            from severed in (toSeq(matched.Pairs[BakeFate.Detached]).Map(static pair => pair.Held)
                    + matched.Free.Filter(row => Edited is StashOverwriteMode.Sever && row.State is BakeDataState.Expired)).IterM(row => target.Keyed(row.Id, None, staging))
            let stale = matched.Free.Filter(row => row.State is BakeDataState.Valid || Edited is StashOverwriteMode.Overwrite).Map(static row => row.Id).Strict()
            from deleted in when(!stale.IsEmpty, target.Deleted(stale, staging)).As()
            let left = toSeq(matched.Pairs[BakeFate.LeftAlone])
            let absent = toHashSet(gone.Map(static row => row.Id))
            let skipped = left.Map(static pair => pair.Held.Id).Partition(absent.Contains)
            let loose = toHashSet(matched.Free.Filter(row => Edited is StashOverwriteMode.Skip && row.State is BakeDataState.Expired && !absent.Contains(row.Id)).Map(static row => row.Id))
            let rows = toHashMap((kept + left).Choose(static pair => pair.Held.Content.Map(held => (pair.Entry.Key, Row: BakeRecord.Row.Of(pair.Held.Id, pair.Entry, held))))).AddOrUpdateRange(recorded)
            let objects = (unique.Choose(entry => rows.Find(entry.Key)) + record.Objects.Filter(row => Traced.IsNone || loose.Contains(row.Id))).Strict()
            let ids = owners.AddOrUpdateRange(kept.Map(static pair => (pair.Entry.Key, pair.Held.Id)))
            select (new BakeResult(unique.Choose(entry => ids.Find(entry.Key)).Strict()) {
                Created = added,
                Changed = changed + beside.Map(static row => row.Id),
                Removed = stale,
                Edited = skipped.Second + toSeq(loose),
                Deleted = skipped.First,
                Losses = resources.Losses,
            }, resources.Settled(objects, Source, record))).Bracket();

    private static IO<Unit> Grouped(BakeTarget target, Seq<BakeEntry> entries, Seq<BakeEntry> fresh, Seq<(BakeEntry Entry, BakedObject Held)> earlier, EditTransaction staging) {
        ILookup<Site, Guid> siblings = earlier.ToLookup(static pair => pair.Entry.Site, static pair => pair.Held.Id);
        FrozenSet<Site> several = entries.CountBy(static entry => entry.Site).Where(static parts => parts.Value > 1).Select(static parts => parts.Key).ToFrozenSet();
        return fresh.Filter(entry => several.Contains(entry.Site)).GroupBy(static entry => entry.Site).IterM(parts =>
            toSeq(siblings[parts.Key]).Head.Match(Some: target.Groups, None: () => target.NewGroup(staging).Map(static index => Seq(index)))
                .Map(groups => toSeq(parts).Iter(entry => groups.Iter(entry.Piece.Attributes.AddToGroup))));
    }

    // --- [MATCHING]

    private (Either<(int Twig, int Item), Site> Location, Either<int, Guid> Part) Slot(BakeEntry entry)
        => Slot(entry.Key, Some(entry.Site), entry.Piece.Part.Id);

    private (Either<(int Twig, int Item), Site> Location, Either<int, Guid> Part) Slot(BakeKey key, Option<Site> site, Option<Guid> part)
        => (site.Filter(_ => !MatchByOrdinal).ToEither((key.TwigIndex, key.ItemIndex)), part.Filter(_ => !MatchByOrdinal).ToEither(key.PartIndex));

    private sealed record Matches(Seq<BakeEntry> Open, Seq<BakedObject> Free, HashMap<BakeKey, BakedObject> Found = default) {
        internal Matches By<T>(Func<BakeEntry, Option<T>> requested, Func<BakedObject, Option<T>> previous) where T : notnull
            => Open.IsEmpty || Free.IsEmpty ? this : Paired(requested, Free.Choose(row => previous(row).Map(key => (Key: key, Row: row)))
                .ToLookup(static row => row.Key, static row => row.Row));

        private Matches Paired<T>(Func<BakeEntry, Option<T>> requested, ILookup<T, BakedObject> rows) where T : notnull {
            Seq<(BakeKey Key, BakedObject Row)> pairs = toSeq(Open.Choose(entry => requested(entry).Map(key => (Match: key, entry.Key)))
                .GroupBy(static row => row.Match, static row => row.Key)).Bind(group => toSeq(group.Zip(rows[group.Key]))).Strict();
            HashMap<BakeKey, BakedObject> held = Found.AddRange(pairs);
            HashSet<Guid> claimed = toHashSet(pairs.Map(static pair => pair.Row.Id));
            return new(Open.Filter(entry => !held.ContainsKey(entry.Key)).Strict(), Free.Filter(row => !claimed.Contains(row.Id)).Strict(), held);
        }
    }

    private (Seq<BakeEntry> Fresh, ILookup<BakeFate, (BakeEntry Entry, BakedObject Held)> Pairs, Seq<BakedObject> Free) Matched(Seq<BakeEntry> entries, Seq<BakedObject> earlier) {
        BakeDataState first = Edited is StashOverwriteMode.Skip ? BakeDataState.Expired : BakeDataState.Valid;
        (Seq<BakedObject> preferred, Seq<BakedObject> rest) = earlier.Partition(row => row.State == first);
        Matches pending = new(entries, preferred + rest);
        (Seq<BakeEntry> open, Seq<BakedObject> free, HashMap<BakeKey, BakedObject> found) = pending
            .By(entry => Some((Slot(entry), entry.Piece.Shape, entry.Piece.Dress)),
                row => row.Content.Map(held => (Slot(row.Key, row.Site, row.PartId), held.Shape, held.Dress)))
            .By(static entry => Conversions.Present(entry.Piece.Part.Id.IsNone, (entry.Piece.Shape, entry.Piece.Dress)),
                static row => row.Content.Filter(_ => row.PartId.IsNone).Map(static held => (held.Shape, held.Dress)))
            .By(entry => Some(Slot(entry)), row => Some(Slot(row.Key, row.Site, row.PartId)))
            .By(entry => Some(Slot(entry.Key, None, None)), row => Some(Slot(row.Key, row.Site, row.PartId)));
        ILookup<BakeFate, (BakeEntry Entry, BakedObject Held)> matched = entries.Choose(entry => found.Find(entry.Key).Map(row => (Entry: entry, Held: row)))
            .ToLookup(pair => BakeResources.Fate(Edited, edited: pair.Held.State is BakeDataState.Expired,
                same: pair.Held.Content.Exists(content => content.Shape == pair.Entry.Piece.Shape && content.Dress == pair.Entry.Piece.Dress)));
        HashSet<BakeKey> detached = toHashSet(matched[BakeFate.Detached].Select(static pair => pair.Entry.Key));
        return (detached.IsEmpty ? open : entries.Filter(entry => !found.ContainsKey(entry.Key) || detached.Contains(entry.Key)).Strict(), matched, free);
    }

    // --- [PREPARATION]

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
