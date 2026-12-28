using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LayerViewportOverride(
    Option<Color> Color = default,
    Option<Color> PlotColor = default,
    Option<PlotWeight> PlotWeight = default,
    Option<bool> Visible = default,
    Option<bool> PersistentVisibility = default,
    Option<bool> VisibleInNewDetails = default) {
    public static LayerViewportOverride Of(Layer layer, Guid viewport)
        => layer.HasPerViewportSettings(viewport)
            ? new(
                Conversions.Present(layer.PerViewportColor(viewport)),
                Conversions.Present(layer.PerViewportPlotColor(viewport)),
                Some(Tables.PlotWeight.FromHost(layer.PerViewportPlotWeight(viewport))),
                Some(layer.PerViewportIsVisible(viewport)),
                Some(layer.PerViewportPersistentVisibility(viewport)),
                Some(layer.PerViewportIsVisibleInNewDetails))
            : new(VisibleInNewDetails: Some(layer.PerViewportIsVisibleInNewDetails));

    internal void Apply(Layer staged, Guid viewport) {
        Color.Iter(color => staged.SetPerViewportColor(viewport, color));
        PlotColor.Iter(color => staged.SetPerViewportPlotColor(viewport, color));
        PlotWeight.Iter(weight => staged.SetPerViewportPlotWeight(viewport, weight.ToHost()));
        Visible.Iter(visible => staged.SetPerViewportVisible(viewport, visible));
        PersistentVisibility.Iter(visible => staged.SetPerViewportPersistentVisibility(viewport, visible));
        VisibleInNewDetails.Iter(visible => staged.PerViewportIsVisibleInNewDetails = visible);
    }
}

public sealed class Layers : CurrentTable<Layer> {
    private Layers() { }

    public static Layers Table { get; } = new();

    // --- [ROWS]

    public override IEqualityComparer<string> Names => StringComparer.OrdinalIgnoreCase;

    protected override RhinoDocCommonTable<Layer> Host(RhinoDoc doc) => doc.Layers;

    protected internal override Seq<Layer> Live(RhinoDoc doc) => toSeq(doc.Layers.GetSorted()).Map(index => doc.Layers[index]).Filter(static row => !row.IsDeleted).Strict();

