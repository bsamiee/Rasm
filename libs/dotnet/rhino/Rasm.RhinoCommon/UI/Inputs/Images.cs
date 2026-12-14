using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Annotation.Styles;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rhino.Resources;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Thumbnail {
    internal void Paint(Graphics graphics, RectangleF bounds, Color color)
        => Switch(
            (Graphics: graphics, Bounds: bounds, Color: color),
            raster: static (at, raster) => at.Graphics.DrawImage(raster.Pixels, Fitted(raster.Pixels.Size, at.Bounds)),
            linework: static (at, linework) => Plotted(at.Graphics, at.Bounds, at.Color, linework.Extent,
                closed: linework.Lines.Dashes + linework.Lines.TextSurfaceShapes,
                open: linework.Lines.CurveShapes),
            hatching: static (at, hatching) => Plotted(at.Graphics, at.Bounds, at.Color, hatching.Extent,
                closed: [],
                open: hatching.Lines.Map(static line => Seq(line.From, line.To))),
            solid: static (at, _) => at.Graphics.FillRectangle(at.Color, at.Bounds));

    internal IO<Unit> Release => IO.lift(() => Switch(
        raster: static raster => raster.Pixels.Dispose(),
        linework: static _ => { },
        hatching: static _ => { },
        solid: static _ => { }));

    // Scales about the center by the tighter axis, and content no axis bounds keeps its own size.
    internal static RectangleF Fitted(SizeF content, RectangleF bounds)
        => float.Min(bounds.Width / content.Width, bounds.Height / content.Height) switch {
            var scale when float.IsFinite(scale) => content * scale,
            _ => content,
        } switch { var size => new RectangleF(bounds.Center - (size / 2f), size) };

    private static void Plotted(Graphics graphics, RectangleF bounds, Color color, SizeF extent, Seq<Seq<Vector2>> closed, Seq<Seq<Vector2>> open) {
        RectangleF frame = Fitted(extent, bounds);
        float scale = float.Max(frame.Width, frame.Height) / float.Max(float.Max(extent.Width, extent.Height), float.Epsilon);
        Func<Seq<Vector2>, IEnumerable<PointF>> placed = points => points.Map(point => new PointF(frame.X + (point.X * scale), frame.Bottom - (point.Y * scale)));
        using Pen pen = new(color);
        closed.Filter(static points => points.Count > 1).Iter(points => graphics.DrawPolygon(pen, [.. placed(points)]));
        open.Filter(static points => points.Count > 1).Iter(points => graphics.DrawLines(pen, placed(points)));
    }

    public sealed record Raster(Bitmap Pixels) : Thumbnail;

    public sealed record Linework(LinetypePreview Lines, SizeF Extent) : Thumbnail;

    public sealed record Hatching(Seq<(Vector2 From, Vector2 To)> Lines, SizeF Extent) : Thumbnail;

    public sealed record Solid : Thumbnail;
}

[SmartEnum]
internal sealed partial class ImageZoom {
    public static readonly ImageZoom Fit = new(new CommandAppearance("image-fit", "Fit") { Icon = Some(new IconResource(Assets.Rhino.Assembly, ResourceIds.Svg_ZoomExtentsSvg)) }, Keys.D0,
        static (image, viewport) => Size.Round(Thumbnail.Fitted(image, new RectangleF(viewport)).Size));

    public static readonly ImageZoom ActualSize = new(new CommandAppearance("image-actual", "Actual Size") { Icon = Some(new IconResource(Assets.Rhino.Assembly, ResourceIds.Svg_Zoom1To1SvgSvg_Zoom1To1Svg)) }, Keys.D1,
        static (image, _) => image);

    public CommandAppearance Appearance { get; }
    public Keys Key { get; }

    [UseDelegateFromConstructor]
    internal partial Size Sized(Size image, Size viewport);
}

public sealed record ImageRow(ReadoutSource<Loading<Bitmap>> Image) : IRow<ImageRow> {
    public RowShape Shape { get; init; } = RowShape.Filled;

