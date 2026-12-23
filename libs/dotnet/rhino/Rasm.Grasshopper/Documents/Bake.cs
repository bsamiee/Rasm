using System.Globalization;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BakedObject(BakeKey Key, Guid Id, BakeDataState State, Option<Site> Site, Option<Guid> PartId);

public readonly union BakeTarget(RhinoDoc, File3dm) {
    private const string PathKey = BakeKey.BakeTwigIndex + nameof(Site.Path);
    private const string PartKey = BakeKey.BakePartIndex + nameof(BakedObject.PartId);
    private const string LocationKey = BakeKey.BakeObjectHash + nameof(Point.Location);
    private static readonly Seq<string> s_keys = [
        PathKey, PartKey, LocationKey,
        BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
    ];

    // --- [TABLES]

    internal IO<int> LayerNamed(string path, EditTransaction staging)
        => this switch {
            RhinoDoc document => IO.lift(() => Conversions.Present(document.Layers.AddFlexible(path)).ToFin(Fault.Of(RhinoReason.Declined, path))),
            File3dm file => Named(file.AllLayers, path, staging),
        };

    private static IO<int> Named(File3dmLayerTable layers, string path, EditTransaction staging) {
        IO<Layer> Child(Option<Layer> parent, string name) {
            Guid id = parent.Map(static layer => layer.Id).IfNone(Guid.Empty);
            return IO.lift(() => Optional(layers.FindName(name, id))).Bind(found => found.Match(
                Some: IO.pure,
                None: () => Added(staging, layers, () => layers.AddLayer(name,
                    parent.Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black), id), layers.FindIndex)));
        }

        return IO.lift(() => Conversions.Present(layers.FindFlexible(path))).Bind(existing => existing.Match(
            Some: IO.pure,
            None: () => toSeq(path.Split(ModelComponent.NamePathSeparator, StringSplitOptions.None))
                .FoldM(Option<Layer>.None, (parent, name) => Child(parent, name).Map(Some))
                .Bind(found => IO.lift(found.Map(static layer => layer.Index).ToFin(Fault.Of(RhinoReason.Missing, path))))));
    }

    private static IO<T> Added<T>(EditTransaction staging, File3dmCommonComponentTable<T> table, Func<int> add, Func<int, T> find) where T : ModelComponent
        => staging.Apply(IO.lift(() => Conversions.Present(add()).ToFin(Fault.Of(RhinoReason.Declined, table.ComponentType))),
                index => IO.lift(() => find(index) is { } row
                    ? Fault.Unless(table.Delete(row), RhinoReason.Declined, (table.ComponentType, index))
                    : fun(() => table.Delete(index))()))
            .Bind(index => IO.lift(() => Conversions.Required(find(index), subject: (table.ComponentType, index))));

    internal IO<Unit> LayerAt(int index, EditTransaction staging) {
        IO<Unit> Fill(int count, IO<int> add)
            => index < count ? IO.fail<Unit>(Fault.Of(RhinoReason.Declined, index)) :
                from last in toSeq(Enumerable.Range(count, checked(index - count + 1)))
                    .FoldM(count - 1, (added, _) => added >= index ? IO.pure(added) : add)
                from found in IO.lift(() => Fault.Unless(last == index, RhinoReason.Declined, index))
                select unit;

        return IO.pure(this).Bind(target => target switch {
            RhinoDoc document when document.Layers.FindIndex(index) is { IsDeleted: false } => unitIO,
            File3dm file when file.AllLayers.FindIndex(index) is { IsDeleted: false } => unitIO,
            RhinoDoc document => Fill(document.Layers.Count, IO.lift(() => Conversions.Present(document.Layers.Add()).ToFin(Fault.Of(RhinoReason.Declined, index)))),
            File3dm { AllLayers: var layers } => Fill(toSeq(layers).Fold(-1, static (highest, layer) => int.Max(highest, layer.Index)) + 1,
                Added(staging, layers, () => layers.Count is 0
                    ? layers.AddDefaultLayer(nameof(Layer.Default), System.Drawing.Color.Black)
                    : layers.AddLayer($"{nameof(Layer)} {layers.Count}",
                        toSeq(layers).Find(static layer => !layer.IsDeleted).Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black)),
                    layers.FindIndex).Map(static layer => layer.Index)),
        });
    }

    internal IO<Unit> Group(ObjectAttributes attributes, EditTransaction staging)
        => (this switch {
            RhinoDoc document => IO.lift(() => Conversions.Present(document.Groups.Add()).ToFin(Fault.Of(RhinoReason.Declined, nameof(ObjectAttributes.AddToGroup)))),
            File3dm { AllGroups: var groups } => Added(staging, groups, groups.AddGroup, groups.FindIndex).Map(static group => group.Index),
        }).Bind(index => IO.lift(() => attributes.AddToGroup(index)));

    // --- [READING]

    private static BakeDataState StateOf(BakeDataState state, ObjectAttributes attributes, GeometryBase shape)
        => state is BakeDataState.Valid && attributes.UserDictionary.TryGetPoint3d(LocationKey, out Point3d original)
            && (shape is not Point point || point.Location != original) ? BakeDataState.Expired : state;

    public static (BakeKey Key, Guid Id, BakeDataState State) Harvest(RhinoObject obj) {
        BakeDataState state = BakeKey.HarvestFromObject(obj, out BakeKey key);
        return (key, obj.Id, StateOf(state, obj.Attributes, obj.Geometry));
    }

    public static (BakeKey Key, Guid Id, BakeDataState State) Harvest(File3dmObject obj) {
        BakeDataState state = BakeKey.HarvestFromObject(obj, out BakeKey key);
        return (key, obj.Id, StateOf(state, obj.Attributes, obj.Geometry));
    }

    public IO<Seq<BakedObject>> Baked(params Seq<Guid> sources)
        => IO.pure(this).Map(target => target.Baked(toHashSet(sources.Filter(static id => id != Guid.Empty)))).OnMainThread;

    internal Seq<BakedObject> Baked(HashSet<Guid> sources)
        => sources.IsEmpty ? [] : (this switch {
            RhinoDoc document => Conversions.Rows(document.Objects.GetObjectList(new ObjectEnumeratorSettings {
                HiddenObjects = true,
                LockedObjects = true,
                ReferenceObjects = false,
            }))
                .Filter(obj => sources.Contains(obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid, Guid.Empty)))
                .Map(static obj => (Row: Harvest(obj), Data: obj.Attributes.UserDictionary)),
            File3dm file => Conversions.Rows(file.Objects)
                .Filter(obj => !obj.IsDeleted && obj.Geometry.ObjectType is not (ObjectType.InstanceDefinition or ObjectType.Grip or ObjectType.Phantom)
                    && sources.Contains(obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid, Guid.Empty)))
                .Map(static obj => (Row: Harvest(obj), Data: obj.Attributes.UserDictionary)),
        }).Filter(static entry => entry.Row.State is BakeDataState.Valid or BakeDataState.Expired)
            .Map(static entry => new BakedObject(entry.Row.Key, entry.Row.Id, entry.Row.State,
                entry.Row.Key.ItemIndex >= 0 && entry.Data.TryGetValue(PathKey, out object path) && path is int[] { Length: > 0 } indices && indices.All(static value => value >= 0)
                    ? Some(new Site(new Grasshopper2.Data.Path(indices), entry.Row.Key.ItemIndex)) : None,
                Conversions.Present(entry.Data.GetGuid(PartKey, Guid.Empty)))).Strict();

    // --- [WRITING]

    internal IO<Guid> Write(BakeKey key, Site site, Option<Guid> partId, GeometryBase shape, ObjectAttributes styled, Option<Guid> prior, EditTransaction staging)
        => (from target in IO.pure(this)
            from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(styled.Duplicate(), subject: key)))
            from located in IO.lift(() => {
                ArchivableDictionary data = attributes.UserDictionary;
                bool Remove(string name) => !data.ContainsKey(name) || data.Remove(name);
                return Fault.Unless(data.Set(PathKey, site.Path.ToArray())
                    && partId.Match(Some: id => data.Set(PartKey, id), None: () => Remove(PartKey))
                    && (shape is Point point ? data.Set(LocationKey, point.Location) : Remove(LocationKey)), RhinoReason.Declined, key);
            })
            from written in target switch {
                RhinoDoc document =>
                    from id in prior.Match(
                        Some: held => ObjectEdits.Replace(document, held, shape, ObjectModes.Ignored),
                        None: () => ObjectEdits.Add(document, [new GeometryPair(shape, Some(attributes))]).Bind(added => IO.lift(added.Head.ToFin(Fault.Of(RhinoReason.Declined, key)))))
                    from found in IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: key))
                    from applied in prior.IsSome ? IO.pure(attributes)
                        : Scopes.Acquired(IO.lift(() => Conversions.Required(found.Attributes.Duplicate(), subject: key)))
                    let data = applied.UserDictionary
                    from keyed in IO.lift(() => key.AssignToDictionary(data))
                    from committed in IO.lift(() => Fault.Unless(data.Set(BakeKey.BakeObjectGuid, found.Id)
                        && data.Set(BakeKey.BakeObjectHash, found.Geometry.DataCRC(0u).ToString(CultureInfo.InvariantCulture))
                        && document.Objects.ModifyAttributes(found, applied, quiet: true), RhinoReason.Declined, key))
                    select id,
                File3dm file =>
                    from id in staging.Apply(
                        IO.lift(() => Conversions.Present(file.Objects.Add(shape, attributes)).ToFin(Fault.Of(RhinoReason.Declined, key))),
                        added => IO.lift(() => Fault.Unless(file.Objects.Delete(added), RhinoReason.Declined, added)))
                    from found in IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: key))
                    from keyed in IO.lift(() => key.AssignToObject(found))
                    select id,
            }
            select written).Bracket();

    internal IO<Unit> Deleted(Seq<Guid> ids, EditTransaction staging)
        => this switch {
            RhinoDoc document => ObjectEdits.Remove(document, new ObjectTarget.Ids(ids), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit),
            File3dm { Objects: var objects } =>
                from originals in ids.MapM(id =>
                    from item in Scopes.Acquired(IO.lift(() => Conversions.Required(objects.FindId(id), subject: id)))
                    from copied in IO.lift(item.EnsurePrivateCopy)
                    from owned in IO.lift(Fault.Unless(!item.IsDocumentControlled && item.Id == id, RhinoReason.Declined, id))
                    select (Id: id, Item: item))
                from removed in originals.IterM(row => staging.Apply(
                    IO.lift(() => Fault.Unless(objects.Delete(row.Id), RhinoReason.Declined, row.Id)),
                    _ => IO.lift(() => objects.Add(row.Item)) >> IO.lift(() => Fault.Unless(objects.FindId(row.Id) is not null, RhinoReason.Declined, row.Id)))
                )
                select unit,
        };

    internal IO<Unit> Severed(Guid id, EditTransaction staging) {
        static Fin<Unit> Clear(ArchivableDictionary dictionary)
            => s_keys.Filter(dictionary.ContainsKey).Strict()
                .Traverse(key => Fault.Unless(dictionary.Remove(key), RhinoReason.Declined, key)).As().Map(static _ => unit);

        return this switch {
            RhinoDoc document => (
                from found in IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: id))
                from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(found.Attributes.Duplicate(), subject: id)))
                from cleared in IO.lift(() => Clear(attributes.UserDictionary))
                from committed in IO.lift(() => Fault.Unless(document.Objects.ModifyAttributes(found, attributes, quiet: true), RhinoReason.Declined, id))
                select unit).Bracket(),
            File3dm file =>
                from found in IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: id))
                let dictionary = found.Attributes.UserDictionary
                from prior in staging.Apply(IO.lift(dictionary.Clone), snapshot =>
                    IO.lift(() => Fault.Unless(dictionary.ReplaceContentsWith(snapshot), RhinoReason.Declined, id)))
                from cleared in IO.lift(() => Clear(dictionary))
                select unit,
        };
    }
}

