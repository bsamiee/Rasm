using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LayerViewportOverride(
    Option<Color> Color = default,
    Option<Color> PlotColor = default,
    Option<PlotWeight> PlotWeight = default,
    Option<bool> Visible = default,
    Option<bool> PersistentVisibility = default,
    Option<bool> VisibleInNewDetails = default) {
    public static LayerViewportOverride Of(Layer layer, Guid viewport, bool includeNewDetails = true) {
        nint source = Native.ConstPointer(layer);
        LayerViewportOverride settings = new(
            Read(Layer.PerViewportSettings.Color, layer.PerViewportColor).Bind(Conversions.Present),
            Read(Layer.PerViewportSettings.PlotColor, layer.PerViewportPlotColor).Bind(Conversions.Present),
            Read(Layer.PerViewportSettings.PlotWeight, layer.PerViewportPlotWeight).Map(Tables.PlotWeight.FromHost),
            Read(Layer.PerViewportSettings.Visible, layer.PerViewportIsVisible),
            Read(Layer.PerViewportSettings.PersistentVisibility, layer.PerViewportPersistentVisibility),
            includeNewDetails ? Some(layer.PerViewportIsVisibleInNewDetails) : None);
        GC.KeepAlive(layer);
        return settings;

        Option<T> Read<T>(Layer.PerViewportSettings field, Func<Guid, T> value)
            => UnsafeNativeMethods.ON_Layer_HasPerViewportSettings(source, viewport, (uint)field) ? Some(value(viewport)) : None;
    }

    internal void Apply(Layer staged, Guid viewport, bool replace) {
        if (replace) staged.DeletePerViewportSettings(viewport);
        Color.Iter(color => staged.SetPerViewportColor(viewport, color));
        PlotColor.Iter(color => staged.SetPerViewportPlotColor(viewport, color));
        PlotWeight.Iter(weight => staged.SetPerViewportPlotWeight(viewport, weight.ToHost()));
        Visible.Iter(visible => staged.SetPerViewportVisible(viewport, visible));
        PersistentVisibility.Iter(visible => staged.SetPerViewportPersistentVisibility(viewport, visible));
        VisibleInNewDetails.Iter(visible => staged.PerViewportIsVisibleInNewDetails = visible);
    }
}

public sealed class Layers : CurrentTable<Layer> {
    public static Layers Table { get; } = new();

    private Layers() : base(
        new(static doc => doc.Layers, Copying(static (row, source) => row.CopyAttributesFrom(source)), static doc => doc.Layers.GetUnusedLayerName(),
            static (doc, row) => doc.Layers.Add(row), static (doc, row, index) => doc.Layers.Modify(row, index, quiet: true),
            Reference: Some(static (RhinoDoc doc, Layer row) => doc.Layers.AddReferenceLayer(row)),
            Restore: Some(static (RhinoDoc doc, int index) => doc.Layers.Undelete(index)),
            Purge: Some(static (RhinoDoc doc, Layer row) => doc.Layers.Purge(row.Index, quiet: true))),
        static doc => doc.Layers.CurrentLayerIndex, static (doc, index) => doc.Layers.SetCurrentLayerIndex(index, quiet: true)) { }

    // --- [ROWS]

    public override IEqualityComparer<string> Names => StringComparer.OrdinalIgnoreCase;

    protected internal override Seq<Layer> Live(RhinoDoc doc) => toSeq(doc.Layers.GetSorted()).Map(index => doc.Layers[index]).Filter(static row => !row.IsDeleted).Strict();
    protected override string Key(Layer row) => row.FullPath;
    protected override (Option<string> Above, string Name) Place(string key) => (Conversions.Present(Layer.GetParentName(key)), Layer.GetLeafName(key));
    protected override Option<Guid> Parent(Layer row) => Conversions.Present(row.ParentLayerId);
    protected override Seq<Step<Layer>> At(Guid parent, string name) => base.At(parent, name).Add(Step.Set(static (Layer row) => row.ParentLayerId, parent));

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

    protected override IO<Unit> Opened(RhinoDoc doc, Layer row)
        => Lineage(row).Rev().IterM(layer => Put(doc, layer.Id, [
            Step.Set(static (Layer held) => held.IsVisible, value: true),
            Step.Set(static (Layer held) => held.IsLocked, value: false),
        ]).Map(unit));

