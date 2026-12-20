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

public readonly union BakeTarget(RhinoDoc, File3dm) {
    private const string LocationKey = BakeKey.BakeObjectHash + nameof(Point.Location);
    private static readonly Seq<string> s_keys = [
        LocationKey,
        BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
    ];

    internal IO<ObjectAttributes> Attributes(Bake bake, EnvIO staging)
        => from layer in Conversions.Present(bake.Pattern.Layer).Traverse(path => LayerNamed(path, staging)).As()
           from attributes in Scopes.Acquired(IO.lift(() => bake.Fallback.Map(static value => value.Duplicate()).IfNone(() => this switch {
               RhinoDoc document => document.CreateDefaultAttributes(),
               File3dm file => new ObjectAttributes {
                   LayerIndex = (Optional(file.AllLayers.FindId(file.Settings.CurrentLayerId)).Filter(static current => !current.IsDeleted)
                               || toSeq(file.AllLayers).Find(static current => !current.IsDeleted))
                           .Map(static current => current.Index)
                           .IfNone(0),
               },
           })))
           let options = bake.Pattern with { Group = false }
           from styled in IO.lift(() => this switch {
               RhinoDoc document => fun(() => options.AssignToAttributes(attributes, document))(),
               File3dm file => fun(() => options.AssignToAttributes(attributes, file))(),
           })
           from assigned in IO.lift(() => layer.Iter(index => attributes.LayerIndex = index))
           from grouped in when(bake.Pattern.Group, Group(attributes, staging)).As()
           select attributes;

    private IO<int> LayerNamed(string path, EnvIO staging)
        => this switch {
            RhinoDoc document => IO.lift(() => Conversions.Present(document.Layers.AddFlexible(path)).ToFin(Fault.Of(RhinoReason.Declined, path))),
            File3dm file => IO.lift(() => Conversions.Present(file.AllLayers.FindFlexible(path))).Bind(existing => existing.Match(
                Some: IO.pure,
                None: () => toSeq(path.Split(ModelComponent.NamePathSeparator, StringSplitOptions.None))
                    .FoldM((Id: Guid.Empty, Index: -1), (parent, name) =>
                        IO.lift(() => Optional(file.AllLayers.FindName(name, parent.Id))).Bind(found => found.Match(
                            Some: static layer => IO.pure((layer.Id, layer.Index)),
                            None: () => from created in Scopes.Acquired(IO.lift(() => Conversions.Present(file.AllLayers.AddLayer(name,
                                        Optional(file.AllLayers.FindId(parent.Id)).Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black), parent.Id))
                                    .ToFin(Fault.Of(RhinoReason.Declined, (path, name)))),
                                    index => IO.lift(() => Fault.Unless(file.AllLayers.Delete(index), RhinoReason.Declined, index))).Scoped(Some(staging))
                                        from layer in IO.lift(() => Conversions.Required(file.AllLayers.FindIndex(created), subject: (path, name)))
                                        select (layer.Id, layer.Index)))).Map(static layer => layer.Index))),
        };

    internal IO<Unit> LayerAt(int index, EnvIO staging) {
        Fin<int> Checked(int added) => Conversions.Present(added).ToFin(Fault.Of(RhinoReason.Declined, index));

        IO<Unit> Fill(int count, Func<IO<int>> add)
            => index < count ? IO.fail<Unit>(Fault.Of(RhinoReason.Declined, index)) :
                from last in toSeq(Enumerable.Range(count, checked(index - count + 1)))
                    .FoldM(count - 1, (added, _) => added >= index ? IO.pure(added) : add())
                from found in IO.lift(() => Fault.Unless(last == index, RhinoReason.Declined, index))
                select unit;

        return IO.lift(() => this switch {
            RhinoDoc document when document.Layers.FindIndex(index) is { IsDeleted: false } => unitIO,
            File3dm file when file.AllLayers.FindIndex(index) is { IsDeleted: false } => unitIO,
            RhinoDoc document => Fill(document.Layers.Count, () => IO.lift(() => Checked(document.Layers.Add()))),
            File3dm file => Fill(toSeq(file.AllLayers).Fold(-1, static (highest, layer) => int.Max(highest, layer.Index)) + 1,
                () => Scopes.Acquired(IO.lift(() => Checked(file.AllLayers.Count is 0
                    ? file.AllLayers.AddDefaultLayer(nameof(Layer.Default), System.Drawing.Color.Black)
                    : file.AllLayers.AddLayer($"{nameof(Layer)} {file.AllLayers.Count}",
                        toSeq(file.AllLayers).Find(static layer => !layer.IsDeleted).Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black)))),
                    added => IO.lift(() => Fault.Unless(file.AllLayers.Delete(added), RhinoReason.Declined, added))).Scoped(Some(staging))),
        }).Flatten();
    }

    internal IO<Unit> Group(ObjectAttributes attributes, EnvIO staging) {
        static Fin<int> Added(int index) => Conversions.Present(index).ToFin(Fault.Of(RhinoReason.Declined, nameof(ObjectAttributes.AddToGroup)));

        return (this switch {
            RhinoDoc document => IO.lift(() => Added(document.Groups.Add())),
            File3dm file => Scopes.Acquired(IO.lift(() => Added(file.AllGroups.AddGroup())),
                index => IO.lift(() => Fault.Unless(file.AllGroups.Delete(index), RhinoReason.Declined, index))).Scoped(Some(staging)),
        }).Bind(index => IO.lift(() => attributes.AddToGroup(index)));
    }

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

    public IO<Seq<(BakeKey Key, Guid Id, BakeDataState State)>> Baked(params Seq<Guid> sources)
        => IO.lift(() => Baked(toHashSet(sources.Filter(static id => id != Guid.Empty)))).OnMainThread;

    internal Seq<(BakeKey Key, Guid Id, BakeDataState State)> Baked(HashSet<Guid> sources)
        => sources.IsEmpty ? [] : (this switch {
            RhinoDoc document => Conversions.Rows(document.Objects.GetObjectList(new ObjectEnumeratorSettings {
                HiddenObjects = true,
                LockedObjects = true,
                ReferenceObjects = false,
            }))
                .Filter(obj => sources.Contains(obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid, Guid.Empty)))
                .Map(static obj => Harvest(obj)),
            File3dm file => Conversions.Rows(file.Objects)
                .Filter(obj => !obj.IsDeleted && obj.Geometry.ObjectType is not (ObjectType.InstanceDefinition or ObjectType.Grip or ObjectType.Phantom)
                    && sources.Contains(obj.Attributes.UserDictionary.GetGuid(BakeKey.BakeProcessGuid, Guid.Empty)))
                .Map(static obj => Harvest(obj)),
        }).Filter(static row => row.State is BakeDataState.Valid or BakeDataState.Expired).Strict();

    internal IO<Guid> Write(BakeKey key, GeometryBase shape, ObjectAttributes styled, Option<Guid> prior, EnvIO staging)
        => (from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(styled.Duplicate(), subject: key)))
            from located in IO.lift(() => {
                ArchivableDictionary data = attributes.UserDictionary;
                return Fault.Unless(shape is Point point ? data.Set(LocationKey, point.Location) : !data.ContainsKey(LocationKey) || data.Remove(LocationKey),
                    RhinoReason.Declined, key);
            })
            from written in this switch {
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
                    from id in Scopes.Acquired(
                        IO.lift(() => Conversions.Present(file.Objects.Add(shape, attributes)).ToFin(Fault.Of(RhinoReason.Declined, key))),
                        added => IO.lift(() => Fault.Unless(file.Objects.Delete(added), RhinoReason.Declined, added))).Scoped(Some(staging))
                    from found in IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: key))
                    from keyed in IO.lift(() => key.AssignToObject(found))
                    select id,
            }
            select written).Bracket();

    internal IO<Unit> Deleted(Seq<Guid> ids)
        => this switch {
            RhinoDoc document => ObjectEdits.Remove(document, new ObjectTarget.Ids(ids), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit),
            File3dm file => (from originals in ids.MapM(id =>
                    from held in IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: id))
                    from geometry in Scopes.Acquired(IO.lift(() => Conversions.Required(held.Geometry.Duplicate(), subject: id)))
                    from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(held.Attributes.Duplicate(), subject: id)))
                    select (Id: id, Geometry: geometry, Attributes: attributes))
                from removed in originals.IterM(row => Scopes.Acquired(
                    IO.lift(() => Fault.Unless(file.Objects.Delete(row.Id), RhinoReason.Declined, row.Id)),
                    _ => IO.lift(() => Fault.Unless(file.Objects.Add(row.Geometry, row.Attributes) == row.Id, RhinoReason.Declined, row.Id)))
                ).BracketFail()
                select unit).Bracket(),
        };

    internal IO<Unit> Severed(Guid id, EnvIO staging) {
        static Fin<Unit> Clear(ArchivableDictionary dictionary)
            => s_keys.Filter(dictionary.ContainsKey).Strict()
                .Traverse(key => Fault.Unless(dictionary.Remove(key), RhinoReason.Declined, key)).As().Map(static _ => unit);

        return this switch {
            RhinoDoc document => IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: id).Bind(held => {
                using ObjectAttributes? copy = held.Attributes.Duplicate();
                return Conversions.Required(copy, subject: id)
                    .Bind(attributes => Clear(attributes.UserDictionary).Bind(_ => Fault.Unless(document.Objects.ModifyAttributes(held, attributes, quiet: true), RhinoReason.Declined, id)));
            })),
            File3dm file =>
                from found in IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: id))
                let dictionary = found.Attributes.UserDictionary
                from prior in Scopes.Acquired(IO.lift(dictionary.Clone), snapshot =>
                    IO.lift(() => Fault.Unless(dictionary.ReplaceContentsWith(snapshot), RhinoReason.Declined, id))).Scoped(Some(staging))
                from cleared in IO.lift(() => Clear(dictionary))
                select unit,
        };
    }
}

