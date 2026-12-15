using System.Collections.Generic;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.UI;
using Rasm.UI.Controls;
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

public sealed record Picked<T>(T Value, string Name) where T : notnull {
    public override string ToString() => Name;

    internal static View Drawn(Bound<Picked<T>> value, Func<RhinoDoc, IO<Picked<T>>> pick)
        => new FileField<Picked<T>>(value) {
            Named = Some<Func<Picked<T>, string>>(static picked => picked.Name),
            Pick = Some<Func<SKRect, IO<Option<Picked<T>>>>>(_ => new DocumentSource.Active().Use(pick).Map(static picked => Some(picked))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<Picked<T>>.None))),
        };
}

public sealed record TablePicker<T>(Bound<Picked<ComponentRef<T>>> Value) : View.Component where T : ModelComponent {
    public override View Drawn(Context context) => Picked<ComponentRef<T>>.Drawn(Value, Picking);

    private IO<Picked<ComponentRef<T>>> Picking(RhinoDoc doc)
        => (typeof(T) switch {
            var type when type == typeof(Layer) =>
                from answer in new LayerDialog(LocalText.Of(Value.Name), doc) { Initial = Start(doc).Map(static id => (ComponentRef<Layer>)new ComponentRef<Layer>.ById(id)).ToSeq() }.Ask(Some(doc))
                from chosen in answer.Asked
                from address in IO.lift(() => chosen.Layers.Head.ToFin(Errors.Cancelled))
                from layer in Layers.Table.Find(doc, address)
                select new Picked<Guid>(layer.Id, layer.Name),
            var type when type == typeof(Linetype) =>
                from answer in new LinetypeDialog(LocalText.Of(Value.Name), doc) {
                    Initial = Start(doc).Map(static id => (LinetypeRef)new LinetypeRef.Row(new ComponentRef<Linetype>.ById(id))),
                }.Ask(Some(doc))
                from chosen in answer.Asked
                from index in chosen.Resolve(doc)
                from linetype in IO.lift(() => Conversions.Required(doc.Linetypes.FindIndex(index), subject: chosen))
                select new Picked<Guid>(linetype.Id, linetype.Name),
            _ =>
                from rows in IO.lift(() => toSeq(toSeq(doc.Manifest.OfType<T>())
                    .Filter(static row => !row.IsDeleted && !row.IsSystemComponent)
                    .Map(static row => new Picked<Guid>(row.Id, row.Name))
                    .OrderBy(static row => row.Name, Comparer<string>.Create(LocalText.Order))))
                from answer in new ValueDialog<Picked<Guid>>(LocalText.Of(Value.Name)) {
                    Domain = new Domain<Picked<Guid>>.Offered(rows),
                    Initial = Start(doc).Bind(id => rows.Find(row => row.Value == id)),
                }.Ask(Some(doc))
                from chosen in answer.Asked
                select chosen,
        }).Map(static picked => new Picked<ComponentRef<T>>(new ComponentRef<T>.ById(picked.Value), picked.Name));

    private Option<Guid> Start(RhinoDoc doc)
        => Value.Value.Bind(picked => Optional(picked.Value switch {
            ComponentRef<T>.ById { Id: var id } => doc.Manifest.FindId<T>(id),
            ComponentRef<T>.ByIndex { Index: var index } => doc.Manifest.FindIndex<T>(index),
            ComponentRef<T>.ByName { Name: var name } => doc.Manifest.FindName<T>(name, Guid.Empty),
        })).Map(static row => row.Id);
}

public sealed record NamedColorPicker(Bound<Unicolour> Value) : View.Component {
    public override View Drawn(Context context)
        => new FileField<Unicolour>(Value) {
            Named = Some<Func<Unicolour, string>>(static colour => colour.Hex),
            Pick = Some<Func<SKRect, IO<Option<Unicolour>>>>(_ =>
                new DocumentSource.Active().Use(doc => new ValueDialog<Unicolour>(LocalText.Of(Value.Name)) {
                    Initial = Value.Value,
                    Palette = Some(NamedColorList.Default),
                    Preview = Some<Func<Unicolour, IO<Unit>>>(colour => Value.Write(EditPhase.Preview, colour)),
                }.Ask(Some(doc)))
                    .Bind(static answer => answer.Asked)
                    .Map(static colour => Some(colour))
                | @catch(static error => error.Is(Errors.Cancelled), _ => Value.Value.Traverse(original => Value.Write(EditPhase.Cancel, original)).As().Map(static _ => Option<Unicolour>.None))),
        };
}

