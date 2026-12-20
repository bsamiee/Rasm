using System.Collections.Specialized;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ReadMode { Import, Insert, Reference, Open, New }

// --- [MODELS] --------------------------------------------------------------------------

public closed record WriteTarget {
    public sealed record Copy(FilePath Path) : WriteTarget;

    public sealed record SaveAs(FilePath Path) : WriteTarget;

    public sealed record Save : WriteTarget;

    public sealed record Template(FilePath Path) : WriteTarget;

    public static implicit operator WriteTarget(FilePath path) => new Copy(path);

    internal Fin<FilePath> Located(RhinoDoc doc)
        => this switch {
            Copy copy => copy.Path,
            SaveAs save => save.Path,
            Template template => template.Path,
            Save => Conversions.Present(doc.Path).ToFin(Fault.Of(RhinoReason.Missing, doc.RuntimeSerialNumber)).Bind(static path => FilePath.From(path)),
        };

    internal bool Accepts(Writing writing, FilePath path, Option<ObjectTarget> scope)
        => (this, writing) switch {
            (Copy, _) => true,
            (Save, null or ModelFormat) => scope.IsNone,
            (SaveAs, null or ModelFormat) => scope.IsNone && FileTypeRow.Accepts([ModelFormat.Extension], path),
            (Template, null) => scope.IsNone && FileTypeRow.Accepts([ModelFormat.Extension], path),
            (Template, ModelFormat model) => scope.IsNone && FileTypeRow.Accepts([ModelFormat.Extension], path)
                && ModelFormat.Default with { Version = model.Version } == model,
            (Save or SaveAs or Template, Prompted or Func<ArchivableDictionary> or Func<RhinoDoc, FilePath, Fin<Unit>>) => false,
        };
}

public sealed record FileWritten(FilePath Path, Option<DocumentSave> Facts) {
    public IO<ContentHash> Hash => IO.lift(() => Conversions.Required(ContentHash.CreateFromFile(Path), subject: Path));
}

public sealed record FileTypeRow(Option<Guid> PlugIn, string Description, Seq<FileExtension> Extensions) {
    public bool Accepts(FilePath path) => Accepts(Extensions, path);

