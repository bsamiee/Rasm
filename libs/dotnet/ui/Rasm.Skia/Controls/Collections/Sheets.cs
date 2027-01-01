using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Sheets<T>(CollectionView<T> Collection, CollectionRows<T> Rows, Arrangement.Sheets Layout) where T : notnull {
    internal View Build(BuildContext context) {
        SolvedTheme theme = context.Theme;
        float rail = theme.Points(Gap.Cell) + 2f * theme.Points(Gap.Inner);
        float labelRoom = theme.Points(Layout.CalloutWidth);
        Option<Side> callout = Layout.Callout.Exists(side => side.Axis == PhysicalAxis.Horizontal && context.Width < labelRoom * 2f + rail) ? Layout.CompactCallout : Layout.Callout;
        bool beside = callout.Exists(static side => side.Axis == PhysicalAxis.Horizontal);
        float offered = callout == Layout.Callout ? context.Width * (float)Layout.WidthShare : context.Width;
        float width = float.Min(theme.Points(Layout.Width), beside ? float.Min(offered, context.Width - labelRoom - rail) : offered);
        return ProjectedCard.Fit(Layout.Aspect, Layout.Tilt, new SKSize(width, float.PositiveInfinity))
            .Map(projected => Stacked(context, projected, callout))
            .IfNone(() => new ListRows<T>(Collection, Rows, new Arrangement.List()).Build(context));
    }

    private View Stacked(BuildContext context, ProjectedCard projected, Option<Side> callout) {
        SolvedTheme theme = context.Theme;
        float footprint = projected.Size.Height;
        float pitch = Layout.Pitch.Based(footprint, footprint, theme);
        float rise = Layout.Rise.Map(theme.Points).IfNone(0f);
        float beat = theme.Points(Gap.Row);
        float dot = theme.Points(Gap.Cell);
        BoxSizing marker = BoxSizing.Fixed(new SKSize(dot, dot));
        View rail = new View.Plotted(PlotPlane.Cartesian.Unit,
            new View.Mark(Figure.Grid.At(PhysicalAxis.Vertical, (float)Fraction.Half)) {
                Style = ElementStyle.Styled(StyleRole.Line, new ViewStyle {
                    Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Soft)) {
                        Patterns = PathEffect.Dash.Validated([beat, beat]).ToOption().Map(static dash => Seq<PathEffect>(dash)).ToSeq(),
                    }),
                }),
            }.Grown()) { BoxSizing = marker };
        ElementStyle stack = ElementStyle.Styled(StyleRole.Sheets, ViewStyle.Unpainted with { Lengths = [(LengthProperty.Gap, new StyleLength(0f))] });
        bool under = callout.Exists(static side => side.Axis == PhysicalAxis.Vertical);
        Option<Selection> selection = Collection.Chosen.Bind(static bound => bound.Value);
        Interaction.Choose choose = Collection.Chooser(Rows);
        return new View.Scroll(PhysicalAxis.Vertical, choose.Drawn(member => Collection.Windowed(Rows,
            (row, last) => member(Sheet(row, last), row.Key), (row, last) => IsOpen(row.Key) ? Extent(full: true) + row.Item.BodyHeight(context) : Extent(last), pitch) with {
            Anchor = selection.Bind(static held => held.Lead),
            Style = stack,
        }) with {
            Accessibility = Collection.CollectionSpeech(choose, AccessibilityRole.List, PhysicalAxis.Vertical),
        }) { KeepsEnd = Collection.Follows, Behavior = Collection.Transfers(Rows) }.Grown();

        bool IsOpen(Key key) => selection.IsSome ? Collection.Selected.Contains(key) : Collection.Opened(key);
        float Extent(bool full) => full ? float.Max(footprint, pitch) : pitch;

        View Sheet(OutlineRow<CollectionItem<T>> row, bool last) {
            ItemViews<T> item = new(Collection, Rows, row);
            bool open = IsOpen(row.Key);
            bool near = Collection.Hover.Exists(key => key.Within(row.Key));
            View tile = item.Card(item.Pictured(policy: Layout.Footprint), callout.IsNone ? Some(item.Name()) : None, item.Toggle, (callout.IsNone ? item.Note.ToSeq() : []) + item.Value.ToSeq()) with {
                Style = new(StyleRole.Card) { States = open ? [StyleState.Chosen] : near ? [StyleState.Hovered] : [] },
            };
            View projectedTile = projected.Drawn(tile, lift: near ? rise : 0f);
            View header = callout.Map(side => {
                View caption = new View.Flex(PhysicalAxis.Horizontal, new View.Layers {
                    Style = new(item.Face.Omitted ? StyleRole.Ring : StyleRole.Handle),
                    BoxSizing = marker,
                }, new View.Flex(PhysicalAxis.Vertical, item.Name(lines: 2).Cons(item.Note.ToSeq())) {
                    Gap = Gap.Inner,
                }.Stretched(PhysicalAxis.Horizontal)) { Align = UnitPoint.Center, Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
                return new View.Flex(side.Axis, side.Map(
                    leading: Seq(caption, rail, projectedTile), trailing: Seq(projectedTile, rail, caption),
                    top: Seq(caption, projectedTile), bottom: Seq(projectedTile, caption))) { Align = UnitPoint.Center, Gap = Gap.Inner }
                    .Stretched(PhysicalAxis.Horizontal);
            }).IfNone(projectedTile);
            return new View.Flex(PhysicalAxis.Vertical, [
                new View.Flex(PhysicalAxis.Vertical, header) {
                    BoxSizing = new BoxSizing(Sizing.Fill, under ? Sizing.Content : new Sizing.Fixed(new StyleLength(Extent(open || last)))),
                },
                .. open ? item.Body.ToSeq() + item.Removal.ToSeq() : [],
            ]) {
                Style = ElementStyle.Styled(StyleRole.ListRow, new ViewStyle {
                    Lengths = [(LengthProperty.Inset, new StyleLength(0f)), (LengthProperty.Extent, new StyleLength(0f))],
                }) with { States = item.Face.Marks },
                Behavior = tile.Behavior,
                Accessibility = tile.Accessibility with { Expanded = item.Face.Body.IsEmpty ? None : Some(open) },
                Width = Sizing.Fill,
            };
        }
    }
}
