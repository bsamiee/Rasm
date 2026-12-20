using System.Collections.Generic;
using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Presentation;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI;
using Rhino.UI.Controls;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TablePicker<T>(Bound<Picked<ComponentRef<T>>> Value) : View.Component where T : ModelComponent {
    public override View Drawn(Context context) => Picker.Drawn(Value, static picked => picked.Name, Choose);

    private IO<Picked<ComponentRef<T>>> Choose(RhinoDoc doc)
        => (typeof(T) switch {
            var type when type == typeof(Layer) => ChooseLayer(doc),
            var type when type == typeof(Linetype) => ChooseLinetype(doc),
            _ => Manifest(doc),
        }).Map(static picked => new Picked<ComponentRef<T>>(
            picked.Index < 0 ? new ComponentRef<T>.ByIndex(picked.Index) : new ComponentRef<T>.ById(picked.Id), picked.Name));

    private IO<(Guid Id, int Index, string Name)> ChooseLayer(RhinoDoc doc)
        => from chosen in new LayerDialog(LocalText.Of(Value.Name), doc) {
            Initial = Value.Value.Bind(static picked => picked.Value is ComponentRef<Layer> address ? Some(address) : None).ToSeq(),
        }.Ask(Some(doc))
           from address in IO.lift(() => chosen.Layers.Head.ToFin(Errors.Cancelled))
           from layer in address.Find(doc.Layers)
           select (layer.Id, layer.Index, layer.FullPath);

    private IO<(Guid Id, int Index, string Name)> ChooseLinetype(RhinoDoc doc)
        => from chosen in new LinetypeDialog(LocalText.Of(Value.Name), doc) {
            Initial = Value.Value.Bind(static picked => picked.Value switch {
                ComponentRef<Linetype>.ByIndex { Index: var index } => LinetypeRef.FromHost(index),
                ComponentRef<Linetype> address => Some<LinetypeRef>(new LinetypeRef.Row(address)),
                _ => None,
            }),
        }.Ask(Some(doc))
           from index in chosen.Resolve(doc)
           from row in Linetypes.Table.Find(doc, new ComponentRef<Linetype>.ByIndex(index))
           select (row.Id, row.Index, row.Name);

    private IO<(Guid Id, int Index, string Name)> Manifest(RhinoDoc doc)
        => from rows in IO.lift(() => toSeq(doc.Manifest.OfType<T>()
               .Where(static row => !row.IsDeleted && !row.IsSystemComponent)
               .OrderBy(static row => row.Name, Comparer<string>.Create(LocalText.Order))
               .Select(static row => new Picked<(Guid Id, int Index)>((row.Id, row.Index), row.Name))).Strict())
           from chosen in new ValueDialog<Picked<(Guid Id, int Index)>>(LocalText.Of(Value.Name), new ValueKind<Picked<(Guid Id, int Index)>>.Choice(rows)) {
               Initial = Value.Value.Bind(picked => picked.Value switch {
                   ComponentRef<T>.ById { Id: var id } => rows.Find(row => row.Value.Id == id),
                   ComponentRef<T>.ByIndex { Index: var index } => rows.Find(row => row.Value.Index == index),
                   ComponentRef<T>.ByName { Name: var name } => rows.Find(row => ComponentRef.Names<T>().Equals(row.Name, name)),
               }),
           }.Ask(Some(doc))
           select (chosen.Value.Id, chosen.Value.Index, chosen.Name);
}

public sealed record NamedColorPicker(Bound<Unicolour> Value) : View.Component {
    public override View Drawn(Context context) => Picker.Drawn(Value, static color => color.Hex, Choose);

    private IO<Unicolour> Choose(RhinoDoc doc)
        => new ValueDialog<Unicolour>(LocalText.Of(Value.Name), ValueKind.Unicolour with { Palette = Some(NamedColorList.Default) }) {
            Initial = Value.Value,
            Preview = Value.Value.Map<Func<Unicolour, IO<Unit>>>(_ => color => Value.Write(EditPhase.Preview, color)),
        }.Ask(Some(doc))
            | @catch(static _ => true, error => Value.Value.Traverse(original => Value.Write(EditPhase.Cancel, original)).As() >> IO.fail<Unicolour>(error));
}

public sealed record ColorSource(DisplayAndPrintColorSourceMode Source, Unicolour Color);

public sealed record ColorPair(ColorSource Display, ColorSource Print);

public sealed record ColorPairPicker(Bound<ColorPair> Value, TimeProvider Clock) : View.Component {
    public override View Drawn(Context context)
        => Picker.Drawn(Value, static pair => LocalText.Of(
            "{0} / {1}", Item.Named(unit, pair.Display.Source).Name, Item.Named(unit, pair.Print.Source).Name).Local, doc =>
            new ValueDialog<ColorPair>(LocalText.Of(Value.Name), new ValueKind<ColorPair>.State(Clock)) { Initial = Value.Value }.Ask(Some(doc)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TablePicker {
    public static Field<TState, Picked<ComponentRef<T>>> Of<TState, T>(Expression<Func<TState, Picked<ComponentRef<T>>>> member) where TState : notnull where T : ModelComponent
        => Row.Of(member) with { Control = new FieldForm<Picked<ComponentRef<T>>>.Drawn(static bound => new TablePicker<T>(bound)) };
}
