using System.Globalization;
using System.Numerics;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Arches.Widgets;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchMenu {
    private static Fin<ArchState> Open(ArchState state) => state with { Relatives = Some(state.Type.Family), MenuRow = 0 };

    private static Fin<ArchState> Close(ArchState state) => state with { Relatives = None, MenuRow = 0 };

    public static StateEdit Toggle(WidgetState<ArchState> state) => state.Value.Relatives.IsSome ? state.Press("Close", Close) : state.Press("Family", Open);

    private static readonly Property<ArchState, int> s_scroll = Property.Of(static (ArchState state) => state.MenuRow);

    public static Seq<Command<ArchState>> Keys { get; } = [
        new Update<ArchState>(Open) {
            Name = "Family", Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Spacebar) { Modifiers = KeyModifiers.None }),
            Shown = static state => state.Relatives.IsNone,
        },
        new Update<ArchState>(Close) {
            Name = "Close", Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None }),
            Shown = static state => state.Relatives.IsSome,
        },
    ];

    private static readonly ColorBinding s_accent = GuideDrawing.Mint;
    private static readonly ColorBinding s_ink = GuideDrawing.Ink;
    private static readonly ColorBinding s_quiet = new ColorBinding.Pair(new ColorBinding.Set(new Unicolour("#535961")), new ColorBinding.Set(new Unicolour("#bfc5cb")));
    private static readonly Option<WidgetPaint> s_highlight = WidgetStyleSheet.Tint(s_accent, 0.22d);
    private static readonly ColorBinding s_surface = new ColorBinding.Pair(
        new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, 249d, 250d, 252d)), new ColorBinding.Set(new Unicolour(ColourSpace.Rgb255, 35d, 38d, 42d)));

    public static Widget At(WidgetState<ArchState> state, RhinoViewport viewport) {
        ArchState current = state.Value;
        Arch arch = current.Arch;
        Point3d top = arch.Ring.IsSome ? arch.Facing.Origin + arch.Up * arch.Contour.Max(point => (point - arch.Facing.Origin) * arch.Up) : arch.Top;
        if (!viewport.IsVisible(top))
            return Widget.Empty;

        Point2d screen = viewport.WorldToClient(top);
        double dpi = viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
        Vector2d up = viewport.WorldToClient(top + arch.Up) - screen;
        Vector2d away = up.IsTiny() ? new Vector2d(0d, 24d) : new Vector2d(up.X, -up.Y) * (24d / up.Length);
        Vector2d position = new(double.Clamp(screen.X / dpi + away.X, 20d, double.Max(20d, viewport.Size.Width / dpi - 20d)) - screen.X / dpi,
            screen.Y / dpi - double.Clamp(screen.Y / dpi - away.Y, 30d, double.Max(30d, viewport.Size.Height / dpi - 35d)));
        bool open = current.Relatives.IsSome;
        WidgetPart mark = Handles.Plate(top, position, new Vector2d(34d, 20d)) with {
            Rank = 0,
            Input = new PartInput.Press(Toggle(state)),
            Role = WidgetRole.Content,
            Style = new WidgetStyle {
                PickboxRadius = 1d, Width = Some<Scalar>(0d), Corners = Corners.Round(9f).ThrowIfFail(),
                Fill = WidgetStyleSheet.Tint(new ColorBinding.Inherit(new ThemeKey.Ground(), []), open ? 0.72d : 0d),
                States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Tint(new ColorBinding.Inherit(new ThemeKey.Ground(), []), 0.72d) })),
            },
        };
        Scalar lit = open ? 1d : mark.In(WidgetStyleState.Hover);
        WidgetPart dots = new(Seq(-1d, 0d, 1d).Map(side => (Primitive)new Primitive.Path(
            new ScalarPoint(position.X + side * (5.7d + 1.2d * lit), position.Y, 0d)))) {
            Frame = mark.Frame, Group = Some(mark), Role = WidgetRole.Modified,
            Style = new WidgetStyle {
                Stroke = Some<WidgetPaint>(open ? s_accent : WidgetStyleSheet.Ink), Fill = Some<WidgetPaint>(open ? s_accent : WidgetStyleSheet.Ink),
                Extent = Some(2.96d + 0.4d * lit), Opacity = Some(0.63d + 0.37d * lit), Reveal = WidgetReveal.Always, Width = Some<Scalar>(0d),
            },
        };
        return new Widget(mark, dots).In(viewport) + state.Theme.Filter(_ => open)
            .Map(theme => Strip(state, viewport, theme, top, viewport.Size.Width / dpi)).IfNone(Widget.Empty);
    }

    // --- [CHOICES]

    private static Widget Strip(WidgetState<ArchState> state, RhinoViewport viewport, SolvedTheme theme, Point3d top, double width) {
        ArchState current = state.Value;
        Arch arch = current.Arch;
        double gap = theme.Points(Gap.Row);
        double pad = theme.Points(Gap.Cell);
        double size = theme.Typed(TypeRole.Label).Size;
        double note = theme.Typed(TypeRole.Note).Size;
        double room = double.Max(0d, width - 4d * pad);
        double control = double.Max(theme.Control, size + 2d * gap);
        StateEdit close = state.Press("Close", Close);
        Option<string> reason = WallOpening.Unavailable(state.Document, arch);
        Seq<(StripTile Tile, Seq<Seq<Complex>> Lines)> choices = current.Family.Types.Map(type => {
            Arch view = type == current.Type ? arch : arch with { Shape = arch.Shape.Taking(type) };
            bool selected = type == current.Type;
            WidgetStyle style = Lettered(selected ? s_accent : s_quiet, size, selected);
            Seq<Seq<Complex>> outlines = view.Section.Map(section => toSeq(Range(0, section.Ring.Count)).Map(section.Face))
                .IfNone(() => [view.Shape.Profile.Line.Sampled()]);
            StateEdit choose = state.Press(type.Title, held => (held.Touched, held.Type == type) switch {
                (true, true) => Close(held),
                (true, false) => held.Shaped(held.Arch.Shape.Taking(type)),
                _ => held,
            });
            return (Choice(state.Width(type.Title, size, style), type.Title, type.Help, choose,
                selected ? Widget.Empty : Preview(arch, view, GuideDrawing.Caught), style, selected), outlines.Strict());
        }).Strict();
        double advance = choices.Max(static choice => choice.Tile.Width);
        Vector2d art = new(2d * control, control);
        double inline = 2d * pad + advance + gap + art.X;
        double stacked = 2d * pad + double.Max(advance, art.X);
        double inlineHeight = art.Y + 2d * gap;
        double stackedHeight = inlineHeight + control;
        double Depth(double tile, double high) => high * double.Ceiling(choices.Count / double.Max(1d, double.Floor((room + gap) / (tile + gap))));
        double artRoom = room - 2d * pad - gap - advance;
        bool below = artRoom <= 0d || Depth(stacked, stackedHeight) < Depth(inline, inlineHeight);
        Vector2d illustration = below ? art : new(double.Min(artRoom, art.X), art.Y);
        Seq<Complex> points = choices.Bind(static choice => choice.Lines.Flatten()).Strict();
        double span = 2d * points.Map(static point => double.Abs(point.Real)).Max(0d);
        double lowest = points.MinBy(static point => point.Imaginary).Imaginary;
        double rise = points.MaxBy(static point => point.Imaginary).Imaginary - lowest;
        StripRow forms = new(below ? stackedHeight : inlineHeight, gap, choices.Map(choice => choice.Tile with {
            Width = below ? stacked : inline - art.X + illustration.X,
            Artwork = new StripArtwork(below ? PhysicalAxis.Vertical : PhysicalAxis.Horizontal, illustration, new Vector2d(pad, gap), gap, (at, frame) => {
                double scale = double.Min(span > 0d ? frame.X / span : frame.X, rise > 0d ? frame.Y / rise : frame.Y);
                return choice.Lines.Map(line => (Primitive)new Primitive.Path(line.Map(point =>
                    (ScalarPoint)new Point3d(at.X + point.Real * scale, at.Y + (point.Imaginary - lowest - rise / 2d) * scale, 0d)).Strict())).Strict();
            }),
        }).Strict());
        StripRow families = new(control, gap, toSeq(ArchFamily.Items).Map(family => {
            bool selected = current.Family == family;
            WidgetStyle style = Lettered(selected ? s_accent : s_quiet, note, selected);
            return Choice(2d * pad + state.Width(family.Title, note, style), family.Title, family.Forms,
                state.Press(ArchGuides.Family, _ => family), Widget.Empty, style, selected);
        }).Strict());
        Seq<StripRow> rows = [
            forms,
            .. current.Type.Crowns.Count > 1 || current.Type.Lobes.IsSome ? Seq(Options(state, note, control, gap, pad)) : [],
            families,
            Actions(state, reason, close, note, control, gap, pad),
        ];
        WidgetStyle captionStyle = new() { FontSize = Some<Scalar>(note), Ink = Some<WidgetPaint>(s_quiet), Weight = Font.FontWeight.Normal };
        QuantityFormat format = theme.Host.Format;
        Notation.Spatial length = new();
        string measures = $"{format.Write(length, current.Span)} span · {format.Write(length, current.Rise)} rise";
        double Width(string text) => state.Width(text, note, captionStyle);
        string caption = Seq($"{current.Type.Title} · {measures}", measures).Find(text => Width(text) + 2d * pad <= room).IfNone(current.Type.Title);
        double content = double.Max(Width(caption) + 2d * pad, rows.Map(static row => {
            Seq<double> widths = row.Tiles.Map(static tile => tile.Width);
            return (row.Uniform ? widths.Max(0d) * widths.Count : Enumerable.Sum(widths)) + row.Gap * double.Max(0d, widths.Count - 1);
        }).Max(0d));
        WidgetStyle surface = new() {
            Fill = GuideDrawing.Wash(s_surface, 0.94d, 0.93d),
            Width = Some<Scalar>(1d), Stroke = WidgetStyleSheet.Tint(s_ink, 0.14d), Corners = Corners.Round(8f).ThrowIfFail(),
            Shadow = new WidgetShadow(new Vector2d(0d, -10d), 28d, 0.13d), HaloWidth = 0d,
        };
        return Handles.Strip(viewport, theme, top, (caption, captionStyle),
            new Vector2d(content + 2d * pad, note + 2d * gap), new Vector2d(pad, gap), control + 2d * gap, surface, close, state.Of(s_scroll), rows).ThrowIfFail();
    }

    private static StripRow Options(WidgetState<ArchState> state, double size, double height, double gap, double pad) {
        ArchState current = state.Value;
        ArchFamily family = current.Family;
        WidgetStyle style = Lettered(s_quiet, size, selected: false);
        StateEdit Kept(string name, Func<ArchState, Fin<ArchState>> change) => state.Press(name, held => held.Touched ? change(held).Map(next => next with { Relatives = Some(family) }) : held);
        StripTile Edit(string name, string help, Option<StateEdit> action, Widget preview)
            => Choice(2d * pad + state.Width(name, size, style), name, help, action, preview, style);

        Seq<StripTile> crowns = current.Type.Crowns.Filter(crown => crown != current.Crown)
            .Map(crown => {
                string name = $"{Item.Named(unit, crown).Name} crown";
                return Edit(name, name, Some(Kept(name, held => ArchGuides.Crown.Written(held, crown))),
                    ArchGuides.Crown.Written(current, crown).Map(next => Preview(current.Arch, next.Arch, GuideDrawing.Caught)).IfFail(Widget.Empty));
            });

        StripTile Stepped(int step, string sign) {
            (int to, Option<Error> refusal) = ArchGuides.Lobes.Domain(current).Nearest(current.Lobes + step);
            string named = string.Create(CultureInfo.CurrentCulture, $"{to} lobes");
            return refusal.Match(
                Some: error => Edit(sign, error.Message, None, Widget.Empty),
                None: () => Edit(sign, named, Some(Kept(named, held => ArchGuides.Lobes.Written(held, held.Lobes + step))),
                    ArchGuides.Lobes.Written(current, to).Map(next => Preview(current.Arch, next.Arch, GuideDrawing.Caught)).IfFail(Widget.Empty)) with {
                    Help = new Readout(new ReadoutRun.Value(to, new Notation.Number(0)), new ReadoutRun.Text(" lobes")),
                });
        }

        Seq<StripTile> lobes = current.Type.Lobes.ToSeq().Bind(_ => {
            string count = string.Create(CultureInfo.CurrentCulture, $"{current.Lobes} lobes");
            return Seq(Stepped(-1, "−"), new StripTile(state.Width(count, size, style), count) {
                Style = style with { States = [] },
            }, Stepped(1, "+"));
        });
        return new StripRow(height, gap, (crowns + lobes).Strict());
    }

    private static WidgetStyle Lettered(ColorBinding ink, double size, bool selected) {
        WidgetStyle hot = new() {
            Ink = Some<WidgetPaint>(selected ? ink : s_ink), Stroke = Some<WidgetPaint>(selected ? ink : s_ink),
        };
        return new() {
            Width = Some<Scalar>(1.05d), Stroke = Some<WidgetPaint>(ink), Ink = Some<WidgetPaint>(ink),
            FontSize = Some<Scalar>(size), Weight = selected ? Font.FontWeight.Medium : Font.FontWeight.Normal,
            Fill = WidgetStyleSheet.Tint(ink, 0d), HaloWidth = 0d, PickboxRadius = 0d,
            States = HashMap((WidgetStyleState.Hover, hot), (WidgetStyleState.Focused, hot)),
        };
    }

    private static StripTile Choice(double width, string name, string help, Option<StateEdit> edit, Widget preview, WidgetStyle style, bool selected = false)
        => new(width, name) {
            Input = edit.Match<PartInput>(Some: static run => new PartInput.Press(run), None: static () => new PartInput.Passive()),
            Help = (Readout)help, Preview = preview, UnderlineInset = Conversions.Present(selected, 10d),
            Highlight = edit.IsSome ? s_highlight : None,
            Style = style with { Opacity = Conversions.Present<Scalar>(edit.IsNone, 0.48d) },
        };

    // --- [ACTIONS]

    private static StripRow Actions(WidgetState<ArchState> state, Option<string> opening, StateEdit close, double size, double height, double gap, double pad) {
        ArchState current = state.Value;
        bool stone = current.Arch.Ring.IsSome;
        bool keyed = current.Stone.Keystone;
        bool row = current.Bays > 1;
        StateEdit Run(CommandDefinition command) => new((on, at) => close.Ran(on, at) >> MainLoop.Post((Macro.Of(command) with { FromMenu = true }).Run(state.Document)));
        Fin<ArchState> Stones(ArchState held) => ArchGuides.Ring.Written(held, stone ? 0d : held.Stone.Crown * held.Metres);
        Fin<ArchState> Key(ArchState held) => ArchGuides.Keystone.Written(held, !keyed);
        Fin<ArchState> Bays(ArchState held) => ArchGuides.Bays.Written(held, row ? 1 : 3);
        Fin<ArchState> Pin(ArchState held) => held with { Thrust = !held.Thrust };
        (Option<StateEdit> Edit, Widget Preview, Option<string> Reason) Change(string name, Func<ArchState, Fin<ArchState>> change)
            => change(current).Match(
                Succ: next => (Some(state.Press(name, held => held.Touched ? change(held).Map(changed => changed with { Relatives = None }) : held)),
                    next.Thrust != current.Thrust
                        ? Standing.Of(next.Arch).Map(standing => GuideDrawing.ThrustOf(standing, next.Arch)).IfNone(Widget.Empty)
                        : Preview(current.Arch, next.Arch, s_accent), Option<string>.None),
                Fail: static error => (Option<StateEdit>.None, Widget.Empty, Some(error.Message)));

        Option<string> Requires(string message) => stone ? None : Some(message);
        Seq<(string Name, string Help, Option<string> Reason, Either<CommandDefinition, Func<ArchState, Fin<ArchState>>> Action)> actions = [
            (stone ? "Line only" : "Add stones", stone ? "Take the stones away" : "Lay stones on this line", None,
                Right<CommandDefinition, Func<ArchState, Fin<ArchState>>>(Stones)),
            (keyed ? "Remove keystone" : "Add keystone", keyed ? "Level the crown stone" : "Raise and widen the crown stone", Requires("A line has no stones"),
                Right<CommandDefinition, Func<ArchState, Fin<ArchState>>>(Key)),
            (current.Thrust ? "Hide thrust" : "Show thrust", "Line the weight takes through the stones", Requires("A line carries nothing"),
                Right<CommandDefinition, Func<ArchState, Fin<ArchState>>>(Pin)),
            (row ? "One bay" : "Three bays", row ? "Keep the first arch alone" : "Two more bays beside this one", Requires("A row is laid in stone"),
                Right<CommandDefinition, Func<ArchState, Fin<ArchState>>>(Bays)),
            ("Cut opening", "Cut the wall behind this arch", opening, WallOpening.Definition),
            ("Split stones", "Make each stone a solid, numbered from the left foot", Requires("A line has no stones"), ArchEditing.Stones),
        ];
        WidgetStyle style = Lettered(s_ink, size, selected: false);
        return new StripRow(height, gap, actions.Map(action => {
            (Option<StateEdit> edit, Widget preview, Option<string> reason) = action.Reason.Match(
                Some: static message => (Option<StateEdit>.None, Widget.Empty, Some(message)),
                None: () => action.Action.Match(
                    Left: command => (Some(Run(command)), command == ArchEditing.Stones ? Numbered(current.Arch) : GuideDrawing.Plan(current.Arch), Option<string>.None),
                    Right: change => Change(action.Name, change)));
            return Choice(2d * pad + state.Width(action.Name, size, style), action.Name, reason.IfNone(action.Help), edit, preview, style);
        }).Strict()) { Uniform = true, Divider = new WidgetStyle { Stroke = WidgetStyleSheet.Tint(s_ink, 0.14d), Width = Some<Scalar>(1d), HaloWidth = 0d } };
    }

    private static Widget Preview(Arch before, Arch next, ColorBinding ink)
        => ArchParts.Contour(before, new WidgetStyle {
            Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1d), Dash = (4d, 4d), Opacity = Some<Scalar>(0.51d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
        }) + ArchParts.Faces(next, new WidgetStyle { Stroke = Some<WidgetPaint>(ink), Width = Some<Scalar>(1.7d), Reveal = WidgetReveal.Always });

    private static Widget Numbered(Arch arch) {
        WidgetStyle label = new() {
            Ink = Some<WidgetPaint>(s_ink), Fill = WidgetStyleSheet.Tint(new ColorBinding.Inherit(new ThemeKey.Ground(), []), 0.91d),
            Weight = Font.FontWeight.Semibold, FontSize = Some<Scalar>(11d), Inset = new Vector2d(4d, 2d), Reveal = WidgetReveal.Always,
        };
        Seq<Option<Point3d>> positions = arch.Stood.Bind(bay => bay.Section.ToSeq().Bind(section =>
            ArchGeometry.Faces(bay, section).Map(face => Load.Region(face, 1d).Map(load => bay.At(load.At)).ToOption())));
        return new Widget(positions.Map((position, index) => position.Map(point => new WidgetPart(
            new Primitive.Label((index + 1).ToString(CultureInfo.CurrentCulture), point)) { Style = label, Role = WidgetRole.Measure })).Somes().ToSeq().Strict());
    }
}
