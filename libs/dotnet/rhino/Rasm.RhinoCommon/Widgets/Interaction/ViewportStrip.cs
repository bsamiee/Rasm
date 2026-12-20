using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using Rhino.Display;

namespace Rasm.RhinoCommon.Widgets.Interaction;

public sealed record StripRow(double Height, double Gap, Seq<StripTile> Tiles) {
    public Option<WidgetStyle> Divider { get; init; }
    public bool Uniform { get; init; }

    public double Width => Sized().Sum(static cell => cell.Width) + Gap * int.Max(0, Tiles.Count - 1);

    internal Seq<(StripTile Tile, double Width)> Sized() {
        double widest = Uniform ? Tiles.Map(static tile => tile.Width).Max(0d) : 0d;
        return Tiles.Map(tile => (tile, Uniform ? widest : tile.Width));
    }

    public static StripRow Illustrated(double room, Vector2d inset, double gap, double lineHeight, Seq<(StripTile Tile, StripArtwork Artwork)> items) {
        double text = items.Map(static item => item.Tile.Width).Max(0d);
        double artWidth = items.Map(static item => item.Artwork.Size.X).Max(0d);
        double artHeight = items.Map(static item => item.Artwork.Size.Y).Max(0d);
        double inlineRoom = room - 2d * inset.X - gap - text;
        double inlineWidth = double.Min(inlineRoom, artWidth);
        double height = double.Max(lineHeight, artHeight) + 2d * inset.Y;
        double stacked = 2d * inset.X + double.Max(text, artWidth);
        double inline = 2d * inset.X + text + gap + inlineWidth;
        bool vertical = inlineRoom <= 0d || Depth(stacked, height + lineHeight) < Depth(inline, height);
        return new(vertical ? height + lineHeight : height, gap, items.Map(item => item.Tile with {
            Width = vertical ? stacked : inline,
            Artwork = Some(item.Artwork with {
                Axis = vertical ? PhysicalAxis.Vertical : PhysicalAxis.Horizontal,
                Gap = gap,
                Inset = inset,
                Size = vertical ? item.Artwork.Size : new Vector2d(double.Min(inlineWidth, item.Artwork.Size.X), item.Artwork.Size.Y),
            }),
        }).Strict());

        double Depth(double width, double tall) => (tall + gap) * double.Ceiling(items.Count / double.Max(1d, double.Floor((room + gap) / (width + gap)))) - gap;
    }
}

public sealed record StripTile(double Width, Readout Label) {
    public PartInput Input { get; init; } = new PartInput.Passive();
    public Option<Readout> Help { get; init; }
    public Option<Readout> Caption { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public Option<Key> Key { get; init; }
    public Func<Scalar, Widget> Preview { get; init; } = static _ => Widget.Empty;
    public Option<StripArtwork> Artwork { get; init; }
    public Option<double> UnderlineInset { get; init; }
    public Option<WidgetPaint> Highlight { get; init; }
}

public sealed record StripArtwork(PhysicalAxis Axis, Vector2d Size, Vector2d Inset, double Gap, Func<Vector2d, Vector2d, Seq<Primitive>> Draw) {
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;

    internal (Vector2d Label, Seq<Primitive> Art) Placed(Vector2d center, Vector2d room) {
        Vector2d inner = new(double.Max(0d, room.X - 2d * Inset.X), double.Max(0d, room.Y - 2d * Inset.Y));
        Vector2d size = new(double.Min(Size.X, inner.X), double.Min(Size.Y, inner.Y));
        return Axis == PhysicalAxis.Horizontal
            ? (center + new Vector2d((size.X + Gap) / 2d, 0d), Draw(center - new Vector2d((inner.X - size.X) / 2d, 0d), size))
            : (center - new Vector2d(0d, (size.Y + Gap) / 2d), Draw(center + new Vector2d(0d, (inner.Y - size.Y) / 2d), size));
    }
}

public static class ViewportStrip {
    // --- [STRIPS]

