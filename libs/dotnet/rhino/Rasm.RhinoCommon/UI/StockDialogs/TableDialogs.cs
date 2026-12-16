using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI;
using Rhino.UI.Forms;

namespace Rasm.RhinoCommon.UI.StockDialogs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LayerDialog(LocalizeStringPair Title, RhinoDoc Document) : StockDialog<(Seq<ComponentRef<Layer>> Layers, bool MadeCurrent)>(Title) {
    public Seq<ComponentRef<Layer>> Initial { get; init; }
    public bool Several { get; init; }
    public bool OffersNewLayer { get; init; } = true;
    public Option<bool> SetsCurrent { get; init; }

    internal override IO<(Seq<ComponentRef<Layer>> Layers, bool MadeCurrent)> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => Several ? Multiple() : Single();

    private IO<(Seq<ComponentRef<Layer>> Layers, bool MadeCurrent)> Multiple()
        => from indices in Initial.MapM(layer => Layers.Table.Find(Document, layer).Map(static found => found.Index))
           from picked in StockDialog.Answered(() => Dialogs.ShowSelectMultipleLayersDialog(indices, Title.Local, OffersNewLayer, out int[] selected)
               ? Some((toSeq(selected).Map<ComponentRef<Layer>>(static index => new ComponentRef<Layer>.ByIndex(index)).Strict(), false))
               : None)
           select picked;

    private IO<(Seq<ComponentRef<Layer>> Layers, bool MadeCurrent)> Single()
        => from start in Initial.Head.Match(
               Some: layer => Layers.Table.Find(Document, layer).Map(static found => found.Index),
               None: () => IO.lift(() => Document.Layers.CurrentLayerIndex))
           from picked in StockDialog.Answered(() => {
               int index = start;
               bool current = SetsCurrent.IfNone(noneValue: false);
               return Dialogs.ShowSelectLayerDialog(ref index, Title.Local, OffersNewLayer, SetsCurrent.IsSome, ref current)
                   ? Some((Seq<ComponentRef<Layer>>(new ComponentRef<Layer>.ByIndex(index)), current))
                   : None;
           })
           select picked;
}

public sealed record LayerMaterialDialog(LocalizeStringPair Title, RhinoDoc Document, Seq<ComponentRef<Layer>> Targets) : StockDialog<Unit>(Title) {
    internal override IO<Unit> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => from indices in Targets.MapM(layer => Layers.Table.Find(Document, layer).Map(static found => found.Index))
           from changed in StockDialog.Answered(() => Conversions.Present(Dialogs.ShowLayerMaterialDialog(Document, indices), unit))
           select unit;
}

public sealed record LinetypeDialog(LocalizeStringPair Title, RhinoDoc Document) : StockDialog<LinetypeRef>(Title) {
    public Option<LinetypeRef> Initial { get; init; }
    public Option<LocalizeStringPair> Message { get; init; }
    public bool OffersByLayer { get; init; } = true;

    internal override IO<LinetypeRef> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => from start in Initial.Match(Some: linetype => linetype.Resolve(Document), None: () => IO.lift(() => Document.Linetypes.CurrentLinetypeIndex))
           from picked in Message.Match(Some: message => Listed(message.Local, start), None: () => Selected(start))
           select picked;

    private IO<LinetypeRef> Listed(string message, int start)
        => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowLineTypes(
            Title.Local, message, Document, Conversions.Unset(Optional(Document.Linetypes.FindIndex(start)).Map(static row => row.Id)))))
            .Map(static LinetypeRef (id) => new LinetypeRef.Row(new ComponentRef<Linetype>.ById(id)));

    private IO<LinetypeRef> Selected(int start)
        => StockDialog.Answered(() => {
            int index = start;
            return Dialogs.ShowSelectLinetypeDialog(ref index, OffersByLayer) ? LinetypeRef.FromHost(index) : None;
        });
}

public sealed record PrintWidthDialog(LocalizeStringPair Title) : StockDialog<PlotWeight>(Title) {
    public Option<PlotWeight> Initial { get; init; }
    public Option<LocalizeStringPair> Message { get; init; }

    internal override IO<PlotWeight> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => StockDialog.Answered(() => Conversions.Present(Dialogs.ShowPrintWidths(
            Title.Local, Conversions.Unset(Message.Map(static said => said.Local)), Initial.IfNone(PlotWeight.Default).ToHost())).Map(PlotWeight.FromHost));
}

public sealed record PaletteDialog(LocalizeStringPair Title, ColorList Palette) : StockDialog<ColorListEntry>(Title) {
    public Option<Eto.Drawing.Color> Initial { get; init; }
    public bool Alpha { get; init; }

    internal override IO<ColorListEntry> Shown(Option<RhinoDoc> owner, Option<Eto.Forms.CheckBox> box)
        => (from dialog in use(() => new ColorListDialog { ColorList = Palette, Color = Initial.IfNone(Eto.Drawing.Colors.White), AllowAlpha = Alpha })
            from chosen in StockDialog.Answered(() => dialog.ShowDialog(StockDialog.Parent(owner)) is Eto.Forms.DialogResult.Ok ? Optional(dialog.SelectedEntry) : None)
            select chosen).Bracket();
}
