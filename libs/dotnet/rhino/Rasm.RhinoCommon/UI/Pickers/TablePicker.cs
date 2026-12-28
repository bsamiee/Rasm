using System.Collections.Generic;
using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Interfaces;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.UI;
using Rhino.UI.Controls;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TablePicker<T>(Bound<Picked<ComponentRef<T>>> Value) : View.Component where T : ModelComponent {
    public override View Drawn(Context context) => Picker.Drawn(Value, static picked => picked.Name, Choose);

    private IO<Picked<ComponentRef<T>>> Choose(RhinoDoc doc)
        => ManifestTable.GetModelComponentTypeFromGenericType<T>() switch {
            ModelComponentType.Layer =>
                from chosen in new LayerDialog(LocalText.Of(Value.Name), doc) {
                    Initial = Value.Value.Map(static picked => picked.Value switch {
                        Guid id => new ComponentRef<Layer>(id),
                        int index => new ComponentRef<Layer>(index),
                        string path => new ComponentRef<Layer>(path),
                    }).ToSeq(),
                }.Ask(Some(doc))
                from address in IO.lift(() => chosen.Layers.Head.ToFin(Errors.Cancelled))
                from layer in address.Find(doc.Layers)
                select Picked(layer, layer.FullPath),
            ModelComponentType.LinePattern =>
                from chosen in new LinetypeDialog(LocalText.Of(Value.Name), doc) {
                    Initial = Value.Value.Bind(static picked => picked.Value switch {
                        Guid id => Some<LinetypeRef>(new ComponentRef<Linetype>(id)),
                        int index => LinetypeRef.FromHost(index),
                        string name => LinetypeRef.FromName(name),
                    }),
                }.Ask(Some(doc))
                from index in chosen.Resolve(doc)
                from row in Linetypes.Table.Find(doc, index)
                select Picked(row, row.Name),
            _ =>
                from rows in IO.lift(() => toSeq(doc.Manifest.OfType<T>()
                    .Where(static row => !row.IsDeleted && !row.IsSystemComponent)
                    .OrderBy(static row => row.Name, Comparer<string>.Create(LocalText.Order))
                    .Select(static row => new Picked<T>(row, row.Name))).Strict())
                from chosen in new ValueDialog<Picked<T>>(LocalText.Of(Value.Name), new ValueKind<Picked<T>>.Choice(rows)) {
                    Initial = Value.Value.Bind(picked => rows.Find(row => picked.Value switch {
                        Guid id => row.Value.Id == id,
                        int index => row.Value.Index == index,
                        string name => ComponentRef.Names<T>().Equals(row.Name, name),
                    })),
                }.Ask(Some(doc))
                select Picked(chosen.Value, chosen.Name),
        };

    private static Picked<ComponentRef<T>> Picked(ModelComponent row, string name)
        => new(row.Index < 0 ? new ComponentRef<T>(row.Index) : new ComponentRef<T>(row.Id), name);
}

public sealed record NamedColorPicker(Bound<Unicolour> Value) : View.Component {
    public override View Drawn(Context context) => Picker.Drawn(Value, static color => color.Hex, Choose);

    private IO<Unicolour> Choose(RhinoDoc doc)
        => new ValueDialog<Unicolour>(LocalText.Of(Value.Name), ValueKind.Unicolour with { Palette = Some(NamedColorList.Default) }) {
            Initial = Value.Value,
            Preview = Value.Value.Map<Func<Unicolour, IO<Unit>>>(_ => color => Value.Write(EditPhase.Preview, color)),
        }.Ask(Some(doc)).Ensuring(outcome => outcome.IsFail ? Value.Value.Traverse(original => Value.Write(EditPhase.Cancel, original)).As().Map(unit) : unitIO);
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
