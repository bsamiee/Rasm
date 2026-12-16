using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI;
using Rhino.UI.Forms;

namespace Rasm.RhinoCommon.UI.StockDialogs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LayerAnswer(Seq<ComponentRef<Layer>> Layers, bool MadeCurrent);

public sealed record LayerDialog(LocalizeStringPair Title, RhinoDoc Document) : StockDialog<LayerAnswer>(Title) {
    public Seq<ComponentRef<Layer>> Initial { get; init; }
    public bool Several { get; init; }
    public bool OffersNewLayer { get; init; } = true;
    public Option<bool> SetsCurrent { get; init; }

    internal override IO<LayerAnswer> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => iff(Several,
            Initial.MapM(layer => Layers.Table.Find(Document, layer).Map(static found => found.Index)).Bind(indices => StockDialog.Answered(() => Conversions.Present(
                Dialogs.ShowSelectMultipleLayersDialog(indices, Title.Local, OffersNewLayer, out int[] layerIndices),
                new LayerAnswer(toSeq(layerIndices).Map(static index => (ComponentRef<Layer>)new ComponentRef<Layer>.ByIndex(index)).Strict(), MadeCurrent: false)))),
            from start in Initial.Head.Match(Some: layer => Layers.Table.Find(Document, layer).Map(static found => found.Index), None: () => IO.lift(() => Document.Layers.CurrentLayerIndex))
            from index in IO.lift(() => new StrongBox<int>(start))
            from current in IO.lift(() => new StrongBox<bool>(SetsCurrent.IfNone(noneValue: false)))
            from chosen in StockDialog.Answered(() => Conversions.Present(
                Dialogs.ShowSelectLayerDialog(ref index.Value, Title.Local, OffersNewLayer, SetsCurrent.IsSome, ref current.Value),
                new LayerAnswer([new ComponentRef<Layer>.ByIndex(index.Value)], current.Value)))
            select chosen).As();
}

public sealed record LayerMaterialDialog(LocalizeStringPair Title, RhinoDoc Document, Seq<ComponentRef<Layer>> Targets) : StockDialog<Unit>(Title) {
    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => Targets.MapM(layer => Layers.Table.Find(Document, layer).Map(static found => found.Index))
            .Bind(indices => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowLayerMaterialDialog(Document, indices), unit)));
}

public sealed record LinetypeDialog(LocalizeStringPair Title, RhinoDoc Document) : StockDialog<LinetypeRef>(Title) {
    public Option<LinetypeRef> Initial { get; init; }
    public Option<LocalizeStringPair> Message { get; init; }
    public bool OffersByLayer { get; init; } = true;

    internal override IO<LinetypeRef> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => Initial.Match(Some: linetype => linetype.Resolve(Document), None: () => IO.lift(() => Document.Linetypes.CurrentLinetypeIndex)).Bind(start => Message.Match(
            Some: message => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowLineTypes(Title.Local, message.Local, Document, Conversions.Unset(Optional(Document.Linetypes.FindIndex(start)).Map(static row => row.Id))))
                .Map(static id => (LinetypeRef)new LinetypeRef.Row(new ComponentRef<Linetype>.ById(id)))),
            None: () => IO.lift(() => new StrongBox<int>(start)).Bind(index =>
                StockDialog.Answered(() => Conversions.Present(Dialogs.ShowSelectLinetypeDialog(ref index.Value, OffersByLayer), index.Value).Bind(LinetypeRef.FromHost)))));
}

public sealed record PrintWidthDialog(LocalizeStringPair Title) : StockDialog<PlotWeight>(Title) {
    public Option<PlotWeight> Initial { get; init; }
    public Option<LocalizeStringPair> Message { get; init; }

    internal override IO<PlotWeight> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowPrintWidths(Title.Local, Conversions.Unset(Message.Map(static said => said.Local)), Initial.IfNone(PlotWeight.Default).ToHost()))
            .Map(PlotWeight.FromHost));
}

public sealed record PaletteDialog(LocalizeStringPair Title, ColorList Palette) : StockDialog<ColorListEntry>(Title) {
    public Option<Eto.Drawing.Color> Initial { get; init; }
    public bool Alpha { get; init; }

    internal override IO<ColorListEntry> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => use(() => new ColorListDialog { ColorList = Palette, Color = Initial.IfNone(Eto.Drawing.Colors.White), AllowAlpha = Alpha })
            .Bind(dialog => StockDialog.Answered(() => Conversions.Present(dialog.ShowDialog(StockDialog.Parent(owner)) is Eto.Forms.DialogResult.Ok, dialog.SelectedEntry).Bind(static entry => Optional(entry))))
            .Bracket();
}
