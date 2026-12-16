using System.Collections.Generic;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI;
using Rhino.UI.Controls;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TablePicker<T>(Bound<Picked<ComponentRef<T>>> Value, TimeProvider Clock) : View.Component where T : ModelComponent {
    public override View Drawn(Context context) => Picker.Drawn(Value, static picked => picked.Name, Choose);

    private IO<Picked<ComponentRef<T>>> Choose(RhinoDoc doc)
        => (typeof(T) switch {
            var type when type == typeof(Layer) => ChooseLayer(doc),
            var type when type == typeof(Linetype) => ChooseLinetype(doc),
            _ => Manifest(doc),
        }).Map(static picked => new Picked<ComponentRef<T>>(
            picked.Index < 0 ? new ComponentRef<T>.ByIndex(picked.Index) : new ComponentRef<T>.ById(picked.Id), picked.Name));

    private IO<(Guid Id, int Index, string Name)> ChooseLayer(RhinoDoc doc)
        => from answer in new LayerDialog(LocalText.Of(Value.Name), doc) {
            Initial = Value.Value.Bind(static picked => picked.Value is ComponentRef<Layer> address ? Some(address) : None).ToSeq(),
        }.Ask(Some(doc))
           from chosen in IO.lift(answer.ToFin(Errors.Cancelled))
           from address in IO.lift(() => chosen.Layers.Head.ToFin(Errors.Cancelled))
           from layer in Layers.Table.Find(doc, address)
           select (layer.Id, layer.Index, layer.FullPath);

    private IO<(Guid Id, int Index, string Name)> ChooseLinetype(RhinoDoc doc)
        => from answer in new LinetypeDialog(LocalText.Of(Value.Name), doc) {
            Initial = Value.Value.Bind(static picked => picked.Value switch {
                ComponentRef<Linetype>.ByIndex { Index: var index } => LinetypeRef.FromHost(index),
                ComponentRef<Linetype> address => Some<LinetypeRef>(new LinetypeRef.Row(address)),
                _ => None,
            }),
        }.Ask(Some(doc))
           from chosen in IO.lift(answer.ToFin(Errors.Cancelled))
           from index in chosen.Resolve(doc)
           from row in Linetypes.Table.Find(doc, new ComponentRef<Linetype>.ByIndex(index))
           select (row.Id, row.Index, row.Name);

    private IO<(Guid Id, int Index, string Name)> Manifest(RhinoDoc doc)
        => from rows in IO.lift(() => toSeq(doc.Manifest.OfType<T>()
               .Where(static row => !row.IsDeleted && !row.IsSystemComponent)
               .OrderBy(static row => row.Name, Comparer<string>.Create(LocalText.Order))
               .Select(static row => new Picked<(Guid Id, int Index)>((row.Id, row.Index), row.Name))).Strict())
           from answer in new ValueDialog<Picked<(Guid Id, int Index)>>(LocalText.Of(Value.Name), new ValueKind<Picked<(Guid Id, int Index)>>.Choice(rows)) {
               Clock = Clock,
               Initial = Value.Value.Bind(picked => picked.Value switch {
                   ComponentRef<T>.ById { Id: var id } => rows.Find(row => row.Value.Id == id),
                   ComponentRef<T>.ByIndex { Index: var index } => rows.Find(row => row.Value.Index == index),
                   ComponentRef<T>.ByName { Name: var name } => rows.Find(row => ComponentRef.Names<T>().Equals(row.Name, name)),
               }),
           }.Ask(Some(doc))
           from chosen in IO.lift(answer.ToFin(Errors.Cancelled))
           select (chosen.Value.Id, chosen.Value.Index, chosen.Name);
}

public sealed record NamedColorPicker(Bound<Unicolour> Value, TimeProvider Clock) : View.Component {
    public override View Drawn(Context context) => Picker.Drawn(Value, static color => color.Hex, Choose);