    // --- [WRITES]

    protected override Option<Func<RhinoDoc, Seq<int>, Fin<Unit>>> Sort => Some<Func<RhinoDoc, Seq<int>, Fin<Unit>>>(static (doc, indices) => {
        doc.Layers.Sort(indices);
        return unit;
    });

    protected override Layer Fresh() => Layer.GetDefaultLayerProperties();

    // --- [CONTENT]

    private static unsafe Fin<uint> Viewports(Layer source, Layer? destination = null)
        => Native.Value<uint>(source.Id, crc => NativeMethods.rhino_layer_viewports_set((ON_Layer*)Native.ConstPointer(source),
            destination is null ? null : (ON_Layer*)Native.NonConstPointer(destination), crc), source, destination);

    private static Fin<T> Isolated<T>(Layer source, Func<Option<Layer>, Fin<T>> take) {
        if (!source.HasPerViewportSettings(Guid.Empty)) return take(None);
        using Layer copy = new();
        using Layer isolated = new();
        isolated.ClearId();
        UserData.Copy(source, copy);
        while (UnsafeNativeMethods.ON_Object_FirstUserData(Native.NonConstPointer(copy)) is var item && item != nint.Zero) {
            if (!UnsafeNativeMethods.ON_Object_AttachUserData(Native.NonConstPointer(isolated), item, detachIfNeeded: true)) {
                if (UnsafeNativeMethods.ON_Object_FirstUserData(Native.NonConstPointer(copy)) != item) UnsafeNativeMethods.ON_Object_Delete(item);
                return Fault.Of(RhinoReason.Declined, source.Id);
            }

            if (isolated.HasPerViewportSettings(Guid.Empty)) return take(Some(isolated));
            isolated.UserData.Purge();
        }

        return Fault.Of(RhinoReason.Missing, source.Id);
    }

    protected override Seq<(Func<Layer, object?> Read, Func<Layer, Step<Layer>> Take)> Contents => [
        (static row => row.GetPersistentLocking(),
            static prior => Step.Write<Layer>(row => IO.lift(() => row.SetPersistentLocking(prior.GetPersistentLocking())))),
        Nested(static row => row.GetCustomSectionStyle(), static (row, style) => row.SetCustomSectionStyle(style)),
        (static row => Native.Available ? Viewports(row).ThrowIfFail()
            : Isolated(row, static held => held.Traverse(static layer => RhinoArchive.Serialized(layer, new SerializationOptions { WriteUserData = true })).As()).ThrowIfFail(),
            static prior => Step.Write<Layer>(row => IO.lift(() => Native.Available
                ? Viewports(prior, row).Map(static _ => unit)
                : Isolated(prior, held => {
                    row.DeletePerViewportSettings(Guid.Empty);
                    held.Iter(layer => UserData.Copy(layer, row));
                    return Fault.Unless(row.HasPerViewportSettings(Guid.Empty) == held.IsSome, RhinoReason.Declined, row.Id);
                })))),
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
            above.Match(
                Some: _ => {
                    staged.SetPersistentVisibility(visible);
                    staged.SetPersistentLocking(locked);
                },
                None: () => {
                    staged.UnsetPersistentVisibility();
                    staged.UnsetPersistentLocking();
                });
        });

    // --- [MIGRATION]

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
            from clippers in ObjectEdits.Edit(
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

    public static Step<Layer> Material(RhinoDoc doc, Option<Guid> renderMaterialId)
        => Step.Write<Layer>(row => renderMaterialId.Traverse(id => IO.lift(() => doc.UndoRecordingIsActive || !doc.UndoRecordingEnabled)
            .Bind(create => Contents.MaterialIndex(doc, id, create))).As()
            .Bind(index => IO.lift(() => { row.RenderMaterialIndex = Conversions.Unset(index); })).OnMainThread);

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

    public static Step<Layer> InViewport(Guid viewport, LayerViewportOverride style, bool replace = false)
        => Step.Write<Layer>(row => IO.lift(() => Fault.Unless(viewport != Guid.Empty, RhinoReason.Invalid, viewport).Map(_ => {
            style.Apply(row, viewport, replace);
            return unit;
        })));
}
