using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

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

    protected override string Key(Layer row) => row.FullPath;

    protected override (Option<string> Above, string Name) Place(string key) => (Conversions.Present(Layer.GetParentName(key)), Layer.GetLeafName(key));

    protected override Option<Guid> Parent(Layer row) => Conversions.Present(row.ParentLayerId);

    protected override Seq<Step<Layer>> At(Guid parent, string name) => base.At(parent, name).Add(Step.Set(static (Layer row) => row.ParentLayerId, parent));

    protected override IO<Option<Layer>> Located(RhinoDoc doc, ComponentRef<Layer> address, bool deleted)
        => address switch {
            string path when deleted => IO.lift(() => Conversions.Rows(doc.Layers).Find(layer => layer.IsDeleted && Names.Equals(layer.FullPath, path))).OnMainThread,
            string path => IO.lift(() => Conversions.Present(doc.Layers.FindByFullPath(path, RhinoMath.UnsetIntIndex)).Bind(index => Optional(doc.Layers.FindIndex(index)))).OnMainThread,
            Guid or int => base.Located(doc, address, deleted),
        };

    internal static Seq<Layer> Lineage(Layer layer) => toSeq(LanguageExt.List.unfold(layer, static held => Optional(held.ParentLayer(rootLevelParent: false)))).Strict();

    public static IO<Seq<Guid>> Duplicate(RhinoDoc doc, Seq<ComponentRef<Layer>> addresses, bool duplicateObjects = false, bool duplicateSublayers = false)
        => addresses.IsEmpty
            ? IO.pure(Seq<Guid>()).OnMainThread
            : Commits.Write(doc,
                from rows in addresses.MapM(address => Table.Find(doc, address))
                from created in EditTransaction.Created(
                    IO.lift(Fin<Seq<int>> () => doc.Layers.Duplicate(rows.Map(static layer => layer.Index), duplicateObjects, duplicateSublayers) switch {
                        [] => Fault.Of(RhinoReason.Declined, addresses),
                        var made => toSeq(made).Strict(),
                    }),
                    made => IO.lift(() => Calls.Each(made.Rev(), (index, at) => Fault.Unless(
                        doc.Layers[index].IsDeleted || doc.Layers.Purge(index, quiet: true), RhinoReason.Declined, index, at))).Map(unit))
                select created.Map(index => doc.Layers[index].Id).Strict());

    public static IO<Unit> SortByName(RhinoDoc doc, bool ascending = true)
        => Commits.Write(doc, Table.Resorted(doc, IO.lift(() => doc.Layers.SortByLayerName(ascending))));

    protected internal override Func<Layer, bool> InUse(RhinoDoc doc) {
        Func<Layer, bool> worn = base.InUse(doc);
        Lazy<FrozenSet<Guid>> used = new(() => Live(doc).Filter(worn).Bind(Lineage).Map(static layer => layer.Id).ToFrozenSet());
        return row => used.Value.Contains(row.Id);
    }

    protected override int CurrentIndex(RhinoDoc doc) => doc.Layers.CurrentLayerIndex;

    protected override bool Activate(RhinoDoc doc, int index) => doc.Layers.SetCurrentLayerIndex(index, quiet: true);

    protected override IO<Unit> Opened(RhinoDoc doc, Layer row)
        => Lineage(row).Rev().IterM(layer => Put(doc, layer.Id, [
            Step.Set(static (Layer held) => held.IsVisible, value: true),
            Step.Set(static (Layer held) => held.IsLocked, value: false),
        ]).Map(unit));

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

    protected override Option<Func<RhinoDoc, Seq<int>, Fin<Unit>>> Sort => Some<Func<RhinoDoc, Seq<int>, Fin<Unit>>>(static (doc, indices) => {
        doc.Layers.Sort(indices);
        return unit;
    });

    // --- [CONTENT]

    protected override Seq<(Func<Layer, object?> Read, Func<Layer, Step<Layer>> Take)> Contents => [
        (static row => row.GetPersistentLocking(),
            static prior => Step.Write<Layer>(row => IO.lift(() => row.SetPersistentLocking(prior.GetPersistentLocking())))),
        Nested(static row => row.GetCustomSectionStyle(), static (row, style) => row.SetCustomSectionStyle(style)),
        (static row => ComponentContent.OpenViewportIds().Filter(row.HasPerViewportSettings).Map(viewport => (viewport, LayerViewportOverride.Of(row, viewport))).Strict(),
            static prior => Step.Write<Layer>(row => IO.lift(() => ComponentContent.OpenViewportIds().Iter(viewport => {
                row.DeletePerViewportSettings(viewport);
                _ = Conversions.Present(prior.HasPerViewportSettings(viewport), viewport).Iter(held => LayerViewportOverride.Of(prior, held).Apply(row, held));
            })))),
        Texts(static row => row.GetUserStrings(), static row => row),
    ];

    protected override Unit Settle(RhinoDoc doc, Option<Layer> live, Layer staged, Func<Guid, Option<Layer>> rows)
        => live.Iter(row => {
            Option<Layer> above = Conversions.Present(staged.ParentLayerId).Bind(rows);
            bool active = doc.Layers.CurrentLayerIndex is var current && (current == row.Index || row.IsParentOf(current));
            (bool hidden, bool closed) = (above.Exists(static parent => !parent.IsVisible), above.Exists(static parent => parent.IsLocked));
            (bool shows, bool locks) = (staged.GetPersistentVisibility(), staged.GetPersistentLocking());
            (bool visible, bool locked) = (staged.IsVisible, staged.IsLocked);
            (staged.IsVisible, staged.IsLocked, visible, locked) = (active, Moved: row.ParentLayerId != staged.ParentLayerId) switch {
                (true, _) => (true, false, shows, locks),
                (false, true) => (shows && !hidden, locks || closed, shows, locks),
                (false, false) => (visible && !hidden, locked || closed, shows || (visible && hidden), locks && (locked || !closed)),
            };
            Action persist = above.IsSome
                ? () => {
                    staged.SetPersistentVisibility(visible);
                    staged.SetPersistentLocking(locked);
                }
            : () => {
                staged.UnsetPersistentVisibility();
                staged.UnsetPersistentLocking();
            };
            persist();
        });

    // --- [MIGRATION]

    [Description("Moves what is on these layers and under them to the target, and removes them. A layer with a piece of a linked file on it stays, as that file states it, and the answer names it")]
    public static IO<Seq<Guid>> Merge(RhinoDoc doc, Seq<ComponentRef<Layer>> sources, ComponentRef<Layer> target)
        => Commits.Write(doc,
            from kept in Table.Find(doc, target)
            from merged in sources.MapM(source => Table.Find(doc, source))
                .Map(static rows => toSeq(rows.DistinctBy(static layer => layer.Id).OrderByDescending(static layer => Lineage(layer).Count)).Strict())
            from acyclic in IO.lift(() => Calls.Each(merged, (layer, index) => Fault.Unless(layer.Id != kept.Id && !layer.IsParentOf(kept), RhinoReason.Invalid, (layer.FullPath, kept.FullPath), index)))
            from idle in IO.lift(() => Calls.Each(merged, (layer, index) => Fault.Unless(!Table.Stays(doc, layer), RhinoReason.Declined, layer.FullPath, index)))
            let ids = merged.Map(static layer => layer.Id).ToFrozenSet()
            let indices = merged.Map(static layer => layer.Index).ToFrozenSet()
            let children = merged.Bind(static layer => Conversions.Rows(layer.GetChildren(allChildren: false))).Filter(child => !ids.Contains(child.Id)).Strict()
            let existing = Conversions.Rows(kept.GetChildren(allChildren: false)).Map(static child => child.Name).ToHashSet(Table.Names)
            from distinct in IO.lift(() => Conversions.Unique(children, static child => child.Name, Table.Names))
            from available in IO.lift(() => Calls.Each(children, (child, index) => Fault.Unless(!existing.Contains(child.Name), RhinoReason.Taken, child.FullPath, index)))
            let moves = Seq(Step.Set(static (ObjectAttributes attributes) => attributes.LayerIndex, kept.Index))
            from moved in ObjectEdits.Attributes(
                doc,
                new ObjectTarget.Where(new ObjectTarget.On(sources), static found => found is { IsReference: false, IsInstanceDefinitionGeometry: false }),
                _ => moves,
                Some(ObjectModes.Ignored))
            from definitions in Definitions.Live(doc).Map(rows => rows.Filter(row => row is { IsReference: false, IsLinkedType: false }
                && Conversions.Rows(row.GetObjects()).Exists(part => indices.Contains(part.Attributes.LayerIndex))).Map(static row => row.Id).Strict()).Bracket()
            from parts in definitions.IterM(id => Definitions.EditMembers(doc, id, part => indices.Contains(part.Attributes.LayerIndex) ? moves : []))
            from clippers in ObjectEdits.Edit<ClippingPlaneSurface>(
                doc,
                new ObjectTarget.Where(ObjectTarget.All.InSpace(ActiveSpace.None, ObjectType.ClipPlane), static found => !found.IsReference),
                found => Optional(found as ClippingPlaneObject).Bind(plane => ClipParticipation.Of(plane.ClippingPlaneGeometry).Moved(indices, kept.Index))
                    .Map(ClippingPlanes.Participation).ToSeq(),
                Some(ObjectModes.Ignored))
            from dimensions in iff(Native.Available, Annotations.DimensionLayer(doc), IO.pure(Option<Guid>.None)).As()
            from dimensioned in when(dimensions.Exists(ids.Contains), Annotations.DimensionLayer(doc, Some(kept.Id))).As()
            from adopted in children.MapM(child => Table.Put(doc, child.Id, [Step.Set(static (Layer row) => row.ParentLayerId, kept.Id)]))
            let used = Table.InUse(doc)
            from emptied in merged.MapM(layer => Table.Find(doc, layer.Id))
            from staying in IO.lift(() => emptied.Filter(used).Map(static layer => layer.Id).Strict())
            from removed in emptied.Filter(layer => !staying.Exists(id => id == layer.Id)).IterM(layer => Table.Removed(doc, layer, Prune.Delete).Map(static _ => unit))
            select staying);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LayerSteps {
    public static Step<Layer> PlotColor(Option<Color> color)
        => Step.Write<Layer>(row => IO.lift(() => color.Match(
            Some: value => { row.PlotColor = value; },
            None: row.DeletePlotColor)));

    public static Step<Layer> Linetype(RhinoDoc doc, LinetypeRef linetype)
        => Step.Write<Layer>(row => linetype.Resolve(doc).Bind(index => IO.lift(() => { row.LinetypeIndex = index; })));

    public static Step<Layer> Material(RhinoDoc doc, Option<Guid> renderMaterialId) {
        return Step.Write<Layer>(row => renderMaterialId.Traverse(Indexed).As().Bind(index => IO.lift(() => { row.RenderMaterialIndex = Conversions.Unset(index); })));

        IO<int> Indexed(Guid id)
            => (from writable in IO.lift(() => Fault.Unless(
                    doc.UndoRecordingIsActive || !doc.UndoRecordingEnabled || toSeq(doc.Materials).Exists(held => !held.IsDeleted && held.RenderMaterialInstanceId == id), RhinoReason.Missing, id))
                from scratch in use(static () => new ObjectAttributes())
                from styled in AttributeSteps.Material(doc, id).Run(scratch)
                select styled.MaterialIndex).Bracket();
    }

    public static Step<Layer> SectionStyle(RhinoDoc doc, Option<ComponentRef<SectionStyle>> reference)
        => Step.Write<Layer>(row => reference.Traverse(address => SectionStyles.Table.Find(doc, address)).As().Bind(style => IO.lift(() => {
            row.RemoveCustomSectionStyle();
            row.SectionStyleIndex = style.Map(static held => held.Index).IfNone(RhinoMath.UnsetIntIndex);
        })));

    public static Step<Layer> CustomSectionStyle(SectionStyle style)
        => Step.Write<Layer>(row => IO.lift(() => {
            row.SectionStyleIndex = RhinoMath.UnsetIntIndex;
            row.SetCustomSectionStyle(style);
        }));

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

    public static Step<Layer> InViewport(Guid viewport, LayerViewportOverride style)
        => Step.Write<Layer>(row => IO.lift(() => Fault.Unless(viewport != Guid.Empty, RhinoReason.Invalid, viewport).Map(_ => {
            style.Apply(row, viewport);
            return unit;
        })));
}
