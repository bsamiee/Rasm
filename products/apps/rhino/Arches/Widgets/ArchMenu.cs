using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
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
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Widgets;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchMenu {
    private static readonly ConditionalWeakTable<RhinoDoc, ConditionalWeakTable<Arch, Lazy<Option<string>>>> s_openings = [];
    private static readonly ConditionalWeakTable<ArchState, FrozenDictionary<ArchType, Fin<(Arch Arch, Seq<Complex> Outline)>>> s_forms = [];
    private static readonly ConditionalWeakTable<Arch, Widget> s_numbers = [];

    public static IO<Unit> FollowWalls(RhinoDoc doc) => (DocumentEvents.ModelChanged(doc) + DocumentEvents.LayersChanged.In(doc).Signal()
            + DocumentEvents.PropertiesChanged.In(doc).Signal()).Within(_ => IO.lift(() => s_openings.Remove(doc)).Map(unit));

    private static Fin<ArchState> Open(ArchFamily family, ArchState state) => state with { Relatives = Some(family), MenuRow = 0 };

    private static Fin<ArchState> Close(ArchState state) => state with { Relatives = None, MenuRow = 0 };

    private static Fin<ArchState> Choose(ArchState state, ArchType type) => state.Touched && state.Type != type
        ? ArchGuides.Type.Written(state, type).Bind(Close) : Close(state);

    private static Seq<Complex> Outline(Arch arch) {
        double floor = -arch.Stilt / arch.Length;
        return arch.Section.Map(section => section.Outline(floor)).IfNone(() => floor is 0d
            ? arch.Shape.Profile.Line.Sampled()
            : [Strokes.Foot + new Complex(0d, floor), .. arch.Shape.Profile.Line.Sampled(), -Strokes.Foot + new Complex(0d, floor)]);
    }

    public static StateEdit Toggle(WidgetState<ArchState> state) {
        ArchFamily family = state.Value.Type.Family;
        return state.Value.Relatives.IsSome ? state.Press("Close", Close) : state.Press("Family", held => Open(family, held));
    }

    private static readonly Property<ArchState, int> s_scroll = Property.Of(static (ArchState state) => state.MenuRow);

    public static Seq<Command<ArchState>> Keys { get; } = [
        new Update<ArchState>(static state => Open(state.Primary.Map(static primary => primary.Family).IfNone(state.Type.Family), state)) {
            Name = "Family", Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Spacebar) { Modifiers = KeyModifiers.None }),
            Shown = static state => state.Draft.IsNone && state.Relatives.IsNone && state.Primary.ForAll(primary => primary.Owner == state.Owner),
        },
        new Update<ArchState>(Close) {
            Name = "Close", Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None }),
            Shown = static state => state.Relatives.IsSome,
        },
        new Update<ArchState>(Close) {
            Name = "Close profile chooser", Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Spacebar) { Modifiers = KeyModifiers.None }),
            Shown = static state => state.Relatives.IsSome,
        },
    ];

    private static readonly ColorBinding s_active = GuideDrawing.Active;
    private static readonly ColorBinding s_ink = GuideDrawing.Ink;
    private static readonly ColorBinding s_quiet = s_ink.With(new ColorModifier.Mix(GuideDrawing.Ground, 0.18d), new ColorModifier.Legible(new ThemeKey.Ground(), 4.5d));
    private static readonly Option<WidgetPaint> s_highlight = WidgetStyleSheet.Tint(s_active, 0.12d);
    private static readonly ColorBinding s_surface = GuideDrawing.Ground.With(new ColorModifier.Mix(s_ink, 0.055d));
    private static readonly TimingCurve s_choiceMotion = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(170d), Easing.EaseOut);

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
            HoverInstance = new Key.Named(nameof(ArchState.Relatives)),
            Tooltip = open ? "Close profile chooser" : "Choose profile · Space",
            Role = WidgetRole.Content,
            Style = new WidgetStyle {
                PickboxRadius = 1d, Width = Some<Scalar>(0d), Corners = Corners.Round(9f).ThrowIfFail(), Transition = Some(s_choiceMotion),
                Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, open ? 0.72d : 0d),
                States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, 0.72d) })),
            },
        };
        Scalar lit = open ? 1d : new Scalar.StateWeight(mark, WidgetStyleState.Hover, WidgetStyleState.Focused);
        WidgetPaint paint = new WidgetPaint.Ramp(lit, [new GradientStop(0d, s_ink), new GradientStop(1d, s_active)]);
        WidgetPart dots = new(Seq(-1d, 0d, 1d).Map(side => (Primitive)new Primitive.Path(
            new ScalarPoint(position.X + side * (5.7d + 1.2d * lit), position.Y, 0d)))) {
            Frame = mark.Frame, Group = Some(mark), Role = WidgetRole.Modified,
            Style = new WidgetStyle {
                Stroke = Some(paint), Fill = Some(paint),
                Extent = Some(2.96d + 0.4d * lit), Opacity = Some(0.63d + 0.37d * lit), Reveal = WidgetReveal.Always, Width = Some<Scalar>(0d),
            },
        };
        return new Widget(mark, dots).In(viewport) + state.Theme.Filter(_ => open)
            .Map(theme => Strip(state, viewport, theme, top, dpi)).IfNone(Widget.Empty);
    }

    // --- [CHOICES]

    private static Widget Strip(WidgetState<ArchState> state, RhinoViewport viewport, SolvedTheme theme, Point3d top, double dpi) {
        ArchState current = state.Value;
        Arch arch = current.Arch;
        double gap = theme.Points(Gap.Row);
        double pad = theme.Points(Gap.Cell);
        double size = theme.Typed(TypeRole.Label).Size;
        double note = theme.Typed(TypeRole.Note).Size;
        double room = double.Max(0d, viewport.Size.Width / dpi - 4d * pad);
        double control = double.Max(theme.Control, size + 2d * gap);
        StateEdit close = state.Press("Close", Close);
        Option<string> reason = s_openings.GetValue(state.Document, static _ => []).GetValue(arch,
            subject => new(() => WallOpening.Unavailable(state.Document, subject))).Value;
        QuantityFormat format = theme.Host.Format;
        Notation.Spatial length = new();
        string Measure(double distance) => format.Write(length, distance);
        FrozenDictionary<ArchType, Fin<(Arch Arch, Seq<Complex> Outline)>> formsByType = s_forms.GetValue(current, static held => held.Family.Types
            .ToFrozenDictionary(static type => type, type => Choose(held, type).Map(next => (next.Arch, Outline: Outline(next.Arch)))));
        Seq<(StripTile Tile, Seq<Seq<Complex>> Lines, double Roof)> choices = current.Family.Types.Map(type => {
            bool selected = type == current.Type;
            Fin<(Arch Arch, Seq<Complex> Outline)> proposed = formsByType[type];
            (Arch view, Seq<Complex> outline) = proposed.IfFail(() => (arch, Outline(arch)));
            WidgetStyle style = Lettered(selected ? s_active : s_quiet, size, selected);
            double roof = outline.Map(point => viewport.WorldToClient(view.At(point)))
                .Filter(static point => point.IsValid).Map(point => point.Y / dpi).Min(double.PositiveInfinity);
            Option<StateEdit> choose = proposed.ToOption().Map(_ => state.Press(type.Title, held => Choose(held, type)));
            return (Choice(state.Width(type.Title, size, style), type.Title, proposed.Match(_ => type.Help, static error => error.Message),
                choose, selected ? None : proposed.ToOption().Map<Func<Scalar, Widget>>(next => at => ArchMotion.Proposed(arch, next.Arch, at)),
                style, selected) with {
                Key = new Key.Named(type.Key).Under(ArchGuides.Type.Key),
                Caption = proposed.ToOption().Map<Readout>(_ => Readout.Of($"{type.Title} · {Measure(view.Rise)} rise")),
            }, Seq(outline), roof);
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
            WidgetStyle style = Lettered(selected ? s_active : s_quiet, note, selected);
            return Choice(2d * pad + state.Width(family.Title, note, style), family.Title, family.Forms,
                state.Press(ArchGuides.Family, _ => family), None, style, selected) with { Key = new Key.Named(family.Title).Under(ArchGuides.Family.Key) };
        }).Strict());
        Seq<StripRow> rows = [forms, families, Options(state, note, control, gap, pad), Actions(state, reason, close, note, control, gap, pad)];
        WidgetStyle captionStyle = new() { FontSize = Some<Scalar>(note), Ink = Some<WidgetPaint>(s_quiet), Weight = Font.FontWeight.Normal };
        string measures = $"{Measure(current.Span)} span · {Measure(current.Rise)} rise";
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
        double reserve = double.Max(0d, viewport.WorldToClient(top).Y / dpi - choices.Min(static choice => choice.Roof));
        return Handles.Strip(viewport, theme, top, (caption, captionStyle),
            new Vector2d(content + 2d * pad, note + 2d * gap), new Vector2d(pad, gap), new Vector2d(control + 2d * gap, control + 2d * gap + reserve),
            surface, close, state.Of(s_scroll), rows).ThrowIfFail();
    }

    private static StripRow Options(WidgetState<ArchState> state, double size, double height, double gap, double pad) {
        ArchState current = state.Value;
        ArchFamily family = current.Family;
        WidgetStyle style = Lettered(s_quiet, size, selected: false);
        Fin<ArchState> Keep(ArchState held, Func<ArchState, Fin<ArchState>> change)
            => held.Touched ? change(held).Map(next => next with { Relatives = Some(family) }) : held;

        StripTile Edit(Key key, string label, string help, Func<ArchState, Fin<ArchState>> change)
            => change(current).Match(
                Succ: next => Choice(2d * pad + state.Width(label, size, style), label, help,
                    state.Press(help, held => Keep(held, change)), Some<Func<Scalar, Widget>>(at => ArchMotion.Proposed(current.Arch, next.Arch, at)), style) with { Key = key },
                Fail: error => Choice(2d * pad + state.Width(label, size, style), label, error.Message, None, None, style) with { Key = key });

        Seq<StripTile> crowns = current.Type.Crowns.Filter(crown => crown != current.Crown).Map(crown => {
            string name = Item.Named(unit, crown).Name;
            string caption = $"{name} crown";
            return Edit(new Key.Named(name).Under(ArchGuides.Crown.Key), caption, caption, held => ArchGuides.Crown.Written(held, crown));
        });

        Seq<StripTile> Count(Property<ArchState, int> property, string one, string several) {
            string Caption(int at) => string.Create(CultureInfo.CurrentCulture, $"{at} {(at == 1 ? one : several)}");
            int Requested(ArchState held, int value, int direction) => property.Domain(held) is Domain<int>.Measured { Scale.Step: > 0d and var step }
                ? int.CreateSaturating(value + direction * step) : int.CreateSaturating(value + (double)direction);
            return property.Read(current).ToSeq().Bind(count => {
                StripTile Step(int direction, string glyph) {
                    int next = Requested(current, count, direction);
                    return Edit(new Key.Named(glyph).Under(property.Key), glyph, Caption(next), held =>
                        from value in property.Read(held).ToFin(Fault.Of(RhinoReason.Missing, property.Key))
                        from edited in property.Written(held, Requested(held, value, direction))
                        select edited);
                }
                string measuring = Caption(count);
                return Seq(Step(-1, "−"), new StripTile(state.Width(measuring, size, style), measuring) { Style = style with { States = [] } }, Step(1, "+"));
            });
        }
        return new StripRow(height, gap, (crowns
            + (current.Type.Lobes.IsSome ? Count(ArchGuides.Lobes, "lobe", "lobes") : [])
            + (current.Arch.Ring.IsSome ? Count(ArchGuides.Count, "stone", "stones") : [])
            + Count(ArchGuides.Bays, "bay", "bays")).Strict());
    }

    private static WidgetStyle Lettered(ColorBinding ink, double size, bool selected) {
        WidgetStyle hot = new() {
            Ink = Some<WidgetPaint>(s_active), Stroke = Some<WidgetPaint>(s_active),
        };
        return new() {
            Width = Some<Scalar>(1.05d), Stroke = Some<WidgetPaint>(ink), Ink = Some<WidgetPaint>(ink),
            FontSize = Some<Scalar>(size), Weight = selected ? Font.FontWeight.Medium : Font.FontWeight.Normal,
            Fill = WidgetStyleSheet.Tint(ink, selected ? 0.09d : 0d), HaloWidth = 0d, PickboxRadius = 0d,
            Transition = Some(s_choiceMotion),
            States = HashMap((WidgetStyleState.Hover, hot), (WidgetStyleState.Focused, hot)),
        };
    }

    private static StripTile Choice(double width, string name, string help, Option<StateEdit> edit, Option<Func<Scalar, Widget>> preview, WidgetStyle style, bool selected = false)
        => new(width, name) {
            Input = edit.Match<PartInput>(Some: static run => new PartInput.Press(run), None: static () => new PartInput.Passive()),
            Help = (Readout)help, Preview = preview.IfNone(static _ => Widget.Empty), UnderlineInset = Conversions.Present(selected, 10d),
            Highlight = edit.IsSome ? s_highlight : None, Key = new Key.Named(name),
            Style = style with { Opacity = Conversions.Present<Scalar>(edit.IsNone, 0.48d) },
        };

    // --- [ACTIONS]

    private static StripRow Actions(WidgetState<ArchState> state, Option<string> opening, StateEdit close, double size, double height, double gap, double pad) {
        ArchState current = state.Value;
        bool stone = current.Arch.Ring.IsSome;
        bool keyed = current.Stone.Keystone;
        StateEdit Run(IO<Unit> command) => new((on, at) => close.Ran(on, at) >> MainLoop.Post(command));
        IO<Unit> Menu(CommandDefinition command, params Seq<MacroStep> steps)
            => (Macro.Of(command, steps) with { FromMenu = true }).Run(state.Document);
        Fin<ArchState> Stones(ArchState held) => ArchGuides.Ring.Written(held, stone ? 0d : held.Stone.Crown * held.Metres);
        Fin<ArchState> Key(ArchState held) => ArchGuides.Keystone.Written(held, !keyed);
        Fin<ArchState> Pin(ArchState held) => held with { Thrust = !held.Thrust };
        Option<string> Requires(string message) => stone ? None : Some(message);
        WidgetStyle style = Lettered(s_ink, size, selected: false);

        StripTile Action(Key key, string name, string help, Option<string> reason, StateEdit edit, Func<Scalar, Widget> preview)
            => Choice(2d * pad + state.Width(name, size, style), name, reason.IfNone(help), reason.IsNone ? Some(edit) : None,
                reason.IsNone ? Some(preview) : None, style) with { Key = key };

        StripTile Change<T>(Property<ArchState, T> property, string name, string help, Option<string> reason,
            Func<ArchState, Fin<ArchState>> change, Func<ArchState, Scalar, Widget> preview) where T : notnull {
            Fin<ArchState> proposed = reason.Match(error => Fin.Fail<ArchState>(Error.New(error)), () => change(current));
            return Action(property.Key, name, help, proposed.Match<Option<string>>(Succ: static _ => None, Fail: static error => Some(error.Message)),
                state.Press(name, held => held.Touched ? change(held).Bind(Close) : Close(held)),
                at => proposed.Match(Succ: next => preview(next, at), Fail: static _ => Widget.Empty));
        }

        Widget Geometry(ArchState next, Scalar at) => ArchMotion.Proposed(current.Arch, next.Arch, at);
        Option<string> split = state.Targets.ForAll(static held => held.Arch.Ring.IsSome) ? None : "Every selected arch needs a stone ring";
        return new StripRow(height, gap, [
            Change(ArchGuides.Ring, stone ? "Line only" : "Add stones", stone ? "Take the stones away" : "Lay stones on this line", None, Stones, Geometry),
            Change(ArchGuides.Keystone, keyed ? "Remove keystone" : "Add keystone", keyed ? "Level the crown stone" : "Raise and widen the crown stone",
                Requires("A line has no stones"), Key, Geometry),
            Change(ArchGuides.Thrust, current.Thrust ? "Hide thrust" : "Show thrust", "Line the weight takes through the stones",
                Requires("A line carries nothing"), Pin, static (next, _) => next.Thrust ? ThrustDrawing.Preview(next.Arch) : Widget.Empty),
            Action(new Key.Named(WallOpening.Definition.EnglishName), "Cut opening", "Cut the wall behind this arch", opening,
                Run(WallOpening.For(state.Document, current.Owner)), _ => GuideDrawing.Plan(current.Arch)),
            Action(new Key.Named(ArchEditing.Stones.EnglishName), "Split stones", "Make each stone a solid, numbered from the left foot", split,
                Run(Menu(ArchEditing.Stones)), _ => Monoid.combine(state.Targets.Map(static held => s_numbers.GetValue(held.Arch, Numbered)))),
            current.Arch.Row.Rail.IsSome
                ? Action(new Key.Named(ArchEditing.Straight), "Straighten row", "Lay the bays on a straight baseline", None,
                    state.Press("Straighten row", held => held.Arch.Rowed(held.Arch.Row with { Rail = None }).Bind(held.Fitted).Bind(Close)), static _ => Widget.Empty)
                : Action(new Key.Named(ArchEditing.AlongCurve), "Along curve", "Set a guide curve for the bays", None,
                    Run(Menu(ArchEditing.Edit, new MacroStep.Literal(new ScriptValue.Named(ArchEditing.AlongCurve)))), static _ => Widget.Empty),
            Action(new Key.Named(ArchEditing.Edit.EnglishName), "Edit values", "Enter dimensions or set a curve for the bays", None,
                Run(Menu(ArchEditing.Edit)), static _ => Widget.Empty),
        ]) { Uniform = true, Divider = new WidgetStyle { Stroke = WidgetStyleSheet.Tint(s_ink, 0.14d), Width = Some<Scalar>(1d), HaloWidth = 0d } };
    }

    private static Widget Numbered(Arch arch) {
        WidgetStyle label = new() {
            Ink = Some<WidgetPaint>(s_ink), Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, 0.91d),
            Weight = Font.FontWeight.Semibold, FontSize = Some<Scalar>(11d), Inset = new Vector2d(4d, 2d), Reveal = WidgetReveal.Always,
        };
        Seq<Option<Point3d>> positions = arch.Stood.Bind(bay => bay.Section.ToSeq().Bind(section =>
            ArchGeometry.Faces(bay, section).Map(face => Load.Region(face, 1d).Map(load => bay.At(load.At)).ToOption())));
        return new Widget(positions.Map((position, index) => position.Map(point => new WidgetPart(
            new Primitive.Label((index + 1).ToString(CultureInfo.CurrentCulture), point)) { Style = label, Role = WidgetRole.Measure })).Somes().ToSeq().Strict());
    }
}