    public static Seq<FileTypeRow> Of(PlugInInfo info)
        => toSeq(info.FileTypeDescriptions)
            .Zip(toSeq(info.FileTypeExtensions), (description, patterns) => new FileTypeRow(
                Conversions.Present(info.Id),
                description,
                toSeq(patterns.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                    .Choose(static pattern => FileExtension.From(pattern.TrimStart('*')).ToOption())
                    .Strict()))
            .Strict();

    internal static Seq<FileExtension> Named(params Seq<string> extensions) => extensions.Choose(static extension => FileExtension.From(extension).ToOption()).Strict();

    internal static bool Accepts(Seq<FileExtension> extensions, FilePath path)
        => path.Extension.Exists(extension => extensions.Exists(accepted => string.Equals(accepted.To(), extension.To(), StringComparison.OrdinalIgnoreCase)));
}

public sealed record ConversionOutput(WriteTarget Target, WriteFormat Format = default, Option<ObjectTarget> Scope = default);

public sealed record FileConversion(DocumentSource Source, params Seq<ConversionOutput> Outputs) {
    public Func<RhinoDoc, IO<Unit>> Prepare { get; init; } = static _ => IO.pure(unit);
}

public closed record ConversionProgress(int Index, int Count, FileConversion Item) {
    public sealed record Started(int Index, int Count, FileConversion Item) : ConversionProgress(Index, Count, Item);

    public sealed record Finished(int Index, int Count, FileConversion Item, Fin<Seq<FileWritten>> Result) : ConversionProgress(Index, Count, Item);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Exchange {

    // --- [PATHS]

    extension(FilePath path) {
        internal IO<FilePath> Existing => IO.lift(() => Fault.Unless(File.Exists(path), RhinoReason.Missing, path).Map(_ => path));
    }

    // --- [FORMATS]

    public static IO<Seq<FileTypeRow>> FileTypes(PlugInType direction)
        => IO.lift(() => toSeq(PlugIn.GetInstalledPlugIns().Keys)
            .Choose(static id => Optional(PlugIn.GetPlugInInfo(id)))
            .Filter(info => info.PlugInType.HasFlag(direction)
                && (info.IsLoaded || (info.PlugInLoadTime is not PlugInLoadTime.Disabled && (!info.IsLoadProtected(out bool silent) || silent))))
            .Bind(FileTypeRow.Of)
            .Strict()).OnMainThread;

    // --- [READS]

    public static IO<Seq<Guid>> Read(
        RhinoDoc doc,
        FilePath path,
        ReadFormat format = default,
        bool scaleGeometry = true,
        ReadMode mode = ReadMode.Import,
        bool useScaleGeometry = true,
        bool allowHeadlessUi = false)
        => (from present in path.Existing
            from intent in IO.lift(Conversions.Known(mode))
            from reading in IO.lift(format.For(path))
            let next = RhinoObject.NextRuntimeSerialNumber
            from read in (intent, scaleGeometry, useScaleGeometry, allowHeadlessUi, reading) switch {
                (ReadMode.Import, true, true, false, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, path)),
                (ReadMode.Import, true, true, false, Func<ArchivableDictionary> options) => Calls.Accepted(() => doc.Import(path, options())),
                (_, _, _, _, Func<ArchivableDictionary> or Prompted) when RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                    => use(() => new FileReadOptions {
                        ImportMode = intent is ReadMode.Import,
                        InsertMode = intent is ReadMode.Insert,
                        ImportReferenceMode = intent is ReadMode.Reference,
                        OpenMode = intent is ReadMode.Open,
                        NewMode = intent is ReadMode.New,
                        BatchMode = reading is not Prompted,
                        UseScaleGeometry = useScaleGeometry,
                        ScaleGeometry = scaleGeometry,
                        AllowUserInterfaceWithHeadlessDocument = allowHeadlessUi,
                    })
                        .Bind(options => (reading is Func<ArchivableDictionary> dictionary
                                ? Calls.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary()))
                                : IO.pure(unit))
                            .Bind(_ => Calls.Accepted(() => RhinoDoc.ReadFile(path, options))))
                        .Bracket(),
                (_, _, _, _, Func<ArchivableDictionary> or Prompted or Func<RhinoDoc, FilePath, Fin<Unit>> or null)
                    => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (doc.RuntimeSerialNumber, mode, scaleGeometry, useScaleGeometry, allowHeadlessUi, format))),
            }
            select Conversions.Rows(doc.Objects.AllObjectsSince(next > 0u ? next - 1u : 0u)).Map(static found => found.Id).Strict()).OnMainThread;

    // --- [WRITES]

    public static IO<FileWritten> Write(DocumentSource source, WriteTarget target, WriteFormat format = default, Option<ObjectTarget> scope = default)
        => IO.lift(() => format.Lowered).Bind(lowered => (source, target, lowered.Writing, scope.IsNone) switch {
            (DocumentSource.Holding held, WriteTarget.Copy copy, ModelFormat model, true) => Archived(held, copy.Path, model),
            (DocumentSource.Holding held, WriteTarget.SaveAs save, ModelFormat model, true) => Archived(held, save.Path, model),
            _ => source.Use(doc => (
                from path in IO.lift(() => target.Located(doc))
                from extension in lowered.Extensions.IsEmpty
                    ? FileTypeRow.Accepts([ModelFormat.Extension], path)
                        ? IO.pure(unit)
                        : FileTypes(PlugInType.FileExport)
                            .Bind(rows => IO.lift(Fault.Unless(rows.Exists(row => row.Accepts(path)), RhinoReason.Unsupported, path)))
                    : IO.lift(Fault.Unless(FileTypeRow.Accepts(lowered.Extensions, path), RhinoReason.Mismatched, (path, format)))
                from supported in IO.lift((
                    Fault.Unless(!doc.IsReadOnly || !Conversions.Present(doc.Path).Exists(own => SaveDestination.Same(path, own)), RhinoReason.Unwritable, path),
                    Fault.Unless(target.Accepts(lowered.Writing, path, scope), RhinoReason.Unsupported, (target, format, scope)))
                    .Apply(static (_, _) => unit).As())
                from written in scope.Match(
                    Some: objects => Export(doc, path, target, lowered.Writing, objects),
                    None: () => Write(doc, path, target, lowered.Writing, None))
                select written).OnMainThread),
        });

    private static IO<FileWritten> Archived(DocumentSource.Holding held, FilePath path, ModelFormat format)
        => (from valid in IO.lift((
                    Fault.Unless(FileTypeRow.Accepts([ModelFormat.Extension], path), RhinoReason.Mismatched, (path, format)),
                    Fault.Unless(ModelFormat.Default with { Version = format.Version, RenderMeshes = format.RenderMeshes, PlugInData = format.PlugInData } == format,
                        RhinoReason.Unsupported, (held, format)))
                .Apply(static (_, _) => unit).As())
            from model in use(static () => new File3dm())
            from units in IO.lift(() => held.Units.Iter(units => (
                model.Settings.ModelUnits, model.Settings.ModelAbsoluteTolerance, model.Settings.ModelRelativeTolerance, model.Settings.ModelAngleToleranceRadians,
                model.Settings.ModelDistanceDisplayMode, model.Settings.ModelDistanceDisplayPrecision) = (
                units.Length, units.Tolerances.Absolute, units.Tolerances.Relative, units.Tolerances.Angle, units.Display, units.Precision)))
            from added in IO.lift(Fin<Seq<Unit>> () => Calls.Each(held.Members, Fin<Unit> (GeometryPair member, int index) =>
                Fault.Unless(model.Objects.Add(member.Geometry, member.Attributes.ValueUnsafe()) != Guid.Empty, RhinoReason.Declined, member.Geometry, index)))
            let options = new File3dmWriteOptions { SaveUserData = format.PlugInData }
            from version in IO.lift(() => format.Version.Iter(value => options.Version = value))
            from meshes in IO.lift(() => options.EnableRenderMeshes(ObjectType.AnyObject, format.RenderMeshes))
            from published in Archives.Write(model, path, Some(options))
            select new FileWritten(path, None)).Bracket();

    private static IO<FileWritten> Export(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, ObjectTarget objects)
        => (objects, writing) switch {
            (ObjectTarget.Definition definition, null) =>
                from found in IO.lift(() => Conversions.Required(doc.InstanceDefinitions.Find(definition.Id, ignoreDeletedInstanceDefinitions: true), subject: definition.Id))
                from exported in Calls.Accepted(() => doc.InstanceDefinitions.Export(found.Index, path))
                select new FileWritten(path, None),
            (ObjectTarget.Definition, _) or (_, Func<RhinoDoc, FilePath, Fin<Unit>>) =>
                from found in objects.In(doc)
                from units in DocumentUnits.Read(doc)
                from written in new DocumentSource.Headless().Use(copy =>
                    from applied in units.Write(copy)
                    from staged in StageInto(doc, copy, found)
                    from result in Write(copy, path, target, writing, None)
                    select result)
                select written,
            (_, ModelFormat or Prompted or Func<ArchivableDictionary> or null) =>
                objects.In(doc).Bind(found => Scopes.Acquired(Selection.Read(doc), before => before.Select(doc, SelectionChange.Replaced))
                    .Bind(_ => Selection.OfObjects(found.Map(static item => item.Id), ObjectSelection.Selected).Select(doc, SelectionChange.Replaced)
                        .Bind(_ => Write(doc, path, target, writing, Some(objects))))
                    .Bracket()),
        };

    private static IO<Unit> StageInto(RhinoDoc source, RhinoDoc copy, Seq<RhinoObject> objects)
        => IO.lift(() => {
            System.Collections.Generic.List<InstanceDefinition> blocks = [];
            System.Collections.Generic.HashSet<Guid> visitedBlocks = [];
            System.Collections.Generic.List<RhinoObject> allObjects = [.. objects];
            System.Collections.Generic.HashSet<int> layerIndices = [];
            System.Collections.Generic.HashSet<int> materialIndices = [];
            System.Collections.Generic.HashSet<int> linetypeIndices = [];
            System.Collections.Generic.HashSet<int> hatchIndices = [];
            System.Collections.Generic.HashSet<int> sectionIndices = [];
            System.Collections.Generic.HashSet<int> groupIndices = [];
            System.Collections.Generic.HashSet<Guid> dimStyleIds = [];

            void CollectBlock(Guid idefId) {
                if (idefId == Guid.Empty || !visitedBlocks.Add(idefId)) return;
                if (source.InstanceDefinitions.FindId(idefId) is not { IsDeleted: false } definition) return;
                foreach (RhinoObject member in definition.GetObjects()) {
                    if (member is null) continue;
                    allObjects.Add(member);
                    if (member.Geometry is InstanceReferenceGeometry nested)
                        CollectBlock(nested.ParentIdefId);
                }

                blocks.Add(definition);
            }

            void CollectDimStyle(Guid styleId) {
                if (styleId == Guid.Empty || !dimStyleIds.Add(styleId)) return;
                if (source.DimStyles.FindId(styleId) is not { IsDeleted: false } style) return;
                CollectDimStyle(style.ParentId);
                if (style.ArrowType1 is DimensionStyle.ArrowType.UserBlock) CollectBlock(style.ArrowBlockId1);
                if (style.ArrowType2 is DimensionStyle.ArrowType.UserBlock) CollectBlock(style.ArrowBlockId2);
                if (style.LeaderArrowType is DimensionStyle.ArrowType.UserBlock) CollectBlock(style.LeaderArrowBlockId);
            }

            foreach (RhinoObject item in objects)
                if (item.Geometry is InstanceReferenceGeometry placed)
                    CollectBlock(placed.ParentIdefId);

            for (int i = 0; i < allObjects.Count; i++) {
                RhinoObject item = allObjects[i];
                ObjectAttributes held = item.Attributes;
                if (held.LayerIndex >= 0) layerIndices.Add(held.LayerIndex);
                if (held.MaterialSource is ObjectMaterialSource.MaterialFromObject && held.MaterialIndex >= 0) materialIndices.Add(held.MaterialIndex);
                if (held.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject && held.LinetypeIndex >= 0) linetypeIndices.Add(held.LinetypeIndex);
                if (held.SectionAttributesSource is ObjectSectionAttributesSource.FromObject) {
                    using SectionStyle? custom = held.GetCustomSectionStyle();
                    if (custom is not null) {
                        if (custom.HatchIndex >= 0) hatchIndices.Add(custom.HatchIndex);
                        if (custom.BoundaryLinetypeIndex >= 0) linetypeIndices.Add(custom.BoundaryLinetypeIndex);
                    } else if (held.SectionStyleIndex >= 0)
                        sectionIndices.Add(held.SectionStyleIndex);
                }

                if (held.GetGroupList() is { } groups)
                    foreach (int group in groups)
                        if (group >= 0)
                            groupIndices.Add(group);
                GeometryBase shape = item.Geometry;
                if (shape is Hatch { PatternIndex: >= 0 } hatch) hatchIndices.Add(hatch.PatternIndex);
                CollectDimStyle(shape switch {
                    AnnotationBase annotation => annotation.DimensionStyleId,
                    ClippingPlaneSurface clipper => clipper.DimensionStyleId,
                    _ => Guid.Empty,
                });
            }

            System.Collections.Generic.List<Layer> orderedLayers = [];
            System.Collections.Generic.HashSet<Guid> visitedLayers = [];
            void CollectLayer(Layer? layer) {
                if (layer?.IsDeleted is not false || !visitedLayers.Add(layer.Id)) return;
                if (layer.ParentLayerId != Guid.Empty)
                    CollectLayer(source.Layers.FindId(layer.ParentLayerId));
                if (layer.RenderMaterialIndex >= 0) materialIndices.Add(layer.RenderMaterialIndex);
                if (layer.LinetypeIndex >= 0) linetypeIndices.Add(layer.LinetypeIndex);
                if (layer.SectionStyleIndex >= 0) sectionIndices.Add(layer.SectionStyleIndex);
                orderedLayers.Add(layer);
            }

            foreach (int index in layerIndices)
                CollectLayer(source.Layers.FindIndex(index));

            foreach (int index in sectionIndices)
                if (source.SectionStyles.FindIndex(index) is { IsDeleted: false } section) {
                    if (section.HatchIndex >= 0) hatchIndices.Add(section.HatchIndex);
                    if (section.BoundaryLinetypeIndex >= 0) linetypeIndices.Add(section.BoundaryLinetypeIndex);
                }

            System.Collections.Generic.Dictionary<int, int> linetypeMap = [];
            foreach (int index in linetypeIndices)
                if (source.Linetypes.FindIndex(index) is { IsDeleted: false } existing) {
                    using Linetype clone = new(existing);
                    int added = copy.Linetypes.Add(clone);
                    if (added >= 0) linetypeMap[index] = added;
                }

            System.Collections.Generic.Dictionary<int, int> hatchMap = [];
            foreach (int index in hatchIndices)
                if (source.HatchPatterns.FindIndex(index) is { IsDeleted: false } existing) {
                    using HatchPattern clone = new(existing);
                    int added = copy.HatchPatterns.Add(clone);
                    if (added >= 0) hatchMap[index] = added;
                }

            System.Collections.Generic.Dictionary<int, int> sectionMap = [];
            foreach (int index in sectionIndices)
                if (source.SectionStyles.FindIndex(index) is { IsDeleted: false } existing) {
                    using SectionStyle clone = new(existing);
                    if (clone.HatchIndex >= 0) clone.HatchIndex = hatchMap.TryGetValue(clone.HatchIndex, out int mappedHatch) ? mappedHatch : -1;
                    if (clone.BoundaryLinetypeIndex >= 0) clone.BoundaryLinetypeIndex = linetypeMap.TryGetValue(clone.BoundaryLinetypeIndex, out int mappedLine) ? mappedLine : -1;
                    int added = copy.SectionStyles.Add(clone);
                    if (added >= 0) sectionMap[index] = added;
                }

            System.Collections.Generic.Dictionary<int, int> materialMap = [];
            foreach (int index in materialIndices)
                if (source.Materials.FindIndex(index) is { IsDeleted: false } existing) {
                    using Material clone = new();
                    clone.CopyFrom(existing);
                    int added = copy.Materials.Add(clone);
                    if (added >= 0) materialMap[index] = added;
                }

            System.Collections.Generic.Dictionary<int, int> layerMap = [];
            System.Collections.Generic.Dictionary<Guid, Guid> layerIdMap = [];
            foreach (Layer existing in orderedLayers) {
                using Layer clone = new();
                clone.CopyAttributesFrom(existing);
                clone.ParentLayerId = existing.ParentLayerId != Guid.Empty && layerIdMap.TryGetValue(existing.ParentLayerId, out Guid parentId) ? parentId : Guid.Empty;
                clone.RenderMaterialIndex = existing.RenderMaterialIndex >= 0 && materialMap.TryGetValue(existing.RenderMaterialIndex, out int mappedMat) ? mappedMat : -1;
                if (existing.LinetypeIndex >= 0)
                    clone.LinetypeIndex = linetypeMap.TryGetValue(existing.LinetypeIndex, out int mappedLine) ? mappedLine : -1;
                clone.SectionStyleIndex = existing.SectionStyleIndex >= 0 && sectionMap.TryGetValue(existing.SectionStyleIndex, out int mappedSection) ? mappedSection : -1;
                int added = copy.Layers.Add(clone);
                if (added >= 0) {
                    layerMap[existing.Index] = added;
                    if (copy.Layers.FindIndex(added) is { } created)
                        layerIdMap[existing.Id] = created.Id;
                }
            }

            System.Collections.Generic.Dictionary<int, int> groupMap = [];
            foreach (int index in groupIndices)
                if (source.Groups.FindIndex(index) is { IsDeleted: false } existing) {
                    int added = Conversions.Present(existing.Name).Match(Some: copy.Groups.Add, None: copy.Groups.Add);
                    if (added >= 0) {
                        groupMap[index] = added;
                        if (copy.Groups.FindIndex(added) is { } created) {
                            NameValueCollection strings = existing.GetUserStrings();
                            for (int i = 0; i < strings.Count; i++)
                                if (strings.GetKey(i) is { Length: > 0 } key && strings[i] is { } value)
                                    _ = created.SetUserString(key, value);
                        }
                    }
                }

            System.Collections.Generic.List<DimensionStyle> orderedDimStyles = [];
            System.Collections.Generic.HashSet<Guid> addedDimStyles = [];
            void OrderDimStyle(Guid styleId) {
                if (styleId == Guid.Empty || !addedDimStyles.Add(styleId)) return;
                if (source.DimStyles.FindId(styleId) is not { IsDeleted: false } style) return;
                OrderDimStyle(style.ParentId);
                orderedDimStyles.Add(style);
            }

            foreach (Guid styleId in dimStyleIds)
                OrderDimStyle(styleId);

            System.Collections.Generic.Dictionary<Guid, Guid> dimStyleMap = [];
            System.Collections.Generic.Dictionary<Guid, int> dimStyleIndexMap = [];
            foreach (DimensionStyle existing in orderedDimStyles) {
                using DimensionStyle clone = existing.Duplicate();
                clone.ParentId = existing.ParentId != Guid.Empty && dimStyleMap.TryGetValue(existing.ParentId, out Guid parentId) ? parentId : Guid.Empty;
                int added = copy.DimStyles.Add(clone, reference: false);
                if (added >= 0 && copy.DimStyles.FindIndex(added) is { } created) {
                    dimStyleMap[existing.Id] = created.Id;
                    dimStyleIndexMap[existing.Id] = added;
                }
            }

            return (
                Blocks: toSeq(blocks).Strict(),
                OrderedDimStyles: toSeq(orderedDimStyles).Strict(),
                LinetypeMap: linetypeMap.ToFrozenDictionary(),
                HatchMap: hatchMap.ToFrozenDictionary(),
                SectionMap: sectionMap.ToFrozenDictionary(),
                MaterialMap: materialMap.ToFrozenDictionary(),
                LayerMap: layerMap.ToFrozenDictionary(),
                GroupMap: groupMap.ToFrozenDictionary(),
                DimStyleMap: dimStyleMap.ToFrozenDictionary(),
                DimStyleIndexMap: dimStyleIndexMap.ToFrozenDictionary());
        }).Bind(tables => {
            void RemapAttributes(ObjectAttributes original, ObjectAttributes cloned) {
                cloned.LayerIndex = tables.LayerMap.TryGetValue(original.LayerIndex, out int targetLayer) ? targetLayer : 0;
                cloned.MaterialIndex = original.MaterialSource is ObjectMaterialSource.MaterialFromObject && tables.MaterialMap.TryGetValue(original.MaterialIndex, out int targetMaterial)
                    ? targetMaterial
                    : -1;
                if (original.LinetypeIndex >= 0)
                    cloned.LinetypeIndex = original.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject && tables.LinetypeMap.TryGetValue(original.LinetypeIndex, out int targetLine)
                        ? targetLine
                        : -1;
                if (original.SectionStyleIndex >= 0)
                    cloned.SectionStyleIndex = original.SectionAttributesSource is ObjectSectionAttributesSource.FromObject
                        && tables.SectionMap.TryGetValue(original.SectionStyleIndex, out int targetSection)
                            ? targetSection
                            : -1;
                using SectionStyle? customSection = cloned.GetCustomSectionStyle();
                if (customSection is not null) {
                    if (customSection.HatchIndex >= 0) customSection.HatchIndex = tables.HatchMap.TryGetValue(customSection.HatchIndex, out int mappedHatch) ? mappedHatch : -1;
                    if (customSection.BoundaryLinetypeIndex >= 0)
                        customSection.BoundaryLinetypeIndex = tables.LinetypeMap.TryGetValue(customSection.BoundaryLinetypeIndex, out int mappedLine) ? mappedLine : -1;
                    cloned.SetCustomSectionStyle(customSection);
                }

                int[]? groups = original.GetGroupList();
                cloned.RemoveFromAllGroups();
                if (groups is not null)
                    foreach (int group in groups)
                        if (tables.GroupMap.TryGetValue(group, out int targetGroup))
                            cloned.AddToGroup(targetGroup);
            }

            void RemapGeometry(GeometryBase cloned) {
                switch (cloned) {
                    case Hatch hatch when hatch.PatternIndex >= 0:
                        hatch.PatternIndex = tables.HatchMap.TryGetValue(hatch.PatternIndex, out int targetHatch) ? targetHatch : 0;
                        return;
                    case AnnotationBase annotation when tables.DimStyleMap.TryGetValue(annotation.DimensionStyleId, out Guid targetStyle):
                        annotation.DimensionStyleId = targetStyle;
                        return;
                    case ClippingPlaneSurface clipper when tables.DimStyleMap.TryGetValue(clipper.DimensionStyleId, out Guid targetStyle):
                        clipper.DimensionStyleId = targetStyle;
                        return;
                    default:
                        return;
                }
            }

            IO<HashMap<Guid, Guid>> stageBlocks = tables.Blocks.FoldM(
                HashMap<Guid, Guid>(),
                IO<HashMap<Guid, Guid>> (HashMap<Guid, Guid> blockMap, InstanceDefinition definition) => (
                    from members in IO.lift(() => Conversions.Rows(definition.GetObjects()))
                    from geometries in members.MapM(IO<GeometryBase> (RhinoObject member) => member.Geometry is InstanceReferenceGeometry placed
                        ? use(() => (GeometryBase)new InstanceReferenceGeometry(blockMap.Find(placed.ParentIdefId).IfNone(placed.ParentIdefId), placed.Xform))
                        : use(IO.lift(Fin<GeometryBase> () => Conversions.Required(member.DuplicateGeometry(), subject: member.Id))))
                    from attributes in members.MapM(IO<ObjectAttributes> (RhinoObject member) => use(IO.lift(Fin<ObjectAttributes> () => Conversions.Required(member.Attributes.Duplicate(), subject: member.Id))))
                    from added in IO.lift(Fin<HashMap<Guid, Guid>> () => {
                        geometries.Iter(RemapGeometry);
                        foreach ((RhinoObject member, ObjectAttributes cloned) in members.Zip(attributes))
                            RemapAttributes(member.Attributes, cloned);
                        int index = copy.InstanceDefinitions.Add(definition.Name, definition.Description, definition.Url, definition.UrlDescription, Point3d.Origin, geometries, attributes);
                        return Fault.Unless(index >= 0, RhinoReason.Declined, definition.Id)
                            .Map(_ => copy.InstanceDefinitions[index] is { } created ? blockMap.Add(definition.Id, created.Id) : blockMap);
                    })
                    select added).Bracket());

            return stageBlocks.Bind(blockMap => IO.lift(Fin<Unit> () => {
                foreach (DimensionStyle existing in tables.OrderedDimStyles)
                    if (tables.DimStyleIndexMap.TryGetValue(existing.Id, out int targetIndex) && copy.DimStyles.FindIndex(targetIndex) is { } target) {
                        bool needsArrowPatch = (existing.ArrowType1 is DimensionStyle.ArrowType.UserBlock && blockMap.ContainsKey(existing.ArrowBlockId1))
                            || (existing.ArrowType2 is DimensionStyle.ArrowType.UserBlock && blockMap.ContainsKey(existing.ArrowBlockId2))
                            || (existing.LeaderArrowType is DimensionStyle.ArrowType.UserBlock && blockMap.ContainsKey(existing.LeaderArrowBlockId));
                        if (needsArrowPatch) {
                            using DimensionStyle patched = target.Duplicate();
                            if (existing.ArrowType1 is DimensionStyle.ArrowType.UserBlock)
                                _ = blockMap.Find(existing.ArrowBlockId1).Iter(arrow1 => patched.ArrowBlockId1 = arrow1);
                            if (existing.ArrowType2 is DimensionStyle.ArrowType.UserBlock)
                                _ = blockMap.Find(existing.ArrowBlockId2).Iter(arrow2 => patched.ArrowBlockId2 = arrow2);
                            if (existing.LeaderArrowType is DimensionStyle.ArrowType.UserBlock)
                                _ = blockMap.Find(existing.LeaderArrowBlockId).Iter(leader => patched.LeaderArrowBlockId = leader);
                            _ = copy.DimStyles.Modify(patched, targetIndex, quiet: true);
                        }
                    }

                for (int i = 0; i < source.Strings.Count; i++)
                    if (source.Strings.GetKey(i) is { Length: > 0 } key && source.Strings.GetValue(i) is { } value)
                        _ = copy.Strings.SetString(key, value);

                return Calls.Each(objects, (item, index) => {
                    using GeometryBase? geometry = item.Geometry is InstanceReferenceGeometry placed
                        ? new InstanceReferenceGeometry(blockMap.Find(placed.ParentIdefId).IfNone(placed.ParentIdefId), placed.Xform)
                        : item.DuplicateGeometry();
                    if (geometry is null) return Fault.Of(RhinoReason.Declined, item.Id, index);
                    RemapGeometry(geometry);
                    using ObjectAttributes? duplicated = item.Attributes.Duplicate();
                    if (duplicated is null) return Fault.Of(RhinoReason.Declined, item.Id, index);
                    RemapAttributes(item.Attributes, duplicated);
                    return Fault.Unless(copy.Objects.Add(geometry, duplicated) != Guid.Empty, RhinoReason.Declined, item.Id, index);
                }).Map(static _ => unit);
            }));
        });

    private static IO<FileWritten> Write(RhinoDoc doc, FilePath path, WriteTarget target, Writing writing, Option<ObjectTarget> scope)
        => (target, Native.Available, writing) switch {
            (WriteTarget.Template, _, ModelFormat template) => DocumentSave.Observed(doc, path, IO.lift(() => doc.SaveAsTemplate(path, template.Version.IfNone(0))), template: true),
            (WriteTarget.Template, _, null) => DocumentSave.Observed(doc, path, IO.lift(() => doc.SaveAsTemplate(path)), template: true),
            (_, _, Func<RhinoDoc, FilePath, Fin<Unit>> direct) => IO.lift(() => direct(doc, path)).Map(_ => new FileWritten(path, None)),
            (_, var native, ModelFormat or Func<ArchivableDictionary> or Prompted or null) => (
                from options in use(() => new FileWriteOptions {
                    SuppressDialogBoxes = writing is not Prompted,
                    AllowUserInterfaceWithHeadlessDocument = writing is Prompted,
                    UpdateDocumentPath = target is WriteTarget.SaveAs or WriteTarget.Save,
                    WriteSelectedObjectsOnly = scope.IsSome,
                })
                from flags in writing switch {
                    ModelFormat format => IO.lift(() => format.Apply(options, native)),
                    Func<ArchivableDictionary> dictionary => Calls.Accepted(() => options.OptionsDictionary.ReplaceContentsWith(dictionary()))
                        .Map(static _ => default((rhino_write_flags Stated, rhino_write_flags Values))),
                    Prompted or null or Func<RhinoDoc, FilePath, Fin<Unit>> => IO.pure(default((rhino_write_flags Stated, rhino_write_flags Values))),
                }
                from written in native
                    ? DocumentSave.Written(doc, path, options, flags)
                    : DocumentSave.Observed(doc, path, IO.lift(() => doc.WriteFile(path, options)), scope, Some(options))
                select written).Bracket(),
        };

    // --- [CONVERSIONS]

    public static IO<Seq<Fin<Seq<FileWritten>>>> Convert(Seq<FileConversion> items, Func<ConversionProgress, IO<Unit>> report, bool continueOnFailure = true)
        => items.FoldWhileM(
            Seq<Fin<Seq<FileWritten>>>(),
            (done, item) =>
                from unattended in IO.lift(static () => RhinoApp.IsRunningUnattended)
                from turned in unless(unattended, MainLoop.Turn).As()
                from started in report(new ConversionProgress.Started(done.Count, items.Count, item))
                from result in item.Source.Use(IO<Seq<FileWritten>> (RhinoDoc doc) => item.Prepare(doc)
                        .Bind(IO<Seq<FileWritten>> (Unit _) => item.Outputs.MapM(IO<FileWritten> (ConversionOutput output) =>
                            Write(doc, output.Target, output.Format, output.Scope))))
                    .Map(static written => Fin.Succ(written))
                    | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<Seq<FileWritten>>(error)))
                from finished in report(new ConversionProgress.Finished(done.Count, items.Count, item, result))
                select done.Add(result),
            step => continueOnFailure || step.State.Last.ForAll(static result => result.IsSucc))
            .As()
            .OnMainThread;
}
