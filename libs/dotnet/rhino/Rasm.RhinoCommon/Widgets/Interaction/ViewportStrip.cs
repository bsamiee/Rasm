using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One row of choices. Each is as wide as its words and its picture need, and a row too long for the room goes on in the next line")]
public sealed record StripRow(params Seq<StripTile> Tiles) {
    [Description("Ink of a line over the row")]
    public Option<WidgetStyle> Divider { get; init; }

    [Description("Makes every tile as wide as the widest")]
    public bool Uniform { get; init; }

    internal Seq<StripLine> Laid(SolvedTheme theme, double room) {
        (double pad, double gap) = (theme.Points(Gap.Cell), theme.Points(Gap.Row));
        Seq<(StripTile Tile, SKRect Letters)> words = Tiles.Map(tile => (Tile: tile, Letters: tile.Label.Measure(theme, tile.Style).Bounds)).Strict();
        double text = words.Map(static word => (double)word.Letters.Width).Max(0d);
        double line = double.Max(theme.Control, words.Map(static word => (double)word.Letters.Height).Max(0d) + 2d * gap);
        Seq<StripArtwork> art = Tiles.Choose(static tile => tile.Artwork).Strict();
        return art.IsEmpty
            ? Wrapped(line, gap, room, words.Map(word => (word.Tile, Uniform ? text + 2d * pad : word.Letters.Width + (word.Tile.IsPlain ? 0d : 2d * pad))).Strict())
            : Illustrated(new Vector2d(art.Map(static one => one.Size.X).Max(0d), art.Map(static one => one.Size.Y).Max(0d)));

        Seq<StripLine> Illustrated(Vector2d size) {
            double height = double.Max(line, size.Y) + 2d * gap;
            double stackedHeight = size.Y + gap + line + 2d * gap;
            double stacked = 2d * pad + double.Max(text, size.X);
            double inline = 2d * pad + text + gap + size.X;
            bool vertical = inline > room || Depth(stacked, stackedHeight) < Depth(inline, height);
            return Wrapped(vertical ? stackedHeight : height, gap, room, Tiles.Map(tile => (tile with {
                Artwork = tile.Artwork.Map(held => held with { Axis = vertical ? PhysicalAxis.Vertical : PhysicalAxis.Horizontal, Gap = gap, Inset = new Vector2d(pad, gap) }),
            }, vertical ? stacked : inline)).Strict());

            double Depth(double width, double tall) => (tall + gap) * double.Ceiling(Tiles.Count / double.Max(1d, double.Floor((room + gap) / (width + gap)))) - gap;
        }
    }

    private Seq<StripLine> Wrapped(double height, double gap, double room, Seq<(StripTile Tile, double Width)> cells)
        => cells.Fold((Lines: Seq<StripLine>(), Line: new StripLine(height, gap, Divider, []), End: 0d), (held, cell) => {
            (StripTile Tile, double Width) placed = (cell.Tile, double.Min(room, cell.Width));
            double end = held.End + placed.Width;
            return end <= room ? (held.Lines, held.Line with { Cells = held.Line.Cells.Add(placed) }, end + gap)
                : (held.Lines.Add(held.Line), new StripLine(height, gap, None, [placed]), placed.Width + gap);
        }) switch {
            (_, { Cells.IsEmpty: true }, _) => [],
            (var lines, var last, _) => lines.Add(last),
        };
}

internal sealed record StripLine(double Height, double Gap, Option<WidgetStyle> Divider, Seq<(StripTile Tile, double Width)> Cells) {
    internal double Width => Cells.Sum(static cell => cell.Width) + Gap * int.Max(0, Cells.Count - 1);
}

public sealed record StripTile(Readout Label) {
    public PartInput Input { get; init; } = new PartInput.Passive();
    public Option<Readout> Help { get; init; }

