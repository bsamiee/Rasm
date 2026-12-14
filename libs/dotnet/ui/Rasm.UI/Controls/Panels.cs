using System.Numerics;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using SuperLinq;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Panel(string Title, Seq<View> Body) {
    private static readonly Seq<StyleState> s_signals = [StyleState.Faulted, StyleState.Warning, StyleState.Success];

    public Option<string> Subtitle { get; init; }
    public Option<GlyphSource> Glyph { get; init; }
    public Seq<View> Actions { get; init; }
    public Option<TextField> Search { get; init; }

    public View Drawn {
        get {
            Seq<View> icon = Icon(Glyph).Strict();
            return new View.Choice(PhysicalAxis.Horizontal, [
                new View.Flex(PhysicalAxis.Vertical,
                    Seq<View>(Header(icon, Title, Subtitle, Actions))
                    + Search.Map(static entry => (entry with { Glyph = entry.Glyph | Some(StyleRole.Magnifier) }).Drawn).ToSeq()
                    + Seq(Body.IsEmpty ? new View.Box { Height = Sizing.Grow.Unit } : Scrolled(Body))).Grown,
                new View.Flex(PhysicalAxis.Vertical, [icon.Head.IfNone(() => new View.Text([Title]) { MaxLines = 1 })]) {
                    Height = Sizing.Grow.Unit,
                },
            ]) {
                Role = StyleRole.Panel,
                Accessible = new Accessible { Role = AccessRole.Group, Label = Title },
            }.Grown;
        }
    }

    internal static View.Flex Header(Seq<View> leading, string title, Option<string> subtitle, Seq<View> trailing)
        => new(PhysicalAxis.Horizontal,
            leading
            + Seq<View>(new View.Flex(PhysicalAxis.Vertical,
                Seq<View>(new View.Text([title]) { MaxLines = 1, Accessible = new Accessible { Role = AccessRole.Heading } })
                + subtitle.Map(static text => (View)new View.Text([text]) { Role = StyleRole.Caption, MaxLines = 1 }).ToSeq()) {
                Width = Sizing.Grow.Unit,
                Align = UnitPoint.Center,
            })
            + trailing) {
            Role = StyleRole.Header,
            Width = Sizing.Grow.Unit,
        };

    internal static Seq<View> Icon(Option<GlyphSource> glyph) => glyph.Map(static art => (View)new View.Glyph(art) { Align = UnitPoint.Center }).ToSeq();

    internal static Option<View> StatusGlyph(HashSet<StyleState> states)
        => states.Contains(StyleState.Busy)
            ? Some(Progress.Ring(None) with { Align = UnitPoint.Center })
            : s_signals.Find(states.Contains).Map(static signal => (View)new View.Box { Role = StyleRole.Status, States = [signal], Align = UnitPoint.Center });

    internal static View Scrolled(Seq<View> content)
        => content.Head.Filter(only => content.Count is 1 && only.Height.Exists(static sizing => sizing.Stretches))
            .IfNone(() => new View.Scroll(PhysicalAxis.Vertical, new View.Flex(PhysicalAxis.Vertical, content) { Width = Sizing.Grow.Unit }).Grown);
}

public sealed record Section(string Title, Seq<View> Content) {
    public Option<GlyphSource> Glyph { get; init; }
    public Option<string> Summary { get; init; }
    public Seq<View> Actions { get; init; }
    public bool Expanded { get; init; } = true;
    public Option<Func<Edit<bool>, IO<Unit>>> Edited { get; init; }

    public View Drawn
        => new Disclosure(
            Panel.Header(Panel.Icon(Glyph), Title, None, Summary.Filter(_ => !Expanded).Map(static summary => (View)new View.Text([summary]) { Role = StyleRole.Caption, MaxLines = 1, Align = UnitPoint.Center }).ToSeq() + Actions),
            new View.Flex(PhysicalAxis.Vertical, Content) { Width = Sizing.Grow.Unit },
            Expanded) {
            Edited = Edited,
        }.Drawn with {
            Role = StyleRole.Section,
            Accessible = new Accessible { Role = AccessRole.Group, Label = Title },
        };
}

public sealed record Card(string Title) {
    public Option<string> Subtitle { get; init; }
    public Option<GlyphSource> Glyph { get; init; }
    public Option<View> Media { get; init; }
    public Seq<View> Content { get; init; }
    public Seq<DialogAction> Actions { get; init; }
    public HashSet<StyleState> States { get; init; }

    public View Drawn
        => new View.Flex(PhysicalAxis.Vertical,
            Media.ToSeq()
            + Seq<View>(Panel.Header(Panel.Icon(Glyph), Title, Subtitle, Panel.StatusGlyph(States).ToSeq()) with { Role = None })
            + Content
            + DialogAction.Footer(Actions, unit)) {
            Role = StyleRole.Card,
            Width = Sizing.Grow.Unit,
            States = States,
            Accessible = new Accessible { Role = AccessRole.Group, Label = Title },
        };
}

public sealed record Disclosure(View Header, View Content, bool Expanded) {
    public Option<Func<Edit<bool>, IO<Unit>>> Edited { get; init; }
    public StyleRole Role { get; init; } = StyleRole.Header;

    private static readonly View s_blank = Face(open: false) with { Opacity = Fraction.MinValue };