    public static Fin<Widget> Draw(RhinoViewport viewport, SolvedTheme theme, Point3d at, (Readout Text, WidgetStyle Style) caption, Vector2d extent, Vector2d padding, Vector2d clearance,
        WidgetStyle style, StateEdit dismiss, Bound<int> scroll, params Seq<StripRow> rows)
        => Optional(viewport.ParentView).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id))
            .Bind(view => Laid(viewport, view.DisplayPipeline.DpiScale, theme, at, caption, extent, padding, clearance, style, dismiss, scroll, rows))
            .Map(widget => widget.In(viewport));

    private static Fin<Widget> Laid(RhinoViewport viewport, double dpi, SolvedTheme theme, Point3d at, (Readout Text, WidgetStyle Style) resting, Vector2d extent, Vector2d padding,
        Vector2d clearance, WidgetStyle style, StateEdit dismiss, Bound<int> scroll, Seq<StripRow> rows) {
        Vector2d room = new Vector2d(viewport.Size.Width, viewport.Size.Height) / dpi;
        double width = double.Min(extent.X, room.X - 2d * padding.X);
        double inside = width - 2d * padding.X;
        double frame = extent.Y + 2d * padding.Y;
        double highest = room.Y - 2d * padding.Y;
        Point2d origin = viewport.WorldToClient(at);
        return rows.IsEmpty || !origin.IsValid || !double.IsFinite(dpi) || dpi <= 0d || inside <= 0d || highest <= frame
            ? Widget.Empty
            : Fault.Unless(rows.ForAll(static row => double.IsFinite(row.Height) && row.Height > 0d && double.IsFinite(row.Gap) && row.Gap >= 0d
                    && row.Tiles.ForAll(static tile => double.IsFinite(tile.Width) && tile.Width > 0d)),
                RhinoReason.OutOfRange, rows)
                .Map(_ => rows.Bind(row => Wrapped(row, inside).Map((line, index) =>
                    new StripLine(double.Min(row.Height, highest - frame), row.Gap, index is 0 ? row.Divider : None, line))).Strict())
                .Map(lines => lines.IsEmpty ? Widget.Empty : Drawn(lines, (origin.X / dpi, origin.Y / dpi)));

        Widget Drawn(Seq<StripLine> lines, (double X, double Y) anchor) {
            Seq<double> offsets = lines.Scan(0d, static (top, line) => top + line.Height + line.Gap).Strict();
            double full = offsets[^1] - lines[^1].Gap;
            double desired = double.Min(full + frame, highest);
            double minimum = frame + lines.Max(static line => line.Height);
            double above = double.Clamp(anchor.Y - clearance.Y - padding.Y, 0d, highest);
            double below = double.Clamp(room.Y - anchor.Y - clearance.X - padding.Y, 0d, highest);
            double right = anchor.X + clearance.X;
            double left = anchor.X - clearance.X - width;
            bool fitsRight = room.X >= right + width + padding.X;
            bool beside = fitsRight || left >= padding.X;
            (double start, double top, double height) = (above >= desired, beside, below >= desired, above >= below) switch {
                (true, _, _, _) => (anchor.X - width / 2d, anchor.Y - clearance.Y - desired, desired),
                (false, true, _, _) => (fitsRight ? right : left, anchor.Y - desired / 2d, desired),
                (false, false, true, _) => (anchor.X - width / 2d, anchor.Y + clearance.X, desired),
                (false, false, false, true) when above >= minimum => (anchor.X - width / 2d, padding.Y, above),
                (false, false, false, false) when below >= minimum => (anchor.X - width / 2d, anchor.Y + clearance.X, below),
                _ => (anchor.X - width / 2d, padding.Y, desired),
            };
            double clippedLeft = double.Clamp(start, padding.X, room.X - width - padding.X);
            double clippedTop = double.Clamp(top, padding.Y, room.Y - height - padding.Y);
            double body = height - frame;
            double excess = double.Max(0d, full - body);
            Seq<double> pages = offsets.Map(offset => double.Min(offset, excess)).Distinct().Strict();
            int last = pages.Count - 1;
            int current = int.Clamp(scroll.Value.IfNone(0), 0, last);
            double skip = pages[current];
            Option<Bound> wheel = last is 0 ? None : Some<Bound>(scroll.Focused(row => Some(last - row), (_, offset) => last - offset) with {
                Domain = new Domain<int>.Measured(Scale.Count.Within(0d, last)),
            });
            Vector2d corner = new(clippedLeft - anchor.X, anchor.Y - clippedTop);
            Vector2d center = new(corner.X + width / 2d, corner.Y - height / 2d);
            Seq<(StripLine Line, double Y)> shown =
                lines.Zip(offsets).Map(static pair => (Line: pair.First, Y: pair.Second)).Filter(row => row.Y >= skip && row.Y + row.Line.Height <= skip + body).Strict();
            Seq<(StripTile Choice, Handle Placed)> tiles = shown.Bind(row => {
                double y = corner.Y - padding.Y + skip - row.Y - row.Line.Height / 2d;
                return row.Line.Tiles.Map(cell => (cell.Tile, Tile(at,
                    new Vector2d(corner.X + padding.X + cell.End - cell.Width / 2d, y), new Vector2d(cell.Width, row.Line.Height), cell.Tile, theme.Host.Format, wheel)));
            }).Strict();
            Scalar hovered = tiles.Fold((Scalar)0d, static (held, tile) => held.Max(tile.Placed.Grip.In(WidgetStyleState.Hover)));
            Seq<(StripTile Choice, Handle Placed, Scalar Active)> choices = tiles.Map(tile =>
                (tile.Choice, tile.Placed, tile.Placed.Grip.In(WidgetStyleState.Hover).Max((1d - hovered) * tile.Placed.Grip.In(WidgetStyleState.Focused)))).Strict();
            Seq<WidgetPart> dividers = shown.Choose(row => row.Line.Divider.Map(ink => {
                double y = corner.Y - padding.Y + skip - row.Y;
                return new WidgetPart(new Primitive.Path(new Point3d(corner.X, y, 0d), new Point3d(corner.X + width, y, 0d))) {
                    Role = WidgetRole.Line, Frame = new PartFrame.Facing(at), Style = ink with { Reveal = WidgetReveal.Always, OccludedOpacity = 1d },
                };
            })).Strict();
            WidgetPart background = WidgetPart.Plate(at, center, new Vector2d(width, height));
            double footer = corner.Y - height + padding.Y + extent.Y / 2d;
            double toggle = last is 0 ? 0d : double.Min(extent.Y, inside / 4d);
            Widget pagesWidget = last is 0 ? Widget.Empty :
                Page(-1, "↑", LocalText.Of("Previous rows").Local, corner.X + padding.X + toggle / 2d)
                + Page(1, "↓", LocalText.Of("Next rows").Local, corner.X + width - padding.X - toggle / 2d);
            return new Widget((background with { Style = background.Style.Combine(style), Scroll = wheel, Click = Some(dismiss), Rank = int.MaxValue }).Cons(dividers)) {
                Menus = [(viewport.Id, new System.Drawing.RectangleF((float)(clippedLeft * dpi), (float)(clippedTop * dpi), (float)(width * dpi), (float)(height * dpi)), dismiss)],
            } + Monoid.combine(choices.Map(static tile => (Widget)tile.Placed + tile.Choice.Preview(
                new Scalar.StateWeight(tile.Placed.Grip, WidgetStyleState.Hover, WidgetStyleState.Focused, WidgetStyleState.Pressed)).While(tile.Active)))
                + pagesWidget + Caption(choices, resting, theme, inside - 2d * toggle, at, new Vector2d(center.X, footer));

            Widget Page(int direction, Readout label, Readout help, double x) {
                int next = current + direction;
                bool enabled = next >= 0 && next <= last;
                StripTile button = new(toggle, label) {
                    Key = new Key.Ordinal(direction < 0 ? 0u : 1u).Under(scroll.Key),
                    Input = enabled ? new PartInput.Press(new StateEdit((_, _) => scroll.Write(EditPhase.Commit, next))) : new PartInput.Passive(),
                    Help = help,
                    Style = enabled ? resting.Style : resting.Style with { Opacity = Some<Scalar>(0.45d) },
                };
                return Tile(at, new Vector2d(x, footer), new Vector2d(toggle, extent.Y), button, theme.Host.Format, wheel);
            }
        }
    }

    private readonly record struct StripLine(double Height, double Gap, Option<WidgetStyle> Divider, Seq<(StripTile Tile, double End, double Width)> Tiles);

    private static Seq<Seq<(StripTile Tile, double End, double Width)>> Wrapped(StripRow row, double room)
        => row.Sized().Fold((Lines: Seq<Seq<(StripTile Tile, double End, double Width)>>(), Line: Seq<(StripTile Tile, double End, double Width)>()), (held, member) => {
            double width = double.Min(room, member.Width);
            double edge = held.Line.Last.Map(cell => cell.End + row.Gap).IfNone(0d) + width;
            return edge <= room ? (held.Lines, held.Line.Add((member.Tile, edge, width)))
                : (held.Lines.Add(held.Line), Seq((member.Tile, width, width)));
        }) switch {
            (_, { IsEmpty: true }) => [],
            (var lines, var last) => lines.Add(last).Map(line => {
                double margin = (room - line[^1].End) / 2d;
                return line.Map(cell => (cell.Tile, cell.End + margin, cell.Width));
            }),
        };

    private static Handle Tile(Point3d at, Vector2d center, Vector2d size, StripTile member, QuantityFormat format, Option<Bound> scroll) {
        WidgetPart plate = WidgetPart.Plate(at, center, size);
        WidgetStyle style = member.Style;
        Option<WidgetPaint> clear = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d);
        WidgetStyle surface = member.Highlight.IsSome ? style with { States = style.States.Map(ink => ink with { Fill = clear }) } : style;
        WidgetStyle focus = surface.States.Find(WidgetStyleState.Focused).IfNone(WidgetStyle.Empty) with { Width = Some<Scalar>(0d) };
        WidgetPart tile = plate with {
            Input = member.Input is PartInput.Press press ? press with { Key = member.Key | press.Key } : member.Input,
            Role = WidgetRole.Tile,
            HoverInstance = member.Input is PartInput.Press ? None : member.Key,
            FocusKey = member.Key,
            Scroll = scroll,
            Style = plate.Style.Combine(surface with { States = surface.States.AddOrUpdate(WidgetStyleState.Focused, focus) }) with { Width = plate.Style.Width },
            Tooltip = member.Help.Map(help => help.Written(format, ScalarScope.Still)).Filter(static help => help.Length > 0),
        };
        (Vector2d label, Seq<Primitive> art) = member.Artwork.Map(artwork => artwork.Placed(center, size)).IfNone((center, Seq<Primitive>()));
        double bottom = center.Y - size.Y / 2d;
        Seq<Primitive> underline = member.UnderlineInset.Filter(inset => size.X > 2d * inset).Map<Primitive>(inset =>
            new Primitive.Path(new Point3d(center.X - size.X / 2d + inset, bottom, 0d), new Point3d(center.X + size.X / 2d - inset, bottom, 0d))).ToSeq();
        WidgetStyle Clear(WidgetStyle ink) => ink with { Fill = clear, HaloWidth = 0d, Shadow = None };
        WidgetStyle Text(WidgetStyle ink) => Clear(ink) with { Width = Some<Scalar>(0d) };
        WidgetStyle Linework(WidgetStyle ink) => Clear(ink) with { States = ink.States.Map(Clear) };
        WidgetPart Content(WidgetStyle ink, params Seq<Primitive> primitives)
            => new(primitives) { Frame = tile.Frame, Role = WidgetRole.Content, Group = Some(tile), Style = ink };

        Option<WidgetPart> highlight = member.Highlight.Map(ink => {
            Scalar rising = new Scalar.StateWeight(tile, WidgetStyleState.Hover, WidgetStyleState.Focused, WidgetStyleState.Pressed).Max(0d).Min(1d);
            Scalar top = bottom + size.Y * (rising > 0d).Choose(rising, 1d);
            double left = center.X - size.X / 2d;
            double right = center.X + size.X / 2d;
            return Content(new WidgetStyle { Fill = Some(ink), Width = Some<Scalar>(0d) },
                new Primitive.Path(new ScalarPoint(left, bottom, 0d), new ScalarPoint(right, bottom, 0d),
                    new ScalarPoint(right, top, 0d), new ScalarPoint(left, top, 0d)) { Closed = true }) with { Shown = Some(rising > 0d) };
        });
        return new Handle(tile) {
            Beside = [
                .. highlight.ToSeq(),
                Content(Text(style) with { States = style.States.Map(Text) }, new Primitive.Label(member.Label, new Point3d(label.X, label.Y, 0d)) { Priority = 10 }),
                .. art.Head.Map(_ => Content(Linework(style.Combine(member.Artwork.Map(static row => row.Style).IfNone(WidgetStyle.Empty))), art)).ToSeq(),
                .. underline.Head.Map(_ => Content(Linework(style) with { Width = Some<Scalar>(1.35d) }, underline)).ToSeq(),
            ],
        };
    }

    private static WidgetPart Caption(Seq<(StripTile Choice, Handle Placed, Scalar Active)> tiles, (Readout Text, WidgetStyle Style) resting,
        SolvedTheme theme, double width, ScalarPoint at, Vector2d middle) {
        bool Fits(Readout text) => text.Measured(theme, resting.Style).Width <= width;
        Seq<(Readout Name, Scalar When)> named = tiles.Choose(tile => (tile.Choice.Caption | tile.Choice.Help).Bind(help =>
            (Some(help).Filter(Fits) || Some(tile.Choice.Label).Filter(Fits)).Map(name => (name, tile.Active)))).Strict();
        return new WidgetPart(new Primitive.Label(
            named.Fold(resting.Text.Shown(named.Fold((Scalar)1d, static (rest, row) => rest - row.When).Max(0d)), static (said, row) => said + row.Name.Shown(row.When)),
            new Point3d(middle.X, middle.Y, 0d))) {
            Role = WidgetRole.Content, Frame = new PartFrame.Facing(at), Style = resting.Style,
        };
    }
}
