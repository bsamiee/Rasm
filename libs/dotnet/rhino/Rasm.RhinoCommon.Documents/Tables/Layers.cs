using System.Collections.Generic;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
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

    public sealed record Row(ComponentRef<Linetype> Address) : LinetypeRef;

    private static readonly Lazy<Seq<(int Index, LinetypeRef Reference)>> s_builtIns = new(static () => [
        BuiltIn(Linetype.Continuous, new Continuous()), BuiltIn(Linetype.ByLayer, new ByLayer()), BuiltIn(Linetype.ByParent, new ByParent()),
        BuiltIn(Linetype.Hidden), BuiltIn(Linetype.Dashed), BuiltIn(Linetype.DashDot), BuiltIn(Linetype.Center), BuiltIn(Linetype.Border), BuiltIn(Linetype.Dots),
    ]);

    public static Option<LinetypeRef> FromHost(int index)
        => index >= 0 ? Some<LinetypeRef>(new Row(new ComponentRef<Linetype>.ByIndex(index))) : s_builtIns.Value.Find(row => row.Index == index).Map(static row => row.Reference);

    public IO<int> Resolve(RhinoDoc doc)
        => IO.lift(() => s_builtIns.Value.Find(row => row.Reference == this)).Bind(found => found.Match(
            Some: static row => IO.pure(row.Index),
            None: () => this switch {
                Row { Address: ComponentRef<Linetype>.ByIndex { Index: < 0 } address } => IO.fail<int>(Fault.Of(RhinoReason.Missing, address)),
                Row row => row.Address.Find(doc.Linetypes).Map(static held => held.Index),
                Continuous or ByLayer or ByParent => IO.fail<int>(Fault.Of(RhinoReason.Missing, this)),
            })).OnMainThread;

    private static (int Index, LinetypeRef Reference) BuiltIn(Linetype pattern, LinetypeRef? reference = null) {
        using Linetype held = pattern;
        int index = held.Index;
        return (index, reference ?? new Row(new ComponentRef<Linetype>.ByIndex(index)));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Layers : CurrentTable<Layer> {

    // --- [ROWS]

    private Layers() { }

    public static Layers Table { get; } = new();

    public override IEqualityComparer<string> Names => StringComparer.OrdinalIgnoreCase;

    protected override RhinoDocCommonTable<Layer> Host(RhinoDoc doc) => doc.Layers;

    protected internal override Seq<Layer> Live(RhinoDoc doc) => toSeq(doc.Layers.GetSorted()).Map(index => doc.Layers[index]).Filter(static row => !row.IsDeleted).Strict();

    protected override string Key(Layer row) => row.FullPath;

    protected override Option<Guid> Parent(Layer row) => Conversions.Present(row.ParentLayerId);

    public override IO<Layer> Find(RhinoDoc doc, ComponentRef<Layer> address)
        => address switch {
            ComponentRef<Layer>.ByName { Name: var path } => IO.lift(() => Found(doc, path)).OnMainThread,
            ComponentRef<Layer>.ById or ComponentRef<Layer>.ByIndex => base.Find(doc, address),
        };

    private static Fin<Layer> Found(RhinoDoc doc, string path)
        => Conversions.Present(doc.Layers.FindByFullPath(path, RhinoMath.UnsetIntIndex)).Bind(index => Optional(doc.Layers.FindIndex(index))).ToFin(Fault.Of(RhinoReason.Missing, path));

    public static IO<Option<Seq<Guid>>> Selected(RhinoDoc doc)
        => IO.lift(() => Conversions.Present(doc.Layers.GetSelected(out List<int> indices), indices).Map(held => toSeq(held).Map(index => doc.Layers[index].Id).Strict())).OnMainThread;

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
        return Products.Each(paths, static (path, index) => Fault.Unless(ModelComponent.IsValidComponentName(Layer.GetLeafName(path)), RhinoReason.Unqualified, path, index).Map(_ => path))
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
        => (from merged in Table.Find(doc, source)
            from kept in Table.Find(doc, target)
            from acyclic in IO.lift(() => Fault.Unless(!Holds(merged, kept), RhinoReason.Invalid, (merged.FullPath, kept.FullPath)))
            from free in IO.lift(() => Fault.Unless(Table.CurrentIndex(doc) != merged.Index, RhinoReason.Declined, merged.FullPath))
            let children = Conversions.Rows(merged.GetChildren(allChildren: false))
            let existing = Conversions.Rows(kept.GetChildren(allChildren: false)).Map(static child => child.Name).ToHashSet(Table.Names)
            from available in IO.lift(Products.Each(children, (child, index) => Fault.Unless(!existing.Contains(child.Name), RhinoReason.Taken, child.FullPath, index)))
            from moved in ObjectEdits.Attributes(
                doc,
                ObjectTarget.All.Every(ObjectType.AnyObject, merged.Index),
                _ => [Step.Set<ObjectAttributes, int>(static attributes => attributes.LayerIndex, static (attributes, index) => attributes.LayerIndex = index, kept.Index)],
                Some(ObjectModes.Ignored))
            from adopted in children.MapM(child => Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(child.Id)), [Under(kept.Id)]))
            from removed in Table.Remove(doc, new ComponentRef<Layer>.ById(merged.Id), Prune.Delete)
            select unit).OnMainThread;
}