    public static IO<Seq<Layer>> UnsortedLive(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.Layers).Filter(static row => !row.IsDeleted).Strict()).OnMainThread;

    protected override string Key(Layer row) => row.FullPath;

    protected override Option<Guid> Parent(Layer row) => Conversions.Present(row.ParentLayerId);

    public override IO<Option<Layer>> TryFind(RhinoDoc doc, ComponentRef<Layer> address)
        => address switch {
            ComponentRef<Layer>.ByName { Name: var path } => IO.lift(() => TryFound(doc, path)).OnMainThread,
            ComponentRef<Layer>.ById or ComponentRef<Layer>.ByIndex => base.TryFind(doc, address),
        };

    public override IO<Layer> Find(RhinoDoc doc, ComponentRef<Layer> address)
        => address switch {
            ComponentRef<Layer>.ByName { Name: var path } => IO.lift(() => Found(doc, path)).OnMainThread,
            ComponentRef<Layer>.ById or ComponentRef<Layer>.ByIndex => base.Find(doc, address),
        };

    private static Option<Layer> TryFound(RhinoDoc doc, string path)
        => Conversions.Present(doc.Layers.FindByFullPath(path, RhinoMath.UnsetIntIndex)).Bind(index => Optional(doc.Layers.FindIndex(index)));

    private static Fin<Layer> Found(RhinoDoc doc, string path) => TryFound(doc, path).ToFin(Fault.Of(RhinoReason.Missing, path));

    public static IO<Option<Seq<Guid>>> Selected(RhinoDoc doc)
        => IO.lift(() => Conversions.Present(doc.Layers.GetSelected(out List<int> indices), indices).Map(held => toSeq(held).Map(index => doc.Layers[index].Id).Strict())).OnMainThread;

    public static IO<Unit> ForceVisible(RhinoDoc doc, ComponentRef<Layer> address)
        => Table.Find(doc, address).Bind(layer => Calls.Accepted(() => doc.Layers.ForceLayerVisible(layer.Id))).OnMainThread;

    public static IO<Seq<Guid>> Duplicate(RhinoDoc doc, Seq<ComponentRef<Layer>> addresses, bool duplicateObjects = false, bool duplicateSublayers = false)
        => addresses.IsEmpty
            ? IO.pure(Seq<Guid>()).OnMainThread
            : Commits.Commit(doc, nameof(Duplicate),
                from rows in addresses.MapM(address => Table.Find(doc, address))
                from created in EditTransaction.Created(
                    IO.lift(Fin<Seq<int>> () => doc.Layers.Duplicate(rows.Map(static layer => layer.Index), duplicateObjects, duplicateSublayers) switch {
                        [] => Fault.Of(RhinoReason.Declined, addresses),
                        var made => toSeq(made).Strict(),
                    }),
                    made => IO.lift(() => Calls.Each(made.Rev(), (index, at) => Fault.Unless(
                        doc.Layers[index].IsDeleted || doc.Layers.Purge(index, quiet: true), RhinoReason.Declined, index, at))).Map(unit))
                select created.Map(index => doc.Layers[index].Id).Strict(),
                new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    protected override IO<Layer> Deleted(RhinoDoc doc, ComponentRef<Layer> address)
        => address switch {
            ComponentRef<Layer>.ByName { Name: var path } => IO.lift(() => Conversions.Rows(doc.Layers)
                .Find(layer => layer.IsDeleted && Names.Equals(layer.FullPath, path)).ToFin(Fault.Of(RhinoReason.Missing, path))),
            ComponentRef<Layer>.ById or ComponentRef<Layer>.ByIndex => base.Deleted(doc, address),
        };

    public static IO<Unit> Select(RhinoDoc doc, Seq<ComponentRef<Layer>> addresses, bool deselect = true)
        => addresses.MapM(address => Table.Find(doc, address))
            .Bind(rows => Calls.Accepted(() => doc.Layers.Select(rows.Map(static row => row.Index), deselect)))
            .OnMainThread;

    public static IO<Unit> SortByName(RhinoDoc doc, bool ascending = true)
        => Table.Resorted(doc, IO.lift(() => doc.Layers.SortByLayerName(ascending))).OnMainThread;

    public static bool IsReferenceParent(Layer layer) => layer.IsReferenceParentLayer;

    public static bool HasSelectedObjects(Layer layer, bool checkSubObjects = false) => layer.HasSelectedObjects(checkSubObjects);

    protected override int CurrentIndex(RhinoDoc doc) => doc.Layers.CurrentLayerIndex;

    protected override bool Activate(RhinoDoc doc, int index) => doc.Layers.SetCurrentLayerIndex(index, quiet: true);

    // --- [WRITES]

    protected override Layer Fresh() => Layer.GetDefaultLayerProperties();

    protected override Layer Copy(Layer live) {
        Layer staged = new();
        staged.CopyAttributesFrom(live);
        return staged;
    }

    protected override string FreeName(RhinoDoc doc) => doc.Layers.GetUnusedLayerName();

    protected override int Insert(RhinoDoc doc, Layer row) => doc.Layers.Add(row);

    protected override Option<Func<RhinoDoc, Layer, int>> Reference => Some<Func<RhinoDoc, Layer, int>>(static (doc, row) => doc.Layers.AddReferenceLayer(row));

    protected override bool Write(RhinoDoc doc, Layer row, int index) => doc.Layers.Modify(row, index, quiet: true);

    protected override Option<Func<RhinoDoc, int, bool>> Restore => Some<Func<RhinoDoc, int, bool>>(static (doc, index) => doc.Layers.Undelete(index));

    protected override Option<Func<RhinoDoc, Layer, bool>> Purge => Some<Func<RhinoDoc, Layer, bool>>(static (doc, row) => doc.Layers.Purge(row.Index, quiet: true));

    protected override Option<Func<RhinoDoc, int>> Unused => Some<Func<RhinoDoc, int>>(static doc => doc.Layers.PurgeUnused());

    protected override Option<Func<RhinoDoc, Seq<int>, Fin<Unit>>> Sort => Some<Func<RhinoDoc, Seq<int>, Fin<Unit>>>(static (doc, indices) => {
        doc.Layers.Sort(indices);
        return unit;
    });

    protected override Fin<Seq<RowSpec<Layer>>> Arranged(Seq<RowSpec<Layer>> rows) {
        ILookup<string, RowSpec<Layer>> declared = rows.ToLookup(static row => row.Key, Names);
        Seq<string> paths = toSeq(rows.Bind(static row => toSeq(LanguageExt.List.unfold(row.Key,
            static path => Conversions.Present(Layer.GetParentName(path)))).Rev()).Distinct(Names));
        return Calls.Each(paths, static (path, index) => Fault.Unless(ModelComponent.IsValidComponentName(Layer.GetLeafName(path)), RhinoReason.Unqualified, path, index).Map(_ => path))
            .Map(valid => valid.ToLookup(Layer.GetParentName, Names))
            .Map(children => toSeq(SuperEnumerable.TraverseDepthFirst("", parent => children[parent]).Skip(1))
                .Map(path => toSeq(declared[path]).Head.IfNone(() => new RowSpec<Layer>(path, []))).Strict());
    }

    protected override Fin<Seq<Step<Layer>>> Placed(RhinoDoc doc, Option<Layer> live, string key) {
        string leaf = Layer.GetLeafName(key);
        return from named in Fault.Unless(ModelComponent.IsValidComponentName(leaf), RhinoReason.Unqualified, leaf)
               from above in Conversions.Present(Layer.GetParentName(key)).Traverse(path => Found(doc, path)).As()
               from acyclic in Fault.Unless(!above.Exists(held => live.Exists(row => Holds(row, held))), RhinoReason.Invalid, key)
               select Seq(
                   Step.Set<Layer, string>(static row => row.Name, static (row, name) => row.Name = name, leaf),
                   Under(Conversions.Unset(above.Map(static held => held.Id))));
    }

    private static Step<Layer> Under(Guid parent) => Step.Set<Layer, Guid>(static row => row.ParentLayerId, static (row, id) => row.ParentLayerId = id, parent);

    private static bool Holds(Layer layer, Layer candidate) => layer.Id == candidate.Id || layer.IsParentOf(candidate);

    // --- [MIGRATION]

    public static IO<Unit> Merge(RhinoDoc doc, ComponentRef<Layer> source, ComponentRef<Layer> target)
        => Commits.Commit(doc, nameof(Merge),
            from merged in Table.Find(doc, source)
            from kept in Table.Find(doc, target)
            from acyclic in IO.lift(() => Fault.Unless(!Holds(merged, kept), RhinoReason.Invalid, (merged.FullPath, kept.FullPath)))
            from free in IO.lift(() => Fault.Unless(Table.CurrentIndex(doc) != merged.Index, RhinoReason.Declined, merged.FullPath))
            let children = Conversions.Rows(merged.GetChildren(allChildren: false))
            let existing = Conversions.Rows(kept.GetChildren(allChildren: false)).Map(static child => child.Name).ToHashSet(Table.Names)
            from available in IO.lift(Calls.Each(children, (child, index) => Fault.Unless(!existing.Contains(child.Name), RhinoReason.Taken, child.FullPath, index)))
            from moved in ObjectEdits.Attributes(
                doc,
                new ObjectTarget.All(new ObjectEnumeratorSettings {
                    ObjectTypeFilter = ObjectType.AnyObject,
                    ReferenceObjects = false,
                    IncludeLights = true,
                    IncludeMarkups = true,
                    LayerIndexFilter = merged.Index,
                    NormalObjects = true,
                    LockedObjects = true,
                    HiddenObjects = true,
                    IdefObjects = false,
                }),
                _ => [Step.Set<ObjectAttributes, int>(static attributes => attributes.LayerIndex, static (attributes, index) => attributes.LayerIndex = index, kept.Index)],
                Some(ObjectModes.Ignored))
            from idefs in MigrateDefinitions(doc, merged.Index, kept.Index)
            from clippers in MigrateClippingPlanes(doc, merged.Index, kept.Index)
            from currentDimensionLayer in iff(Native.Available, Annotations.DimensionLayer(doc), IO.pure(Option<Guid>.None)).As()
            from migratedDimensionLayer in when(currentDimensionLayer == Some(merged.Id), Annotations.DimensionLayer(doc, Some(kept.Id))).As()
            from adopted in children.MapM(child => Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(child.Id)), [Under(kept.Id)]))
            from removed in Table.Remove(doc, new ComponentRef<Layer>.ById(merged.Id), Prune.Delete)
            select unit, new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    private static IO<Unit> MigrateDefinitions(RhinoDoc doc, int fromLayer, int toLayer) {
        return IO.lift(() => Conversions.Rows(doc.InstanceDefinitions).Filter(static idef => !idef.IsDeleted && !idef.IsReference)
                .Map(static idef => (idef.Index, Parts: Conversions.Rows(idef.GetObjects())))
                .Filter(row => row.Parts.Exists(part => part.Attributes.LayerIndex == fromLayer)).Strict())
            .Bind(rows => rows.IterM(row => EditTransaction.Recorded(
                Copied(row.Parts, fromLayer), Copied(row.Parts, toLayer).Bind(next => Written(row.Index, next)), (prior, _) => Written(row.Index, prior)).Bracket()));

        IO<(Seq<GeometryBase> Shapes, Seq<ObjectAttributes> Styles)> Copied(Seq<RhinoObject> parts, int layer)
            => from shapes in Scopes.Acquired(Scopes.Transfer(parts.Map(static part => Calls.Copied(part.Geometry))))
               from styles in Scopes.Acquired(Scopes.Transfer(parts.Map(part => Calls.Of(part.Attributes.Duplicate).Map(copy => {
                   if (copy.LayerIndex == fromLayer) copy.LayerIndex = layer;
                   return copy;
               }))))
               select (shapes, styles);

        IO<Unit> Written(int index, (Seq<GeometryBase> Shapes, Seq<ObjectAttributes> Styles) parts)
            => Calls.Accepted(() => doc.InstanceDefinitions.ModifyGeometry(index, parts.Shapes, parts.Styles));
    }

    private static IO<Unit> MigrateClippingPlanes(RhinoDoc doc, int fromLayer, int toLayer)
        => ObjectEdits.Edit<ClippingPlaneSurface>(
            doc,
            new ObjectTarget.All(new ObjectEnumeratorSettings {
                ObjectTypeFilter = ObjectType.ClipPlane,
                ReferenceObjects = false,
                NormalObjects = true,
                LockedObjects = true,
                HiddenObjects = true,
            }),
            found => found is ClippingPlaneObject plane && plane.ClippingPlaneGeometry.ParticipationListsEnabled
                ? ClipParticipation.Of(plane.ClippingPlaneGeometry) switch {
                    ClipParticipation.Only only when only.Layers.Contains(fromLayer)
                        => [ClippingPlanes.Participation(new ClipParticipation.Only(only.Objects, only.Layers.Remove(fromLayer).Add(toLayer)))],
                    ClipParticipation.Except except when except.Layers.Contains(fromLayer)
                        => [ClippingPlanes.Participation(new ClipParticipation.Except(except.Objects, except.Layers.Remove(fromLayer).Add(toLayer)))],
                    ClipParticipation.Only or ClipParticipation.Except or ClipParticipation.Everything => [],
                }
                : [],
            Some(ObjectModes.Ignored)).Map(unit);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LayerSteps {
    public static Step<Layer> Color(Color color)
        => Step.Set<Layer, Color>(static row => row.Color, static (row, value) => row.Color = value, color);

    public static Step<Layer> PlotColor(Option<Color> color)
        => Step.Write<Layer>(row => IO.lift(() => color.Match(
            Some: value => { row.PlotColor = value; },
            None: row.DeletePlotColor)));

    public static Step<Layer> PlotWeight(PlotWeight weight)
        => Step.Set<Layer, double>(static row => row.PlotWeight, static (row, value) => row.PlotWeight = value, weight.ToHost());

    public static Step<Layer> Linetype(RhinoDoc doc, LinetypeRef linetype)
        => Step.Write<Layer>(row => linetype.Resolve(doc).Bind(index => IO.lift(() => { row.LinetypeIndex = index; })));

    public static Step<Layer> Material(RhinoDoc doc, Option<Guid> renderMaterialId)
        => Step.Write<Layer>(row => renderMaterialId.Match(
            Some: id => IO.lift(() => Conversions.Required(doc.RenderMaterials.Find(id), subject: id).Map(material => {
                row.RenderMaterial = material;
                return unit;
            })),
            None: () => IO.lift(() => {
                row.RenderMaterial = null;
                row.RenderMaterialIndex = -1;
            })));

    public static Step<Layer> MaterialIndex(Option<int> index)
        => Step.Write<Layer>(row => IO.lift(() => index.Match(
            Some: value => Fault.Unless(value >= -1, RhinoReason.OutOfRange, value).Map(_ => {
                row.RenderMaterialIndex = value;
                return unit;
            }),
            None: () => {
                row.RenderMaterialIndex = -1;
                return unit;
            })));

    public static Step<Layer> SectionStyle(RhinoDoc doc, Option<ComponentRef<SectionStyle>> reference)
        => Step.Write<Layer>(row => reference.Match(
            Some: address => SectionStyles.Table.Find(doc, address).Bind(style => IO.lift(() => {
                row.RemoveCustomSectionStyle();
                row.SectionStyleIndex = style.Index;
            })),
            None: () => IO.lift(() => {
                row.RemoveCustomSectionStyle();
                row.SectionStyleIndex = RhinoMath.UnsetIntIndex;
            })));

    public static Step<Layer> CustomSectionStyle(SectionStyle style)
        => Step.Write<Layer>(row => IO.lift(() => {
            row.SectionStyleIndex = RhinoMath.UnsetIntIndex;
            row.SetCustomSectionStyle(style);
        }));

    public static Step<Layer> Description(string description)
        => Step.Set<Layer, string>(static row => Conversions.Unset(Optional(row.Description)), static (row, value) => row.Description = value, description);

    public static Step<Layer> Visible(bool visible, bool persistent = false)
        => Step.Write<Layer>(row => IO.lift(() => {
            row.IsVisible = visible;
            if (persistent) row.SetPersistentVisibility(visible);
        }));

    public static Step<Layer> ModelVisible(Option<bool> visible, Option<bool> persistent = default)
        => Step.Write<Layer>(row => IO.lift(() => {
            visible.Match(Some: value => { row.ModelIsVisible = value; }, None: row.DeleteModelVisible);
            persistent.Match(Some: value => { row.ModelPersistentVisibility = value; }, None: row.UnsetModelPersistentVisibility);
        }));

    public static Step<Layer> Locked(bool locked, bool persistent = false)
        => Step.Write<Layer>(row => IO.lift(() => {
            row.IsLocked = locked;
            if (persistent) row.SetPersistentLocking(locked);
        }));

    public static Step<Layer> Expanded(bool expanded)
        => Step.Set<Layer, bool>(static row => row.IsExpanded, static (row, value) => row.IsExpanded = value, expanded);

    public static Step<Layer> VisibleInNewDetails(bool visible)
        => Step.Set<Layer, bool>(static row => row.PerViewportIsVisibleInNewDetails, static (row, value) => row.PerViewportIsVisibleInNewDetails = value, visible);

    public static Step<Layer> InViewport(Guid viewport, LayerViewportOverride style)
        => Step.Write<Layer>(row => IO.lift(() => Fault.Unless(viewport != Guid.Empty, RhinoReason.Invalid, viewport).Map(_ => {
            style.Apply(row, viewport);
            return unit;
        })));

    public static Step<Layer> ClearViewport(Option<Guid> viewport = default)
        => Step.Write<Layer>(row => IO.lift(() => row.DeletePerViewportSettings(Conversions.Unset(viewport))));
}
