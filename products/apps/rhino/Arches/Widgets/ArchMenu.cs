using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Arches.Widgets;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchMenu {
    private static readonly ICache<(Arch Arch, ArchType Type), Fin<Arch>> s_forms =
        new ConcurrentLruBuilder<(Arch, ArchType), Fin<Arch>>().WithCapacity(64).WithAtomicGetOrAdd().Build();
    private static readonly ICache<ArchShape, Seq<Complex>> s_profiles =
        new ConcurrentLruBuilder<ArchShape, Seq<Complex>>().WithCapacity(64).WithAtomicGetOrAdd().Build();
    private static readonly ConditionalWeakTable<Arch, Widget> s_numbers = [];

    private static Fin<ArchState> Close(ArchState state) => state with { Menu = None };

    private static Fin<Arch> Form(ArchState state, ArchType type)
        => state.Type == type ? state.Arch : s_forms.GetOrAdd((state.Arch, type), proposal =>
            state.Shaped(proposal.Arch.Shape.Taking(proposal.Type)).Map(static next => next.Arch));

    private static Fin<ArchState> Choose(ArchState state, ArchType type)
        => Form(state, type).Bind(arch => Close(state with { Arch = arch }));

    private static Fin<Seq<(Arch Before, Arch After)>> Proposed(WidgetState<ArchState> state, Func<ArchState, Fin<Arch>> form)
        => state.Targets.Traverse(target => form(target).Map(next => (Before: target.Arch, After: next))).As();

    private static Widget Outline(Seq<(Arch Before, Arch After)> arches, Scalar progress)
        => Monoid.combine(arches.Map(pair => ArchMotion.Proposed(pair.Before, pair.After, progress)));

    public static StateEdit Toggle(WidgetState<ArchState> state, Option<Guid> viewport = default) {
        ArchFamily family = state.Value.Type.Family;
        Option<Guid> origin = viewport || state.PointerViewport || Optional(state.Document.Views.ActiveView).Map(static view => view.ActiveViewportID);
        return state.Value.Menu.IsSome ? state.Press("Close", Close) : state.Press("Family", held => held with { Menu = new ProfileMenu(family, origin) });
    }

    private static readonly Property<ArchState, int> s_scroll = Property.Of(static (ArchState state) => state.Menu, static menu => menu.Row);

    private static readonly ColorBinding s_active = GuideDrawing.Active;
    private static readonly ColorBinding s_ink = GuideDrawing.Ink;
    private static readonly ColorBinding s_quiet = s_ink.With(new ColorModifier.Mix(GuideDrawing.Ground, 0.18d), new ColorModifier.Legible(new ThemeKey.Ground(), 4.5d));
    private static readonly Option<WidgetPaint> s_highlight = WidgetStyleSheet.Tint(s_active, 0.12d);
    private static readonly ColorBinding s_surface = GuideDrawing.Ground.With(new ColorModifier.Mix(s_ink, 0.055d));
    private static readonly TimingCurve s_choiceMotion = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(170d), Easing.EaseOut);
    private static readonly WidgetStyle s_departing = new() { Leave = ArchMotion.Leaving };

    private static readonly Key.Named s_trigger = new(nameof(ArchState.Menu));
    private static readonly WidgetStyle s_divider = new() { Stroke = WidgetStyleSheet.Tint(s_ink, 0.14d), Width = Some<Scalar>(1d), HaloWidth = 0d };

    public static Widget At(WidgetState<ArchState> state, RhinoViewport viewport) {
        ArchState current = state.Value;
        Arch arch = current.Arch;
        Point3d top = arch.Ring.IsSome ? arch.Facing.Origin + arch.Up * arch.Contour.Max(point => (point - arch.Facing.Origin) * arch.Up) : arch.Top;
        return current.Primary.ForAll(primary => primary.Owner == current.Owner) && viewport.IsVisible(top)
            ? At(state, viewport, top) : Widget.Empty;
    }

    private static Widget At(WidgetState<ArchState> state, RhinoViewport viewport, Point3d top) {
        ArchState current = state.Value;
        Point2d screen = viewport.WorldToClient(top);
        double dpi = viewport.ParentView?.DisplayPipeline.DpiScale ?? 1d;
        Vector2d up = viewport.WorldToClient(top + current.Arch.Up) - screen;
        Vector2d away = up.IsTiny() ? new Vector2d(0d, 24d) : new Vector2d(up.X, -up.Y) * (24d / up.Length);
        Vector2d position = new(double.Clamp(screen.X / dpi + away.X, 20d, double.Max(20d, viewport.Size.Width / dpi - 20d)) - screen.X / dpi,
            screen.Y / dpi - double.Clamp(screen.Y / dpi - away.Y, 30d, double.Max(30d, viewport.Size.Height / dpi - 35d)));
        bool open = current.Menu.IsSome;
        float shown = (float)state.Sampled(s_trigger, open ? Fraction.MaxValue : Fraction.MinValue, s_choiceMotion);
        WidgetPart mark = Handles.Plate(top, position, new Vector2d(34d, 20d)) with {
            Rank = 0,
            Input = new PartInput.Press(Toggle(state, Some(viewport.Id))) { Key = s_trigger },
            Tooltip = open ? "Close profile chooser" : "Choose profile",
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
            .Map(theme => Strip(state, viewport, theme, top, dpi).Styled(s_departing).While(shown)).IfNone(Widget.Empty);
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
        string Measure(double distance) => state.Units.Format(distance, appendUnit: true);
        Seq<(StripTile Tile, Seq<Complex> Profile)> choices = current.Family.Types.Map(type => {
            bool selected = type == current.Type;
            Fin<Seq<(Arch Before, Arch After)>> proposed = Proposed(state, target => Form(target, type));
            ArchShape shape = proposed.Match(static next => next[0].After.Shape, _ => arch.Shape.Taking(type));
            Seq<Complex> profile = s_profiles.GetOrAdd(shape, static held => held.Profile.Line.Sampled());
            WidgetStyle style = Lettered(selected ? s_active : s_quiet, size, selected);
            Option<StateEdit> choose = proposed.ToOption().Map(_ => state.Press(type.Title, held => Choose(held, type)));
            return (Choice(state.Width(type.Title, size, style), type.Title, proposed.Match(_ => type.Help, static error => error.Message),
                choose, selected ? None : proposed.ToOption().Map<Func<Scalar, Widget>>(next => at => Outline(next, at)),
                style, selected) with {
                Key = new Key.Named(type.Key).Under(ArchGuides.Type.Key),
                Caption = proposed.ToOption().Map<Readout>(next => Readout.Of($"{type.Title} · {Measure(next[0].After.Rise)} rise")),
            }, profile);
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
        StripRow forms = new(below ? stackedHeight : inlineHeight, gap, choices.Map(choice => {
            double span = 2d * double.Max(-Strokes.Foot.Real, choice.Profile.Map(static point => double.Abs(point.Real)).Max(0d));
            double low = double.Min(0d, choice.Profile.Map(static point => point.Imaginary).Min(0d));
            double high = double.Max(0d, choice.Profile.Map(static point => point.Imaginary).Max(0d));
            return choice.Tile with {
                Width = below ? stacked : inline - art.X + illustration.X,
                Artwork = new StripArtwork(below ? PhysicalAxis.Vertical : PhysicalAxis.Horizontal, illustration, new Vector2d(pad, gap), gap, (at, frame) => {
                    double scale = double.Min(frame.X / span, frame.Y / double.Max(high - low, RhinoMath.ZeroTolerance));
                    ScalarPoint On(Complex point) => new(at.X + point.Real * scale, at.Y + (point.Imaginary - (low + high) / 2d) * scale, 0d);
                    return [new Primitive.Path(On(Strokes.Foot), On(-Strokes.Foot)), new Primitive.Path(choice.Profile.Map(On).Strict())];
                }) { Style = new WidgetStyle { Width = Some<Scalar>(1.05d) } },
            };
        }).Strict());
        StripRow families = new(control, gap, toSeq(ArchFamily.Items).Map(family => {
            bool selected = current.Family == family;
            WidgetStyle style = Lettered(selected ? s_active : s_quiet, note, selected);
            Option<Func<Scalar, Widget>> preview = selected ? None : Proposed(state, target => Form(target, family.Types[0])).ToOption()
                .Map<Func<Scalar, Widget>>(arches => at => Outline(arches, at));
            return Choice(2d * pad + state.Width(family.Title, note, style), family.Title, family.Forms,
                state.Press(ArchGuides.Family, _ => family), preview, style, selected) with { Key = new Key.Named(family.Key).Under(ArchGuides.Family.Key) };
        }).Strict());
        Seq<StripRow> rows = [forms, families, Options(state, note, control, gap, pad), Actions(state, close, note, control, gap, pad)];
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
        return Handles.Strip(viewport, theme, top, (caption, captionStyle),
            new Vector2d(content + 2d * pad, note + 2d * gap), new Vector2d(pad, gap), new Vector2d(control + 2d * gap, control + 2d * gap),
            surface, close, state.Of(s_scroll), rows).ThrowIfFail();
    }

    private static StripRow Options(WidgetState<ArchState> state, double size, double height, double gap, double pad) {
        ArchState current = state.Value;
        WidgetStyle style = Lettered(s_quiet, size, selected: false);
        Fin<ArchState> Keep(ArchState held, Func<ArchState, Fin<ArchState>> change)
            => change(held).Map(next => next with { Menu = held.Menu });

        StripTile Edit(Key key, string label, string help, Func<ArchState, Fin<ArchState>> change) {
            Fin<Seq<(Arch Before, Arch After)>> proposal = Proposed(state, target => change(target).Map(static next => next.Arch));
            Option<Seq<(Arch Before, Arch After)>> available = proposal.ToOption();
            return Choice(2d * pad + state.Width(label, size, style), label, proposal.Match(_ => help, static error => error.Message),
                available.Map(_ => state.Press(help, held => Keep(held, change))),
                available.Map<Func<Scalar, Widget>>(arches => at => Outline(arches, at)), style) with { Key = key };
        }

        Seq<StripTile> crowns = current.Type.Crowns.Filter(crown => crown != current.Crown).Map(crown => {
            string name = Item.Named(unit, crown).Name;
            string caption = $"{name} crown";
            return Edit(new Key.Named(name).Under(ArchGuides.Crown.Key), caption, caption, held => ArchGuides.Crown.Written(held, crown));
        });

        Seq<StripTile> Count(Property<ArchState, int> property, string one, string several) {
            string Caption(int at) => string.Create(CultureInfo.CurrentCulture, $"{at} {(at is 1 ? one : several)}");
            int Requested(ArchState held, int value, int direction) => property.Domain(held) is Domain<int>.Measured { Scale.Step: > 0d and var step }
                ? int.CreateSaturating(value + direction * step) : int.CreateSaturating(value + (double)direction);
            return property.Read(current).ToSeq().Bind(count => {
                StripTile Step(int direction, string glyph) {
                    int next = Requested(current, count, direction);
                    return Edit(new Key.Named(glyph).Under(property.Key), glyph, Caption(next), held =>
                        property.Read(held).ToFin(Fault.Of(RhinoReason.Missing, property.Key))
                            .Bind(value => property.Written(held, Requested(held, value, direction))));
                }

                string measuring = Caption(count);
                return Seq(Step(-1, "−"), new StripTile(state.Width(measuring, size, style), measuring) { Style = style with { States = [] } }, Step(1, "+"));
            });
        }

        return new StripRow(height, gap, (crowns
            + (current.Type.Lobes.IsSome ? Count(ArchGuides.Lobes, "lobe", "lobes") : [])
            + (current.Arch.Ring.IsSome ? Count(ArchGuides.Count, "stone", "stones") : [])
            + Count(ArchGuides.Bays, "bay", "bays")).Strict()) { Divider = s_divider };
    }

    private static WidgetStyle Lettered(ColorBinding ink, double size, bool selected) {
        WidgetStyle hot = new() {
            Ink = Some<WidgetPaint>(s_active), Stroke = Some<WidgetPaint>(s_active),
        };
        return new() {
            Width = Some<Scalar>(0d), Stroke = Some<WidgetPaint>(ink), Ink = Some<WidgetPaint>(ink),
            FontSize = Some<Scalar>(size), Weight = Font.FontWeight.Normal,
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

    private static StripRow Actions(WidgetState<ArchState> state, StateEdit close, double size, double height, double gap, double pad) {
        ArchState current = state.Value;
        bool stone = current.Arch.Ring.IsSome;
        bool keyed = current.Stone.Keystone;
        StateEdit Run(IO<Unit> command) => new((on, at) => close.Ran(on, at) >> MainLoop.Post(command));
        IO<Unit> Menu(CommandDefinition command, params Seq<MacroStep> steps)
            => (Macro.Of(command, steps) with { FromMenu = true }).Run(state.Document);
        Fin<ArchState> Stones(ArchState held) => ArchGuides.Ring.Written(held, stone ? 0d : held.Stone.Crown * held.Metres);
        Fin<ArchState> Key(ArchState held) => ArchGuides.Keystone.Written(held, !keyed);
        Fin<ArchState> Pin(ArchState held) => held with { Thrust = !current.Thrust };
        Option<string> Requires(string message) => stone ? None : Some(message);
        WidgetStyle style = Lettered(s_ink, size, selected: false);
        bool placed = current.Owner != Guid.Empty;
        bool cut = placed && WallOpening.CutExists(state.Document, current.Owner, current.Arch);

        StripTile Action(Key key, string name, string help, Option<string> reason, StateEdit edit, Func<Scalar, Widget> preview)
            => Choice(2d * pad + state.Width(name, size, style), name, reason.IfNone(help), reason.IsNone ? Some(edit) : None,
                reason.IsNone ? Some(preview) : None, style) with { Key = key };

        StripTile Change<T>(Property<ArchState, T> property, string name, string help, Option<string> reason,
            Func<ArchState, Fin<ArchState>> change, Func<ArchState, Scalar, Widget> preview) where T : notnull {
            Fin<ArchState> proposed = reason.Match<Fin<ArchState>>(static error => Error.New(error), () => change(current));
            return Action(property.Key, name, help, proposed.Match<Option<string>>(Succ: static _ => None, Fail: static error => Some(error.Message)),
                state.Press(name, held => change(held).Bind(Close)),
                at => proposed.Match(Succ: next => preview(next, at), Fail: static _ => Widget.Empty));
        }

        Widget Geometry(ArchState next, Scalar at) => ArchMotion.Proposed(current.Arch, next.Arch, at);
        bool keep = placed && (cut || state.Targets.Tail.Exists(held => WallOpening.CutExists(state.Document, held.Owner, held.Arch)));
        Option<string> split = Conversions.Present(state.Targets.Exists(static held => held.Arch.Ring.IsNone), "Every selected arch needs a stone ring");
        Seq<StripTile> document = !placed ? [] : [
            Action(new Key.Named(WallOpening.Definition.EnglishName), cut ? "Restore wall" : "Cut opening",
                cut ? "Remove this opening and keep other cuts" : "Cut a wall with this arch", None,
                Run(WallOpening.For(state.Document, current.Owner, restore: cut)), _ => GuideDrawing.Plan(current.Arch)),
            Action(new Key.Named(ArchEditing.Stones.EnglishName), keep ? "Copy stones" : "Split stones",
                keep ? "Make numbered stone solids and keep the arches that cut the wall" : "Make each stone a solid, numbered from the left foot", split,
                Run(keep ? (Macro.Of(ArchEditing.Stones, MacroStep.Of(ArchEditing.KeepOriginal, value: true), new MacroStep.Enter()) with {
                    FromMenu = true, Scripted = true,
                }).Run(state.Document) : Menu(ArchEditing.Stones)),
                _ => Monoid.combine(state.Targets.Map(static held => s_numbers.GetValue(held.Arch, Numbered)))),
            current.Arch.Row.Rail.IsSome
                ? Action(new Key.Named(ArchEditing.Straight), "Straighten row", "Lay the bays on a straight baseline", None,
                    state.Press("Straighten row", held => held.Arch.Rowed(held.Arch.Row with { Rail = None }).Bind(held.Fitted).Bind(Close)), static _ => Widget.Empty)
                : Action(new Key.Named(ArchEditing.AlongCurve), "Along curve", "Set a guide curve for the bays", None,
                    Run(Menu(ArchEditing.Edit, new MacroStep.Literal(new ScriptValue.Named(ArchEditing.AlongCurve)))), static _ => Widget.Empty),
            Action(new Key.Named(ArchEditing.Edit.EnglishName), "Edit values", "Enter dimensions or set a curve for the bays", None,
                Run(Menu(ArchEditing.Edit)), static _ => Widget.Empty),
        ];
        return new StripRow(height, gap, [
            Change(ArchGuides.Ring, stone ? "Line only" : "Add stones", stone ? "Take the stones away" : "Lay stones on this line", None, Stones, Geometry),
            Change(ArchGuides.Keystone, keyed ? "Remove keystone" : "Add keystone", keyed ? "Level the crown stone" : "Raise and widen the crown stone",
                Requires("A line has no stones"), Key, Geometry),
            Change(ArchGuides.Thrust, current.Thrust ? "Hide thrust" : "Show thrust", "Line the weight takes through the stones",
                Requires("A line carries nothing"), Pin, static (next, _) => next.Thrust ? ThrustDrawing.Preview(next.Arch) : Widget.Empty),
            .. document,
        ]) { Divider = s_divider };
    }

    private static Widget Numbered(Arch arch) {
        WidgetStyle label = new() {
            Ink = Some<WidgetPaint>(s_ink), Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, 0.91d),
            Weight = Font.FontWeight.Semibold, FontSize = Some<Scalar>(11d), Inset = new Vector2d(4d, 2d), Reveal = WidgetReveal.Always,
        };
        Seq<Option<Point3d>> positions = arch.Stood.Bind(bay => bay.Section.ToSeq().Bind(section => {
            Seq<Complex>[] faces = [.. ArchGeometry.Faces(bay, section)];
            return ArchEditing.StoneOrder(section, toSeq(faces))
                .Map(index => Load.Region(faces[index], 1d).Map(load => bay.At(load.At)).ToOption());
        }));
        return new Widget(positions.Map((position, index) => position.Map(point => new WidgetPart(
            new Primitive.Label((index + 1).ToString(CultureInfo.CurrentCulture), point)) { Style = label, Role = WidgetRole.Measure })).Somes().ToSeq().Strict());
    }
}