public sealed record ColorSource(DisplayAndPrintColorSourceMode Source, Unicolour Color);

public sealed record ColorPair(ColorSource Display, ColorSource Print);

public sealed record ColorPairPicker(Bound<ColorPair> Value) : View.Component {
    public override View Drawn(Context context)
        => new FileField<ColorPair>(Value) {
            Named = Some<Func<ColorPair, string>>(static pair => LocalText.Of(
                "{0} / {1}", Item.Named(unit, pair.Display.Source).Name, Item.Named(unit, pair.Print.Source).Name).Local),
            Pick = Some<Func<SKRect, IO<Option<ColorPair>>>>(_ =>
                IO.lift(() => Value.Value.ToFin(Fault.Of(RhinoReason.Missing, Value.Key)))
                    .Bind(initial => new DocumentSource.Active().Use(doc => new StateDialog<ColorPair>(new Question<ColorPair>(Value.Name, initial, Group.Derived<ColorPair>())).Ask(Some(doc))))
                    .Bind(static answer => answer.Asked)
                    .Map(static pair => Some(pair))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure(Option<ColorPair>.None))),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TablePicker {
    public static Field<TState, Picked<ComponentRef<T>>> Of<TState, T>(Expression<Func<TState, Picked<ComponentRef<T>>>> member) where TState : notnull where T : ModelComponent
        => Row.Of(member) with { Control = new FieldForm<Picked<ComponentRef<T>>>.Drawn(static bound => new TablePicker<T>(bound)) };
}

public static class ItemPictures {
    extension(ItemPicture) {
        public static ItemPicture Linework(LinetypePreview lines, SKSize extent, Unicolour ink)
            => new ItemPicture.Live((lines, extent, ink), size => Stroked(size, extent, lines.Dashes + lines.CurveShapes + lines.TextSurfaceShapes, ink));

        public static ItemPicture Hatching(Seq<(Vector2 From, Vector2 To)> lines, SKSize extent, Unicolour ink)
            => new ItemPicture.Live((lines, extent, ink), size => Stroked(size, extent, lines.Map(static line => Seq(line.From, line.To)), ink));

        public static ItemPicture Solid(Unicolour ink) => new ItemPicture.Live(ink, size => Filled(size, ink));
    }

    private static IO<SKImage> Stroked(SKSizeI size, SKSize extent, Seq<Seq<Vector2>> polylines, Unicolour ink)
        => (from surface in use(() => SKSurface.Create(new SKImageInfo(size.Width, size.Height)))
            from paint in use(() => new SKPaint { ColorF = Inked(ink), IsAntialias = true, IsStroke = true })
            from path in use(static () => new SKPath())
            let target = SKRect.Create(size.Width, size.Height).AspectFit(extent)
            from traced in IO.lift(() => polylines.Iter(line => path.AddPoly([.. line.Map(static point => new SKPoint(point.X, point.Y))], close: false)))
            from placed in IO.lift(() => path.Transform(SKMatrix.CreateScaleTranslation(target.Width / extent.Width, target.Height / extent.Height, target.Left, target.Top)))
            from stroked in IO.lift(() => surface.Canvas.DrawPath(path, paint))
            select surface.Snapshot()).Bracket();

    private static IO<SKImage> Filled(SKSizeI size, Unicolour ink)
        => (from surface in use(() => SKSurface.Create(new SKImageInfo(size.Width, size.Height)))
            from cleared in IO.lift(() => surface.Canvas.Clear(Inked(ink)))
            select surface.Snapshot()).Bracket();

    private static SKColorF Inked(Unicolour ink) => new((float)ink.Rgb.R, (float)ink.Rgb.G, (float)ink.Rgb.B, (float)ink.Alpha.A);
}
