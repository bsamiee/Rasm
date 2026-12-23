using Arches.Modeling.Masonry;
using Arches.Viewport.Controls;
using Arches.Viewport.Drawing;
using Arches.Viewport.Inspection;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino.DocObjects;
using SkiaSharp;

namespace Arches.Viewport;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchWidget {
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
        ((WidgetRole.Caught, Option<uint>.None), new WidgetStyle { Ink = Some<WidgetPaint>(GuideDrawing.Caught), Stroke = Some<WidgetPaint>(GuideDrawing.Caught) })));

    public static WidgetDefinition<ArchState> Definition { get; } = Over(ArchParts.Controls) with {
        Echo = Some<(TimingCurve, Func<ArchState, ArchState, Widget>)>((ArchMotion.Leaving, ArchMotion.Echo)),
        Transforming = Some(ArchMotion.Transforming),
    };

    public static WidgetDefinition<ArchState> Prompted { get; } = Over(ArchParts.Placement);

    public static WidgetDefinition<ArchState> Review { get; } = Over(ArchParts.Controls, proposed: true);

    public static WidgetDefinition<ArchState> Opening { get; } = Over(
        ArchParts.Controls.Filter(static handle => handle.Value.Key != ArchParameters.Depth.Key), proposed: true, opening: true);

    private static WidgetDefinition<ArchState> Over(Seq<Handle<ArchState>> handles, bool proposed = false, bool opening = false) {
        WidgetDefinition<ArchState> controls = new(handles);
        Widget Handles(WidgetState<ArchState> state) => controls.Of(state).Styled(s_figures);
        Widget Model(WidgetState<ArchState> state) {
            ArchState arch = state.Value;
            Widget outline = arch.Draft.Match(
                Some: draft => ArchPreview.Drafted(arch.Arch, draft),
                None: () => state.Held ? ArchPreview.Contour(arch.Placed, ArchPreview.Previous) + Monoid.combine(state.Targets.Map(static held => ArchPreview.Preview(held.Arch)))
                    : proposed ? ArchPreview.Preview(arch.Arch, settled: true)
                    : arch is { Touched: true, Thrust: true, Arch.Ring.IsSome: true, Menu.IsNone: true } ? ArchPreview.XRay(arch.Arch) : Widget.Empty);
            return outline + (arch.Menu.IsNone ? Handles(state) : Widget.Empty)
                + (arch is { Draft.IsNone: true, Touched: true } ? Standing.PreparePlaces(arch) : Widget.Empty)
                + (opening ? GuideDrawing.Opening(arch.Arch) : Widget.Empty)
                + (state.Document.IsHeadless && arch.Draft.IsSome ? Crown(state, None) : Widget.Empty);
        }

        Widget InView(WidgetState<ArchState> state, ViewportRef row) {
            Widget crown = Crown(state, DraftingAids.Current(row.Viewport));
            return DetailViewport.Of(row.Viewport).Map(screen => {
                ArchState arch = state.Value;
                bool open = arch.Menu.Exists(menu => menu.Viewport.ForAll(id => id == screen.Id));
                (Widget menu, Seq<SKRect> trigger, Seq<ArchState> shown) = state.Field.IsNone && !state.Held && arch.Draft.IsNone
                    ? ArchMenu.At(state, row.Viewport, screen) : (Widget.Empty, [], state.Targets);
                Seq<SKRect> plates = menu.OccupiedIn(screen.Id);
                ArchDetail view = new(arch, row.Viewport, screen, trigger + plates);
                bool modal = open && !plates.IsEmpty;
                Widget controlsHere = modal ? Widget.Empty : crown + (arch.Menu.IsSome ? Handles(state) : Widget.Empty);
                Widget pressure = modal ? Monoid.combine(shown.Filter(static target => target.Touched && target.Thrust && target.Arch.Ring.IsSome)
                    .Map(static target => ThrustDrawing.Preview(target.Arch))).Passive() : Pressure(state, view);
                Widget retained = arch is { Touched: true, Thrust: true, Arch.Ring.IsSome: true, Menu.IsSome: true }
                    && !state.Held && !proposed && (!modal || shown.Exists(row => row.Owner == arch.Owner && row.Arch == arch.Arch))
                    ? ArchPreview.XRay(arch.Arch) : Widget.Empty;
                return retained + controlsHere + pressure + menu;
            }).IfNone(crown);
        }

        return new(Model) { Clock = TimeProvider.System, InViewport = Some<Func<WidgetState<ArchState>, ViewportRef, Widget>>(InView) };
    }

    private static Widget Crown(WidgetState<ArchState> state, Option<DraftingAids> aids)
        => new WidgetDefinition<ArchState>([ArchParts.Crown(aids)]).Of(state).Styled(s_figures);

    private static Widget Pressure(WidgetState<ArchState> state, ArchDetail view) {
        ArchState current = state.Value;
        bool comparing = state.Held && (state.Holds(ArchParameters.Ring) || state.Holds(ArchParameters.Foot));
        bool local = state.PointerViewport == Some(view.Screen.Id) || (state.Held && state.Focus.IsSome);
        bool field = state.Field.IsSome;
        bool inspect = field ? ArchParts.Field(state).IsSome : local && (state.Inspecting || state.Held || state.Hovered.IsSome);
        bool approaching = local && !state.Held && current.Arch.Ring.IsSome && (ArchParts.HoveredStone(state.Hovered).IsSome
            || state.Hovered.Exists(key => key.Within(state.Of(ArchParameters.Ring).Key) || key.Within(state.Of(ArchParameters.Foot).Key)));
        Seq<ArchState> targets = (current.Thrust, comparing, approaching) switch {
            (true, false, _) => state.Targets.Filter(static target => target.Touched && target.Arch.Ring.IsSome),
            (_, true, _) => state.Targets,
            (_, _, true) => [current],
            _ => [],
        };
        bool diagram = !field && !state.Held && targets.Exists(target => target.Owner == current.Owner && target.Thrust)
            && current.Primary.ForAll(primary => primary.Owner == current.Owner);
        bool plotted = diagram && inspect && state.Inspecting && ThrustDrawing.SelectedBed(state.Hovered, current.Owner).IsSome;
        Option<DetailPlacement> detail = inspect && !plotted ? view.Inspect(state) : None;
        ArchDetail remaining = detail.Map(view.Avoiding).IfNone(view);
        return Monoid.combine(targets.Map(target => ThrustDrawing.Draw(target, state, remaining, diagram, comparing, plotted, field)))
            + detail.Map(static placed => placed.Widget).IfNone(Widget.Empty);
    }
}
