using System.Collections.Generic;
using System.Drawing;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Styling;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PlotWeight {
    private readonly double _millimeters;

    private PlotWeight(double millimeters) => _millimeters = millimeters;

    public static PlotWeight Default { get; } = new(0d);

    public static PlotWeight NoPlot { get; } = new(-1d);

    public Option<UnitsNet.Length> Width => Some(_millimeters).Filter(static width => width > 0d).Map(static width => UnitsNet.Length.FromMillimeters(Quantities.Exact(width)));

    public static PlotWeight Of(LineWidth width) => FromHost(width.Width.Millimeters.ToDouble());

    public static PlotWeight FromHost(double millimeters) => millimeters < 0d ? NoPlot : new PlotWeight(millimeters);

    public double ToHost() => _millimeters;
}

public closed record LinetypeRef {
    public sealed record Continuous : LinetypeRef;

    public sealed record ByLayer : LinetypeRef;

    public sealed record ByParent : LinetypeRef;

    public sealed record Hidden : LinetypeRef;

    public sealed record Dashed : LinetypeRef;

    public sealed record DashDot : LinetypeRef;

    public sealed record Center : LinetypeRef;

    public sealed record Border : LinetypeRef;

    public sealed record Dots : LinetypeRef;

    public sealed record Row(ComponentRef<Linetype> Address) : LinetypeRef;

    public sealed record Custom(Linetype Pattern) : LinetypeRef;

    private static readonly Lazy<Seq<(int Index, string Name, LinetypeRef Reference)>> s_builtIns = new(static () => [
        BuiltIn(Linetype.Continuous, new Continuous()), BuiltIn(Linetype.ByLayer, new ByLayer()), BuiltIn(Linetype.ByParent, new ByParent()),
        BuiltIn(Linetype.Hidden, new Hidden()), BuiltIn(Linetype.Dashed, new Dashed()), BuiltIn(Linetype.DashDot, new DashDot()),
        BuiltIn(Linetype.Center, new Center()), BuiltIn(Linetype.Border, new Border()), BuiltIn(Linetype.Dots, new Dots()),
    ]);

    public static Option<LinetypeRef> FromHost(int index)
        => index >= 0 ? Some<LinetypeRef>(new Row(new ComponentRef<Linetype>.ByIndex(index))) : s_builtIns.Value.Find(row => row.Index == index).Map(static row => row.Reference);

    public static Option<LinetypeRef> FromName(string name)
        => Conversions.Present(name).Map(value => s_builtIns.Value.Find(row => StringComparer.OrdinalIgnoreCase.Equals(row.Name, value))
            .Map(static row => row.Reference)
            .IfNone(() => new Row(new ComponentRef<Linetype>.ByName(value))));

    public IO<int> Resolve(RhinoDoc doc)
        => IO.lift(() => s_builtIns.Value.Find(row => row.Reference == this)).Bind(found => found.Match(
            Some: static row => IO.pure(row.Index),
            None: () => this switch {
                Row { Address: ComponentRef<Linetype>.ByIndex { Index: < 0 } address } => IO.fail<int>(Fault.Of(RhinoReason.Missing, address)),
                Row row => row.Address.Find(doc.Linetypes).Map(static held => held.Index),
                Custom custom => IO.fail<int>(Fault.Of(RhinoReason.Unsupported, custom)),
                Continuous or ByLayer or ByParent or Hidden or Dashed or DashDot or Center or Border or Dots => IO.fail<int>(Fault.Of(RhinoReason.Missing, this)),
            })).OnMainThread;

    private static (int Index, string Name, LinetypeRef Reference) BuiltIn(Linetype pattern, LinetypeRef reference) {
        using Linetype held = pattern;
        return (held.Index, held.Name, reference);
    }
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
        => Step.Write<Layer>(row => IO.lift(() => index.Match<Fin<Unit>>(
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

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Layers : CurrentTable<Layer> {

    // --- [ROWS]

    private Layers() { }

    public static Layers Table { get; } = new();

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
                let created = doc.Layers.Duplicate(rows.Map(static layer => layer.Index), duplicateObjects, duplicateSublayers)
                from valid in IO.lift(() => Fault.Unless(created.Length > 0, RhinoReason.Declined, addresses))
                select toSeq(created).Map(index => doc.Layers[index].Id).Strict(),
                new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<Unit> Undelete(RhinoDoc doc, ComponentRef<Layer> address)
        => Commits.Commit(doc, nameof(Undelete),
            (address switch {
                ComponentRef<Layer>.ByName { Name: var path } => IO.lift(() => Conversions.Rows(doc.Layers)
                    .Find(layer => Table.Names.Equals(layer.FullPath, path))
                    .ToFin(Fault.Of(RhinoReason.Missing, path))),
                ComponentRef<Layer>.ById or ComponentRef<Layer>.ByIndex => address.Find(doc.Layers, deleted: true),
            }).Bind(layer => Calls.Accepted(() => doc.Layers.Undelete(layer.Index))),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> Select(RhinoDoc doc, Seq<ComponentRef<Layer>> addresses, bool deselect = true)
        => addresses.MapM(address => Table.Find(doc, address))
            .Bind(rows => Calls.Accepted(() => doc.Layers.Select(rows.Map(static row => row.Index), deselect)))
            .OnMainThread;

    public static IO<Unit> SortByName(RhinoDoc doc, bool ascending = true)
        => IO.lift(() => doc.Layers.SortByLayerName(ascending)).OnMainThread;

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

    protected override Option<Func<RhinoDoc, Layer, bool>> Purge => Some<Func<RhinoDoc, Layer, bool>>(static (doc, row) => doc.Layers.Purge(row.Index, quiet: true));

    protected override Option<Func<RhinoDoc, int>> Unused => Some<Func<RhinoDoc, int>>(static doc => doc.Layers.PurgeUnused());

    protected override Option<Action<RhinoDoc, Seq<int>>> Sort => Some<Action<RhinoDoc, Seq<int>>>(static (doc, indices) => doc.Layers.Sort(indices));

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

    // --- [MERGE]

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

    private static IO<Unit> MigrateDefinitions(RhinoDoc doc, int fromLayer, int toLayer)
        => IO.lift(() => Conversions.Rows(doc.InstanceDefinitions).Filter(static idef => !idef.IsDeleted && !idef.IsReference).Strict())
            .Bind(idefs => idefs.MapM(idef => {
                Seq<RhinoObject> parts = Conversions.Rows(idef.GetObjects());
                return !parts.Exists(part => part.Attributes.LayerIndex == fromLayer)
                    ? unitIO
                    : (from geometries in Scopes.Acquired(Scopes.Transfer(parts.Map(static part => Calls.Copied(part.Geometry))))
                       from attributes in Scopes.Acquired(Scopes.Transfer(parts.Map(part => Calls.Of(part.Attributes.Duplicate).Map(copy => {
                           if (copy.LayerIndex == fromLayer) copy.LayerIndex = toLayer;
                           return copy;
                       }))))
                       from modified in Calls.Accepted(() => doc.InstanceDefinitions.ModifyGeometry(idef.Index, geometries, attributes))
                       select modified).Bracket();
            })).Map(unit);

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