    [Description("What the foot of the strip says while the tile is lit, the fullest first. The first that fits is written")]
    public Seq<Readout> Captions { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public Option<Key> Key { get; init; }
    public Func<Scalar, Widget> Preview { get; init; } = static _ => Widget.Empty;
    public Option<StripArtwork> Artwork { get; init; }
    public Option<double> UnderlineInset { get; init; }
    public Option<WidgetPaint> Highlight { get; init; }

    [Description("Words between choices, which take no more room than their letters")]
    internal bool IsPlain => Key.IsNone && Input is PartInput.Passive;
}

[Description("A picture beside or above the words of a tile, wherever a row of them comes out shorter, drawn from its middle and the size it is given")]
public sealed record StripArtwork(Vector2d Size, Func<Vector2d, Vector2d, Seq<Primitive>> Draw) {
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    internal PhysicalAxis Axis { get; init; } = PhysicalAxis.Horizontal;
    internal Vector2d Inset { get; init; }
    internal double Gap { get; init; }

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
    [Description("Rows of choices on a plate beside a place, over a foot that says what is lit. Rows the room has no place for are paged. Clearance is what the plate keeps free around the place, in points")]
    public static Widget Draw(CalloutViewport viewport, SolvedTheme theme, (Point3d Anchor, Point2d Client, Seq<Point3d> Avoid) placement,
        (Seq<Readout> Text, WidgetStyle Style) resting, Vector2d clearance, WidgetStyle style, StateEdit dismiss, Bound<int> scroll, SKRect trigger = default, params Seq<StripRow> rows) {
        Point3d at = placement.Anchor;
        Point2d origin = placement.Client;
        double gap = theme.Points(Gap.Row);
        Vector2d padding = new(theme.Points(Gap.Cell), gap);
        Box2d port = viewport.Room(origin);
        Box2d room = new(new Interval(port.X.T0 + padding.X, port.X.T1 - padding.X), new Interval(port.Y.T0 + padding.Y, port.Y.T1 - padding.Y));
        Box2d tab = trigger.IsEmpty ? default : viewport.Local(origin, trigger);
        SKRect foot = Worded(resting.Text, room.X.Length - 4d * padding.X).Measure(theme, resting.Style).Bounds;
        double footer = foot.Height + 2d * gap;
        double frame = footer + 2d * padding.Y;
        double above = room.Y.T1 - double.Max(0d, tab.Y.T1) - gap;
        double below = double.Min(0d, tab.Y.T0) - room.Y.T0 - gap;
        double side = double.Max(double.Min(0d, tab.X.T0) - room.X.T0, room.X.T1 - double.Max(0d, tab.X.T1)) - gap;
        Seq<StripLine> whole = Laid(room.X.Length - 2d * padding.X);
        double minimum = frame + whole.Map(static line => line.Height).Max(0d);
        double width = double.Min(double.Max(foot.Width + 2d * padding.X, whole.Map(static line => line.Width).Max(0d)) + 2d * padding.X,
            double.Max(above, below) >= minimum ? room.X.Length : double.Min(room.X.Length, side));
        double inside = width - 2d * padding.X;
        Seq<StripLine> laid = inside > 0d && room.Y.Length >= minimum ? Laid(inside) : [];
        return laid.IsEmpty ? Widget.Empty : Placed(laid);

        Seq<StripLine> Laid(double wide) => rows.Bind(row => row.Laid(theme, wide)).Strict();

        Readout Worded(Seq<Readout> texts, double wide)
            => texts.Find(text => text.Measure(theme, resting.Style).Bounds.Width <= wide)
                .IfNone(() => texts.Last.Map(text => Fitted(text, theme, resting.Style, wide)).IfNone(new Readout()));

        Widget Placed(Seq<StripLine> lines) {
            Seq<double> offsets = lines.Scan(0d, static (top, line) => top + line.Height + line.Gap).Strict();
            double full = offsets[lines.Count - 1] + lines[^1].Height;
            double desired = double.Min(full + frame, room.Y.Length);
            Seq<double> heights = [desired, above, below, room.Y.T1 - clearance.Y, -room.Y.T0 - clearance.Y, minimum];
            Box2d reserved = new(new Interval(-clearance.X, clearance.X), new Interval(-clearance.Y, clearance.Y));
            CalloutSiting siting = new() { Avoid = placement.Avoid, Toward = Some(new Vector2d(0d, 1d)), Directions = 4, Gaps = [Gap.Row] };
            CalloutField field = siting.Field(viewport, theme, origin, new CalloutFootprint(0d, None, default), [trigger], []) with {
                Room = room,
                Margin = 0d,
                Reserved = reserved.IsEmpty ? [] : [reserved],
            };
            return Ranked.First(heights.Filter(height => height >= minimum && height <= desired).Distinct().Bind(Fits),
                    static row => (row.Fit.Tier.Crosses, row.Fit.Tier.Overlaps, -row.Box.Y.Length, row.Fit.Tier.Direction, row.Fit.Cost))
                .Map(row => Drawn(row.Box, row.Fit.At, lines, offsets, full).In(viewport.Id)).IfNone(Widget.Empty);

            Seq<(Box2d Box, CalloutField.Fit Fit)> Fits(double height) {
                Box2d box = new(new Interval(-width / 2d, width / 2d), new Interval(-height / 2d, height / 2d));
                CalloutField measured = field with { Footprint = field.Footprint with { Caption = box } };
                return measured.Fits([new Vector2d(0d, clearance.Y + height / 2d)], None, lead: false).Map(fit => (box, fit));
            }
        }

        Widget Drawn(Box2d footprint, Vector2d center, Seq<StripLine> lines, Seq<double> offsets, double full) {
            Box2d box = footprint.Shifted(center);
            double height = footprint.Y.Length;
            int last = offsets.Take(lines.Count - 1).TakeWhile(y => full - y + frame > height).Count;
            int current = int.Clamp(scroll.Value.IfNone(0), 0, last);
            double skip = offsets[current];
            Option<Bound> wheel = last is 0 || !scroll.Settable ? None : Some<Bound>(scroll.Focused(
                row => Some(last - int.Clamp(row, 0, last)), (_, offset) => last - offset) with {
                Domain = new Domain<int>.Measured(Scale.Count.Within(0d, last)),
            });
            Seq<(StripLine Line, double Top)> shown = lines.Zip(offsets, static (line, y) => (Line: line, Y: y)).Skip(current)
                .TakeWhile(row => row.Y - skip + row.Line.Height + frame <= height)
                .Map(row => (row.Line, box.Y.T1 - padding.Y - (row.Y - skip))).Strict();
            Seq<(StripTile Choice, Handle Placed, Scalar Weight, Scalar Active)> choices = shown.Bind(row => {
                double y = row.Top - row.Line.Height / 2d;
                Seq<double> starts = row.Line.Cells.Scan(center.X - row.Line.Width / 2d, (x, cell) => x + cell.Width + row.Line.Gap);
                return row.Line.Cells.Zip(starts, (cell, x) => {
                    (Handle handle, Scalar weight) = Tile(at, new Vector2d(x + cell.Width / 2d, y), new Vector2d(cell.Width, row.Line.Height), cell.Tile, theme, wheel);
                    Scalar active = handle.Grip.In(WidgetStyleState.Focused).Max(handle.Grip.In(WidgetStyleState.Hover));
                    return (cell.Tile, handle, weight, active);
                });
            }).Strict();
            WidgetPart background = WidgetPart.Plate(at, center, new Vector2d(width, height));
            Seq<WidgetPart> dividers = shown.Choose(row => row.Line.Divider.Map(ink =>
                new WidgetPart(new Primitive.Path(new Point3d(box.X.T0, row.Top, 0d), new Point3d(box.X.T1, row.Top, 0d))) {
                    Role = WidgetRole.Line, Frame = background.Frame, Style = ink with { Reveal = WidgetReveal.Always, OccludedOpacity = 1d },
                }));
            double middle = box.Y.T0 + padding.Y + footer / 2d;
            double toggle = last is 0 ? 0d : double.Min(footer, inside / 4d);
            Widget pages = last is 0 ? Widget.Empty :
                Page(-1, "↑", LocalText.Of("Previous rows").Local) + Page(1, "↓", LocalText.Of("Next rows").Local);
            double available = inside - 2d * toggle;
            Scalar idle = choices.Fold((Scalar)1d, static (rest, row) => rest - row.Active).Max(0d);
            Readout caption = choices.Fold(Worded(resting.Text, available).Shown(idle), (said, row) =>
                said + Worded(row.Choice.Captions.IsEmpty ? [row.Choice.Help.IfNone(row.Choice.Label)] : row.Choice.Captions, available).Shown(row.Active));
            Widget strip = new Widget((background with { Style = background.Style.Combine(style), Scroll = wheel, Click = Some(dismiss) }).Cons(dividers)) {
                Menus = [(viewport.Id, viewport.ClientBounds(origin, box), trigger, dismiss)],
            } + Monoid.combine(choices.Map(static tile => (Widget)tile.Placed)) + pages
                + new WidgetPart(new Primitive.Label(caption, new Point3d(center.X, middle, 0d))) {
                    Role = WidgetRole.Content, Frame = background.Frame, Style = resting.Style,
                };
            return strip.MapParts(static part => part with { IsMenu = true })
                + Monoid.combine(choices.Map(static tile => tile.Choice.Preview(tile.Weight).Passive().While(tile.Active)));

            Widget Page(int direction, Readout label, Readout help) {
                int next = current + direction;
                bool enabled = scroll.Settable && next >= 0 && next <= last;
                StripTile button = new(label) {
                    Key = new Key.Ordinal(direction < 0 ? 0u : 1u).Under(scroll.Key),
                    Input = enabled ? new PartInput.Press(new StateEdit((_, _) =>
                        scroll.Edited(new Edit<int>(EditPhase.Commit, row => int.Clamp(int.Clamp(row, 0, last) + direction, 0, last))))) : new PartInput.Passive(),
                    Help = help,
                    Style = enabled ? resting.Style : resting.Style with { Opacity = Some<Scalar>(0.45d) },
                };
                return Tile(at, new Vector2d(center.X + direction * (inside - toggle) / 2d, middle), new Vector2d(toggle, footer), button, theme, wheel).Placed;
            }
        }
    }

