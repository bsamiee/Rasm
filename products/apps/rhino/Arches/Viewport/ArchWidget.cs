using Arches.Masonry;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino.DocObjects;

namespace Arches.Viewport;

internal static class ArchWidget {
    private static Widget Pressure(WidgetState<ArchState> state, bool inspect = false) {
        ArchState current = state.Value;
        bool comparing = state.Held && (state.Holds(ArchParameters.Ring) || state.Holds(ArchParameters.Foot));
        bool approaching = !state.Held && current.Arch.Ring.IsSome && (ArchParts.HoveredStone(state.Hovered).IsSome
            || state.Hovered.Exists(key => key.Within(state.Of(ArchParameters.Ring).Key) || key.Within(state.Of(ArchParameters.Foot).Key)));
        Seq<ArchState> targets = (current.Thrust, comparing, approaching) switch {
            (true, false, _) => state.Targets.Filter(static target => target.Touched),
            (_, true, _) => state.Targets,
            (_, _, true) => [current],
            _ => [],
        };
        bool diagram = !state.Held && current.Menu.IsNone && targets.Exists(target => target.Owner == current.Owner && target.Thrust)
            && current.Primary.ForAll(primary => primary.Owner == current.Owner);
        return Monoid.combine(targets.Map(target => ThrustDrawing.Draw(target, state, diagram, comparing, inspect)))
            + (inspect && !diagram ? ArchDetail.Inspect(state) : Widget.Empty);
    }

    private static readonly WidgetStyleSheet s_figures = new(HashMap(
        ((WidgetRole.Readout, Option<uint>.None), new WidgetStyle {
            Ink = Some<WidgetPaint>(GuideDrawing.Ink), Stroke = WidgetStyleSheet.Tint(GuideDrawing.Ink, 0.25d), Width = Some<Scalar>(0.75d),
            Fill = GuideDrawing.Wash(GuideDrawing.Ground.With(new ColorModifier.Mix(GuideDrawing.Ink, 0.045d)), 0.94d, 0.87d),
            FontSize = Some<Scalar>(11.5d), Weight = Font.FontWeight.Normal, Inset = new Vector2d(9d, 5d), Gap = 20d,
            Corners = Corners.Round(5f).ThrowIfFail(), Shadow = new WidgetShadow(new Vector2d(0d, -4d), 12d, 0.15d),
            Reveal = WidgetReveal.Engaged, Leave = ArchMotion.Leaving,
            States = HashMap(
                (WidgetStyleState.Pressed, new WidgetStyle { Stroke = WidgetStyleSheet.Tint(GuideDrawing.Active, 0.77d) }),
                (WidgetStyleState.Faulted, new WidgetStyle { Stroke = Some<WidgetPaint>(GuideDrawing.Fault), Width = Some<Scalar>(1.35d) })),
        }),
        ((WidgetRole.Caught, Option<uint>.None), new WidgetStyle { Ink = Some<WidgetPaint>(GuideDrawing.Active), Stroke = Some<WidgetPaint>(GuideDrawing.Active) })));

    private static WidgetDefinition<ArchState> Over(Seq<Handle<ArchState>> handles, bool proposed = false) {
        WidgetDefinition<ArchState> controls = new(handles);
        return new(state => {
            ArchState arch = state.Value;
            Widget outline = arch.Draft.Match(
                Some: draft => ArchPreview.Drafted(arch.Arch, draft),
                None: () => state.Held ? ArchPreview.Contour(arch.Placed, ArchPreview.Previous) + Monoid.combine(state.Targets.Map(static held => ArchPreview.Preview(held.Arch)))
                    : proposed ? ArchPreview.Preview(arch.Arch) : Widget.Empty);
            Widget menu = !state.Held && arch.Draft.IsNone
                ? ArchDetail.InViewport(state, viewport => ArchMenu.At(state, viewport), Widget.Empty, arch.Menu.Bind(static held => held.Viewport)) : Widget.Empty;
            return arch.Menu.IsSome && !menu.Parts.IsEmpty
                ? (proposed ? outline : Widget.Empty) + menu + (arch.Thrust ? Pressure(state) : Widget.Empty)
                : outline + controls.Of(state).Styled(s_figures) + menu
                    + Pressure(state, state.Inspecting || state.Held || state.Hovered.IsSome)
                    + (arch is { Draft.IsNone: true, Touched: true } ? Standing.PreparePlaces(arch) : Widget.Empty);
        }) { Clock = TimeProvider.System, TracksViewport = true };
    }

    public static WidgetDefinition<ArchState> Definition { get; } = Over(ArchParts.All) with {
        Echo = Some<(TimingCurve, Func<ArchState, ArchState, Widget>)>((ArchMotion.Leaving, ArchMotion.Echo)),
        Transforming = Some(ArchMotion.Transforming),
    };

    public static WidgetDefinition<ArchState> Prompted { get; } = Over(ArchParts.Placement);

    public static WidgetDefinition<ArchState> Review { get; } = Over(ArchParts.All, proposed: true);
}
