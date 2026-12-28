using System.Globalization;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Extensions;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BakedObject(BakeKey Key, Guid Id, BakeDataState State, Option<Site> Site, Option<Guid> PartId) {
    internal Option<BakedContent> Content { get; init; }
}

internal sealed record BakeEntry(BakeKey Key, Site Site, BakePiece Piece);

public readonly union BakeTarget(RhinoDoc, File3dm) {
    private const string PathKey = BakeKey.BakeTwigIndex + nameof(Site.Path);
    private const string PartKey = BakeKey.BakePartIndex + nameof(BakedObject.PartId);
    private const string ShapeKey = BakeKey.BakeObjectHash + nameof(BakedContent.Shape);
    private const string DressKey = BakeKey.BakeObjectHash + nameof(BakedContent.Dress);
    private const string SheetKey = BakeKey.BakeObjectHash + nameof(BakedContent.Sheet);
    private const string StoredKey = BakeKey.BakeObjectHash + nameof(BakedContent.Stored);
    private const string ModeKey = BakeKey.BakeObjectHash + nameof(BakedContent.Mode);
    private static readonly Seq<string> s_keys = [
        PathKey, PartKey, ShapeKey, DressKey, SheetKey, StoredKey, ModeKey,
        BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
    ];

    // --- [TABLES]

    internal ManifestTable Manifest => this switch {
        RhinoDoc document => document.Manifest,
        File3dm file => file.Manifest,
    };

    internal Option<int> Index<T>(Option<Guid> id) where T : ModelComponent {
        ManifestTable rows = Manifest;
        return id.Bind(held => Optional(rows.FindId<T>(held))).Filter(static row => !row.IsDeleted).Map(static row => row.Index);
    }

    internal int CurrentLayer => this switch {
        RhinoDoc document => document.Layers.CurrentLayerIndex,
        File3dm file => (Optional(file.AllLayers.FindId(file.Settings.CurrentLayerId)).Filter(static current => !current.IsDeleted)
            || toSeq(file.AllLayers).Find(static current => !current.IsDeleted)).Map(static current => current.Index).IfNone(0),
    };

    internal IO<int> LayerNamed(string path, EditTransaction staging)
        => this switch {
            RhinoDoc document => IO.lift(() => (Found: Conversions.Present(document.Layers.FindFlexible(path)), document.Layers.Count)).Bind(held => held.Found.Match(
                Some: IO.pure,
                None: () => EditTransaction.Created(
                    IO.lift(() => Conversions.Present(document.Layers.AddFlexible(path)).ToFin(Fault.Of(RhinoReason.Declined, path))),
                    _ => Enumerable.Range(held.Count, document.Layers.Count - held.Count).Reverse().IterM(index => Calls.Accepted(() => document.Layers.Delete(index, quiet: true)))))),
            File3dm file => Named(file.AllLayers, path, staging),
        };

    private static IO<int> Named(File3dmLayerTable layers, string path, EditTransaction staging) {
        IO<Layer> Child(Option<Layer> parent, string name) {
            Guid id = parent.Map(static layer => layer.Id).IfNone(Guid.Empty);
            return IO.lift(() => Optional(layers.FindName(name, id))).Bind(found => found.Match(
                Some: IO.pure,
                None: () => Inserted(staging, layers, () => layers.AddLayer(name,
                    parent.Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black), id), layers.FindIndex)));
        }

        return IO.lift(() => Conversions.Present(layers.FindFlexible(path))).Bind(existing => existing.Match(
            Some: IO.pure,
            None: () => toSeq(path.Split(ModelComponent.NamePathSeparator, StringSplitOptions.None))
                .FoldM(Option<Layer>.None, (parent, name) => Child(parent, name).Map(Some))
                .Bind(found => IO.lift(found.Map(static layer => layer.Index).ToFin(Fault.Of(RhinoReason.Missing, path))))));
    }

    private static IO<T> Inserted<T>(EditTransaction staging, File3dmCommonComponentTable<T> table, Func<int> add, Func<int, T> find) where T : ModelComponent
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
            RhinoDoc document => Fill(document.Layers.Count, EditTransaction.Created(
                IO.lift(() => Conversions.Present(document.Layers.Add()).ToFin(Fault.Of(RhinoReason.Declined, index))),
                added => Calls.Accepted(() => document.Layers.Delete(added, quiet: true)))),
            File3dm { AllLayers: var layers } => Fill(toSeq(layers).Fold(-1, static (highest, layer) => int.Max(highest, layer.Index)) + 1,
                Inserted(staging, layers, () => layers.Count is 0
                    ? layers.AddDefaultLayer(nameof(Layer.Default), System.Drawing.Color.Black)
                    : layers.AddLayer($"{nameof(Layer)} {layers.Count}",
                        toSeq(layers).Find(static layer => !layer.IsDeleted).Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black)),
                    layers.FindIndex).Map(static layer => layer.Index)),
        });
    }

    internal IO<int> NewGroup(EditTransaction staging)
        => this switch {
            RhinoDoc document => EditTransaction.Created(
                IO.lift(() => Conversions.Present(document.Groups.Add()).ToFin(Fault.Of(RhinoReason.Declined, nameof(ObjectAttributes.AddToGroup)))),
                added => Calls.Accepted(() => document.Groups.Delete(added))),
            File3dm { AllGroups: var groups } => Inserted(staging, groups, groups.AddGroup, groups.FindIndex).Map(static group => group.Index),
        };

    internal IO<Seq<int>> Groups(Guid id)
        => this switch {
            RhinoDoc document => IO.lift(() => toSeq(document.Objects.FindId(id)?.Attributes.GetGroupList() ?? []).Strict()),
            File3dm file => IO.lift(() => toSeq(file.Objects.FindId(id)?.Attributes.GetGroupList() ?? []).Strict()),
        };

    // --- [TEXT]

    internal IO<Option<string>> Text(string entry, KeyName section)
        => this switch {
            RhinoDoc document => UserText.Get(document, entry, Some(section)),
            File3dm file => UserText.Get(file, entry, Some(section)),
        };

    internal IO<Unit> WriteText(string entry, KeyName section, string text, EditTransaction staging)
        => this switch {
            RhinoDoc document => Put(document, entry, section, Some(text)),
            File3dm file => UserText.Get(file, entry, Some(section))
                .Bind(prior => staging.Apply(Put(file, entry, section, Some(text)), _ => Put(file, entry, section, prior))),
        };

    private static IO<Unit> Put(TextOwner owner, string entry, KeyName section, Option<string> text)
        => UserText.Write(owner, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((entry, text)), Some(section));

    // --- [READING]

    public Option<BakedObject> Harvest(RhinoObject obj) {
        ManifestTable rows = Manifest;
        return obj.Attributes.TryAttachedDictionary.Bind(data => {
            BakeDataState state = BakeKey.HarvestFromObject(obj, out BakeKey? key);
            return Optional(key).Map(held => Harvested(held, obj.Id, state, data, () => BakedContent.Of(rows, obj)));
        });
    }

    public Option<BakedObject> Harvest(File3dmObject obj) {
        ManifestTable rows = Manifest;
        return obj.Attributes.TryAttachedDictionary.Bind(data => {
            BakeDataState state = BakeKey.HarvestFromObject(obj, out BakeKey? key);
            return Optional(key).Map(held => Harvested(held, obj.Id, state, data, () => BakedContent.Of(rows, obj)));
        });
    }

    private static BakedObject Harvested(BakeKey key, Guid id, BakeDataState state, ArchivableDictionary data, Func<Guid> stored) {
        Option<BakedContent> content = Conversions.Present(data.GetGuid(StoredKey, Guid.Empty)).Map(held =>
            new BakedContent(data.GetGuid(ShapeKey, Guid.Empty), data.GetGuid(DressKey, Guid.Empty), data.GetGuid(SheetKey, Guid.Empty), held,
                (ObjectMode)data.GetInteger(ModeKey, (int)ObjectMode.Normal)));
        return new(key, id, state is BakeDataState.Valid && content.Exists(held => held.Stored != stored()) ? BakeDataState.Expired : state,
            key.ItemIndex >= 0 && data.TryGetValue(PathKey, out object path) && path is int[] { Length: > 0 } indices && indices.All(static value => value >= 0)
                ? Some(new Site(new Grasshopper2.Data.Path(indices), key.ItemIndex)) : None,
            Conversions.Present(data.GetGuid(PartKey, Guid.Empty))) { Content = content };
    }

    public IO<Seq<BakedObject>> Baked(params Seq<Guid> sources)
        => IO.pure(this).Map(target => target.Baked(toHashSet(sources.Filter(static id => id != Guid.Empty)))).OnMainThread;

    internal Seq<BakedObject> Baked(HashSet<Guid> sources) {
        BakeTarget target = this;
        return sources.IsEmpty ? [] : (this switch {
            RhinoDoc document => Conversions.Rows(document.Objects.GetObjectList(new ObjectEnumeratorSettings {
                HiddenObjects = true,
                LockedObjects = true,
                ReferenceObjects = false,
            })).Filter(obj => From(sources, obj.Attributes)).Choose(target.Harvest),
            File3dm file => Conversions.Rows(file.Objects)
                .Filter(obj => !obj.IsDeleted && obj.Geometry.ObjectType is not (ObjectType.InstanceDefinition or ObjectType.Grip or ObjectType.Phantom) && From(sources, obj.Attributes))
                .Choose(target.Harvest),
        }).Filter(static row => row.State is BakeDataState.Valid or BakeDataState.Expired).Strict();

        static bool From(HashSet<Guid> sources, ObjectAttributes attributes)
            => attributes.TryAttachedDictionary.Exists(data => sources.Contains(data.GetGuid(BakeKey.BakeProcessGuid, Guid.Empty)));
    }

    // --- [WRITING]

    internal IO<Seq<Guid>> Added(Seq<BakePiece> pieces, EditTransaction staging)
        => this switch {
            RhinoDoc document => ObjectEdits.Add(document, pieces.Map(static piece => new GeometryPair(piece.Geometry, Some(piece.Attributes))).Strict()),
            File3dm file => pieces.MapM(piece => staging.Apply(
                IO.lift(() => Conversions.Present(file.Objects.Add(piece.Geometry, piece.Attributes)).ToFin(Fault.Of(RhinoReason.Declined, piece.Geometry.ObjectType))),
                added => IO.lift(() => Fault.Unless(file.Objects.Delete(added), RhinoReason.Declined, added)))),
        };

    internal IO<Guid> Changed(BakedObject row, BakePiece piece, EditTransaction staging) {
        return IO.pure(this).Bind(target => target switch {
            RhinoDoc document =>
                from id in row.State is BakeDataState.Valid && row.Content.Exists(content => content.Shape == piece.Shape)
                    ? IO.pure(row.Id)
                    : ObjectEdits.Replace(document, row.Id, piece.Geometry, ObjectModes.Ignored)
                from found in IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: row.Key))
                from carried in IO.lift(() => Carried(found.Attributes))
                from committed in IO.lift(() => Fault.Unless(document.Objects.ModifyAttributes(found, piece.Attributes, quiet: true), RhinoReason.Declined, row.Key))
                select id,
            File3dm file =>
                from found in IO.lift(() => Conversions.Required(file.Objects.FindId(row.Id), subject: row.Key))
                from carried in IO.lift(() => Carried(found.Attributes))
                from added in target.Added([piece], staging)
                from deleted in target.Deleted([row.Id], staging)
                select added[0],
        });

        Unit Carried(ObjectAttributes live) {
            _ = toSeq(live.GetGroupList() ?? []).Iter(piece.Attributes.AddToGroup);
            return row.Content.Filter(content => content.Mode != live.Mode).Iter(_ => piece.Attributes.Mode = live.Mode);
        }
    }

    internal IO<Unit> Recorded(Guid id, BakeEntry entry, Option<BakedContent> content) {
        return this switch {
            RhinoDoc document => (
                from found in IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: entry.Key))
                from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(found.Attributes.Duplicate(), subject: entry.Key)))
                from stamped in IO.lift(() => Stamped(attributes.UserDictionary, found.Geometry, content.IfNone(() => Current(BakedContent.Of(document.Manifest, found)))))
                from committed in IO.lift(() => Fault.Unless(document.Objects.ModifyAttributes(found, attributes, quiet: true), RhinoReason.Declined, entry.Key))
                select unit).Bracket(),
            File3dm file =>
                from found in IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: entry.Key))
                from stamped in IO.lift(() => Stamped(found.Attributes.UserDictionary, found.Geometry, content.IfNone(() => Current(BakedContent.Of(file.Manifest, found)))))
                select unit,
        };

        BakedContent Current(Guid stored) => new(entry.Piece.Shape, entry.Piece.Dress, entry.Piece.Sheet, stored, entry.Piece.Mode);

        Fin<Unit> Stamped(ArchivableDictionary data, GeometryBase geometry, BakedContent held) {
            entry.Key.AssignToDictionary(data);
            return Fault.Unless(data.Set(BakeKey.BakeObjectGuid, id) && data.Set(BakeKey.BakeObjectHash, geometry.DataCRC(0u).ToString(CultureInfo.InvariantCulture))
                && data.Set(PathKey, entry.Site.Path.ToArray())
                && entry.Piece.Part.Id.Match(Some: part => data.Set(PartKey, part), None: () => !data.ContainsKey(PartKey) || data.Remove(PartKey))
                && data.Set(ShapeKey, held.Shape) && data.Set(DressKey, held.Dress) && data.Set(SheetKey, held.Sheet) && data.Set(StoredKey, held.Stored)
                && data.Set(ModeKey, (int)held.Mode),
                RhinoReason.Declined, entry.Key);
        }
    }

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