    static IO<RowCells> IRow<ImageRow>.Realize(IO<ImageRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from held in atomIO((Image: (Loading<Bitmap>)new Loading<Bitmap>.Pending(None), Zoom: ImageZoom.Fit))
           from readout in use(static () => new Label { TextAlignment = TextAlignment.Right, VerticalAlignment = VerticalAlignment.Center })
           from scroll in Containers.Frame(static () => new Scrollable { Border = BorderType.None, ExpandContentWidth = false, ExpandContentHeight = false })
           from view in first.Image.Live(
               use(static () => new ImageView()),
               (made, content) => held.SwapIO(state => state with { Image = content }).Bind(_ => Shown(made, scroll, readout, held)), scope)
           let shown = Shown(view, scroll, readout, held)
           let groups = Seq(toSeq(ImageZoom.Items).Map(zoom => Zoomed(held, shown, zoom)))
           from strip in CommandControl.Strip(groups, IconSlot.PanelButton, scope)
           from keyed in CommandRows.Keyed(groups, scope)
           from keys in Subscriptions.Inline<KeyEventArgs>(h => scroll.KeyDown += h, h => scroll.KeyDown -= h).Attach(args => CommandRows.Pressed(keyed, args))
           from sized in Subscriptions.On<EventArgs>(h => scroll.SizeChanged += h, h => scroll.SizeChanged -= h).Attach(_ => shown)
           from placed in IO.lift(() => { scroll.Content = view; })
           from heading in RowTable.Lined([new TableCell(strip.Control), new TableCell { ScaleWidth = true }, new TableCell(readout)])
           from body in Containers.Frame(() => new StackLayout(new StackLayoutItem(heading), new StackLayoutItem(scroll, expand: true)) {
               Spacing = RhinoLayout.StackedSpacing(Orientation.Vertical, RhinoLayout.SpacingType.Table),
               HorizontalContentAlignment = HorizontalAlignment.Stretch,
           })
           select new RowCells(body, shown.Bind(_ => strip.Refresh)) { Menu = groups };

    private static IO<Unit> Shown(ImageView view, Scrollable scroll, Label readout, Atom<(Loading<Bitmap> Image, ImageZoom Zoom)> held)
        => from state in held.ValueIO
           from drawn in IO.lift(() => state.Image.Held.Match(
               Some: image => {
                   (view.Image, view.Size) = (image, state.Zoom.Sized(image.Size, scroll.ClientSize));
                   readout.Text = LocalText.Of("{0:P0}", (double)view.Width / image.Width).Local;
               },
               None: () => (view.Image, readout.Text) = (null, "")))
           select unit;

    private static Command<Invoke> Zoomed(Atom<(Loading<Bitmap> Image, ImageZoom Zoom)> held, IO<Unit> shown, ImageZoom zoom)
        => new Command<Invoke>.Run(
            zoom.Appearance,
            new Invoke.Effect(_ => held.SwapIO(state => state with { Zoom = zoom }).Bind(_ => shown)) { Shortcut = Some(Application.Instance.CommonModifier | zoom.Key) }) {
            Enabled = new RowRule(_ => held.ValueIO.Map(static state => state.Image.Held.IsSome)),
            Marked = new RowRule(_ => held.ValueIO.Map(state => state.Zoom == zoom)),
        };
}

public sealed record TileRow(ReadoutSource<Loading<Bitmap>> Image, Func<RowScope, IO<Option<string>>> File) : IRow<TileRow> {
    public RowShape Shape { get; init; } = RowShape.Block;

    static IO<RowCells> IRow<TileRow>.Realize(IO<TileRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from view in first.Image.Live(
               use(static () => new ImageView()),
               static (made, content) => IO.lift(() => { made.Image = content.Held.ValueUnsafe(); }), scope)
           from pressed in atomIO(false)
           from armed in ViewOps.Handled<MouseEventArgs>(h => view.MouseDown += h, h => view.MouseDown -= h, args => pressed.Swap(_ => args.Buttons is MouseButtons.Primary))
           from dragged in ViewOps.Admitted<MouseEventArgs>(h => view.MouseMove += h, h => view.MouseMove -= h, args => args.Buttons is MouseButtons.Primary && view.Image is not null && pressed.Value).Attach(_ =>
               from started in pressed.SwapIO(static _ => false)
               from current in latest
               from path in current.File(scope)
               from sent in path.Traverse(held => DataTransfer.Drag(view, [held], Optional(view.Image))).As()
               select unit)
           select new RowCells(view, IO.pure(unit));
}

public sealed record PreviewRow(Thumbnail Thumbnail, Size Extent) : IRow<PreviewRow> {
    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<PreviewRow>.Realize(IO<PreviewRow> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from view in Surfaces.Of(first.Thumbnail, static (graphics, bounds, thumbnail, zone) => thumbnail.Paint(graphics, bounds, zone.Text.Enabled))
           from released in use(IO.pure(view), static held => held.State.Release)
           select new RowCells(view,
               from current in latest
               let prior = view.State
               from shown in view.Show(current.Thumbnail)
               from dropped in unless(ReferenceEquals(prior, current.Thumbnail), prior.Release).As()
               from sized in unless(view.Size == current.Extent, IO.lift(() => { view.Size = current.Extent; })).As()
               select unit);
}

public sealed record ViewportRow(Option<Guid> Mode, Option<CameraPose> Pose) : IRow<ViewportRow> {
    public RowShape Shape { get; init; } = RowShape.Filled;

    static IO<RowCells> IRow<ViewportRow>.Realize(IO<ViewportRow> latest, LocalizeStringPair label, RowScope scope)
        => from control in use(() => new ViewportControl(label.Local))
           select new RowCells(control,
               from current in latest
               from moded in current.Mode.Traverse(id => DisplayModes.With(id, display => IO.lift(() => { control.Viewport.DisplayMode = display; }))).As()
               from posed in current.Pose.Traverse(held => IO.lift(() => Cameras.Write(control.Viewport, held))).As()
               from refreshed in IO.lift(control.Refresh)
               select unit);
}