    public View Drawn
        => new View.Flex(PhysicalAxis.Vertical,
            Seq(Edited.Match(
                    Some: edited => new Part.Press(_ => edited(Edit.Of(EditPhase.Commit, !Expanded))).Drawn(new View.Flex(PhysicalAxis.Horizontal, [Face(Expanded), Header]) {
                        Accessible = new Accessible { Role = AccessRole.Disclosure, Expanded = Expanded },
                    }),
                    None: () => Header) with {
                Role = Role,
                Width = Sizing.Grow.Unit,
                Sticks = PhysicalAxis.Vertical,
            })
            + (Expanded ? Seq(Content) : [])) {
            Width = Sizing.Grow.Unit,
        };

    internal static View Chevron(Option<bool> open, Option<IO<Unit>> toggle)
        => (from shown in open
            let chevron = Face(shown) with { Accessible = new Accessible { Role = AccessRole.Disclosure, Expanded = shown } }
            select toggle.Map(run => new Part.Press(_ => run).Drawn(chevron)).IfNone(chevron)).IfNone(s_blank);

    private static View.Box Face(bool open) => new() { Role = StyleRole.Chevron, States = open ? [StyleState.Selected] : [], Align = UnitPoint.Center };
}

public sealed record Split(PhysicalAxis Along, Seq<(View Content, Factor Weight)> Panes, Func<Edit<Seq<Factor>>, IO<Unit>> Edited) {
    public View Drawn {
        get {
            double total = Panes.Fold(0d, static (sum, pane) => sum + (float)pane.Weight);
            Seq<View> shared = Panes.Map(pane => {
                Sizing share = new Sizing.Percent(new Fraction((float)((float)pane.Weight / total)));
                return Along.Map(horizontal: pane.Content with { Width = share }, vertical: pane.Content with { Height = share });
            });
            View panes = new View.Flex(Along, shared.Intersperse(View.Divider(Along)).Strict()).Grown;
            return Panes.Count > 1
                ? Divided(new Handles<Seq<Factor>>(Panes.Map(static pane => pane.Weight), Points.Listed(
                    (Seq<Factor> weights) => weights.Map(static weight => (double)(float)weight).Scan(0d, static (sum, weight) => sum + weight).Tail.Init.Map(at => (float)(at / total)),
                    edge => Along.With(new Vector2(0.5f), edge),
                    (_, to) => Some(Along.Of(to)),
                    (_, edges) => toSeq((Seq(0f) + edges.Map(static held => held.Item)).Add(1f).Window(2, pair => Factor.Validated((float)((pair[1] - pair[0]) * total))))
                        .Traverse(static weight => weight).As().ToOption().Map(weights => (weights, edges.Map(static held => held.Key))),
                    static (_, _) => None) with {
                    Removed = static (_, _) => None,
                }, Edited),
                    new PlotPlane.Track(Along, new Axis.Linear(Along.Map(horizontal: AxisRange.Unit, vertical: new AxisRange(1f, 0f)))), panes)
                : panes;
        }
    }

    internal static View Divided<TValue>(Handles<TValue> handles, PlotPlane.Track plane, View content) where TValue : notnull
        => (handles with {
            Points = handles.Points with { Placed = static (_, _, _) => None },
            BackgroundCursor = CursorShape.Default,
            Handle = (_, at) => new View.Pin(plane.Along.Cross.With(at, 0f), new View.Box()) { Span = plane.Along.Cross.With(Vector2.Zero, 1f) },
        }).Drawn(plane, [content]);
}

public sealed record Board<TItem>(Seq<TItem> Items, Func<TItem, Key> Keyed, Func<TItem, View> Face, int Columns) where TItem : notnull {
    public Func<TItem, int> Span { get; init; } = static _ => 1;
    public Func<TItem, int> Rows { get; init; } = static _ => 1;
    public Factor Cell { get; init; } = Factor.Unit;
    public Option<Func<Seq<Key>, Part.Choice>> Choice { get; init; }

    public Fin<View> Drawn {
        get {
            Seq<(Key Key, View Face, int Columns, int Rows)> tiles = Items.Map(item => (Keyed(item), Face(item), int.Max(1, Span(item)), int.Max(1, Rows(item)))).Strict();
            Option<Part.Choice> choice = Choice.Map(made => made(tiles.Map(static tile => tile.Key).Strict()));
            return toSeq(SuperEnumerable.Generate(int.Max(1, Columns), static count => count / 2).TakeWhile(static count => count > 0))
                .Traverse(count => tiles.Traverse(tile => Placed(tile, count)).As().Map(placed => choice.Match(
                    Some: made => made.Drawn(placed, members => Gridded(members, count)),
                    None: () => Gridded(placed, count)))).As()
                .Map(static alternatives => (View)new View.Choice(PhysicalAxis.Horizontal, alternatives) { Width = Sizing.Grow.Unit });
        }
    }

    private Fin<View> Placed((Key Key, View Face, int Columns, int Rows) tile, int count) {
        int columns = int.Min(tile.Columns, count);
        return Factor.Validated(columns * (float)Cell / tile.Rows).Map(aspect => tile.Face with { Key = tile.Key, Spanning = new CellSpan(columns, tile.Rows), Aspect = aspect });
    }

    private static View.Grid Gridded(Seq<View> tiles, int count)
        => new(new Tracks(LanguageExt.Seq.repeat<Sizing>(Sizing.Grow.Unit, count)), [tiles]) {
            Role = StyleRole.Stack,
            Width = Sizing.Grow.Unit,
        };
}
