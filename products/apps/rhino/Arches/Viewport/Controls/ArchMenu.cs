using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Commands;
using Arches.Modeling;
using Arches.Modeling.Masonry;
using Arches.Modeling.Profiles;
using Arches.Viewport.Drawing;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Geometry.Statics;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Input.Gumballs;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;

namespace Arches.Viewport.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchMenu {
    private static readonly ICache<(Arch Arch, ArchType Type), Fin<Arch>> s_forms =
        new ConcurrentLruBuilder<(Arch, ArchType), Fin<Arch>>().WithCapacity(64).WithAtomicGetOrAdd().Build();
    private static readonly ConditionalWeakTable<Arch, Widget> s_numbers = [];

    private static readonly Property<ArchState, int> s_scroll = Property.Of(static (ArchState state) => state.Menu, static menu => menu.Row);

    private static readonly ColorBinding s_quiet = GuideDrawing.Ink.With(new ColorModifier.Mix(GuideDrawing.Ground, 0.18d), new ColorModifier.Legible(new ThemeKey.Ground(), 4.5d));
    private static readonly ColorBinding s_surface = GuideDrawing.Ground.With(new ColorModifier.Mix(GuideDrawing.Ink, 0.055d));
    private static readonly TimingCurve s_choiceMotion = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(170d), Easing.EaseOut);

    private static readonly Key.Named s_trigger = new(nameof(ArchState.Menu));
    private static readonly WidgetStyle s_divider = new() { Stroke = WidgetStyleSheet.Tint(GuideDrawing.Ink, 0.14d), Width = Some<Scalar>(1d), HaloWidth = 0d };

    // --- [LAYOUT]

    public static (Widget Drawing, Seq<SKRect> Trigger, Seq<ArchState> Targets) At(WidgetState<ArchState> state, RhinoViewport viewport, DetailViewport view) {
        ArchState current = state.Value;
        Point3d top = Crown(current.Arch);
        bool open = OpenIn(current.Menu, viewport.Id);
        DetailViewport layout = view.Scaled(state.Presence.EffectiveScale);
        return (from theme in state.Theme
                where current.Primary.ForAll(primary => primary.Owner == current.Owner) && (open || viewport.IsVisible(top))
                from screen in layout.Project(top)
                select Trigger(theme, screen)).IfNone((Widget.Empty, Seq<SKRect>(), state.Targets));

        (Widget, Seq<SKRect>, Seq<ArchState>) Trigger(SolvedTheme theme, Point2d screen) {
            double dpi = layout.Dpi;
            Vector2d up = layout.Project(top + current.Arch.Up).Map(point => point - screen).IfNone(Vector2d.Zero);
            double radius = theme.Control / 2d;
            Vector2d half = new(radius + theme.Points(Gap.Cell), radius);
            double gap = theme.Points(Gap.Row);
            Vector2d away = (up.IsTiny() ? new Vector2d(0d, -1d) : up / up.Length) * (2d * radius + gap);
            double Inset(double value, double length, double extent) => double.Clamp(value, extent + gap, double.Max(extent + gap, length / dpi - extent - gap));
            Point2d center = new(Inset(screen.X / dpi + away.X, layout.Port.Width, half.X), Inset(screen.Y / dpi + away.Y, layout.Port.Height, half.Y));
            Vector2d position = new(center.X - screen.X / dpi, screen.Y / dpi - center.Y);
            SKRect occupied = new((float)((center.X - half.X) * dpi), (float)((center.Y - half.Y) * dpi),
                (float)((center.X + half.X) * dpi), (float)((center.Y + half.Y) * dpi));
            float shown = (float)state.Sampled(s_trigger, open ? Fraction.MaxValue : Fraction.MinValue, s_choiceMotion, fades: true);
            WidgetStyle raised = new() { Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, 0.72d) };
            WidgetPart mark = WidgetPart.Plate(top, position, half * 2d) with {
                Rank = 0,
                Input = new PartInput.Press(Toggle(state, Some(viewport.Id))) { Key = s_trigger },
                Tooltip = open ? "Close profile chooser" : "Choose profile",
                Role = WidgetRole.Content,
                Style = new WidgetStyle {
                    PickboxRadius = 1d, Width = Some<Scalar>(0d), Corners = Corners.Round((float)radius).ThrowIfFail(), Transition = Some(s_choiceMotion),
                    Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, open ? 0.72d : 0d),
                    States = HashMap((WidgetStyleState.Hover, raised), (WidgetStyleState.Focused, raised)),
                },
            };
            Scalar lit = open ? 1d : new Scalar.StateWeight(mark, WidgetStyleState.Hover, WidgetStyleState.Focused);
            WidgetPaint paint = new WidgetPaint.Ramp(lit, [new GradientStop(0d, GuideDrawing.Ink), new GradientStop(1d, GuideDrawing.Active)]);
            WidgetPart dots = new(Seq(-1d, 0d, 1d).Map(side => (Primitive)new Primitive.Path(
                new ScalarPoint(position.X + side * (5.7d + 1.2d * lit), position.Y, 0d)))) {
                Frame = mark.Frame, Group = Some(mark), Role = WidgetRole.Modified,
                Style = new WidgetStyle {
                    Stroke = Some(paint), Fill = Some(paint),
                    Extent = Some(2.96d + 0.4d * lit), Opacity = Some(0.63d + 0.37d * lit), Reveal = WidgetReveal.Always, Width = Some<Scalar>(0d),
                },
            };
            (Widget strip, Seq<ArchState> targets) = open
                ? Strip(state, layout, theme, top, screen, occupied, new Vector2d(double.Abs(position.X) + half.X + gap, double.Abs(position.Y) + half.Y + gap))
                : (Widget.Empty, state.Targets);
            return (new Widget(mark, dots) + strip.Styled(new WidgetStyle { Leave = ArchMotion.Leaving }).While(shown), [occupied], targets);
        }
    }

    private static bool OpenIn(Option<ProfileMenu> menu, Option<Guid> viewport) => menu.Exists(held => held.Viewport.ForAll(owner => viewport.ForAll(owner.Equals)));

    private static Fin<Arch> Form(ArchState state, ArchType type)
        => state.Type == type ? state.Arch : s_forms.GetOrAdd((state.Arch, type), proposal =>
            state.Shaped(proposal.Arch.Shape.Taking(proposal.Type)).Map(static next => next.Arch));

    private static double WidthOf(SolvedTheme theme, Readout label, WidgetStyle style) => Readout.ContentBounds(label.Measure(theme, style)).Width;

    private static (StripTile Tile, Option<Seq<ArchState>> Proposal) Edit(WidgetState<ArchState> state, SolvedTheme theme, WidgetStyle style, double pad, Key key, string label,
        string help, Func<ArchState, Fin<ArchState>> change, bool stay, Option<string> reason = default) {
        Fin<ArchState> Apply(ArchState held) => change(held).Map(next => next with { Menu = stay ? held.Menu : None });
        Fin<Seq<ArchState>> proposal = reason.Match<Fin<Seq<ArchState>>>(static error => Error.New(error), () => state.Targets.Traverse(Apply).As());
        Option<Seq<ArchState>> available = proposal.ToOption();
        return (Choice(key, 2d * pad + WidthOf(theme, label, style), label, proposal.Match(_ => help, static error => error.Head.Message),
            available.Map(_ => state.Press(stay ? help : label, Apply)), style), available);
    }

    public static StateEdit Toggle(WidgetState<ArchState> state, Option<Guid> viewport = default) {
        ArchFamily family = state.Value.Type.Family;
        return new((picked, point, admitted) => {
            Option<Guid> asked = admitted || viewport || state.PointerViewport;
            return state.Press("Profile chooser", held => held with {
                Menu = Conversions.Present(!OpenIn(held.Menu, asked), new ProfileMenu(family, asked)),
            }).Ran(picked, point);
        });
    }

    private static Point3d Crown(Arch arch) => arch.Ring.IsNone ? arch.Top
        : arch.Facing.Origin + arch.Up * arch.Contour.Max(point => (point - arch.Facing.Origin) * arch.Up);

    // --- [CHOICES]

    private static (Widget Drawing, Seq<ArchState> Targets) Strip(WidgetState<ArchState> state, DetailViewport viewport, SolvedTheme theme, Point3d top, Point2d client,
        SKRect trigger, Vector2d clearance) {
        ArchState current = state.Value;
        Arch arch = current.Arch;
        Seq<ArchState> targets = state.Targets;
        double gap = theme.Points(Gap.Row);
        double pad = theme.Points(Gap.Cell);
        double size = theme.Typed(TypeRole.Label).Size;
        double note = theme.Typed(TypeRole.Note).Size;
        double room = double.Max(0d, viewport.Port.Width / viewport.Dpi - 4d * pad);
        double control = double.Max(theme.Control, size + 2d * gap);
        StateEdit close = state.Press("Close", held => current.Menu.Exists(open => held.Menu.Exists(menu => ReferenceEquals(open, menu)))
            ? held with { Menu = None } : held);
        Vector2d illustration = new(2d * control, control);
        WidgetStyle captionStyle = new() { FontSize = Some<Scalar>(note), Ink = Some<WidgetPaint>(s_quiet), Weight = Font.FontWeight.Normal };
        double footer = note + 2d * gap;
        double Width(string text) => WidthOf(theme, text, captionStyle);
        string Caption(ArchState profile) {
            string rise = $"{state.Units.Format(double.Abs(profile.Rise))} rise";
            string measures = $"{state.Units.Format(profile.Span)} span · {rise}";
            return Seq($"{profile.Type.Title} · {measures}", measures, rise).Find(text => Width(text) + 2d * footer <= room).IfNone(profile.Type.Title);
        }

        Fin<Seq<ArchState>> Proposed(ArchType type) => targets.Traverse(target => Form(target, type).Map(target.With)).As();
        Seq<(StripTile Tile, StripArtwork Artwork, Option<Seq<ArchState>> Proposal)> choices = current.Family.Types.Map(type => {
            bool selected = type == current.Type;
            Fin<Seq<ArchState>> proposed = Proposed(type);
            Option<Seq<ArchState>> available = proposed.ToOption();
            ArchShape shape = available.Map(static next => next[0].Arch.Shape).IfNone(() => arch.Shape.Taking(type));
            WidgetStyle style = Lettered(selected ? GuideDrawing.Active : s_quiet, size, selected);
            return (Tile: Choice(new Key.Named(type.Key).Under(ArchParameters.Type.Key), WidthOf(theme, type.Title, style), type.Title,
                proposed.Match(_ => type.Help, static error => error.Head.Message),
                available.Map(_ => state.Press(type.Title, held => Form(held, type).Map(held.With))), style, selected) with {
                Caption = available.Map<Readout>(next => Caption(next[0])),
            }, Artwork: Sketch(shape.Profile.Line.Sampled()), Proposal: available);
        }).Strict();

        StripArtwork Sketch(Seq<Complex> outline) {
            double span = 2d * double.Max(-Strokes.Foot.Real, outline.Map(static point => double.Abs(point.Real)).Max(0d));
            double low = double.Min(0d, outline.Map(static point => point.Imaginary).Min(0d));
            double high = double.Max(0d, outline.Map(static point => point.Imaginary).Max(0d));
            return new(PhysicalAxis.Horizontal, illustration, Vector2d.Zero, 0d, (at, frame) => {
                double scale = double.Min(frame.X / span, frame.Y / double.Max(high - low, RhinoMath.ZeroTolerance));
                ScalarPoint On(Complex point) => new(at.X + point.Real * scale, at.Y + (point.Imaginary - (low + high) / 2d) * scale, 0d);
                return [new Primitive.Path(On(Strokes.Foot), On(-Strokes.Foot)), new Primitive.Path(outline.Map(On).Strict())];
            }) { Style = new WidgetStyle { Width = Some<Scalar>(1.05d) } };
        }

        Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> groups = toSeq(ArchFamily.Items).Map(family => {
            bool selected = current.Family == family;
            WidgetStyle style = Lettered(selected ? GuideDrawing.Active : s_quiet, note, selected);
            Option<Seq<ArchState>> available = family == current.Type.Family ? Some(targets) : Proposed(family.Types[0]).ToOption();
            return (Tile: Choice(new Key.Named(family.Key).Under(ArchParameters.Family.Key), 2d * pad + WidthOf(theme, family.Title, style), family.Title, family.Forms,
                state.Press(ArchParameters.Family, _ => family), style, selected) with {
                Caption = available.Map<Readout>(next => Caption(next[0])),
            }, Proposal: available);
        }).Strict();
        Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> options = Options(state, theme, note, pad);
        Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> actions = Actions(state, theme, close, note, pad);
        Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> entries = choices.Map(static choice => (choice.Tile, choice.Proposal)) + groups + options + actions;
        Option<(StripTile Tile, Option<Seq<ArchState>> Proposal)> Entry(Key target) => entries.Find(entry => entry.Tile.Key.Exists(target.Within));
        Option<(StripTile Tile, Option<Seq<ArchState>> Proposal)> active = state.Hovered.Bind(Entry) || state.Focus.Bind(held => Entry(held.Target));
        StripTile Previewed((StripTile Tile, Option<Seq<ArchState>> Proposal) entry) => entry.Proposal.Map(next => entry.Tile with {
            Preview = progress => Monoid.combine(targets.Zip(next).Map(pair =>
                ArchMotion.Proposed(pair.First.Arch, pair.Second.Arch, progress, active.Exists(held => held.Tile.Key == entry.Tile.Key)))),
        }).IfNone(entry.Tile);
        StripRow Row(Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> items, Option<WidgetStyle> divider = default)
            => new(control, gap, items.Map(Previewed)) { Divider = divider };
        Seq<StripRow> rows = [
            StripRow.Illustrated(room, new Vector2d(pad, gap), gap, control, choices.Map(choice => (Previewed((choice.Tile, choice.Proposal)), choice.Artwork))),
            Row(groups), Row(options, s_divider), Row(actions, s_divider),
        ];
        string caption = Caption(current);
        double content = double.Max(Width(caption) + 2d * pad, rows.Max(static row => row.Width));
        WidgetStyle surface = new() {
            Fill = GuideDrawing.Wash(s_surface, 0.94d, 0.93d),
            Width = Some<Scalar>(1d), Stroke = WidgetStyleSheet.Tint(GuideDrawing.Ink, 0.14d), Corners = Corners.Round(8f).ThrowIfFail(),
            Shadow = new WidgetShadow(new Vector2d(0d, -10d), 28d, 0.13d), HaloWidth = 0d,
        };
        double headroom = choices.Choose(choice => choice.Proposal.Bind(next => viewport.Project(Crown(next[0].Arch))))
            .Map(peak => (client.Y - peak.Y) / viewport.Dpi + theme.Points(Gap.Float)).Max(clearance.Y);
        Widget strip = ViewportStrip.Draw(viewport, theme, (top, client, targets.Map(static target => Crown(target.Arch))), (caption, captionStyle),
            new Vector2d(content + 2d * pad, footer), new Vector2d(pad, gap), new Vector2d(clearance.X, headroom),
            surface, close, state.Of(s_scroll), trigger, rows).ThrowIfFail();
        return (strip, active.Filter(entry => strip.Parts.Exists(part => part.FocusKey == entry.Tile.Key)).Bind(static entry => entry.Proposal).IfNone(targets));
    }

    private static Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> Options(WidgetState<ArchState> state, SolvedTheme theme, double size, double pad) {
        ArchState current = state.Value;
        WidgetStyle style = Lettered(s_quiet, size, selected: false);
        (StripTile Tile, Option<Seq<ArchState>> Proposal) OptionAt(Key key, string label, string help, Func<ArchState, Fin<ArchState>> change)
            => Edit(state, theme, style, pad, key, label, help, change, stay: true);

        Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> crowns = current.Type.Crowns.Filter(crown => crown != current.Crown).Map(crown => {
            string name = Item.Named(unit, crown).Name;
            string caption = $"{name} crown";
            return OptionAt(new Key.Named(name).Under(ArchParameters.Crown.Key), caption, caption, held => ArchParameters.Crown.Written(held, crown));
        });

        Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> Count(Property<ArchState, int> property, string one, string several) {
            string Caption(int at) => string.Create(CultureInfo.CurrentCulture, $"{at} {(at is 1 ? one : several)}");
            int Requested(ArchState held, int value, int direction) => property.Domain(held) is Domain<int>.Measured { Scale.Step: > 0d and var step }
                ? int.CreateSaturating(value + direction * step) : int.CreateSaturating(value + (double)direction);
            return property.Read(current).ToSeq().Bind(count => {
                (StripTile Tile, Option<Seq<ArchState>> Proposal) Step(int direction, string glyph) {
                    int next = Requested(current, count, direction);
                    return OptionAt(new Key.Named(glyph).Under(property.Key), glyph, Caption(next), held =>
                        property.Read(held).ToFin(Fault.Of(RhinoReason.Missing, property.Key))
                            .Bind(value => property.Written(held, Requested(held, value, direction))));
                }

                string measuring = Caption(count);
                StripTile countLabel = new(WidthOf(theme, measuring, style), measuring) { Style = style with { States = [] } };
                return Seq(Step(-1, "−"), (countLabel, Option<Seq<ArchState>>.None), Step(1, "+"));
            });
        }

        return (crowns
            + (current.Type.Lobes.IsSome ? Count(ArchParameters.Lobes, "lobe", "lobes") : [])
            + (current.Arch.Ring.IsSome ? Count(ArchParameters.Count, "stone", "stones") : [])
            + Count(ArchParameters.Bays, "bay", "bays")).Strict();
    }

    private static WidgetStyle Lettered(ColorBinding ink, double size, bool selected) {
        WidgetStyle hot = new() {
            Ink = Some<WidgetPaint>(GuideDrawing.Active), Stroke = Some<WidgetPaint>(GuideDrawing.Active),
        };
        return new() {
            Width = Some<Scalar>(0d), Corners = Corners.Square, Stroke = Some<WidgetPaint>(ink), Ink = Some<WidgetPaint>(ink),
            FontSize = Some<Scalar>(size), Weight = Font.FontWeight.Normal,
            Fill = WidgetStyleSheet.Tint(ink, selected ? 0.09d : 0d), HaloWidth = 0d, PickboxRadius = 0d,
            Transition = Some(s_choiceMotion),
            States = HashMap((WidgetStyleState.Hover, hot), (WidgetStyleState.Focused, hot)),
        };
    }

    private static StripTile Choice(Key key, double width, string name, string help, Option<StateEdit> edit, WidgetStyle style, bool selected = false)
        => new(width, name) {
            Input = edit.Match<PartInput>(Some: static run => new PartInput.Press(run), None: static () => new PartInput.Passive()),
            Help = (Readout)help, Key = key, UnderlineInset = Conversions.Present(selected, 0d),
            Highlight = WidgetStyleSheet.Tint(GuideDrawing.Active, edit.IsSome ? 0.12d : 0.06d),
            Style = style with { Opacity = Conversions.Present<Scalar>(edit.IsNone, 0.48d) },
        };

    // --- [ACTIONS]

    private static IO<Unit> TransformSelection(WidgetState<ArchState> state, Seq<GumballSubject> subjects, Guid viewport, string name, bool copy) {
        RhinoDoc document = state.Document;
        Rhino.Geometry.Plane datum = state.Value.Arch.Span.Frame;
        ViewportTarget.Id target = new(viewport);
        GumballPlacement placement = new() { Basis = new GumballBasis.Fixed(datum), Pivot = new GumballPivot.Fixed(datum.Origin), Viewport = target };
        return from frame in GumballFrames.Resolve(document, subjects, placement)
               from moved in Viewports.With(document, target, row => Prompt.Of(name, GumballRequest.For(frame) with {
                   Whole = true,
                   Preview = Some<Func<GumballMove, Widget>>(move => move.ObjectTransform.Map(transform =>
                       ArchMotion.Transforming(state, transform, row.Viewport).In(viewport)).IfNone(Widget.Empty)),
               }).Ask(document))
               from changed in moved.ObjectTransform.Filter(static transform => !transform.IsIdentity).Traverse(transform =>
                   from accepted in GumballFrames.Resolve(document, subjects, placement)
                   let ids = new ObjectTarget.Serials(accepted.Subjects.Choose(static subject => subject.RuntimeSerial))
                   from commit in Commits.Commit(document, name, ObjectEdits.Transform(document, ids, transform,
                       deleteOriginal: !copy && !moved.Edits.HasFlag(GumballEdits.Copy)), new Redraw.AllViews())
                   select commit.Value).As()
               select unit;
    }

    private static Seq<(StripTile Tile, Option<Seq<ArchState>> Proposal)> Actions(WidgetState<ArchState> state, SolvedTheme theme, StateEdit close, double size, double pad) {
        ArchState current = state.Value;
        bool stone = current.Arch.Ring.IsSome;
        bool keyed = current.Stone.Keystone;
        StateEdit Run(IO<Unit> command) => new((on, at) => close.Ran(on, at) >> MainLoop.Post(command));
        IO<Unit> Menu(CommandDefinition command, params Seq<MacroStep> steps)
            => (Macro.Of(command, steps) with { FromMenu = true }).Run(state.Document);
        Fin<ArchState> Stones(ArchState held) => ArchParameters.Ring.Written(held, stone ? 0d : held.Stone.Crown * held.Metres);
        Fin<ArchState> Key(ArchState held) => ArchParameters.Keystone.Written(held, !keyed);
        Fin<ArchState> Pin(ArchState held) => held with { Thrust = !current.Thrust };
        Option<string> Requires(string message) => Conversions.Present(state.Targets.Exists(static held => held.Arch.Ring.IsNone), message);
        WidgetStyle style = Lettered(GuideDrawing.Ink, size, selected: false);
        bool placed = current.Owner != Guid.Empty;
        bool cut = placed && WallOpening.CutExists(state.Document, current.Owner, current.Arch);

        StripTile Action(Key key, string name, string help, Option<string> reason, StateEdit edit, Func<Scalar, Widget> preview)
            => Choice(key, 2d * pad + WidthOf(theme, name, style), name, reason.IfNone(help), Conversions.Present(reason.IsNone, edit), style) with {
                Preview = reason.IsNone ? preview : static _ => Widget.Empty,
            };

        (StripTile Tile, Option<Seq<ArchState>> Proposal) Change(Property<ArchState> property, string name, string help, Option<string> reason, Func<ArchState, Fin<ArchState>> change)
            => Edit(state, theme, style, pad, property.Key, name, help, change, stay: false, reason);

        bool keep = placed && (cut || state.Targets.Tail.Exists(held => WallOpening.CutExists(state.Document, held.Owner, held.Arch)));
        Option<string> split = Requires("Every selected arch needs a stone ring");
        Option<Seq<GumballSubject>> subjects = placed ? state.Targets.Traverse(target => Optional(state.Document.Objects.FindId(target.Owner))
            .Bind(owner => ArchObjects.Definition.ObjectIds(owner).Traverse(id => Optional(state.Document.Objects.FindId(id))
                .Map(item => new GumballSubject(id) { RuntimeSerial = Some(item.RuntimeSerialNumber) })).As())).As()
            .Map(static groups => groups.Flatten().Distinct().Strict()) : None;
        StripTile Move(string name, string help, bool copy) => Action(new Key.Named(name), name, help,
            Conversions.Present(subjects.IsNone, "The selected arches are no longer available"),
            new StateEdit((on, at, viewport) => close.Ran(on, at) >> MainLoop.Post(
                (from port in viewport || current.Menu.Bind(static held => held.Viewport)
                 from selection in subjects
                 select TransformSelection(state, selection, port, name, copy)).IfNone(unitIO))),
            _ => GuideDrawing.Plan(current.Arch));
        Seq<StripTile> document = !placed ? [] : [
            Move("Transform", "Move, lift, turn or scale the selected arches at the springing line", copy: false),
            Move("Copy", "Place a transformed copy and keep the selected arches", copy: true),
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
                    state.Press("Straighten row", held => held.Arch.Rowed(held.Arch.Row with { Rail = None }).Map(held.With)), static _ => Widget.Empty)
                : Action(new Key.Named(ArchEditing.AlongCurve), "Along curve", "Set a guide curve for the bays", None,
                    Run(Menu(ArchEditing.Edit, new MacroStep.Literal(new ScriptValue.Named(ArchEditing.AlongCurve)))), static _ => Widget.Empty),
            Action(new Key.Named(ArchEditing.Edit.EnglishName), "Edit values", "Enter dimensions or set a curve for the bays", None,
                Run(Menu(ArchEditing.Edit)), static _ => Widget.Empty),
        ];
        return [
            Change(ArchParameters.Ring, stone ? "Line only" : "Add stones", stone ? "Take the stones away" : "Lay stones on this line", None, Stones),
            Change(ArchParameters.Keystone, keyed ? "Remove keystone" : "Add keystone", keyed ? "Level the crown stone" : "Raise and widen the crown stone",
                Requires("A line has no stones"), Key),
            Change(ArchParameters.Thrust, current.Thrust ? "Hide thrust" : "Show thrust", "Line the weight takes through the stones",
                Requires("A line carries nothing"), Pin),
            .. document.Map(static tile => (tile, Option<Seq<ArchState>>.None)),
        ];
    }

    private static Widget Numbered(Arch arch) {
        WidgetStyle label = new() {
            Ink = Some<WidgetPaint>(GuideDrawing.Ink), Fill = WidgetStyleSheet.Tint(GuideDrawing.Ground, 0.91d),
            FontSize = Some<Scalar>(11d), Inset = new Vector2d(4d, 2d), Reveal = WidgetReveal.Always,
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
