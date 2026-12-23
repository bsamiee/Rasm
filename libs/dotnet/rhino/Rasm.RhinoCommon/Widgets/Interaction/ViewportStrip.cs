using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record StripRow(double Height, double Gap, Seq<StripTile> Tiles) {
    public Option<WidgetStyle> Divider { get; init; }
    public bool Uniform { get; init; }

    public double Width => (Uniform ? Widest * Tiles.Count : Tiles.Sum(static tile => tile.Width)) + Gap * int.Max(0, Tiles.Count - 1);

    private double Widest => Tiles.Map(static tile => tile.Width).Max(0d);

    internal Seq<StripRow> Wrapped(double room) {
        double limit = Uniform ? double.Min(room, Widest) : room;
        StripRow line = this with { Tiles = [], Uniform = false };
        return Tiles.Fold((Lines: Seq<StripRow>(), Line: line, End: 0d), (held, tile) => {
            StripTile cell = tile with { Width = Uniform ? limit : double.Min(limit, tile.Width) };
            double end = held.End + cell.Width;
            return end <= room ? (held.Lines, held.Line with { Tiles = held.Line.Tiles.Add(cell) }, end + Gap)
                : (held.Lines.Add(held.Line), line with { Divider = None, Tiles = [cell] }, cell.Width + Gap);
        }) switch {
            (_, { Tiles.IsEmpty: true }, _) => [],
            (var lines, var last, _) => lines.Add(last),
        };
    }

    public static StripRow Illustrated(double room, Vector2d inset, double gap, double lineHeight, Seq<(StripTile Tile, StripArtwork Artwork)> items) {
        double text = items.Map(static item => item.Tile.Width).Max(0d);
        double artWidth = items.Map(static item => item.Artwork.Size.X).Max(0d);
        double artHeight = items.Map(static item => item.Artwork.Size.Y).Max(0d);
        double height = double.Max(lineHeight, artHeight) + 2d * inset.Y;
        double stackedHeight = artHeight + gap + lineHeight + 2d * inset.Y;
        double stacked = 2d * inset.X + double.Max(text, artWidth);
        double inline = 2d * inset.X + text + gap + artWidth;
        bool vertical = inline > room || Depth(stacked, stackedHeight) < Depth(inline, height);
        return new(vertical ? stackedHeight : height, gap, items.Map(item => item.Tile with {
            Width = vertical ? stacked : inline,
            Artwork = Some(item.Artwork with {
                Axis = vertical ? PhysicalAxis.Vertical : PhysicalAxis.Horizontal,
                Gap = gap,
                Inset = inset,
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

    internal (Vector2d Label, double Width, Seq<Primitive> Art) Placed(Vector2d center, Vector2d room, Vector2d letters) {
        Vector2d inner = new(double.Max(0d, room.X - 2d * Inset.X), double.Max(0d, room.Y - 2d * Inset.Y));
        bool inline = Axis == PhysicalAxis.Horizontal;
        Vector2d available = inner - (inline ? new Vector2d(letters.X + Gap, 0d) : new Vector2d(0d, letters.Y + Gap));
        Vector2d size = new(double.Min(Size.X, available.X), double.Min(Size.Y, available.Y));
        (Vector2d axis, double span, double text) = inline ? (new Vector2d(1d, 0d), size.X, letters.X) : (new Vector2d(0d, -1d), size.Y, letters.Y);
        return size is { X: > 0d, Y: > 0d }
            ? (center + (span + Gap) / 2d * axis, inline ? double.Max(text, inner.X - span - Gap) : inner.X, Draw(center - (text + Gap) / 2d * axis, size))
            : (center, inner.X, []);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ViewportStrip {
    public static Fin<Widget> Draw(DetailViewport viewport, SolvedTheme theme, (Point3d Anchor, Point2d Client, Seq<Point3d> Avoid) placement,
        (Readout Text, WidgetStyle Style) resting, Vector2d extent, Vector2d padding, Vector2d clearance,
        WidgetStyle style, StateEdit dismiss, Bound<int> scroll, SKRect trigger = default, params Seq<StripRow> rows) {
        Point3d at = placement.Anchor;
        Point2d origin = placement.Client;
        Box2d port = viewport.Room(origin);
        Box2d room = new(new Interval(port.X.T0 + padding.X, port.X.T1 - padding.X), new Interval(port.Y.T0 + padding.Y, port.Y.T1 - padding.Y));
        Box2d tab = trigger.IsEmpty ? default : viewport.Local(origin, trigger);
        double frame = extent.Y + 2d * padding.Y;
        double minimum = frame + rows.Filter(static row => !row.Tiles.IsEmpty).Map(static row => row.Height).Max(0d);
        double gap = theme.Points(Gap.Row);
        double above = room.Y.T1 - double.Max(0d, tab.Y.T1) - gap;
        double below = double.Min(0d, tab.Y.T0) - room.Y.T0 - gap;
        double side = double.Max(double.Min(0d, tab.X.T0) - room.X.T0, room.X.T1 - double.Max(0d, tab.X.T1)) - gap;
        double width = double.Min(extent.X, double.Max(above, below) >= minimum ? room.X.Length : double.Min(room.X.Length, side));
        double inside = width - 2d * padding.X;
        return Fault.Unless(rows.ForAll(static row => row.Height is > 0d and < double.PositiveInfinity && row.Gap is >= 0d and < double.PositiveInfinity
                    && row.Tiles.ForAll(static tile => tile.Width is > 0d and < double.PositiveInfinity)),
                RhinoReason.OutOfRange, rows)
            .Map(_ => inside > 0d && room.Y.Length >= minimum ? rows.Bind(row => row.Wrapped(inside)).Strict() : Seq<StripRow>())
            .Map(lines => lines.IsEmpty ? Widget.Empty : Placed(lines));

        Widget Placed(Seq<StripRow> lines) {
            Seq<double> offsets = lines.Scan(0d, static (top, line) => top + line.Height + line.Gap).Strict();
            double full = offsets[lines.Count - 1] + lines[^1].Height;
            double desired = double.Min(full + frame, room.Y.Length);
            Seq<double> heights = [desired, above, below, room.Y.T1 - clearance.Y, -room.Y.T0 - clearance.Y, minimum];
            Box2d reserved = new(new Interval(-clearance.X, clearance.X), new Interval(-clearance.Y, clearance.Y));
            DetailSiting siting = new() { Avoid = placement.Avoid, Toward = Some(new Vector2d(0d, 1d)), Directions = 4, Gaps = [Gap.Row] };
            DetailField field = siting.Field(viewport, theme, origin, new DetailFootprint(0d, None, default), [trigger], []) with {
                Room = room,
                Margin = 0d,
                Reserved = reserved.IsEmpty ? [] : [reserved],
            };
            return Ranked.First(heights.Filter(height => height >= minimum && height <= desired).Distinct().Bind(Fits),
                    static row => (row.Fit.Tier.Crosses, row.Fit.Tier.Overlaps, -row.Box.Y.Length, row.Fit.Tier.Direction, row.Fit.Cost))
                .Map(row => Drawn(row.Box, row.Fit.At, lines, offsets, full).In(viewport.Id)).IfNone(Widget.Empty);

            Seq<(Box2d Box, DetailField.Fit Fit)> Fits(double height) {
                Box2d box = new(new Interval(-width / 2d, width / 2d), new Interval(-height / 2d, height / 2d));
                DetailField measured = field with { Footprint = field.Footprint with { Caption = box } };
                return measured.Fits([new Vector2d(0d, clearance.Y + height / 2d)], None, lead: false).Map(fit => (box, fit));
            }
        }

        Widget Drawn(Box2d footprint, Vector2d center, Seq<StripRow> lines, Seq<double> offsets, double full) {
            Box2d box = footprint.Shifted(center);
            double height = footprint.Y.Length;
            int last = offsets.Take(lines.Count - 1).TakeWhile(y => full - y + frame > height).Count;
            int current = int.Clamp(scroll.Value.IfNone(0), 0, last);
            double skip = offsets[current];
            Option<Bound> wheel = last is 0 || !scroll.Settable ? None : Some<Bound>(scroll.Focused(
                row => Some(last - int.Clamp(row, 0, last)), (_, offset) => last - offset) with {
                Domain = new Domain<int>.Measured(Scale.Count.Within(0d, last)),
            });
            Seq<(StripRow Line, double Top)> shown = lines.Zip(offsets, static (line, y) => (Line: line, Y: y)).Skip(current)
                .TakeWhile(row => row.Y - skip + row.Line.Height + frame <= height)
                .Map(row => (row.Line, box.Y.T1 - padding.Y - (row.Y - skip))).Strict();
            Seq<(StripTile Choice, Handle Placed, Scalar Weight, Scalar Active)> choices = shown.Bind(row => {
                double y = row.Top - row.Line.Height / 2d;
                Seq<double> starts = row.Line.Tiles.Scan(center.X - row.Line.Width / 2d, (x, tile) => x + tile.Width + row.Line.Gap);
                return row.Line.Tiles.Zip(starts, (tile, x) => {
                    (Handle handle, Scalar weight) = Tile(at, new Vector2d(x + tile.Width / 2d, y), row.Line.Height, tile, theme, wheel);
                    Scalar active = handle.Grip.In(WidgetStyleState.Focused).Max(handle.Grip.In(WidgetStyleState.Hover));
                    return (tile, handle, weight, active);
                });
            }).Strict();
            WidgetPart background = WidgetPart.Plate(at, center, new Vector2d(width, height));
            Seq<WidgetPart> dividers = shown.Choose(row => row.Line.Divider.Map(ink =>
                new WidgetPart(new Primitive.Path(new Point3d(box.X.T0, row.Top, 0d), new Point3d(box.X.T1, row.Top, 0d))) {
                    Role = WidgetRole.Line, Frame = background.Frame, Style = ink with { Reveal = WidgetReveal.Always, OccludedOpacity = 1d },
                }));
            double footer = box.Y.T0 + padding.Y + extent.Y / 2d;
            double toggle = last is 0 ? 0d : double.Min(extent.Y, inside / 4d);
            Widget pages = last is 0 ? Widget.Empty :
                Page(-1, "↑", LocalText.Of("Previous rows").Local) + Page(1, "↓", LocalText.Of("Next rows").Local);
            double available = inside - 2d * toggle;
            Readout Caption(Readout text) => Fitted(text, theme, resting.Style, available);
            Scalar idle = choices.Fold((Scalar)1d, static (rest, row) => rest - row.Active).Max(0d);
            Readout caption = choices.Fold(Caption(resting.Text).Shown(idle), (said, row) =>
                said + Caption((row.Choice.Caption || row.Choice.Help).IfNone(row.Choice.Label)).Shown(row.Active));
            Widget strip = new Widget((background with { Style = background.Style.Combine(style), Scroll = wheel, Click = Some(dismiss) }).Cons(dividers)) {
                Menus = [(viewport.Id, viewport.ClientBounds(origin, box), trigger, dismiss)],
            } + Monoid.combine(choices.Map(static tile => (Widget)tile.Placed)) + pages
                + new WidgetPart(new Primitive.Label(caption, new Point3d(center.X, footer, 0d))) {
                    Role = WidgetRole.Content, Frame = background.Frame, Style = resting.Style,
                };
            return strip.MapParts(static part => part with { IsMenu = true })
                + Monoid.combine(choices.Map(static tile => tile.Choice.Preview(tile.Weight).Passive().While(tile.Active)));

            Widget Page(int direction, Readout label, Readout help) {
                int next = current + direction;
                bool enabled = scroll.Settable && next >= 0 && next <= last;
                StripTile button = new(toggle, label) {
                    Key = new Key.Ordinal(direction < 0 ? 0u : 1u).Under(scroll.Key),
                    Input = enabled ? new PartInput.Press(new StateEdit((_, _) =>
                        scroll.Edited(new Edit<int>(EditPhase.Commit, row => int.Clamp(int.Clamp(row, 0, last) + direction, 0, last))))) : new PartInput.Passive(),
                    Help = help,
                    Style = enabled ? resting.Style : resting.Style with { Opacity = Some<Scalar>(0.45d) },
                };
                return Tile(at, new Vector2d(center.X + direction * (inside - toggle) / 2d, footer), extent.Y, button, theme, wheel).Placed;
            }
        }
    }

    private static Readout Fitted(Readout text, SolvedTheme theme, WidgetStyle style, double width) {
        bool Fits(Readout candidate) => Readout.ContentBounds(candidate.Measure(theme, style)).Width <= width;
        return text.Runs is [ReadoutRun.Text plain] && !Fits(text) ? Shortened(plain, Shaping.GraphemeBreaks(plain.Content)) : text;

        Readout Shortened(ReadoutRun.Text run, Seq<int> ends) {
            int middle = ends.Count / 2;
            Readout cut = new(run with { Content = run.Content[..ends[middle]] + "…" });
            return (Fits(cut), middle) switch {
                (true, _) => ends.Count <= 2 ? cut : Shortened(run, ends.Skip(middle)),
                (false, 0) => new Readout(),
                _ => Shortened(run, ends.Take(middle)),
            };
        }
    }

    private static (Handle Placed, Scalar Weight) Tile(Point3d at, Vector2d center, double height, StripTile member, SolvedTheme theme, Option<Bound> scroll) {
        Vector2d size = new(member.Width, height);
        WidgetPart plate = WidgetPart.Plate(at, center, size);
        WidgetStyle style = member.Style;
        (Vector2d label, double width, Seq<Primitive> art) = member.Artwork.Map(artwork => {
            SKRect letters = Readout.ContentBounds(member.Label.Measure(theme, style));
            return artwork.Placed(center, size, new Vector2d(letters.Width, letters.Height));
        }).IfNone((center, size.X, Seq<Primitive>()));
        Readout title = Fitted(member.Label, theme, style, width);
        Option<Readout> help = member.Help || member.Caption || Conversions.Present(!ReferenceEquals(title, member.Label), member.Label);
        WidgetStyle surface = plate.Style.Combine(style);
        WidgetStyle backing = new() { Fill = style.Fill || Some(WidgetPaint.Transparent) };
        WidgetPart tile = plate with {
            Input = member.Input is PartInput.Press press ? press with { Key = member.Key | press.Key } : member.Input,
            Role = WidgetRole.Tile,
            HoverInstance = member.Input is PartInput.Press ? None : member.Key,
            FocusKey = member.Key,
            Scroll = scroll,
            Style = member.Highlight.IsNone ? surface : surface.Combine(new WidgetStyle {
                States = HashMap((WidgetStyleState.Hover, backing), (WidgetStyleState.Focused, backing), (WidgetStyleState.Pressed, backing)),
            }),
            Tooltip = help.Bind(text => Conversions.Present(text.Written(theme.Host.Format, ScalarScope.Still))),
        };
        Scalar weight = new Scalar.StateWeight(tile, WidgetStyleState.Hover, WidgetStyleState.Focused, WidgetStyleState.Pressed).Max(0d).Min(1d);
        double bottom = center.Y - size.Y / 2d;
        Seq<Primitive> underline = member.UnderlineInset.Filter(inset => size.X > 2d * inset).Map<Primitive>(inset =>
            new Primitive.Path(new Point3d(center.X - size.X / 2d + inset, bottom, 0d), new Point3d(center.X + size.X / 2d - inset, bottom, 0d))).ToSeq();
        static WidgetStyle Clear(WidgetStyle ink) => ink with { Fill = Some(WidgetPaint.Transparent), HaloWidth = 0d, Shadow = None };
        WidgetStyle Text(WidgetStyle ink) => Clear(ink) with { Width = Some<Scalar>(0d) };
        WidgetStyle Linework(WidgetStyle ink) => Clear(ink) with { States = ink.States.Map(Clear) };
        WidgetPart Content(WidgetStyle ink, params Seq<Primitive> primitives)
            => new(primitives) { Frame = tile.Frame, Role = WidgetRole.Content, Group = Some(tile), Style = ink };

        Option<WidgetPart> highlight = member.Highlight.Map(ink => {
            Scalar top = bottom + height * (weight > 0d).Choose(weight, 1d);
            return Content(new WidgetStyle { Fill = Some(ink), Width = Some<Scalar>(0d), Opacity = style.Opacity },
                Primitive.Path.Rectangle(new ScalarPoint(center.X - size.X / 2d, bottom, 0d), new ScalarPoint(center.X + size.X / 2d, top, 0d))).While(weight > 0d);
        });
        return (new Handle(tile) {
            Beside = [
                .. highlight.ToSeq(),
                Content(Text(style) with { States = style.States.Map(Text) },
                    new Primitive.Label(title, new Point3d(label.X, label.Y, 0d)) { Priority = 10 }),
                .. art.Head.Map(_ => Content(Linework(style.Combine(member.Artwork.Map(static row => row.Style).IfNone(WidgetStyle.Empty))), art)).ToSeq(),
                .. underline.Head.Map(_ => Content(Linework(style) with { Width = Some<Scalar>(1.35d) }, underline)).ToSeq(),
            ],
        }, weight);
    }
}
