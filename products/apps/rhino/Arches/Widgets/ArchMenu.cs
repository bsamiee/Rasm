using System.Globalization;
using Arches.Commands;
using Arches.Masonry;
using Arches.Profiles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Interfaces;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Wacton.Unicolour;

namespace Arches.Widgets;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchMenu {
    public static Fin<ArchState> Toggle(ArchState state) => state with { Relatives = state.Relatives.IsSome ? None : Some(state.Type.Family) };

    public static Seq<Command<ArchState>> Keys { get; } = [
        new Update<ArchState>(Toggle) {
            Name = "Family", Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Spacebar) { Modifiers = KeyModifiers.None }),
            Shown = static state => state.Relatives.IsNone,
        },
        new Update<ArchState>(Toggle) {
            Name = "Close", Keys = Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None }),
            Shown = static state => state.Relatives.IsSome,
        },
    ];

    private static ColorBinding.Set Color(double red, double green, double blue) => new(new Unicolour(ColourSpace.Rgb255, red, green, blue));

    private static readonly ColorBinding s_accent = new ColorBinding.Pair(Color(0d, 103d, 97d), Color(140d, 225d, 211d));
    private static readonly ColorBinding s_ink = new ColorBinding.Pair(Color(25d, 32d, 41d), Color(241d, 243d, 246d));
    private static readonly ColorBinding s_etch = new ColorBinding.Pair(Color(30d, 43d, 57d), Color(233d, 241d, 255d));

    public static Widget At(WidgetState<ArchState> state, RhinoViewport viewport) {
        ArchState current = state.Value;
        Arch arch = current.Arch;
        Point3d top = arch.Ring.IsSome ? arch.Facing.Origin + arch.Up * arch.Contour.Max(point => (point - arch.Facing.Origin) * arch.Up) : arch.Top;
        if (!viewport.IsVisible(top))
            return Widget.Empty;

        Point2d screen = viewport.WorldToClient(top);
        double dpi = viewport.ParentView.DisplayPipeline.DpiScale;
        Vector2d up = viewport.WorldToClient(top + arch.Up) - screen;
        Vector2d away = up.IsTiny() ? new Vector2d(0d, 24d) : new Vector2d(up.X, -up.Y) * (24d / up.Length);
        Vector2d position = new(double.Clamp(screen.X / dpi + away.X, 20d, double.Max(20d, viewport.Size.Width / dpi - 20d)) - screen.X / dpi,
            screen.Y / dpi - double.Clamp(screen.Y / dpi - away.Y, 30d, double.Max(30d, viewport.Size.Height / dpi - 35d)));
        bool open = current.Relatives.IsSome;
        WidgetPart mark = Handles.Plate(top, position, new Vector2d(34d, 20d)) with {
            Rank = 0,
            Input = new PartInput.Press(state.Press("Family", Toggle)),
            Style = new WidgetStyle {
                Reveal = WidgetReveal.Always, PickboxRadius = 1d, Width = Some<Scalar>(0d), Corners = new Corners(9f, 9f, 9f, 9f),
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
        return new Widget(mark, dots) + (open ? Strip(state, viewport, top) : Widget.Empty);
    }

    // --- [CHOICES]

    private static Widget Strip(WidgetState<ArchState> state, RhinoViewport viewport, Point3d top) {
        ArchState current = state.Value;
        Arch arch = current.Arch;
        Seq<Arch> views = current.Family.Types.Map(type => arch with { Shape = arch.Shape.Taking(type) }).Strict();
        double scale = double.Min(45d, 39d / double.Max(0.6d, views.Max(view => view.Shape.Profile.Rise + current.Ring / current.Span)));
        StripRow forms = Handles.Row(views, 44d, 7d, view => double.Clamp(76d + view.Shape.Type.Title.Length * 6.6d, 112d, 157d),
            (view, plate, at) => {
                ArchType type = view.Shape.Type;
                Seq<Seq<System.Numerics.Complex>> outlines = view.Section.Map(section => toSeq(Range(0, section.Ring.Count)).Map(section.Face))
                    .IfNone(() => [view.Shape.Profile.Line.Sampled()]);
                Seq<Primitive> profile = outlines.Map(line => (Primitive)new Primitive.Path(line.Map(point =>
                    (ScalarPoint)new Point3d(at.X - 40d + point.Real * scale, at.Y - 16d + point.Imaginary * scale, 0d)).Strict())).Strict();
                string title = type.Title.Length > 13 ? type.Title.Replace(' ', '\n') : type.Title;
                return Choice(plate, at, title, type.Help, state.Press(type.Title, held => held.Touched ? held.Shaped(held.Arch.Shape.Taking(type)) : held),
                    type == current.Type ? Widget.Empty : Preview(arch, view), type == current.Type ? Some(s_accent) : None, profile);
            });
        StripRow families = Handles.Row(toSeq(ArchFamily.Items), 22d, 3d, static family => 14d + 5.8d * family.Title.Length,
            (family, plate, at) => Choice(plate, at, family.Title, family.Forms, state.Press(ArchGuides.Family, _ => family), Widget.Empty,
                current.Family == family ? Some(s_accent) : None));
        Seq<StripRow> options = current.Type.Crowns.Count > 1 || current.Type.Lobes.IsSome
            ? [Options(state)] : [];
        Option<string> reason = WallOpening.Unavailable(state.Document, arch);
        Readout caption = Readout.Of($"{current.Type.Title}   ·   {Readout.Length(current.Span)} span   ·   {Readout.Length(current.Rise)} rise")
            + reason.Map<Readout>(static message => $"   ·   Cut opening unavailable — {message}").IfNone(new Readout());
        WidgetStyle surface = new() {
            Fill = HostUtils.RunningInDarkMode ? WidgetStyleSheet.Tint(Color(35d, 38d, 42d), 0.93d) : WidgetStyleSheet.Tint(Color(249d, 250d, 252d), 0.94d),
            Width = Some<Scalar>(1d), Stroke = WidgetStyleSheet.Tint(s_etch, 0.14d), Corners = new Corners(8f, 8f, 8f, 8f),
            Shadow = new WidgetShadow(new Vector2d(0d, -10d), 28d, 0.13d), HaloWidth = 0d,
        };
        StateEdit close = state.Press("Close", static held => held with { Relatives = None });
        return Handles.Strip(viewport, top, caption, new Vector2d(694d, 21d), new Vector2d(8d, 4d), 40d, surface, close,
            [forms, .. options, families, Actions(state, reason, close)]);
    }

    private static StripRow Options(WidgetState<ArchState> state) {
        ArchState current = state.Value;
        ArchFamily family = current.Family;
        Seq<(string Name, Func<ArchState, Fin<ArchState>> Change)> crowns = current.Type.Crowns.Filter(crown => crown != current.Crown)
            .Map(crown => (crown == ArchCrown.Pointed ? "Pointed crown" : "Round crown",
                fun((ArchState held) => ArchGuides.Crown.Written(held, crown))));
        Seq<(string Name, Func<ArchState, Fin<ArchState>> Change)> lobes = current.Type.Lobes.ToSeq().Bind(_ =>
            Seq(-1, 1).Filter(step => current.Lobes + step is >= 2 and <= 31).Map(step =>
                (string.Create(CultureInfo.CurrentCulture, $"{(step < 0 ? "−" : "+")}  {current.Lobes} lobes"),
                    fun((ArchState held) => ArchGuides.Lobes.Written(held, held.Lobes + step)))));
        return Handles.Row(crowns + lobes, 22d, 3d, static item => item.Name.Length * 6d + 22d,
            (item, plate, at) => Choice(plate, at, item.Name, item.Name,
                state.Press(item.Name, held => held.Touched ? item.Change(held).Map(next => next with { Relatives = Some(family) }) : held),
                item.Change(current).Map(next => Preview(current.Arch, next.Arch)).IfFail(Widget.Empty)));
    }

    private static Handle Choice(WidgetPart plate, Vector2d at, string name, string help, Option<StateEdit> edit, Widget preview,
        Option<ColorBinding> selected = default, Seq<Primitive> profile = default) {
        ColorBinding ink = selected.IfNone(s_ink);
        WidgetStyle style = new() {
            Width = Some<Scalar>(1.05d), Stroke = Some<WidgetPaint>(ink), Ink = Some<WidgetPaint>(ink),
            FontSize = Some<Scalar>(profile.IsEmpty ? 11.5d : 13d), Weight = selected.IsSome ? Font.FontWeight.Semibold : Font.FontWeight.Normal,
            Fill = WidgetStyleSheet.Tint(ink, 0d), HaloWidth = 0d, PickboxRadius = 0d,
            Corners = new Corners(4f, 4f, 4f, 4f),
            States = HashMap((WidgetStyleState.Hover, new WidgetStyle { Fill = WidgetStyleSheet.Tint(s_etch, 0.14d) }),
                (WidgetStyleState.Focused, new WidgetStyle { Fill = WidgetStyleSheet.Tint(s_etch, 0.14d) })),
        };
        Primitive.Label label = new(name, new Point3d(at.X + (profile.IsEmpty ? 0d : 23d), at.Y, 0d)) { Priority = 10 };
        Seq<Primitive> underline = selected.IsSome && plate.Primitives is [Primitive.Path { Through: [var left, var right, ..] }]
            ? [new Primitive.Path(new ScalarPoint(left.X + 10d, left.Y, 0d), new ScalarPoint(right.X - 10d, right.Y, 0d))]
            : [];
        return Handles.Tile(plate, edit.Match<PartInput>(Some: static run => new PartInput.Press(run), None: static () => new PartInput.Passive()), help,
            edit.IsSome ? style : style with { Opacity = Some<Scalar>(0.48d) }, profile.Add(label) + underline, preview);
    }

    // --- [ACTIONS]

    private static StripRow Actions(WidgetState<ArchState> state, Option<string> opening, StateEdit close) {
        ArchState current = state.Value;
        bool stone = current.Arch.Ring.IsSome;
        bool keyed = current.Stone.Keystone;
        bool row = current.Bays > 1;
        StateEdit Run(CommandDefinition command) => new((on, at) => close.Ran(on, at) >> MainLoop.Post((Macro.Of(command) with { FromMenu = true }).Run(state.Document)));
        Fin<ArchState> Stones(ArchState held) => ArchGuides.Ring.Written(held, stone ? 0d : held.Stone.Crown);
        Fin<ArchState> Key(ArchState held) => ArchGuides.Keystone.Written(held, !keyed);
        Fin<ArchState> Bays(ArchState held) => ArchGuides.Bays.Written(held, row ? 1 : 3);
        Fin<ArchState> Pin(ArchState held) => held with { Thrust = !held.Thrust };
        (Option<StateEdit> Edit, Widget Preview, Option<string> Reason) Change(string name, Func<ArchState, Fin<ArchState>> change)
            => change(current).Match(
                Succ: next => (Some(state.Press(name, held => held.Touched ? change(held).Map(changed => changed with { Relatives = None }) : held)),
                    next.Thrust != current.Thrust
                        ? Standing.Of(next.Arch).Map(standing => GuideDrawing.ThrustOf(standing, next.Arch)).IfNone(Widget.Empty)
                        : Preview(current.Arch, next.Arch), Option<string>.None),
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
        return Handles.Row(actions, 23d, 5d, static action => 21d + action.Name.Length * 6.2d, (action, plate, at) => {
            (Option<StateEdit> edit, Widget preview, Option<string> reason) = action.Reason.Match(
                Some: static message => (Option<StateEdit>.None, Widget.Empty, Some(message)),
                None: () => action.Action.Match(
                    Left: command => (Some(Run(command)), command == ArchEditing.Stones ? Numbered(current.Arch) : GuideDrawing.Plan(current.Arch), Option<string>.None),
                    Right: change => Change(action.Name, change)));
            return Choice(plate, at, action.Name, reason.IfNone(action.Help), edit, preview);
        });
    }

    private static Widget Preview(Arch before, Arch next)
        => ArchParts.Contour(before, new WidgetStyle {
            Stroke = Some<WidgetPaint>(s_ink), Width = Some<Scalar>(1d), Dash = (4d, 4d), Opacity = Some<Scalar>(0.51d), HaloWidth = 0d, Reveal = WidgetReveal.Always,
        }) + ArchParts.Faces(next, new WidgetStyle { Stroke = Some<WidgetPaint>(s_accent), Width = Some<Scalar>(1.7d), Reveal = WidgetReveal.Always });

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