    private static Readout Fitted(Readout text, SolvedTheme theme, WidgetStyle style, double width) {
        bool Fits(Readout candidate) => candidate.Measure(theme, style).Bounds.Width <= width;
        return text.Runs is [ReadoutRun.Text plain] && !Fits(text) ? Shortened(plain, TextBoundaries.Graphemes(plain.Content)) : text;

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

    private static (Handle Placed, Scalar Weight) Tile(Point3d at, Vector2d center, Vector2d size, StripTile member, SolvedTheme theme, Option<Bound> scroll) {
        WidgetPart plate = WidgetPart.Plate(at, center, size);
        WidgetStyle style = member.Style;
        (Vector2d label, double width, Seq<Primitive> art) = member.Artwork.Map(artwork => {
            SKRect letters = member.Label.Measure(theme, style).Bounds;
            return artwork.Placed(center, size, new Vector2d(letters.Width, letters.Height));
        }).IfNone((center, size.X, Seq<Primitive>()));
        Readout title = Fitted(member.Label, theme, style, width);
        Option<Readout> help = member.Help || member.Captions.Head || Conversions.Present(!ReferenceEquals(title, member.Label), member.Label);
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
            Tooltip = help.Bind(text => Conversions.Present(text.Written(theme.Host.Format))),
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
            Scalar top = bottom + size.Y * (weight > 0d).Choose(weight, 1d);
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
