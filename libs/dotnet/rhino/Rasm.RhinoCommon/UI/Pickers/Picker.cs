using System.Collections.Generic;
using System.Linq.Expressions;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.UI;
using Rhino.UI.Controls;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorSource(DisplayAndPrintColorSourceMode Source, Unicolour Color);

public sealed record ColorPair(ColorSource Display, ColorSource Print);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Picker {
    public static Field<TState, T> Of<TState, T>(
        Expression<Func<TState, T>> member, Func<Bound<T>, RhinoDoc, IO<T>> pick, Func<T, string>? named = null) where TState : notnull where T : notnull
        => Row.Of(member).Drawn(bound => new FileField<T>(bound) {
            Named = Optional(named),
            Pick = Some<Func<SKRect, IO<Option<T>>>>(_ => new DocumentSource.Modeless()
                .Use(doc => (StockDialog.Attended >> pick(bound, doc)).OnMainThread)
                .Map(static chosen => Some(chosen))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<T>.None))),
        });

    public static Field<TState, Picked<T>> InViewport<TState, T>(Expression<Func<TState, Picked<T>>> member, Func<RhinoDoc, IO<Picked<T>>> pick) where TState : notnull where T : notnull
        => Of(member, (_, doc) => IO.lift(() => Optional(EtoExtensions.WindowsFromDocument<Window>(doc).FirstOrDefault(static window => window.HasFocus)))
            .Bind(focused => focused.Match(
                Some: window => Calls.Captured<EventArgs, Picked<T>>(picked => window.PushPickButton((_, args) => picked(args)), _ => pick(doc)),
                None: () => pick(doc))), static picked => picked.Name);

    // --- [TABLES]

    public static Field<TState, Picked<ComponentRef<T>>> Table<TState, T>(Expression<Func<TState, Picked<ComponentRef<T>>>> member) where TState : notnull where T : ModelComponent
        => Of(member, Chosen<T>, static picked => picked.Name);

    private static IO<Picked<ComponentRef<T>>> Chosen<T>(Bound<Picked<ComponentRef<T>>> value, RhinoDoc doc) where T : ModelComponent
        => ManifestTable.GetModelComponentTypeFromGenericType<T>() switch {
            ModelComponentType.Layer =>
                from chosen in StockDialog.Layer(value.Name, doc, value.Value.Map(static picked => picked.Value switch {
                    Guid id => new ComponentRef<Layer>(id),
                    int index => new ComponentRef<Layer>(index),
                    string path => new ComponentRef<Layer>(path),
                }))
                from layer in chosen.Layer.Find(doc.Layers)
                select Named<T>(layer, layer.FullPath),
            ModelComponentType.LinePattern =>
                from chosen in StockDialog.Linetype(value.Name, doc, value.Value.Bind(static picked => picked.Value switch {
                    Guid id => Some<LinetypeRef>(new ComponentRef<Linetype>(id)),
                    int index => LinetypeRef.FromHost(index),
                    string name => LinetypeRef.FromName(name),
                }))
                from index in chosen.Resolve(doc)
                from row in Linetypes.Table.Find(doc, index)
                select Named<T>(row, row.Name),
            _ =>
                from rows in IO.lift(() => toSeq(doc.Manifest.OfType<T>()
                    .Where(static row => !row.IsDeleted && !row.IsSystemComponent)
                    .OrderBy(static row => row.Name, Comparer<string>.Create(LocalText.Order))
                    .Select(static row => new Picked<T>(row, row.Name))).Strict())
                from chosen in StockDialog.Choice(value.Name, rows, Some(doc), value.Value.Bind(picked => rows.Find(row => picked.Value switch {
                    Guid id => row.Value.Id == id,
                    int index => row.Value.Index == index,
                    string name => ComponentRef.Names<T>().Equals(row.Name, name),
                })))
                select Named<T>(chosen.Value, chosen.Name),
        };

    private static Picked<ComponentRef<T>> Named<T>(ModelComponent row, string name) where T : ModelComponent
        => new(row.Index < 0 ? new ComponentRef<T>(row.Index) : new ComponentRef<T>(row.Id), name);

    // --- [COLORS]

    public static Field<TState, Unicolour> NamedColor<TState>(Expression<Func<TState, Unicolour>> member) where TState : notnull
        => Of(member, static (value, doc) => StockDialog.Color(value.Name, Some(doc), value.Value, alpha: true, palette: NamedColorList.Default,
                preview: value.Value.IsSome ? color => value.Write(EditPhase.Preview, color) : null)
            .Ensuring(outcome => outcome.IsFail ? value.Value.Traverse(original => value.Write(EditPhase.Cancel, original)).As().Map(static _ => unit) : unitIO), static color => color.Hex);

    public static Field<TState, ColorPair> Colors<TState>(Expression<Func<TState, ColorPair>> member, TimeProvider clock) where TState : notnull
        => Of(member, (value, doc) => IO.lift(() => value.Value.ToFin(Fault.Of(RhinoReason.Missing, value.Name)))
                .Bind(held => StockDialog.Form(value.Name, held, clock, owner: Some(doc))),
            static pair => LocalText.Of("{0} / {1}", Item.Of(pair.Display.Source).Name, Item.Of(pair.Print.Source).Name).Local);
}
