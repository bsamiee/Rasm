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

// --- [MODELS] --------------------------------------------------------------------------

public readonly union BakeTarget(RhinoDoc, File3dm) {
    private const string LocationKey = BakeKey.BakeObjectHash + nameof(Point.Location);
    private static readonly Seq<string> s_keys = [
        LocationKey,
        BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
    ];

    // --- [ATTRIBUTES]

    internal IO<ObjectAttributes> Attributes(Bake bake)
        => this switch {
            RhinoDoc document => Scopes.Acquired(IO.lift(() => bake.Fallback.Map(static value => value.Duplicate()).IfNone(() => document.CreateDefaultAttributes())))
                .Bind(attributes => IO.lift(() => {
                    bake.Pattern.AssignToAttributes(attributes, document);
                    return attributes;
                })),
            File3dm file => Scopes.Acquired(IO.lift(() => bake.Fallback.Map(static value => value.Duplicate()).IfNone(() => new ObjectAttributes {
                LayerIndex = (Optional(file.AllLayers.FindId(file.Settings.CurrentLayerId)).Filter(static layer => !layer.IsDeleted)
                            || toSeq(file.AllLayers).Find(static layer => !layer.IsDeleted))
                        .Map(static layer => layer.Index)
                        .IfNone(0),
            })))
                .Bind(attributes => IO.lift(() => {
                    bake.Pattern.AssignToAttributes(attributes, file);
                    return attributes;
                })),
        };

    internal Fin<Unit> LayerAt(int index) {
        static Fin<Unit> Added(int index, int count, Func<int> add)
            => Fault.Unless(index >= count && Enumerable.Range(count, checked(index - count + 1)).Select(_ => add())
                .FirstOrDefault(added => added < 0 || added >= index, -1) == index, RhinoReason.Declined, index);

        return this switch {
            RhinoDoc document when document.Layers.FindIndex(index) is { IsDeleted: false } => unit,
            File3dm file when file.AllLayers.FindIndex(index) is { IsDeleted: false } => unit,
            RhinoDoc document => Added(index, document.Layers.Count, document.Layers.Add),
            File3dm file => Added(index, toSeq(file.AllLayers).Fold(-1, static (highest, layer) => int.Max(highest, layer.Index)) + 1, () => file.AllLayers.Count is 0
                ? file.AllLayers.AddDefaultLayer(nameof(Layer.Default), System.Drawing.Color.Black)
                : file.AllLayers.AddLayer($"{nameof(Layer)} {file.AllLayers.Count}",
                    toSeq(file.AllLayers).Find(static layer => !layer.IsDeleted).Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black))),
        };
    }

    internal Fin<Unit> Group(ObjectAttributes attributes)
        => Conversions.Present(this switch {
            RhinoDoc document => document.Groups.Add(),
            File3dm file => file.AllGroups.AddGroup(),
        }).ToFin(Fault.Of(RhinoReason.Declined, nameof(ObjectAttributes.AddToGroup)))
            .Map(index => { attributes.AddToGroup(index); return unit; });

    // --- [OBJECTS]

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
        => IO.lift(() => {
            ArchivableDictionary data = styled.UserDictionary;
            return Fault.Unless(shape is Point point ? data.Set(LocationKey, point.Location) : !data.ContainsKey(LocationKey) || data.Remove(LocationKey),
                RhinoReason.Declined, key);
        }) >> (this switch {
            RhinoDoc document =>
                from written in prior.Match(
                    Some: held => ObjectEdits.Replace(document, held, shape, ObjectModes.Ignored)
                        .Bind(replaced => IO.lift(() => Fault.Unless(document.Objects.ModifyAttributes(replaced, styled, quiet: true), RhinoReason.Declined, key).Map(_ => replaced))),
                    None: () => ObjectEdits.Add(document, [new GeometryPair(shape, Some(styled))]).Bind(added => IO.lift(added.Head.ToFin(Fault.Of(RhinoReason.Declined, key)))))
                from found in IO.lift(() => Conversions.Required(document.Objects.FindId(written), subject: key))
                from keyed in IO.lift(fun(() => key.AssignToObject(found)))
                select written,
            File3dm file =>
                from written in Scopes.Acquired(
                    IO.lift(() => Conversions.Present(file.Objects.Add(shape, styled)).ToFin(Fault.Of(RhinoReason.Declined, key))),
                    id => IO.lift(() => Fault.Unless(file.Objects.Delete(id), RhinoReason.Declined, id))).Scoped(Some(staging))
                from found in IO.lift(() => Conversions.Required(file.Objects.FindId(written), subject: key))
                from keyed in IO.lift(fun(() => key.AssignToObject(found)))
                select written,
        });

    internal IO<Unit> Deleted(Seq<Guid> ids)
        => this switch {
            RhinoDoc document => ObjectEdits.Remove(document, new ObjectTarget.Ids(ids), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit),
            File3dm file => IO.lift(() => ids.Traverse(id => Fault.Unless(file.Objects.Delete(id), RhinoReason.Declined, id)).As()).Map(unit),
        };

    internal Fin<Unit> Severed(Guid id) {
        static Fin<Unit> Clear(ObjectAttributes attributes) {
            ArchivableDictionary dictionary = attributes.UserDictionary;
            return s_keys.Filter(dictionary.ContainsKey).Strict()
                .Traverse(key => Fault.Unless(dictionary.Remove(key), RhinoReason.Declined, key)).As().Map(static _ => unit);
        }

        return this switch {
            RhinoDoc document => Conversions.Required(document.Objects.FindId(id), subject: id).Bind(held => {
                using ObjectAttributes? copy = held.Attributes.Duplicate();
                return Conversions.Required(copy, subject: id)
                    .Bind(attributes => Clear(attributes).Bind(_ => Fault.Unless(document.Objects.ModifyAttributes(held, attributes, quiet: true), RhinoReason.Declined, id)));
            }),
            File3dm file => Conversions.Required(file.Objects.FindId(id), subject: id).Bind(held => Clear(held.Attributes)),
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

    // --- [RECONCILIATION]

    private sealed record Part(BakeKey Key, GeometryBase Shape, bool Skip, Option<Guid> Prior, bool Borrowed);

    private sealed record Entry(IPear Pear, ITypeAssistant Assistant, Seq<Part> Parts);

    public IO<Seq<Guid>> Into(BakeTarget target) => Committed(target, Process, [this]);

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
                    .Bind(target => Committed(target, context.ProcessName, bakes)))
                .ThrowIfFail().Map(static id => id.ToString())],
        };

    private static IO<Seq<Guid>> Committed(BakeTarget target, string process, Seq<Bake> bakes) {
        IO<Seq<Guid>> work =
            from valid in IO.lift(() => bakes.Traverse(static bake => (Conversions.Known(bake.Mode), Conversions.Known(bake.Edited))
                .Apply(static (_, _) => unit).As()).As())
            let counts = toHashMap(bakes.Choose(static bake => bake.Source.Filter(static id => id != Guid.Empty))
                .CountBy(static id => id).Select(static pair => (pair.Key, pair.Value)))
            let shared = toHashSet(bakes.Filter(static bake => bake.Mode is BakeUpdateMode.Update)
                .Choose(bake => bake.Source.Filter(id => counts.Find(id).Exists(static count => count is 1))))
            let existing = target.Baked(shared).ToLookup(static row => row.Key.ProcessGuid)
            from batches in bakes.MapM(bake => bake.Reconciled(target,
                bake.Source.Filter(id => id != Guid.Empty && bake.Mode is BakeUpdateMode.Update)
                    .ToSeq().Bind(id => shared.Contains(id) ? toSeq(existing[id]) : target.Baked([id])).Strict()))
            select batches.Flatten().Strict();
        return target switch {
            RhinoDoc document => Commits.Commit(document, $"{nameof(Bake)} {process}", work, Some<Redraw>(new Redraw.AllViews(Deferred: true))).Map(static committed => committed.Value),
            File3dm => work,
        };
    }

    private IO<Seq<Guid>> Reconciled(BakeTarget target, Seq<(BakeKey Key, Guid Id, BakeDataState State)> earlier)
        => (from baseline in target.Attributes(this)
            from layered in when(baseline.LayerIndex >= 0, IO.lift(() => target.LayerAt(baseline.LayerIndex))).As()
            let slots = toHashMap(
                from groupRows in earlier.GroupBy(static row => (row.Key.TwigIndex, row.Key.ItemIndex, row.Key.PartIndex))
                let rows = toSeq(groupRows)
                let skip = Edited is StashOverwriteMode.Skip && rows.Exists(static row => row.State is BakeDataState.Expired)
                let prior = rows.Find(row => Edited is StashOverwriteMode.Overwrite || row.State is BakeDataState.Valid).Map(static row => row.Id)
                select (groupRows.Key, (Skip: skip, Prior: prior)))
            let assistants = memoUnsafe(static (Type type) => Optional(TypeAssistantServer.FindByType(type)).Filter(static assistant => assistant.ZupportsBake))
            let entries = toSeq(
                from twig in Values.AllTwigs.Index()
                from leaf in twig.Item.Pears.Index()
                where leaf.Item is not null
                from assistant in assistants(leaf.Item.Type).ToSeq()
                let parts = Conversions.Rows(assistant.ToGeometry(leaf.Item)).Map((shape, index) => {
                    BakeKey key = new(Process, Conversions.Unset(Source), twig.Index, leaf.Index, index);
                    (bool skip, Option<Guid> prior) = slots.Find((twig.Index, leaf.Index, index)).IfNone((false, Option<Guid>.None));
                    return new Part(key, shape, skip, prior, ReferenceEquals(shape, leaf.Item.Item));
                }).Strict()
                where !parts.IsEmpty
                select new Entry(leaf.Item, assistant, parts)).Strict()
            let skipped = toHashSet(entries.Bind(static entry => entry.Parts.Filter(static part => part.Skip)
                .Map(static part => (part.Key.TwigIndex, part.Key.ItemIndex, part.Key.PartIndex))))
            from written in (from staging in IO.env
                             from groups in entries.MapM(entry => Written(target, baseline, entry, staging))
                             select groups.Flatten().Strict()).BracketFail()
            let retained = toHashSet(written)
            let stale = earlier.Filter(row => !retained.Contains(row.Id) && (row.State is BakeDataState.Valid || Edited is StashOverwriteMode.Overwrite)
                && !skipped.Contains((row.Key.TwigIndex, row.Key.ItemIndex, row.Key.PartIndex))).Map(static row => row.Id).Strict()
            from deleted in when(!stale.IsEmpty, target.Deleted(stale)).As()
            from severed in when(Edited is StashOverwriteMode.Sever, IO.lift(() => earlier.Filter(static row => row.State is BakeDataState.Expired)
                .Traverse(row => target.Severed(row.Id)).As()).Map(unit)).As()
            select written).Bracket();

    private IO<Seq<Guid>> Written(BakeTarget target, ObjectAttributes baseline, Entry entry, EnvIO staging) {
        IO<Guid> Place(Part part, ObjectAttributes styled)
            => (part.Borrowed
                    ? Scopes.Acquired(IO.lift(() => Conversions.Required(part.Shape.Duplicate(), subject: part.Key)))
                    : IO.pure(part.Shape))
                .Bind(shape => target.Write(part.Key, shape, styled, part.Prior, staging));

        Seq<Part> pending = entry.Parts.Filter(static part => !part.Skip).Strict();
        return pending.IsEmpty
            ? IO.pure(Seq<Guid>())
            : (from styled in Prepared(target, baseline, entry.Pear, entry.Assistant)
               from grouped in when(entry.Parts.Count > 1, IO.lift(() => target.Group(styled))).As()
               from placed in pending.MapM(part => Place(part, styled))
               select placed).Bracket();
    }

    private IO<ObjectAttributes> Prepared(BakeTarget target, ObjectAttributes baseline, IPear pear, ITypeAssistant assistant)
        => from metadata in IO.lift(() => Optional(pear.TryMeta()))
           let index = metadata.Bind(meta => Meta.UseLayer && meta.Get(StandardNames.Rhino.Layer, out int layer) ? Conversions.Present(layer) : None)
           from created in index.Traverse(layer => IO.lift(() => target.LayerAt(layer))).As()
           from attributes in Scopes.Acquired(IO.lift(() => target switch {
               RhinoDoc document => Meta.ModifyAttributes(baseline, document, metadata.ValueUnsafe()),
               File3dm file => Meta.ModifyAttributes(baseline, file, metadata.ValueUnsafe()),
           }))
           from assigned in IO.lift(() => index.Iter(layer => attributes.LayerIndex = layer))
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
