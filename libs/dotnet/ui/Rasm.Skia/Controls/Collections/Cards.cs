using System.Numerics;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record CollectionView<T> where T : notnull {
    private static readonly Key s_caption = new Key.Named(nameof(StyleRole.OverlayCaption));

    // --- [TILES]

    private View Captioned(Snapshot<T> held, Item<T> face, View caption)
        => (from rename in Renamed
            where !Disabled
            from item in held.Targets.Head
            let name = new Bound<string>(Identity(item), face.Name, Some(face.Name), edit => rename(item, edit)) { Settable = true, Format = Items.Format }
            select caption with {
                Behavior = caption.Behavior with { Part = new Part.Enter(name, new TextRules()) },
                Spoken = Accessible.Derived with { Role = AccessRole.TextBox, Label = name.Name, Value = name.Value.Map(static text => (AccessValue)new AccessValue.Text(text)) },
            }).IfNone(caption);

    private View Carded(OutlineRow<(T Item, Item<T> Face)> row, int index, BoxSizing sizing, Look style, Arrangement.Frames? film = null,
        Option<Look> overlay = default, Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default, Option<View> pictureOverride = default) {
        Snapshot<T> held = Held([row.Item.Item]);
        Item<T> face = row.Item.Face;
        Option<Shortcut> shortcut = !Disabled && Numbered && ConsoleKey.D1 + index <= ConsoleKey.D9
            ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None })
            : None;
        View name = Captioned(held, face, new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 });
        bool callout = Arrangement is Arrangement.Sheets { Callout.IsSome: true };
        Option<View> caption = callout ? None : Some(name);
        Seq<View> body = Arrangement is Arrangement.Sheets ? [] : Bodied(face, held, row.Key, Layout, Relaid, Pictures);
        Item<T> shown = Arrangement is Arrangement.Sheets || film is { CaptionMin.IsSome: true }
            ? face with { Actions = [], Note = callout ? None : face.Note }
            : face;
        View card = Card(shown, held, body, shortcut, Pictures, caption, overlay, film?.CaptionAlignment, footprint, policy, pictureOverride);
        return card with {
            BoxSizing = sizing,
            Style = style,
            Behavior = card.Behavior with { Menu = Acting(face.Actions, row.Item.Item) },
        };
    }

    private View Gallery(Projection projection, Context context, Arrangement.Gallery gallery) {
        Seq<OutlineRow<(T Item, Item<T> Face)>> rows = projection.Rows;
        float basis = gallery.Tile.Based(context.Theme.Control * (float)Aspect, context.Width, context.Theme);
        float gap = gallery.Spacing.Map(context.Theme.Points).IfNone(context.Theme.Points(Gap.Group));
        Option<(int Columns, float Width, float Height, float Caption)> fitted = gallery.Fit.Filter(_ => !rows.IsEmpty)
            .Map(fit => {
                float height = context.Theme.Points(fit.Height);
                float caption = context.Theme.Points(fit.Caption);
                float aspect = (float)fit.Aspect;
                return Enumerable.Range(1, rows.Count).Select(columns => {
                    int down = (rows.Count - 1) / columns + 1;
                    float width = float.Max(0f, float.Min((context.Width - gap * (columns - 1)) / columns,
                        ((height - gap * (down - 1)) / down - caption) * aspect));
                    return (Columns: columns, Width: width, Height: width / aspect + caption, Caption: caption);
                }).MaxBy(static grid => grid.Width);
            });
        int count = fitted.Map(static fit => fit.Columns).IfNone(() => basis > 0f
            ? int.Clamp(int.CreateSaturating(context.Width / basis), 1, int.Max(1, rows.Count))
            : 1);
        Sizing track = fitted.Map<Sizing>(static fit => new Sizing.Fixed(new Metric.Points(fit.Width))).IfNone(Sizing.Fill);
        Tracks columns = new(toSeq(Enumerable.Repeat(track, count)));
        Look spacing = gallery.Spacing.Map(metric => new Look(StyleRole.Flex) {
            Rules = new([(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, metric)] })]),
        }).IfNone(Look.None);
        float cellWidth = fitted.Map(static fit => fit.Width).IfNone(() => float.Max(1f, Layouts.WithoutGaps(context.Width, gap, count) / count));
        SKSize Tile(int span) {
            float width = span * cellWidth + (span - 1) * gap;
            return new(width, fitted.Map(static fit => fit.Height)
                .IfNone(() => gallery.RowHeight.Map(height => context.Theme.Points(height(span))).IfNone(width / ((float)Aspect * span))));
        }

        SKSize tile = Tile(1);
        SKSize hero = count >= 2 && gallery.FillOdd ? Tile(2) : tile;
        Part.Choose choose = Chooser(projection);
        bool hideCaption = fitted.Exists(static fit => fit.Caption <= 0f);
        View CardAt(OutlineRow<(T Item, Item<T> Face)> row, int index, int span) {
            BoxSizing sizing = fitted.Map(fit => new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Points(fit.Height))))
                .IfNone(() => gallery.RowHeight.Map(height => new BoxSizing(Sizing.Fill, new Sizing.Fixed(height(span))))
                    .IfNone(BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Clamped((float)Aspect * span) }));
            OutlineRow<(T Item, Item<T> Face)> shown = hideCaption
                ? row with { Item = (row.Item.Item, row.Item.Face with { Name = "", Note = None, Value = None, On = None, Actions = [] }) }
                : row;
            View card = Carded(shown, index, sizing, new Look(StyleRole.Card), footprint: span > 1 ? hero : tile, policy: gallery.Footprint);
            return card with { Spoken = card.Spoken with { Label = row.Item.Face.Name } };
        }

        return !gallery.FillOdd && Added.IsNone && projection.Flat
            ? new Scroll(PhysicalAxis.Vertical, choose.Listed(PhysicalAxis.Vertical, key => projection.ByKey.Find(key)
                .Map(entry => CardAt(entry.Row, entry.Index, 1)).IfNone(static () => new Layers())) with {
                Across = columns,
                Extent = new Metric.Points(float.Max(1f, tile.Height)),
                Anchor = Selection.Of(Chosen).Lead,
                Style = spacing,
                Align = UnitPoint.Center,
                Behavior = Transfers(choose) with { Part = Disabled ? None : Some<Part>(choose) },
            }).Grown()
            : choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
                new Flex(PhysicalAxis.Vertical, projection.Sectioned(section => new Grid(columns, [section.Map((row, index) => {
                    int span = gallery.FillOdd && count >= 2 && index is 0 && (int.IsOddInteger(section.Count) || !Find.Terms.IsEmpty) ? 2 : 1;
                    View card = CardAt(row, index, span);
                    return member(card with { BoxSizing = card.BoxSizing with { Span = new CellSpan(span, 1) } }, row.Key);
                })]) { Style = spacing, Align = UnitPoint.Center }.Stretched(PhysicalAxis.Horizontal)) + Addition.ToSeq()) {
                    Gap = Gap.Group,
                    Style = spacing,
                    Align = UnitPoint.Center,
                }.Stretched(PhysicalAxis.Horizontal)) {
                Behavior = Transfers(choose),
            }.Grown());
    }

    private View Sheets(Projection projection, Context context, Arrangement.Sheets sheets) {
        SolvedTheme theme = context.Theme;
        float rail = theme.Points(Gap.Cell);
        float labelRoom = 7f * theme.Control;
        Option<Side> callout = sheets.Callout.Map(side => side.Axis == PhysicalAxis.Horizontal && context.Width < labelRoom * 2f + rail
            ? Side.Bottom : side);
        bool beside = callout.Exists(static side => side.Axis == PhysicalAxis.Horizontal);
        float offered = callout == sheets.Callout ? context.Width * (float)sheets.WidthShare : context.Width;
        float width = float.Min(theme.Points(sheets.Width), beside ? float.Min(offered, context.Width - labelRoom - rail) : offered);
        return ProjectedCard.Fit(sheets.Aspect, sheets.Tilt, new SKSize(width, float.PositiveInfinity))
            .Map(projected => DrawSheets(projection, theme, sheets, projected, callout))
            .IfNone(() => Listed(projection, context, new Arrangement.List()));
    }

    private View DrawSheets(Projection projection, SolvedTheme theme, Arrangement.Sheets sheets, ProjectedCard projected, Option<Side> callout) {
        float footprint = projected.Size.Height;
        float pitch = sheets.Pitch.Clamped(footprint, theme);
        float rise = sheets.Rise.Map(theme.Points).IfNone(0f);
        float beat = theme.Points(Gap.Row);
        float dot = theme.Points(Gap.Cell);
        BoxSizing marker = FixedSize(new SKSize(dot, dot));
        Stroke guide = new(new ColorValue.Ink(Ink.Soft)) {
            Patterns = PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq(),
        };
        View rail = new Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center,
            new Mark(new Figure.Path([new Vector2(0f, (float)Fraction.Half), new Vector2(1f, (float)Fraction.Half)])) {
                Style = new(StyleRole.Line) { Rules = new([(StyleRole.Line, new ViewStyle { Strokes = Seq(guide) })]) },
            }.Grown())) { BoxSizing = marker };
        Look stack = new(StyleRole.Sheets) {
            Rules = new([(StyleRole.Sheets, ViewStyle.Unpainted with {
                Lengths = [(StyleLength.Gap, new Metric.Points(0f))],
            })]),
        };
        Option<Selection> selection = Chosen.Bind(static bound => bound.Value);
        Part.Choose choose = Chooser(projection) with { Toggles = selection.Exists(static held => held is Selection.Many) };
        return choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
            new Flex(PhysicalAxis.Vertical, projection.Sectioned(section => new Flex(PhysicalAxis.Vertical,
                section.Map((row, index) => member(Sheet(row, index, section.Count), row.Key))) { Style = stack }.Stretched(PhysicalAxis.Horizontal))
                + Addition.ToSeq()) { BoxSizing = BoxSizing.Content with { Width = Sizing.Fill } }) {
            Behavior = Transfers(choose),
        }.Grown());

        View Sheet(OutlineRow<(T Item, Item<T> Face)> row, int index, int count) {
            Item<T> face = row.Item.Face;
            Snapshot<T> held = Held([row.Item.Item]);
            bool open = selection.Map(current => current.Holds(row.Key)).IfNone(() => Opened(row.Key));
            bool near = Hover.Exists(key => key.Within(row.Key));
            View tile = Carded(row, index, BoxSizing.Content, new Look(StyleRole.Card) {
                States = open ? [StyleState.Chosen] : near ? [StyleState.Hovered] : [],
            });
            View projectedTile = projected.Drawn(tile, lift: near ? rise : 0f);
            View caption = new Flex(PhysicalAxis.Horizontal, new Layers {
                Style = new(face.Omitted ? StyleRole.Ring : StyleRole.Handle),
                BoxSizing = marker,
            }, new Flex(PhysicalAxis.Vertical, Seq(Captioned(held, face, new Text(face.Name) { Role = TypeRole.Label, MaxLines = 2 }))
                + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note, MaxLines = 2 }).ToSeq()) {
                Gap = Gap.Inner,
            }.Stretched(PhysicalAxis.Horizontal)) { Align = UnitPoint.Center, Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
            View header = callout.Map(side => new Flex(side.Axis, side.Map(
                near: Seq(caption, rail, projectedTile), far: Seq(projectedTile, rail, caption),
                top: Seq(caption, projectedTile), bottom: Seq(projectedTile, caption))) { Align = UnitPoint.Center, Gap = Gap.Inner }
                .Stretched(PhysicalAxis.Horizontal)).IfNone(projectedTile);
            bool stackedCaption = callout.Exists(static side => side.Axis == PhysicalAxis.Vertical);
            float extent = open || stackedCaption || index == count - 1 ? float.Max(footprint, pitch) : pitch;
            View shown = new Flex(PhysicalAxis.Vertical, header) {
                BoxSizing = new BoxSizing(Sizing.Fill, stackedCaption ? Sizing.Content : new Sizing.Fixed(new Metric.Points(extent))),
            };
            Seq<View> body = open ? Bodied(face, held, row.Key, Layout, Relaid, Pictures) + Removal(row).ToSeq() : [];
            return new Flex(PhysicalAxis.Vertical, shown.Cons(body)) {
                Style = new(StyleRole.ListRow) {
                    States = face.Omitted ? [StyleState.Muted] : [],
                    Rules = new([(StyleRole.ListRow, new ViewStyle {
                        Lengths = [(StyleLength.Inset, new Metric.Points(0f)), (StyleLength.Extent, new Metric.Points(0f))],
                    })]),
                },
                Behavior = tile.Behavior,
                Spoken = tile.Spoken with { Expanded = face.Body.IsEmpty ? None : Some(open) },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        }
    }

    // --- [CARDS]

    internal static View Card(Item<T> face, Snapshot<T> held, Seq<View> body, Option<Shortcut> shortcut,
        Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures, Option<View> caption, Option<Look> overlay = default, UnitPoint? alignment = null,
        Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default, Option<View> pictureOverride = default)
        => new Layers(
            (pictureOverride || face.Picture.Map(picture => LivePicture.Pictured(picture, pictures, footprint, policy)))
                .IfNone(() => new Layers { Style = new(StyleRole.Well) }).Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq<View>(new Flex(PhysicalAxis.Horizontal,
                    shortcut.Map(static key => (View)new Text(key.Spelled) { Style = new(StyleRole.Badge), VerticalAlignment = Fraction.Half }).ToSeq()
                    + face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
                    + caption.ToSeq()
                    + Caption(face.Reading, TypeRole.Value)
                    + face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Form = ControlForm.Gauge }).ToSeq()
                    + face.On.Map(on => Form.Control(on, held)).ToSeq()) { Align = UnitPoint.Leading })
                + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note }).ToSeq()
                + face.Value.Map(value => Form.Control(value, held)).ToSeq()
                + body
                + Actioned(face.Actions, held)) {
                Key = overlay.Map(static _ => s_caption),
                Style = overlay.IfNone(static () => new Look(StyleRole.OverlayCaption)),
                Align = alignment ?? UnitPoint.Bottom,
            }.Grown()) {
            Style = new(StyleRole.Card),
            Spoken = Accessible.Derived with { Label = face.Name, Help = face.Note, Shortcut = shortcut },
        };
}
