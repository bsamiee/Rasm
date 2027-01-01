using System.Globalization;
using Grasshopper2.Bake;
using Grasshopper2.Extensions;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Materials;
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

    internal ManifestTable Manifest => this switch {
        RhinoDoc document => document.Manifest,
        File3dm file => file.Manifest,
    };

    internal int CurrentLayer => this switch {
        RhinoDoc document => document.Layers.CurrentLayerIndex,
        File3dm file => (Optional(file.AllLayers.FindId(file.Settings.CurrentLayerId)).Filter(static current => !current.IsDeleted)
            || toSeq(file.AllLayers).Find(static current => !current.IsDeleted)).Map(static current => current.Index).IfNone(0),
    };

    // --- [TABLES]

    internal ObjectAttributes CreateAttributes() => this switch {
        RhinoDoc document => document.CreateDefaultAttributes(),
        File3dm => new ObjectAttributes { LayerIndex = CurrentLayer },
    };

    internal Option<int> Index<T>(Option<Guid> id) where T : ModelComponent {
        ManifestTable rows = Manifest;
        return id.Bind(held => Optional(rows.FindId<T>(held))).Filter(static row => !row.IsDeleted).Map(static row => row.Index);
    }

    internal IO<int> LayerNamed(string path, EditTransaction staging)
        => this switch {
            RhinoDoc { Layers: var layers } => EditTransaction.Created(IO.lift(() => {
                int count = layers.Count;
                return (Index: layers.AddFlexible(path), Added: Enumerable.Range(count, layers.Count - count));
            }), row => row.Added.Reverse().Select(index => Calls.Accepted(() => layers.Delete(index, quiet: true))).RunEvery())
                .Bind(row => IO.lift(Conversions.Present(row.Index).ToFin(Fault.Of(RhinoReason.Declined, path)))),
            File3dm file => Named(file.AllLayers, path, staging),
        };

    private static IO<int> Named(File3dmLayerTable layers, string path, EditTransaction staging) {
        IO<Layer> Child(Option<Layer> parent, string name) {
            Guid id = parent.Map(static layer => layer.Id).IfNone(Guid.Empty);
            return IO.lift(() => Optional(layers.FindName(name, id))).Bind(found => found.Match(
                Some: IO.pure,
                None: () => Inserted(staging, layers, () => layers.AddLayer(name,
                    parent.Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black), id))));
        }

        return IO.lift(() => Conversions.Present(layers.FindFlexible(path))).Bind(existing => existing.Match(
            Some: IO.pure,
            None: () => toSeq(path.Split(ModelComponent.NamePathSeparator, StringSplitOptions.None))
                .FoldM(Option<Layer>.None, (parent, name) => Child(parent, name).Map(Some))
                .Bind(found => IO.lift(found.Map(static layer => layer.Index).ToFin(Fault.Of(RhinoReason.Missing, path))))));
    }

    private static IO<T> Inserted<T>(EditTransaction staging, File3dmCommonComponentTable<T> table, Func<int> add) where T : ModelComponent {
        System.Collections.Generic.IReadOnlyList<T> rows = table;
        return staging.Apply(IO.lift(() => Conversions.Present(add()).ToFin(Fault.Of(RhinoReason.Declined, table.ComponentType))),
                index => IO.lift(() => rows[index] is { } row
                    ? Fault.Unless(table.Delete(row), RhinoReason.Declined, (table.ComponentType, index))
                    : fun(() => table.Delete(index))()))
            .Bind(index => IO.lift(() => Conversions.Required(rows[index], subject: (table.ComponentType, index))));
    }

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
                        toSeq(layers).Find(static layer => !layer.IsDeleted).Map(static layer => layer.Color).IfNone(System.Drawing.Color.Black))).Map(static layer => layer.Index)),
        });
    }

    internal IO<int> NewGroup(EditTransaction staging)
        => this switch {
            RhinoDoc document => EditTransaction.Created(
                IO.lift(() => Conversions.Present(document.Groups.Add()).ToFin(Fault.Of(RhinoReason.Declined, nameof(ObjectAttributes.AddToGroup)))),
                added => Calls.Accepted(() => document.Groups.Delete(added))),
            File3dm { AllGroups: var groups } => Inserted(staging, groups, groups.AddGroup).Map(static group => group.Index),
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

    internal static IO<Guid> Filed(File3dm file, string name, Material made, Option<Guid> held, EditTransaction staging) {
        return IO.lift(() => (made.Name, made.RenderMaterialInstanceId) = (name, Guid.Empty)).Bind(_ => held.Match(
            Some: Replace,
            None: () => Inserted(staging, file.AllMaterials, () => file.AllMaterials.AddMaterial(made)).Map(static added => added.Id)));

        IO<Guid> Replace(Guid id)
            => from live in IO.lift(() => Conversions.Required(file.AllMaterials.FindId(id), subject: name))
               from cleared in IO.lift(made.ClearMaterialChannels)
               from channels in IO.lift(() => toSeq(Enumerable.InfiniteSequence(1, 1)
                   .Select(index => (Index: index, Id: live.MaterialChannelIdFromIndex(index))).TakeWhile(static channel => channel.Id != Guid.Empty))
                   .Traverse(AddChannel).As())
               from saved in Changed(staging, live, made)
               select id;

        Fin<Unit> AddChannel((int Index, Guid Id) channel)
            => Fault.Unless(made.MaterialChannelIndexFromId(channel.Id, bAddIdIfNotPresent: true) == channel.Index, RhinoReason.Declined, channel);
    }

    private static IO<Unit> Changed(EditTransaction staging, Material live, Material made)
        => staging.Apply(Scopes.Acquired(IO.lift(() => new Material(live))), IO.lift(() => {
            (made.Id, made.Index) = (live.Id, live.Index);
            live.CopyFrom(made);
        }), (prior, _) => IO.lift(() => live.CopyFrom(prior)));

    private static IO<GeometryBase> Channeled(File3dm file, BakePiece piece, EditTransaction staging) {
        return piece.Faces.IsEmpty ? IO.pure(piece.Geometry) : piece.Geometry switch {
            Brep brep => Painted(brep.DuplicateBrep, identity),
            Extrusion extrusion => Painted(() => extrusion.ToBrep(splitKinkyFaces: false), extrusion.GetBrepFormComponentIndex),
            Surface surface => Painted(surface.ToBrep, identity),
            var other => IO.pure(other),
        };

        IO<GeometryBase> Painted(Func<Brep> copy, Func<ComponentIndex, ComponentIndex> face)
            => from worn in IO.lift(() => Conversions.Required(file.AllMaterials.FindIndex(piece.Attributes.MaterialIndex), subject: nameof(ObjectAttributes.MaterialIndex)))
               from shape in Scopes.Acquired(Calls.Of(copy))
               let missing = piece.Faces.Exists(row => worn.MaterialChannelIndexFromId(row.Material, bAddIdIfNotPresent: false) <= 0)
               from palette in missing ? Scopes.Acquired(IO.lift(() => new Material(worn))) : IO.pure(worn)
               from painted in IO.lift(() => piece.Faces.Traverse(row => Paint(shape, face(row.Face).Index, palette, row.Material, missing)).As())
               from saved in when(missing, Changed(staging, worn, palette)).As()
               select (GeometryBase)shape;

        static Fin<Unit> Paint(Brep shape, int index, Material palette, Guid material, bool missing)
            => from valid in Conversions.Within(index, shape.Faces.Count)
               let channel = palette.MaterialChannelIndexFromId(material, bAddIdIfNotPresent: missing)
               from accepted in Fault.Unless(channel > 0, RhinoReason.Declined, material)
               select ignore(shape.Faces[index].MaterialChannelIndex = channel);
    }

    // --- [BLOCKS]

    internal static IO<Guid> Defined(File3dm file, DefinitionMetadata metadata, Seq<BakePiece> pieces, Option<Guid> held, EditTransaction staging) {
        File3dmInstanceDefinitionTable blocks = file.AllInstanceDefinitions;
        return from shapes in pieces.MapM(piece => Channeled(file, piece, staging))
               from made in Inserted(staging, blocks, () => blocks.Add(
                   metadata.Name.Unused(name => blocks.FindName(name) is not null),
                   Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription), Point3d.Origin,
                   shapes, pieces.Map(static piece => piece.Attributes)))
               from members in staging.Apply(IO.lift(made.GetObjectIds), ids => IO.lift(() => ignore(file.Objects.Delete(ids))))
               let id = made.Id
               from pointed in held.ToSeq().Bind(old => Instances(file).Filter(row => row.Placement.ParentIdefId == old)
                   .Map(static row => (row.Instance, Motion: row.Placement.Xform))).Strict().IterM(row =>
                   from attributes in Scopes.Acquired(Calls.Of(row.Instance.Attributes.Duplicate))
                   from shape in Scopes.Acquired(IO.lift(() => new InstanceReferenceGeometry(id, row.Motion)))
                   from deleted in ((BakeTarget)file).Deleted([row.Instance.Id], staging)
                   from placed in Placed(file, shape, attributes, staging)
                   select unit)
               select id;
    }

    private static Seq<(File3dmObject Instance, InstanceReferenceGeometry Placement)> Instances(File3dm file)
        => Conversions.Rows(file.Objects).Choose(static held => held is { IsDeleted: false, Geometry: InstanceReferenceGeometry placed } ? Some((held, placed)) : None);

    internal static (Seq<BakeRecord.Resource> Blocks, Seq<BakeRecord.Resource> Materials, IO<Unit> Cleared) Clearing(
        File3dm file, Seq<BakeRecord.Resource> blocks, Seq<BakeRecord.Resource> materials, Seq<BakeRecord.Resource> named, Seq<BakeRecord.Resource> painted) {
        ILookup<Guid, Guid> uses = (blocks.IsEmpty ? [] : Instances(file)).ToLookup(static row => row.Placement.ParentIdefId, static row => row.Instance.Id);
        (Seq<BakeRecord.Resource> freed, HashSet<Guid> members) = blocks.Rev().Fold((Freed: Seq<BakeRecord.Resource>(), Members: HashSet<Guid>()), (held, row) =>
            uses[row.Id].All(held.Members.Contains)
                ? (held.Freed.Add(row), held.Members.AddOrUpdateRange(file.AllInstanceDefinitions.FindId(row.Id)?.GetObjectIds() ?? [])) : held);
        HashSet<Guid> worn = materials.IsEmpty ? [] : toHashSet(Conversions.Rows(file.Objects).Filter(held => !held.IsDeleted && !members.Contains(held.Id)).Bind(Worn)
            + Conversions.Rows(file.AllLayers).Choose(layer => Optional(file.AllMaterials.FindIndex(layer.RenderMaterialIndex))).Map(static row => row.Id));
        (Seq<BakeRecord.Resource> shown, Seq<BakeRecord.Resource> unworn) = materials.Partition(row => worn.Contains(row.Id));
        Seq<string> pictures = painted.Choose(row => Optional(file.AllMaterials.FindId(row.Id)))
            .Bind(material => MaterialTexture.Read(material, static (_, reference) => Conversions.Present(reference?.FullPath)).Somes()).Distinct().Strict();
        return (toSeq(blocks.Except(freed)).Strict(), shown, IO.lift(() => {
            _ = pictures.IsEmpty ? unit : toSeq(pictures.Filter(File.Exists).ExceptBy(file.EmbeddedFiles.Select(static embedded => Path.GetFileName(embedded.Filename)),
                static path => Path.GetFileName(path), StringComparer.OrdinalIgnoreCase)).Iter(path => ignore(file.EmbeddedFiles.Add(path)));
            _ = freed.Iter(row => ignore(file.AllInstanceDefinitions.Delete(file.AllInstanceDefinitions.FindId(row.Id))));
            _ = file.Objects.Delete(members);
            _ = unworn.Iter(row => ignore(file.AllMaterials.Delete(file.AllMaterials.FindId(row.Id))));
            return named.Filter(row => file.AllInstanceDefinitions.FindName(row.Name) is not { } held || held.Id == row.Id)
                .Iter(row => Optional(file.AllInstanceDefinitions.FindId(row.Id)).Iter(held => held.Name = row.Name));
        }));

        Seq<Guid> Worn(File3dmObject held)
            => Optional(held.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject ? file.AllMaterials.FindIndex(held.Attributes.MaterialIndex) : null).ToSeq().Bind(whole =>
                whole.Id.Cons(held.Geometry is Brep brep ? toSeq(brep.Faces).Map(face => whole.MaterialChannelIdFromIndex(face.MaterialChannelIndex)) : []));
    }

    // --- [READING]

    internal TextOwner Text => this switch { RhinoDoc document => document, File3dm file => file };

    public IO<Seq<BakedObject>> Baked(params Seq<Guid> sources)
        => IO.pure(this).Bind(target => IO.lift(() => target.Found(toHashSet(sources.Filter(static id => id != Guid.Empty))))
            .Bind(found => toSeq(found.GroupBy(static row => row.Object.Key.ProcessGuid)).MapM(rows => BakeRecord.Read(target, Some(rows.Key)).Map(record => record.Standing(toSeq(rows).Strict()))))
            .Map(static rows => rows.Flatten().Strict())).OnMainThread;

    internal Seq<(BakedObject Object, Func<Guid> Content)> Found(HashSet<Guid> sources) {
        ManifestTable rows = Manifest;
        return sources.IsEmpty ? [] : (this switch {
            RhinoDoc document => toSeq(document.Objects.GetObjectList(new ObjectEnumeratorSettings {
                HiddenObjects = true,
                LockedObjects = true,
                ReferenceObjects = false,
            })).Filter(obj => obj is not null && From(sources, obj.Attributes)).Choose(obj => Known(BakeKey.HarvestFromObject(obj, out BakeKey key), key, obj.Id, () => BakedContent.Of(rows, obj))),
            File3dm file => toSeq(file.Objects)
                .Filter(obj => obj is { IsDeleted: false } && From(sources, obj.Attributes) && obj.Geometry.ObjectType is not (ObjectType.InstanceDefinition or ObjectType.Grip or ObjectType.Phantom))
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
            File3dm file => pieces.MapM(piece => Channeled(file, piece, staging).Bind(shape => Placed(file, shape, piece.Attributes, staging)).Bracket()),
        };

    private static IO<Guid> Placed(File3dm file, GeometryBase shape, ObjectAttributes attributes, EditTransaction staging)
        => staging.Apply(
            IO.lift(() => Conversions.Present(file.Objects.Add(shape, attributes)).ToFin(Fault.Of(RhinoReason.Declined, shape.ObjectType))),
            added => IO.lift(() => Fault.Unless(file.Objects.Delete(added), RhinoReason.Declined, added)));

    internal IO<Guid> Changed(BakedObject row, BakePiece piece, EditTransaction staging) {
        return IO.pure(this).Bind(target => target switch {
            RhinoDoc document =>
                from kept in EditTransaction.Keep(document, [row.Id])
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

    internal IO<Unit> Deleted(Seq<Guid> ids, EditTransaction staging)
        => this switch {
            RhinoDoc document => ObjectEdits.Remove(document, new ObjectTarget.Ids(ids), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit),
            File3dm { Objects: var objects } => ids.IterM(id => staging.Apply(
                from item in Scopes.Acquired(IO.lift(() => Conversions.Required(objects.FindId(id), subject: id)))
                from copied in IO.lift(item.EnsurePrivateCopy)
                from owned in IO.lift(Fault.Unless(!item.IsDocumentControlled && item.Id == id, RhinoReason.Declined, id))
                select item,
                IO.lift(() => Fault.Unless(objects.Delete(id), RhinoReason.Declined, id)),
                (item, _) => IO.lift(() => objects.Add(item)) >> IO.lift(() => Fault.Unless(objects.FindId(id) is not null, RhinoReason.Declined, id)))),
        };

    internal IO<Unit> Keyed(Guid id, Option<BakeKey> key, EditTransaction staging) {
        static Fin<Unit> Clear(ArchivableDictionary dictionary)
            => s_keys.Filter(dictionary.ContainsKey).Strict()
                .Traverse(key => Fault.Unless(dictionary.Remove(key), RhinoReason.Declined, key)).As().Map(static _ => unit);

        return this switch {
            RhinoDoc document => (
                from kept in EditTransaction.Keep(document, [id])
                from found in IO.lift(() => Conversions.Required(document.Objects.FindId(id), subject: id))
                from attributes in Scopes.Acquired(IO.lift(() => Conversions.Required(found.Attributes.Duplicate(), subject: id)))
                let data = attributes.UserDictionary
                from changed in IO.lift(() => key.Match(Some: held => {
                    held.AssignToDictionary(data);
                    return Fault.Unless(data.Set(BakeKey.BakeObjectGuid, id) && data.Set(BakeKey.BakeObjectHash, found.Geometry.DataCRC(0u).ToString(CultureInfo.InvariantCulture)),
                        RhinoReason.Declined, held);
                }, None: () => Clear(data)))
                from committed in IO.lift(() => Fault.Unless(document.Objects.ModifyAttributes(found, attributes, quiet: true), RhinoReason.Declined, id))
                select unit).Bracket(),
            File3dm file =>
                from found in IO.lift(() => Conversions.Required(file.Objects.FindId(id), subject: id))
                let dictionary = found.Attributes.UserDictionary
                from prior in when(dictionary.ContainsKey(BakeKey.BakeProcessGuid), staging.Apply(IO.lift(dictionary.Clone), snapshot =>
                    IO.lift(() => Fault.Unless(dictionary.ReplaceContentsWith(snapshot), RhinoReason.Declined, id))).Map(unit)).As()
                from changed in IO.lift(() => key.Match(Some: held => fun(() => held.AssignToObject(found))(), None: () => Clear(dictionary)))
                select unit,
        };
    }
}