public sealed record Bake(string Process, Option<Guid> Source, ITree Values) {
    private readonly record struct Slot(Either<(int Twig, int Item), Site> Location, Either<int, Guid> Part);

    public StashOverwriteMode Edited { get; init; }
    public bool MatchByOrdinal { get; init; }
    public Func<Site, IPear, int, GeometryBase, Option<Guid>> PartId { get; init; } = static (_, _, _, _) => None;
    public BakeUpdateMode Mode { get; init; } = BakeUpdateMode.Update;
    public UserPattern Pattern { get; init; }
    public MetaPattern Meta { get; init; }
    public Option<ObjectAttributes> Fallback { get; init; }
    public Func<IPear, ObjectAttributes, ObjectAttributes> Styled { get; init; } = static (_, attributes) => attributes;

    public static Bake Named(string process, ITree values) => new(process, GeometryStashObject.NameToGuid(process), values);

    public IO<Seq<Guid>> Into(BakeTarget target) => Into(target, Process, this);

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
                .ThrowIfFail().Map(static id => id.ToString())],
        };

    public static IO<Seq<Guid>> Into(BakeTarget target, string process, params Seq<Bake> bakes) {
        IO<Seq<Guid>> work = EditTransaction.Run(staging =>
            from valid in IO.lift(() => bakes.Traverse(static bake => (Conversions.Known(bake.Mode), Conversions.Known(bake.Edited))
                .Apply(static (_, _) => unit).As()).As())
            from sources in IO.lift(() => Conversions.Unique(bakes.Choose(static bake => bake.Traced).Strict(), identity))
            let existing = target.Baked(toHashSet(sources)).ToLookup(static row => row.Key.ProcessGuid)
            let assistants = memoUnsafe(static (Type type) => Optional(TypeAssistantServer.FindByType(type)).Filter(static assistant => assistant.ZupportsBake))
            from batches in bakes.MapM(bake => bake.Reconciled(target, bake.Traced.ToSeq().Bind(id => toSeq(existing[id])), assistants, staging))
            from severed in batches.Bind(static batch => batch.Detach).IterM(id => target.Severed(id, staging))
            let stale = batches.Bind(static batch => batch.Prune).Strict()
            let written = batches.Bind(static batch => batch.Written).Strict()
            from deleted in when(!stale.IsEmpty, target.Deleted(stale, staging)).As()
            select written);
        return target switch {
            RhinoDoc document => Commits.Commit(document, $"{nameof(Bake)} {process}", work, Some<Redraw>(new Redraw.AllViews(Deferred: true))).Map(static committed => committed.Value),
            File3dm => work,
        };
    }

    private Option<Guid> Traced => Source.Filter(id => id != Guid.Empty && Mode is BakeUpdateMode.Update);

    private IO<ObjectAttributes> Attributes(BakeTarget target, EditTransaction staging)
        => from layer in Conversions.Present(Pattern.Layer).Traverse(path => target.LayerNamed(path, staging)).As()
           from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(Fallback.Match(
               Some: static value => value.Duplicate(),
               None: () => target switch {
                   RhinoDoc document => document.CreateDefaultAttributes(),
                   File3dm file => new ObjectAttributes {
                       LayerIndex = (Optional(file.AllLayers.FindId(file.Settings.CurrentLayerId)).Filter(static current => !current.IsDeleted)
                           || toSeq(file.AllLayers).Find(static current => !current.IsDeleted)).Map(static current => current.Index).IfNone(0),
                   },
               }), subject: Process)))
           let options = Pattern with { Group = false, Layer = "" }
           from styled in IO.lift(() => target switch {
               RhinoDoc document => fun(() => options.AssignToAttributes(attributes, document))(),
               File3dm file => fun(() => options.AssignToAttributes(attributes, file))(),
           })
           from assigned in IO.lift(() => layer.Iter(index => attributes.LayerIndex = index))
           from grouped in when(Pattern.Group, target.Group(attributes, staging)).As()
           select attributes;

    private Slot Address(BakeKey key, Option<Site> site, Option<Guid> part)
        => new(site.Filter(_ => !MatchByOrdinal).ToEither((key.TwigIndex, key.ItemIndex)), part.Filter(_ => !MatchByOrdinal).ToEither(key.PartIndex));

    private IO<(Seq<Guid> Written, Seq<Guid> Detach, Seq<Guid> Prune)> Reconciled(
        BakeTarget target, Seq<BakedObject> earlier, Func<Type, Option<ITypeAssistant>> assistants, EditTransaction staging)
        => (from baseline in Attributes(target, staging)
            from layered in when(baseline.LayerIndex >= 0, target.LayerAt(baseline.LayerIndex, staging)).As()
            let slots = toHashMap(
                from groupRows in earlier.GroupBy(row => Address(row.Key, row.Site, row.PartId))
                let rows = toSeq(groupRows)
                let skip = Edited is StashOverwriteMode.Skip && rows.Exists(static row => row.State is BakeDataState.Expired)
                let valid = rows.Find(static row => row.State is BakeDataState.Valid)
                let prior = (valid || rows.Find(_ => Edited is StashOverwriteMode.Overwrite)).Map(static row => row.Id)
                select (groupRows.Key, (Skip: skip, Prior: prior)))
            let entries = toSeq(
                from twig in Values.AllTwigs.Index()
                from leaf in twig.Item.Pears.Index()
                where leaf.Item is not null
                from assistant in assistants(leaf.Item.Type).ToSeq()
                select (Pear: leaf.Item, Assistant: assistant, Twig: twig.Index, Site: new Site(Values.Paths[twig.Index], leaf.Index)))
            from written in entries.MapM(entry => Written(target, baseline, entry.Pear, entry.Assistant, entry.Site,
                    new BakeKey(Process, Conversions.Unset(Source), entry.Twig, entry.Site.Item, -1), slots, staging))
                .Map(static groups => groups.Flatten().Strict())
            let retained = toHashSet(written)
            let detach = Edited is StashOverwriteMode.Sever
                ? earlier.Filter(static row => row.State is BakeDataState.Expired).Map(static row => row.Id).Strict()
                : []
            let stale = earlier.Filter(row => !retained.Contains(row.Id) && (row.State is BakeDataState.Valid || Edited is StashOverwriteMode.Overwrite)
                && !slots.Find(Address(row.Key, row.Site, row.PartId)).Exists(static slot => slot.Skip)).Map(static row => row.Id).Strict()
            select (written, detach, stale)).Bracket();

    private IO<Seq<Guid>> Written(BakeTarget target, ObjectAttributes baseline, IPear pear, ITypeAssistant assistant, Site site, BakeKey key,
        HashMap<Slot, (bool Skip, Option<Guid> Prior)> slots, EditTransaction staging)
        => (from parts in (from converted in IO.lift(() => Conversions.Rows(assistant.ToGeometry(pear)).Strict())
                           from owned in Scopes.Acquired(IO.pure(converted.Filter(shape => !ReferenceEquals(shape, pear.Item) && !shape.IsDocumentControlled)))
                           select converted).Uninterrupted
            from located in IO.lift(() => Conversions.Unique(parts.Map((shape, index) => {
                BakeKey native = key.WithPart(index);
                Option<Guid> id = PartId(site, pear, index, shape).Filter(static value => value != Guid.Empty);
                return (Shape: shape, Key: native, Part: id, Slot: Address(native, site, id));
            }).Strict(), static part => part.Slot))
            let pending = located.Choose(part => {
                (bool skip, Option<Guid> prior) = (slots.Find(part.Slot) || slots.Find(Address(part.Key, None, None))).IfNone((false, Option<Guid>.None));
                return Conversions.Present(!skip, (part.Shape, part.Key, part.Part, Prior: prior));
            }).Strict()
            from placed in pending.IsEmpty ? IO.pure(Seq<Guid>()) :
                from styled in Prepared(target, baseline, pear, assistant, staging)
                from grouped in when(parts.Count > 1, target.Group(styled, staging)).As()
                from written in pending.MapM(part => Placed(target, pear, site, part, styled, staging))
                select written
            select placed).Bracket();

    private static IO<Guid> Placed(BakeTarget target, IPear pear, Site site, (GeometryBase Shape, BakeKey Key, Option<Guid> Part, Option<Guid> Prior) part,
        ObjectAttributes styled, EditTransaction staging)
        => (ReferenceEquals(part.Shape, pear.Item) || part.Shape.IsDocumentControlled
                ? Scopes.Acquired(IO.lift(() => Conversions.Required(part.Shape.Duplicate(), subject: part.Key)))
                : IO.pure(part.Shape))
            .Bind(shape => target.Write(part.Key, site, part.Part, shape, styled, part.Prior, staging)).Bracket();

    private IO<ObjectAttributes> Prepared(BakeTarget target, ObjectAttributes baseline, IPear pear, ITypeAssistant assistant, EditTransaction staging)
        => from metadata in IO.lift(() => Optional(pear.TryMeta()))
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
           from adjusted in Scopes.Retained(attributes, IO.lift(() => target switch {
               RhinoDoc document => assistant.ModifyBakeAttributes(pear, document, attributes) ?? attributes,
               File3dm file => assistant.ModifyBakeAttributes(pear, file, attributes) ?? attributes,
           }))
           from styled in Scopes.Retained(adjusted, IO.lift(() => Conversions.Required(Styled(pear, adjusted), subject: pear.Type)))
           from text in IO.lift(() => metadata.ToSeq().Bind(meta => toSeq(meta.Names())
               .Filter(static name => !string.Equals(name[0], StandardNames.Rhino.Id[0], StringComparison.OrdinalIgnoreCase))
               .Map(name => (Name: name.ToString(), Text: meta[name].ToString())))
               .Traverse(row => Fault.Unless(styled.SetUserString(row.Name, row.Text), RhinoReason.Declined, row.Name)).As())
           select styled;
}
