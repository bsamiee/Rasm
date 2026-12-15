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

    private static readonly Seq<(Func<Linetype> BuiltIn, LinetypeRef Reference)> s_builtIns =
        [(static () => Linetype.Continuous, new Continuous()), (static () => Linetype.ByLayer, new ByLayer()), (static () => Linetype.ByParent, new ByParent())];

    public static Option<LinetypeRef> FromHost(int index)
        => s_builtIns.Find(row => Indexed(row.BuiltIn) == index).Map(static row => row.Reference)
            || Conversions.Present(index).Map(static held => (LinetypeRef)new Row(new ComponentRef<Linetype>.ByIndex(held)));

    public IO<int> Resolve(RhinoDoc doc)
        => this switch {
            Continuous or ByLayer or ByParent => IO.lift(() => s_builtIns.Find(row => row.Reference == this).Map(static row => Indexed(row.BuiltIn)).ToFin(Fault.Of(RhinoReason.Missing, this))),
            Row { Address: var address } => address.Find(doc.Linetypes).Map(static found => found.Index),
        };

    private static int Indexed(Func<Linetype> builtIn) => map(builtIn(), static held => map(held.Index, index => fun(held.Dispose)().Return(index)));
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

    protected override Layer Copy(Layer live) => map(new Layer(), staged => fun(() => staged.CopyAttributesFrom(live))().Return(staged));

    protected override string FreeName(RhinoDoc doc) => doc.Layers.GetUnusedLayerName();

    protected override int Insert(RhinoDoc doc, Layer row) => doc.Layers.Add(row);

    protected override Option<Func<RhinoDoc, Layer, int>> Reference => Some<Func<RhinoDoc, Layer, int>>(static (doc, row) => doc.Layers.AddReferenceLayer(row));

    protected override bool Write(RhinoDoc doc, Layer row, int index) => doc.Layers.Modify(row, index, quiet: true);

    protected override Option<Func<RhinoDoc, Layer, bool>> Purge => Some<Func<RhinoDoc, Layer, bool>>(static (doc, row) => doc.Layers.Purge(row.Index, quiet: true));

    protected override Option<Func<RhinoDoc, int>> Unused => Some<Func<RhinoDoc, int>>(static doc => doc.Layers.PurgeUnused());

    protected override Option<Action<RhinoDoc, Seq<int>>> Sort => Some<Action<RhinoDoc, Seq<int>>>(static (doc, indices) => doc.Layers.Sort(indices));

    protected override Fin<Seq<string>> Arranged(Seq<string> keys)
        => Products.Each(toSeq((keys.Bind(Lineage) + keys).Distinct(StringComparer.OrdinalIgnoreCase)), static (key, index) =>
                Fault.Unless(ModelComponent.IsValidComponentName(Layer.GetLeafName(key)), RhinoReason.Unqualified, key, index).Map(_ => key))
            .Map(static names => names.Choose(Conversions.Present).ToLookup(Layer.GetParentName, StringComparer.OrdinalIgnoreCase))
            .Map(static children => toSeq(SuperEnumerable.TraverseDepthFirst("", parent => children[parent]).Skip(1)));

    private static Seq<string> Lineage(string key)
        => LanguageExt.List.unfold(key, static path => path.Length is 0 ? None : Some((path, Layer.GetParentName(path))))
            .Aggregate(Seq<string>(), static (parents, path) => path.Cons(parents));

    protected override Fin<Seq<Step<Layer>>> Placed(RhinoDoc doc, Option<Layer> live, string key)
        => map(Layer.GetLeafName(key), leaf =>
            from named in Fault.Unless(ModelComponent.IsValidComponentName(leaf), RhinoReason.Unqualified, leaf)
            from above in Conversions.Present(Layer.GetParentName(key)).Traverse(path => Found(doc, path)).As()
            from acyclic in Fault.Unless(!above.Exists(held => live.Exists(row => Holds(row, held))), RhinoReason.Invalid, key)
            select Seq(
                Step.Set<Layer, string>(static row => row.Name, static (row, name) => row.Name = name, leaf),
                Under(Conversions.Unset(above.Map(static held => held.Id)))));

    private static Step<Layer> Under(Guid parent) => Step.Set<Layer, Guid>(static row => row.ParentLayerId, static (row, id) => row.ParentLayerId = id, parent);

    private static bool Holds(Layer layer, Layer candidate) => layer.Id == candidate.Id || layer.IsParentOf(candidate);

    // --- [MERGE]

    public static IO<Unit> Merge(RhinoDoc doc, ComponentRef<Layer> source, ComponentRef<Layer> target)
        => (from merged in Table.Find(doc, source)
            from kept in Table.Find(doc, target)
            from acyclic in IO.lift(() => Fault.Unless(!Holds(merged, kept), RhinoReason.Invalid, (merged.FullPath, kept.FullPath)))
            from free in IO.lift(() => Fault.Unless(Table.CurrentIndex(doc) != merged.Index, RhinoReason.Declined, merged.FullPath))
            from moved in ObjectEdits.Attributes(
                doc,
                ObjectTarget.All.Every(ObjectType.AnyObject, merged.Index),
                _ => [Step.Set<ObjectAttributes, int>(static attributes => attributes.LayerIndex, static (attributes, index) => attributes.LayerIndex = index, kept.Index)],
                Some(ObjectModes.Ignored))
            from adopted in Conversions.Rows(merged.GetChildren(allChildren: false))
                .MapM(child => Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(child.Id)), [Under(kept.Id)]))
            from removed in Table.Remove(doc, new ComponentRef<Layer>.ById(merged.Id), Prune.Delete)
            select unit).OnMainThread;
}
