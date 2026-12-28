using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record CollectionView<T> where T : notnull {
    private static readonly Key s_caption = new Key.Named(nameof(StyleRole.OverlayCaption));

    private View Captioned(Snapshot<T> held, Item<T> face, View caption)
        => (from rename in Renamed
            from item in held.Targets.Head
            select TextField.Inline(caption, new Bound<string>(Identity(item), face.Name, Some(face.Name), edit => rename(item, edit)) { Settable = true, Format = Items.Format }))
            .IfNone(caption);

    internal View Carded(CollectionRows<T> projection, OutlineRow<CollectionItem<T>> row, int index, BoxSizing sizing, ElementStyle style, Arrangement.Frames? film = null,
        Option<ElementStyle> overlay = default, Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default, Option<View> pictureOverride = default, bool captioned = true) {
        Snapshot<T> held = Held(row);
        Item<T> face = row.Item.Face;
        Option<Shortcut> shortcut = !Disabled && Numbered && index is >= 0 and < 9
            ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None })
            : None;
        bool callout = Arrangement is Arrangement.Sheets { Callout.IsSome: true };
        Option<View> caption = !callout && captioned ? Some(Captioned(held, face, new Text(face.Name) { Role = TypeRole.Label, MaxLines = 1 })) : None;
        Seq<View> body = Arrangement is not Arrangement.Sheets ? Bodied(face, held, row.Key, Layout, Relaid, Pictures) : [];
        Item<T> shown = (captioned, callout || Arrangement is Arrangement.Sheets || film is { CaptionMin.IsSome: true }) switch {
            (false, _) => face with { Note = None, Value = None, On = None, Actions = [] },
            (true, true) => face with { Actions = [], Note = callout ? None : face.Note },
            (true, false) => face,
        };
        View card = Card(shown, held, body, shortcut, Pictures, caption, overlay, film?.CaptionAlignment, footprint, policy, pictureOverride);
        return card with {
            BoxSizing = sizing,
            Style = style,
            Behavior = card.Behavior with { Menu = Acting(projection, face.Actions, row) },
            Spoken = card.Spoken with { Role = AccessRole.ListItem, Collection = row.Access(hierarchical: false, projection.Selected.Contains(row.Key)) },
        };
    }

    private View Gallery(CollectionRows<T> projection, Context context, Arrangement.Gallery gallery) {
        Seq<OutlineRow<CollectionItem<T>>> rows = projection.Rows;
        float basis = gallery.Tile.Based(context.Theme.Control * (float)Aspect, context.Width, context.Theme);
        float gap = gallery.Spacing.Map(context.Theme.Points).IfNone(context.Theme.Points(Gap.Group));
        Option<(int Columns, float Width, float Height, float Caption)> fitted = gallery.Fit.Filter(_ => !rows.IsEmpty)
            .Map(fit => {
                float height = context.Theme.Points(fit.Height);
                float caption = context.Theme.Points(fit.Caption);
                float aspect = (float)fit.Aspect;
                float Across(int cols) => (context.Width - gap * (cols - 1)) / cols;
                float Down(int cols) {
                    int lines = (rows.Count - 1) / cols + 1;
                    return ((height - gap * (lines - 1)) / lines - caption) * aspect;
                }

                int Crossing(int low, int high) {
                    int mid = low + (high - low + 1) / 2;
                    return low == high ? low : Across(mid) >= Down(mid) ? Crossing(mid, high) : Crossing(low, mid - 1);
                }

                int cross = Across(1) < Down(1) ? 1 : Crossing(1, rows.Count);
                int left = (rows.Count - 1) / ((rows.Count - 1) / cross + 1) + 1;
                return Seq(1, left, cross, int.Min(rows.Count, cross + 1)).Distinct().Map(cols => {
                    float w = float.Max(0f, float.Min(Across(cols), Down(cols)));
                    return (Columns: cols, Width: w, Height: w / aspect + caption, Caption: caption);
                }).MaxBy(static grid => grid.Width);
            });
        int count = fitted.Map(static fit => fit.Columns).IfNone(() => basis > 0f
            ? int.Clamp(int.CreateSaturating(context.Width / basis), 1, int.Max(1, rows.Count))
            : 1);
        Sizing track = fitted.Map<Sizing>(static fit => new Sizing.Fixed(new StyleLength(fit.Width))).IfNone(Sizing.Fill);
        Tracks columns = new(toSeq(Enumerable.Repeat(track, count)));
        ElementStyle spacing = gallery.Spacing.Map(metric => ElementStyle.Styled(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, metric)] })).IfNone(ElementStyle.None);
        float cellWidth = fitted.Map(static fit => fit.Width).IfNone(() => float.Max(1f, Extents.WithoutGaps(context.Width, gap, count) / count));
        SKSize Tile(int span) {
            float width = span * cellWidth + (span - 1) * gap;
            return new(width, fitted.Map(static fit => fit.Height)
                .IfNone(() => gallery.RowHeight.Map(height => context.Theme.Points(height(span))).IfNone(width / ((float)Aspect * span))));
        }

        SKSize tile = Tile(1);
        SKSize hero = count >= 2 && gallery.FillOdd ? Tile(2) : tile;
        Part.Choose choose = Chooser(projection);
        bool hideCaption = fitted.Exists(static fit => fit.Caption <= 0f);
        View CardAt(OutlineRow<CollectionItem<T>> row, int index, int span) {
            BoxSizing sizing = fitted.Map(fit => new BoxSizing(Sizing.Fill, new Sizing.Fixed(new StyleLength(fit.Height))))
                .IfNone(() => gallery.RowHeight.Map(height => new BoxSizing(Sizing.Fill, new Sizing.Fixed(height(span))))
                    .IfNone(BoxSizing.Content with { Width = Sizing.Fill, Aspect = Factor.Clamped((float)Aspect * span) }));
            return Carded(projection, row, index, sizing, new ElementStyle(StyleRole.Card), footprint: span > 1 ? hero : tile, policy: gallery.Footprint, captioned: !hideCaption);
        }

        return !gallery.FillOdd && Added.IsNone && projection.Flat
            ? new Scroll(PhysicalAxis.Vertical, choose.Listed(PhysicalAxis.Vertical, key => projection.ByKey.Find(key)
                .Map(entry => CardAt(entry.Row, entry.Index, 1)).IfNone(static () => new Layers())) with {
                Across = columns,
                Extent = new StyleLength(float.Max(1f, tile.Height)),
                Anchor = Selection.Of(Chosen).Lead,
                Style = spacing,
                Align = UnitPoint.Center,
                Spoken = CollectionSpeech(choose, AccessRole.List, PhysicalAxis.Vertical),
                Behavior = Transfers(choose, ownsChoice: true),
            }).Grown()
            : choose.Drawn(member => new Scroll(PhysicalAxis.Vertical,
                new Flex(PhysicalAxis.Vertical, projection.Sectioned(section => new Grid(columns, [section.Map((row, index) => {
                    int span = gallery.FillOdd && count >= 2 && index is 0 && (int.IsOddInteger(section.Count) || !Find.Terms.IsEmpty) ? 2 : 1;
                    View card = CardAt(row, projection.ByKey[row.Key].Index, span);
                    return member(card with { BoxSizing = card.BoxSizing with { Span = new CellSpan(span, 1) } }, row.Key);
                })]) { Style = spacing, Align = UnitPoint.Center }.Stretched(PhysicalAxis.Horizontal)) + Addition(context.Format.Culture).ToSeq()) {
                    Gap = Gap.Group,
                    Style = spacing,
                    Align = UnitPoint.Center,
                }.Stretched(PhysicalAxis.Horizontal)) {
                Behavior = Transfers(choose),
                Spoken = CollectionSpeech(choose, AccessRole.List, PhysicalAxis.Vertical),
            }.Grown());
    }

    private View Sheets(CollectionRows<T> projection, Context context, Arrangement.Sheets sheets) {
        SolvedTheme theme = context.Theme;
        float rail = theme.Points(Gap.Cell);
        float labelRoom = 7f * theme.Control;
        Option<Side> callout = sheets.Callout.Map(side => side.Axis == PhysicalAxis.Horizontal && context.Width < labelRoom * 2f + rail
            ? Side.Bottom : side);
        bool beside = callout.Exists(static side => side.Axis == PhysicalAxis.Horizontal);
        float offered = callout == sheets.Callout ? context.Width * (float)sheets.WidthShare : context.Width;
        float width = float.Min(theme.Points(sheets.Width), beside ? float.Min(offered, context.Width - labelRoom - rail) : offered);
        return ProjectedCard.Fit(sheets.Aspect, sheets.Tilt, new SKSize(width, float.PositiveInfinity))
            .Map(projected => DrawSheets(projection, context, sheets, projected, callout))
            .IfNone(() => Listed(projection, context, new Arrangement.List()));
    }

    private View DrawSheets(CollectionRows<T> projection, Context context, Arrangement.Sheets sheets, ProjectedCard projected, Option<Side> callout) {
        SolvedTheme theme = context.Theme;
        float footprint = projected.Size.Height;
        float pitch = sheets.Pitch.Clamped(footprint, theme);
        float rise = sheets.Rise.Map(theme.Points).IfNone(0f);
        float beat = theme.Points(Gap.Row);
        float dot = theme.Points(Gap.Cell);
        BoxSizing marker = BoxSizing.Fixed(new SKSize(dot, dot));
        Stroke guide = new(new ColorValue.Ink(Ink.Soft)) {
            Patterns = PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq(),
        };
        View rail = new Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center,
            new Mark(new Figure.Path([new Vector2(0f, (float)Fraction.Half), new Vector2(1f, (float)Fraction.Half)])) {
                Style = ElementStyle.Styled(StyleRole.Line, new ViewStyle { Strokes = Seq(guide) }),
            }.Grown())) { BoxSizing = marker };
        ElementStyle stack = ElementStyle.Styled(StyleRole.Sheets, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, new StyleLength(0f))] });
        Option<Selection> selection = Chosen.Bind(static bound => bound.Value);
        Part.Choose choose = Chooser(projection) with { Toggles = ToggleOnPress || selection.Exists(static held => held is Selection.Many) };
        bool IsOpen(Key key) => selection.IsSome ? projection.Selected.Contains(key) : Opened(key);
        return new Scroll(PhysicalAxis.Vertical, choose.Drawn(member => projection.Window(Addition(context.Format.Culture),
            (row, index, count) => member(Sheet(row, index, count), row.Key), (row, index, count) => {
                bool open = IsOpen(row.Key);
                float baseExtent = open || index == count - 1 ? float.Max(footprint, pitch) : pitch;
                return open ? baseExtent + row.Item.Face.Body.Count * theme.Control * 2f : baseExtent;
            }, pitch) with { Anchor = selection.Bind(static held => held.Lead), Style = stack }) with {
            Behavior = Transfers(choose, ownsChoice: true),
            Spoken = CollectionSpeech(choose, AccessRole.List, PhysicalAxis.Vertical),
        }).Grown();

        View Sheet(OutlineRow<CollectionItem<T>> row, int index, int count) {
            Item<T> face = row.Item.Face;
            Snapshot<T> held = Held(row);
            bool open = IsOpen(row.Key);
            bool near = Hover.Exists(key => key.Within(row.Key));
            View tile = Carded(projection, row, projection.ByKey[row.Key].Index, BoxSizing.Content, new ElementStyle(StyleRole.Card) {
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
                BoxSizing = new BoxSizing(Sizing.Fill, stackedCaption ? Sizing.Content : new Sizing.Fixed(new StyleLength(extent))),
            };
            Seq<View> body = open ? Bodied(face, held, row.Key, Layout, Relaid, Pictures) + Removal(row, context.Format.Culture).ToSeq() : [];
            return new Flex(PhysicalAxis.Vertical, shown.Cons(body)) {
                Style = ElementStyle.Styled(StyleRole.ListRow, new ViewStyle {
                    Lengths = [(LengthProperty.Inset, new StyleLength(0f)), (LengthProperty.Extent, new StyleLength(0f))],
                }) with { States = face.Omitted ? [StyleState.Muted] : [] },
                Behavior = tile.Behavior,
                Spoken = tile.Spoken with { Expanded = face.Body.IsEmpty ? None : Some(open) },
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            };
        }
    }

    internal static View Card(Item<T> face, Snapshot<T> held, Seq<View> body, Option<Shortcut> shortcut,
        Func<ItemPicture.Live, Option<Fin<ImageSource>>> pictures, Option<View> caption, Option<ElementStyle> overlay = default, UnitPoint? alignment = null,
        Option<SKSize> footprint = default, Option<FootprintPolicy> policy = default, Option<View> pictureOverride = default)
        => new Layers(
            (pictureOverride || face.Picture.Map(picture => LivePicture.Pictured(picture, pictures, footprint, policy)))
                .IfNone(() => new Layers { Style = StyleRole.Well }).Grown(),
            new Flex(PhysicalAxis.Vertical,
                Seq<View>(new Flex(PhysicalAxis.Horizontal,
                    shortcut.Map(static key => CommandAppearance.Badge(key.Spelled)).ToSeq()
                    + face.Icon.Map(static icon => (View)new Glyph(icon)).ToSeq()
                    + caption.ToSeq()
                    + Caption(face.Reading, TypeRole.Value)
                    + face.Progress.Map(static progress => (View)new ProgressIndicator(progress) { Kind = ControlKind.Gauge }).ToSeq()
                    + face.On.Map(on => Form.Control(on, held)).ToSeq()) { Align = UnitPoint.Leading })
                + face.Note.Map(static note => (View)new Text(note) { Role = TypeRole.Note }).ToSeq()
                + face.Value.Map(value => Form.Control(value, held)).ToSeq()
                + body
                + Actioned(face.Actions, held)) {
                Key = overlay.Map(static _ => s_caption),
                Style = overlay.IfNone(static () => new ElementStyle(StyleRole.OverlayCaption)),
                Align = alignment ?? UnitPoint.Bottom,
            }.Grown()) {
            Style = StyleRole.Card,
            Spoken = Accessible.Derived with { Label = face.Name, Help = face.Note, Shortcut = shortcut },
        };
}