    private IO<Unicolour> Choose(RhinoDoc doc)
        => new ValueDialog<Unicolour>(LocalText.Of(Value.Name), ValueKind.Unicolour) {
            Clock = Clock,
            Initial = Value.Value,
            Palette = Some(NamedColorList.Default),
            Preview = Value.Value.Map<Func<Unicolour, IO<Unit>>>(_ => color => Value.Write(EditPhase.Preview, color)),
        }.Ask(Some(doc)).Bind(static answer => IO.lift(answer.ToFin(Errors.Cancelled)))
            | @catch(static _ => true, error => Value.Value.Traverse(original => Value.Write(EditPhase.Cancel, original)).As() >> IO.fail<Unicolour>(error));
}

public sealed record ColorSource(DisplayAndPrintColorSourceMode Source, Unicolour Color);

public sealed record ColorPair(ColorSource Display, ColorSource Print);

public sealed record ColorPairPicker(Bound<ColorPair> Value, TimeProvider Clock) : View.Component {
    public override View Drawn(Context context)
        => Picker.Drawn(Value, static pair => LocalText.Of(
            "{0} / {1}", Item.Named(unit, pair.Display.Source).Name, Item.Named(unit, pair.Print.Source).Name).Local, doc =>
            from initial in IO.lift(() => Value.Value.ToFin(Fault.Of(RhinoReason.Missing, Value.Key)))
            from answer in new StateDialog<ColorPair>(new Question<ColorPair>(Value.Name, initial, Rasm.UI.Interfaces.Group.Derived<ColorPair>()), Clock).Ask(Some(doc))
            from chosen in IO.lift(answer.ToFin(Errors.Cancelled))
            select chosen);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TablePicker {
    public static Field<TState, Picked<ComponentRef<T>>> Of<TState, T>(Expression<Func<TState, Picked<ComponentRef<T>>>> member, TimeProvider clock) where TState : notnull where T : ModelComponent
        => Row.Of(member) with { Control = new FieldForm<Picked<ComponentRef<T>>>.Drawn(bound => new TablePicker<T>(bound, clock)) };
}

public static class ItemPictures {
    extension(ItemPicture) {
        public static ItemPicture Strokes(Seq<Seq<Vector2>> lines, SKSize extent, Unicolour ink)
            => ItemPicture.Live.Of((lines, extent, ink), size => Picture(size, canvas => Stroke(canvas, size, extent, lines, ink)));

        public static ItemPicture Solid(Unicolour ink) => ItemPicture.Live.Of(ink, size => Picture(size, canvas => IO.lift(() => canvas.Clear(Inked(ink)))));
    }

    private static IO<SKImage> Picture(SKSizeI size, Func<SKCanvas, IO<Unit>> draw)
        => (from surface in use(Calls.Of(() => SKSurface.Create(new SKImageInfo(size.Width, size.Height))))
            from drawn in draw(surface.Canvas)
            select surface.Snapshot()).Bracket();

    private static IO<Unit> Stroke(SKCanvas canvas, SKSizeI size, SKSize extent, Seq<Seq<Vector2>> lines, Unicolour ink)
        => from valid in IO.lift(() => Fault.Unless(float.IsFinite(extent.Width) && float.IsFinite(extent.Height) && extent.Width > 0 && extent.Height > 0, RhinoReason.Mismatched, extent))
           from paint in use(() => new SKPaint { ColorF = Inked(ink), IsAntialias = true, IsStroke = true })
           from builder in use(static () => new SKPathBuilder())
           from built in IO.lift(() => lines.Iter(line => builder.AddPoly(line.Map(static point => new SKPoint(point.X, point.Y)).AsSpan(), close: false)))
           from path in use(() => builder.Detach())
           let target = SKRect.Create(size.Width, size.Height).AspectFit(extent)
           from placed in IO.lift(() => path.Transform(SKMatrix.CreateScaleTranslation(target.Width / extent.Width, target.Height / extent.Height, target.Left, target.Top)))
           from drawn in IO.lift(() => canvas.DrawPath(path, paint))
           select unit;

    private static SKColorF Inked(Unicolour ink) => new((float)ink.Rgb.R, (float)ink.Rgb.G, (float)ink.Rgb.B, (float)ink.Alpha.A);
}
