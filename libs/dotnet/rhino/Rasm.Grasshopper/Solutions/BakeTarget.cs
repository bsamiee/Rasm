using System.ComponentModel;
using System.Globalization;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Extensions;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union BakeTarget(RhinoDoc, File3dm) {
    private static readonly Seq<string> s_keys = [
        BakeKey.BakeObjectGuid, BakeKey.BakeObjectHash, BakeKey.BakeProcessName, BakeKey.BakeProcessGuid, BakeKey.BakeTwigIndex, BakeKey.BakeItemIndex, BakeKey.BakePartIndex,
    ];

    // --- [TABLES]

    internal ManifestTable Manifest => this switch {
        RhinoDoc document => document.Manifest,
        File3dm file => file.Manifest,
    };

    internal ObjectAttributes Attributes => this switch {
        RhinoDoc document => document.CreateDefaultAttributes(),
        File3dm => new ObjectAttributes { LayerIndex = CurrentLayer },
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

    // --- [MATERIALS]

    internal IO<Option<Guid>> MaterialContent(Guid id)
        => this switch {
            RhinoDoc document => IO.lift(() => Optional(document.RenderMaterials.Find(id)).Map(static live => BakedContent.Of(live))),
            File3dm file => IO.lift(() => Optional(file.AllMaterials.FindId(id)).Map(static live => BakedContent.Of(live))),
        };

    internal static IO<Guid> Filed(File3dm file, string name, Material made, Option<Guid> held, EditTransaction staging)
        => from named in IO.lift(() => (made.Name, made.RenderMaterialInstanceId) = (name, Guid.Empty))
           from id in held.Match(
               Some: id => staging.Apply(IO.lift(() => Conversions.Required(file.AllMaterials.FindId(id), subject: name).Map(live => {
                   Material prior = new(live);
                   _ = Channels(live).Iter(channel => ignore(made.MaterialChannelIndexFromId(channel, bAddIdIfNotPresent: true)));
                   (made.Id, made.Index) = (live.Id, live.Index);
                   live.CopyFrom(made);
                   return (Live: live, Prior: prior);
               })), static changed => IO.lift(() => changed.Live.CopyFrom(changed.Prior))).Map(_ => id),
               None: () => Inserted(staging, file.AllMaterials, () => file.AllMaterials.AddMaterial(made), file.AllMaterials.FindIndex).Map(static added => added.Id))
           from embedded in IO.lift(() => {
               FrozenSet<string> files = file.EmbeddedFiles.Select(static embedded => System.IO.Path.GetFileName(embedded.Filename)).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
               return toSeq(made.GetTextures()).Choose(static texture => Conversions.Present(texture.FileReference?.FullPath)).Distinct()
                   .Filter(path => !files.Contains(System.IO.Path.GetFileName(path)) && File.Exists(path)).Iter(path => ignore(file.EmbeddedFiles.Add(path)));
           })
           select id;

    private static Seq<Guid> Channels(Material worn) => toSeq(Enumerable.InfiniteSequence(1, 1).Select(worn.MaterialChannelIdFromIndex).TakeWhile(static id => id != Guid.Empty)).Strict();

    private static IO<GeometryBase> Channeled(File3dm file, BakePiece piece)
        => piece.Faces.IsEmpty ? IO.pure(piece.Geometry) :
            from worn in IO.lift(() => Conversions.Required(file.AllMaterials.FindIndex(piece.Attributes.MaterialIndex), subject: nameof(ObjectAttributes.MaterialIndex)))
            from shape in Scopes.Acquired(piece.Geometry switch {
                Extrusion extrusion => Calls.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false)),
                Surface surface => Calls.Of<GeometryBase>(surface.ToBrep),
                var other => Calls.Copied(other),
            })
            from painted in IO.lift(() => piece.Faces.Traverse(Fin<Unit> (row) =>
                (shape, piece.Geometry is Extrusion extrusion ? extrusion.GetBrepFormComponentIndex(row.Face) : row.Face) switch {
                    (Brep brep, { Index: var index }) => Conversions.Within(index, brep.Faces.Count)
                        .Map(_ => ignore(brep.Faces[index].MaterialChannelIndex = worn.MaterialChannelIndexFromId(row.Material, bAddIdIfNotPresent: true))),
                    _ => unit,
                }).As())
            select shape;

    // --- [BLOCKS]

    internal IO<Option<Guid>> BlockContent(Guid id)
        => this switch {
            RhinoDoc document => Definitions.Find(document, id).Map(found => found.Map(row => BakedContent.Of(document.Manifest, row))),
            File3dm file => IO.lift(() => Optional(file.AllInstanceDefinitions.FindId(id)).Map(row => BakedContent.Of(file, row))),
        };

    internal static IO<Guid> Defined(File3dm file, DefinitionMetadata metadata, Seq<BakePiece> pieces, Option<Guid> held, EditTransaction staging) {
        File3dmInstanceDefinitionTable blocks = file.AllInstanceDefinitions;
        return from shapes in pieces.MapM(piece => Channeled(file, piece))
               from made in Inserted(staging, blocks, () => blocks.Add(
                   Enumerable.InfiniteSequence(2, 1).Select(number => $"{metadata.Name} ({number})").Prepend(metadata.Name).First(name => blocks.FindName(name) is null),
                   Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription), Point3d.Origin,
                   shapes, pieces.Map(static piece => piece.Attributes)), blocks.FindIndex)
               from members in staging.Apply(IO.lift(made.GetObjectIds), ids => IO.lift(() => ignore(file.Objects.Delete(ids))))
               let id = made.Id
               from pointed in held.ToSeq().Bind(old => Instances(file, old)).Strict().IterM(row =>
                   from attributes in Scopes.Acquired(Calls.Of(row.Instance.Attributes.Duplicate))
                   from shape in Scopes.Acquired(IO.lift(() => new InstanceReferenceGeometry(id, row.Motion)))
                   from deleted in ((BakeTarget)file).Deleted([row.Instance.Id], staging)
                   from placed in Placed(file, shape, attributes, staging)
                   select unit)
               select id;
    }

    private static Seq<(File3dmObject Instance, Transform Motion)> Instances(File3dm file, Guid block)
        => Conversions.Rows(file.Objects).Choose(held => held is { IsDeleted: false, Geometry: InstanceReferenceGeometry placed } && placed.ParentIdefId == block ? Some((held, placed.Xform)) : None);

    [Description("What a file can let go of once every bake into it is done, and what something in it still shows")]
    internal static (Seq<BakeRecord.Resource> Blocks, Seq<BakeRecord.Resource> Materials, IO<Unit> Cleared) Clearing(
        File3dm file, Seq<BakeRecord.Resource> blocks, Seq<BakeRecord.Resource> materials, Seq<BakeRecord.Resource> named) {
        (Seq<BakeRecord.Resource> freed, HashSet<Guid> members) = blocks.Rev().Fold((Freed: Seq<BakeRecord.Resource>(), Members: HashSet<Guid>()), (held, row) =>
            Instances(file, row.Id).ForAll(placed => held.Members.Contains(placed.Instance.Id))
                ? (held.Freed.Add(row), held.Members.AddOrUpdateRange(file.AllInstanceDefinitions.FindId(row.Id)?.GetObjectIds() ?? [])) : held);
        HashSet<Guid> worn = materials.IsEmpty ? [] : toHashSet((Conversions.Rows(file.Objects).Filter(held => !held.IsDeleted && !members.Contains(held.Id)).Bind(Worn)
            + Conversions.Rows(file.AllLayers).Choose(layer => Optional(file.AllMaterials.FindIndex(layer.RenderMaterialIndex))).Map(static row => row.Id)).Distinct());
        (Seq<BakeRecord.Resource> shown, Seq<BakeRecord.Resource> unworn) = materials.Partition(row => worn.Contains(row.Id));
        return (blocks.Filter(row => !freed.Exists(gone => gone == row)).Strict(), shown, IO.lift(() => {
            _ = freed.Iter(row => ignore(file.AllInstanceDefinitions.Delete(file.AllInstanceDefinitions.FindId(row.Id))));
            _ = file.Objects.Delete(members);
            _ = unworn.Iter(row => ignore(file.AllMaterials.Delete(file.AllMaterials.FindId(row.Id))));
            Seq<InstanceDefinitionGeometry> live = Conversions.Rows(file.AllInstanceDefinitions);
            return named.Filter(row => !live.Exists(held => held.Id != row.Id && string.Equals(held.Name, row.Name, StringComparison.OrdinalIgnoreCase)))
                .Iter(row => live.Find(held => held.Id == row.Id).Iter(held => held.Name = row.Name));
        }));

        Seq<Guid> Worn(File3dmObject held)
            => Optional(held.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject ? file.AllMaterials.FindIndex(held.Attributes.MaterialIndex) : null).ToSeq().Bind(whole =>
                whole.Id.Cons(held.Geometry is Brep brep ? toSeq(brep.Faces).Map(face => whole.MaterialChannelIdFromIndex(face.MaterialChannelIndex)) : []));
    }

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

    [Description("What stands of the bakes of these sources, and whether a designer changed it since")]
    public IO<Seq<BakedObject>> Baked(params Seq<Guid> sources)
        => IO.pure(this).Bind(target => IO.lift(() => target.Found(toHashSet(sources.Filter(static id => id != Guid.Empty)))).OnMainThread
            .Bind(found => toSeq(found.GroupBy(static row => row.Object.Key.ProcessGuid)).MapM(rows => BakeRecord.Read(target, Some(rows.Key)).Map(record => record.Standing(toSeq(rows).Strict()))))
            .Map(static rows => rows.Flatten().Strict()));

    internal Seq<(BakedObject Object, Func<Guid> Content)> Found(HashSet<Guid> sources) {
        ManifestTable rows = Manifest;
        return sources.IsEmpty ? [] : (this switch {
            RhinoDoc document => Conversions.Rows(document.Objects.GetObjectList(new ObjectEnumeratorSettings {
                HiddenObjects = true,
                LockedObjects = true,
                ReferenceObjects = false,
            })).Filter(obj => From(sources, obj.Attributes)).Choose(obj => Known(BakeKey.HarvestFromObject(obj, out BakeKey key), key, obj.Id, () => BakedContent.Of(rows, obj))),
            File3dm file => Conversions.Rows(file.Objects)
                .Filter(obj => !obj.IsDeleted && obj.Geometry.ObjectType is not (ObjectType.InstanceDefinition or ObjectType.Grip or ObjectType.Phantom) && From(sources, obj.Attributes))
                .Choose(obj => Known(BakeKey.HarvestFromObject(obj, out BakeKey key), key, obj.Id, () => BakedContent.Of(rows, obj))),
        }).Strict();

        static Option<(BakedObject Object, Func<Guid> Content)> Known(BakeDataState state, BakeKey key, Guid id, Func<Guid> content)
            => Conversions.Present(state is BakeDataState.Valid or BakeDataState.Expired, (Object: new BakedObject(key, id, state, None, None), Content: content));

        static bool From(HashSet<Guid> sources, ObjectAttributes attributes)
            => attributes.HasUserData && attributes.UserData.OfType<UserDictionary>().Any(data => sources.Contains(data.Dictionary.GetGuid(BakeKey.BakeProcessGuid, Guid.Empty)));
    }

    internal IO<Guid> Content(Guid id) {
        ManifestTable rows = Manifest;
        return this switch {
            RhinoDoc document => IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: id).Map(found => BakedContent.Of(rows, found))),
            File3dm file => IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: id).Map(found => BakedContent.Of(rows, found))),
        };
    }

    // --- [WRITING]

    internal IO<Seq<Guid>> Added(Seq<BakePiece> pieces, EditTransaction staging)
        => this switch {
            RhinoDoc document => ObjectEdits.Add(document, pieces.Map(static piece => new GeometryPair(piece.Geometry, Some(piece.Attributes))).Strict()),
            File3dm file => pieces.MapM(piece => Channeled(file, piece).Bind(shape => Placed(file, shape, piece.Attributes, staging)).Bracket()),
        };

    private static IO<Guid> Placed(File3dm file, GeometryBase shape, ObjectAttributes attributes, EditTransaction staging)
        => staging.Apply(
            IO.lift(() => Conversions.Present(file.Objects.Add(shape, attributes)).ToFin(Fault.Of(RhinoReason.Declined, shape.ObjectType))),
            added => IO.lift(() => Fault.Unless(file.Objects.Delete(added), RhinoReason.Declined, added)));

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

    internal IO<Unit> Keyed(Guid id, BakeKey key)
        => this switch {
            RhinoDoc document => Rewritten(document, id, (found, data) => {
                key.AssignToDictionary(data);
                return Fault.Unless(data.Set(BakeKey.BakeObjectGuid, id) && data.Set(BakeKey.BakeObjectHash, found.Geometry.DataCRC(0u).ToString(CultureInfo.InvariantCulture)),
                    RhinoReason.Declined, key);
            }),
            File3dm file => IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: key).Map(found => fun(() => key.AssignToObject(found))())),
        };

    private static IO<Unit> Rewritten(RhinoDoc document, Guid id, Func<RhinoObject, ArchivableDictionary, Fin<Unit>> change)
        => (from found in IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: id))
            from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(found.Attributes.Duplicate(), subject: id)))
            from changed in IO.lift(() => change(found, attributes.UserDictionary))
            from committed in IO.lift(() => Fault.Unless(document.Objects.ModifyAttributes(found, attributes, quiet: true), RhinoReason.Declined, id))
            select unit).Bracket();

    internal IO<Unit> Deleted(Seq<Guid> ids, EditTransaction staging)
        => this switch {
            RhinoDoc document => ObjectEdits.Remove(document, new ObjectTarget.Ids(ids), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit),
            File3dm { Objects: var objects } =>
                from originals in ids.MapM(id =>
                    from item in IO.lift(() => Conversions.Required(objects.FindId(id), subject: id))
                    from copied in IO.lift(item.EnsurePrivateCopy)
                    from owned in IO.lift(Fault.Unless(!item.IsDocumentControlled && item.Id == id, RhinoReason.Declined, id))
                    select (Id: id, Item: item))
                from removed in originals.IterM(row => staging.Apply(
                    IO.lift(() => Fault.Unless(objects.Delete(row.Id), RhinoReason.Declined, row.Id)),
                    _ => IO.lift(() => objects.Add(row.Item)) >> IO.lift(() => Fault.Unless(objects.FindId(row.Id) is not null, RhinoReason.Declined, row.Id))))
                select unit,
        };

    internal IO<Unit> Severed(Guid id, EditTransaction staging) {
        static Fin<Unit> Clear(ArchivableDictionary dictionary)
            => s_keys.Filter(dictionary.ContainsKey).Strict()
                .Traverse(key => Fault.Unless(dictionary.Remove(key), RhinoReason.Declined, key)).As().Map(static _ => unit);

        return this switch {
            RhinoDoc document => Rewritten(document, id, static (_, data) => Clear(data)),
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