public sealed record Bake(string Process, Option<Guid> Source, ITree Values) {
    public StashOverwriteMode Edited { get; init; }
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
        IO<Seq<Guid>> work = IO.env.Bind(environment => (
            from valid in IO.lift(() => bakes.Traverse(static bake => (Conversions.Known(bake.Mode), Conversions.Known(bake.Edited))
                .Apply(static (_, _) => unit).As()).As())
            from sources in IO.lift(() => Conversions.Unique(bakes.Choose(static bake => bake.Traced).Strict(), identity))
            let existing = target.Baked(toHashSet(sources)).ToLookup(static row => row.Key.ProcessGuid)
            let assistants = memoUnsafe(static (Type type) => Optional(TypeAssistantServer.FindByType(type)).Filter(static assistant => assistant.ZupportsBake))
            from staging in IO.env
            from batches in bakes.MapM(bake => bake.Reconciled(target, bake.Traced.ToSeq().Bind(id => toSeq(existing[id])), assistants, staging))
                .Scoped(Some(environment))
            from severed in batches.Bind(static batch => batch.Detach).IterM(id => target.Severed(id, staging))
                .Scoped(Some(environment))
            from active in IO.lift(() => environment.Token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : Fin.Succ(unit))
            let stale = batches.Bind(static batch => batch.Prune).Strict()
            from deleted in when(!stale.IsEmpty, target.Deleted(stale)).As()
            select batches.Bind(static batch => batch.Written).Strict()).BracketFail().Uninterrupted);
        return target switch {
            RhinoDoc document => Commits.Commit(document, $"{nameof(Bake)} {process}", work, Some<Redraw>(new Redraw.AllViews(Deferred: true))).Map(static committed => committed.Value),
            File3dm => work.OnMainThread,
        };
    }

    private Option<Guid> Traced => Source.Filter(id => id != Guid.Empty && Mode is BakeUpdateMode.Update);

    private IO<(Seq<Guid> Written, Seq<Guid> Detach, Seq<Guid> Prune)> Reconciled(
        BakeTarget target, Seq<(BakeKey Key, Guid Id, BakeDataState State)> earlier, Func<Type, Option<ITypeAssistant>> assistants, EnvIO staging)
        => (from baseline in target.Attributes(this, staging)
            from layered in when(baseline.LayerIndex >= 0, target.LayerAt(baseline.LayerIndex, staging)).As()
            let slots = toHashMap(
                from groupRows in earlier.GroupBy(static row => (row.Key.TwigIndex, row.Key.ItemIndex, row.Key.PartIndex))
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
                select (Pear: leaf.Item, Assistant: assistant, Twig: twig.Index, Item: leaf.Index))
            from written in entries.MapM(entry => Written(target, baseline, entry.Pear, entry.Assistant,
                    new BakeKey(Process, Conversions.Unset(Source), entry.Twig, entry.Item, -1),
                    index => slots.Find((entry.Twig, entry.Item, index)).IfNone((false, Option<Guid>.None)), staging))
                .Map(static groups => groups.Flatten().Strict())
            let retained = toHashSet(written)
            let detach = Edited is StashOverwriteMode.Sever
                ? earlier.Filter(static row => row.State is BakeDataState.Expired).Map(static row => row.Id).Strict()
                : []
            let stale = earlier.Filter(row => !retained.Contains(row.Id) && (row.State is BakeDataState.Valid || Edited is StashOverwriteMode.Overwrite)
                && !slots.Find((row.Key.TwigIndex, row.Key.ItemIndex, row.Key.PartIndex)).Exists(static slot => slot.Skip)).Map(static row => row.Id).Strict()
            select (written, detach, stale)).Bracket();

    private IO<Seq<Guid>> Written(BakeTarget target, ObjectAttributes baseline, IPear pear, ITypeAssistant assistant, BakeKey key,
        Func<int, (bool Skip, Option<Guid> Prior)> slot, EnvIO staging)
        => (from parts in (from converted in IO.lift(() => Conversions.Rows(assistant.ToGeometry(pear)).Strict())
                           from owned in Scopes.Acquired(IO.pure(converted.Filter(shape => !ReferenceEquals(shape, pear.Item) && !shape.IsDocumentControlled)))
                           select converted).Uninterrupted
            let pending = toSeq(parts.Index()).Choose(part => {
                (bool skip, Option<Guid> prior) = slot(part.Index);
                return Conversions.Present(!skip, (part.Item, part.Index, Prior: prior));
            }).Strict()
            from placed in pending.IsEmpty ? IO.pure(Seq<Guid>()) :
                from styled in Prepared(target, baseline, pear, assistant, staging)
                from grouped in when(parts.Count > 1, target.Group(styled, staging)).As()
                from written in pending.MapM(part =>
                    (ReferenceEquals(part.Item, pear.Item) || part.Item.IsDocumentControlled
                        ? Scopes.Acquired(IO.lift(() => Conversions.Required(part.Item.Duplicate(), subject: key.WithPart(part.Index))))
                        : IO.pure(part.Item))
                    .Bind(shape => target.Write(key.WithPart(part.Index), shape, styled, part.Prior, staging)).Bracket())
                select written
            select placed).Bracket();

    private IO<ObjectAttributes> Prepared(BakeTarget target, ObjectAttributes baseline, IPear pear, ITypeAssistant assistant, EnvIO staging)
        => from metadata in IO.lift(() => Optional(pear.TryMeta()))
           let index = metadata.Bind(meta => Meta.UseLayer && meta.Get(StandardNames.Rhino.Layer, out int stored) ? Conversions.Present(stored) : None)
           from layer in index.Match(
               Some: value => target.LayerAt(value, staging).Map(_ => Some(value)),
               None: () => metadata.Bind(meta => Meta.UseLayer && meta.Get(StandardNames.Rhino.Layer, out string path) ? Conversions.Present(path) : None)
                   .Traverse(path => target.LayerNamed(path, staging)).As())
           from attributes in Scopes.Acquired(IO.lift(() => target switch {
               RhinoDoc document => Meta.ModifyAttributes(baseline, document, metadata.ValueUnsafe()),
               File3dm file => Meta.ModifyAttributes(baseline, file, metadata.ValueUnsafe()),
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
