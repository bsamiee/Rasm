using System.Globalization;
using Darkroom.Pictures;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Filmstrips;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ComparisonStrip {
    private static readonly Unicolour s_chosen = new("#FFCE8C");

    // --- [ROWS]

    public static Seq<Row<Workspace>> Rows(Workspace workspace, TestStrip strip, Snapshot<Workspace> state, SolvedTheme theme) {
        CultureInfo culture = state.Format.Culture;
        Seq<TestBand> bands = strip.Bands(workspace).Strict();
        int page = strip.PageOf(workspace);
        (string title, Option<string> hint, Option<Scale> limits) = strip.Source switch {
            StripSource.Looks => (Wording.Write(culture, "Strip.RenderLooks"), Wording.Write(culture, "Strip.LooksHint"), None),
            StripSource.LookSettings selected => (workspace.Looks.FindStack(selected.Look).Map(look => look.DisplayName(culture))
                .IfNone(() => Wording.Write(culture, "Strip.RenderLooks")), None, None),
            StripSource.Family family => (family.Kind.Caption, Wording.Write(culture, "Strip.FamilyHint"), None),
            StripSource.Strengths strengths => (from effect in workspace.Stack.Find(strengths.Effect)
                                                from main in TestStrip.Strength(effect, strengths.Setting)
                                                let format = RhinoQuantities.Of(workspace.Document)
                                                let measured = MeasureStep(effect, main, bands, format)
                                                select (main.Said(effect, format),
                                                    measured.Map(step => Wording.Write(culture, "Strip.StepHint", ("step", step.Label))),
                                                    measured.Map(static step => step.Scale))).IfNone((Wording.Write(culture, "Strip.Steps"), None, None)),
        };
        return [
            .. Menu(title, state, Candidates(workspace, strip, bands, theme.Motion), hint),
            .. Pages(culture, page, strip.PageCount(workspace), next => Workspace.Write(workspace.Document, view =>
                view.Held<PictureTool.Strip>().Exists(active => active.Bands == strip)
                    ? view with { Tool = Some<PictureTool>(new PictureTool.Strip(strip with { Page = next })) }
                    : view)),
            .. limits.ToSeq().Bind(scale => Seq(-1, 1).Map(shift => Row.Change(Wording.Write(culture, shift < 0 ? "Strip.Finer" : "Strip.Wider"),
                (Workspace state) => strip.Zoom(scale, shift).Map(next => state.Tooled(Some<PictureTool>(new PictureTool.Strip(next))))))),
            Row.Run<Workspace>(Wording.Write(culture, "Strip.Cancel"), state => Workspace.Write(state.Document, view =>
                view.Held<PictureTool.Strip>().Exists(active => active.Bands.Session == strip.Session)
                    ? view with { Tool = None, Preview = None }
                    : view)),
        ];
    }

    public static Seq<Row<Workspace>> Rows(Workspace workspace, ViewportComparison styles, Snapshot<Workspace> state, MotionLevel motion) {
        CultureInfo culture = state.Format.Culture;
        string title = Wording.Write(culture, "Views.StyleCompareTitle");
        return [
            .. styles.Stands(workspace) ? Menu(title, state, Candidates(workspace, styles, motion))
                : [Overlays.Said(title, Wording.Write(culture, "Views.StyleCompareMoved"))],
            .. styles.Stands(workspace) && styles.Editing.IsNone ? Seq<Row<Workspace>>(Row.Run<Workspace>(
                Wording.Write(culture, "Style.Edit"), current => styles.Edit(current, Pointed(current)))) : [],
            Row.Run<Workspace>(Wording.Write(culture, "Strip.RenderLooks"), static current => TestStrip.Open(current, new StripSource.Looks())),
            .. Pages(culture, styles.Page, styles.PageCount(workspace), page => Workspace.Write(workspace.Document, view =>
                view.ViewportComparison == Some(styles) ? view with { ViewportComparison = Some(styles with { Page = page }) } : view)),
            Row.Run<Workspace>(Wording.Write(culture, "Strip.Cancel"), state => styles.Cancel(state.Document)),
        ];
        ViewportStyleChoice Pointed(Workspace current) {
            Key scope = Scope(styles.Session.IfNone(styles.ViewportId), styles.Page);
            return state.Hovered.Bind(key => styles.Choices(current).Find(choice => PanelInterface.KeyOf(choice.Id).Under(scope) == key))
                .IfNone(styles.Current);
        }
    }

    private static Seq<Row<Workspace>> Pages(CultureInfo culture, int page, int pages, Func<int, IO<Unit>> visit)
        => pages <= 1 ? [] : [
            Row.Run<Workspace>(Wording.Write(culture, "Strip.PreviousPage"), _ => visit(page - 1)) with { Shown = _ => page > 0 },
            Row.Show<Workspace>(nameof(Pages), _ => new View.Text(Wording.Write(culture, "Strip.Page", ("page", page + 1), ("pages", pages))) {
                Role = TypeRole.Value, Style = StyleRole.Caption, VerticalAlignment = Fraction.Half,
            }),
            Row.Run<Workspace>(Wording.Write(culture, "Strip.NextPage"), _ => visit(page + 1)) with { Shown = _ => page + 1 < pages },
        ];

    private static Seq<Row<Workspace>> Menu(string title, Snapshot<Workspace> state, Seq<PictureBand> bands, Option<string> hint = default) {
        Option<string> detail = state.Hovered.Bind(key => bands.Find(band => band.Id == key)).Map(static band => band.Label)
            || bands.Find(static band => band.Current).Map(static band => band.Label) || hint;
        return [
            new Group<Workspace>(bands.Map<Row<Workspace>>((band, index) => Row.Run<Workspace>(band.Label, _ => band.Pick)
                .Styled(keys: index < 9 && band.Pick.IsSucc ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None }) : None) with {
                Key = band.Id,
                Emphasis = band.Current ? Emphasis.Primary : Emphasis.Standard,
            })) { Key = new Key.Named(nameof(ComparisonStrip)), Name = title, Folded = true },
            .. detail.Map<Row<Workspace>>(static said => Overlays.Said(said)).ToSeq(),
        ];
    }

    private static Key Scope(Guid session, int page) => new Key.Ordinal((uint)page).Under(PanelInterface.KeyOf(session));

    // --- [BANDS]

    private static Seq<PictureBand> Candidates(Workspace workspace, ViewportComparison styles, MotionLevel motion, Option<CameraView> camera = default) {
        Key scope = Scope(styles.Session.IfNone(styles.ViewportId), styles.Page);
        return styles.Choices(workspace).Map(choice => new PictureBand(PanelInterface.KeyOf(choice.Id).Under(scope), choice.Name,
            workspace.View.ViewportComparison.IsSome ? Pick(workspace, styles, choice, motion) : styles.Apply(workspace, choice)) {
            Current = choice.Id == styles.Current.Id,
            Picture = camera.Filter(_ => choice.Id != styles.Current.Id).Map(seen =>
                new CameraPicture(seen, choice.Id, (seen, workspace.Picture.SceneStamp, styles.Appearance(choice)),
                    size => RenderPicture.Styled(workspace, seen, styles, choice, size)) {
                    Projection = new PictureProjection.Matched(Some(styles.ViewportId)),
                    FrameGroup = styles.Session.Map<object>(static id => id),
                }),
        }).Strict();
    }

    private static Seq<PictureBand> Candidates(Workspace workspace, TestStrip strip, Seq<TestBand> bands, MotionLevel motion, Option<CameraView> camera = default) {
        Key scope = Scope(strip.Session, strip.PageOf(workspace));
        return bands.Map(band => new PictureBand(band.Id.Under(scope), band.Label, band.Grade.Map(_ => Pick(workspace.Document, strip, band, motion))) {
            Current = band.Current,
            Picture = from seen in camera
                      from stack in band.Chain
                      from frame in workspace.Picture.Frame
                      select new CameraPicture(seen, band.Id, (frame, workspace.Picture.Revision, stack),
                          size => RenderPicture.Slice(workspace, frame, stack, strip.Comparison, size)) {
                          FrameGroup = Some<object>(strip.Session),
                      },
        }).Strict();
    }

    public static Option<Widget> Shown(WidgetState<Workspace> workspace, ViewportComparison styles)
        => from camera in workspace.Value.Picture.LiveCamera.Filter(_ => styles.Stands(workspace.Value))
           from theme in workspace.Theme
           from drawn in Drawn(workspace, camera, Scope(styles.Session.IfNone(styles.ViewportId), styles.Page),
               Candidates(workspace.Value, styles, theme.Motion, Some(camera)), styles.Filling)
           select drawn;

    public static Option<Widget> Shown(WidgetState<Workspace> workspace, GradedFrame frame, TestStrip strip)
        => workspace.Theme.Bind(theme => Drawn(workspace, frame.Camera, Scope(strip.Session, strip.PageOf(workspace.Value)),
            Candidates(workspace.Value, strip, strip.Bands(workspace.Value), theme.Motion, Some(frame.Camera)), strip.Filling));

    private static Option<Widget> Drawn(WidgetState<Workspace> workspace, CameraView camera, Key scope, Seq<PictureBand> bands, Option<(Key Id, long Started)> filling) {
        PictureReading picture = workspace.Value.Picture;
        return new PictureBands(scope, camera, bands) {
            Unavailable = (Wording.Write(LocalText.Culture, "Strip.Loading"), Wording.Write(LocalText.Culture, "Strip.Unavailable")),
            Filling = filling.Map(fill => fill.Id.Under(scope)),
            Over = from viewer in picture.LiveCamera
                   from tolerance in picture.Tolerance
                   select (viewer, tolerance),
            Region = picture.LiveRegion.Map(static region => (region.Left, region.Width)).IfNone((0f, 1f)),
            Chosen = Some(s_chosen),
        }.In(workspace);
    }

    // --- [PICKS]

    private static IO<Unit> Pick(Workspace workspace, ViewportComparison styles, ViewportStyleChoice choice, MotionLevel motion) {
        Key key = PanelInterface.KeyOf(choice.Id);
        return Filled(workspace.Document, motion,
            (view, start) => view.ViewportComparison == Some(styles) ? view with { ViewportComparison = Some(styles with { Filling = Some((key, start)) }) } : view,
            (view, start) => view.ViewportComparison.Exists(held => held.Session == styles.Session && held.Filling == Some((key, start))),
            view => view.ViewportComparison.Map(held => held.Apply(workspace with { View = view }, choice)).IfNone(unitIO),
            static view => view with { ViewportComparison = view.ViewportComparison.Map(static held => held with { Filling = None }) });
    }

    private static IO<Unit> Pick(RhinoDoc doc, TestStrip strip, TestBand band, MotionLevel motion)
        => Filled(doc, motion,
            (view, start) => view.Held<PictureTool.Strip>().Exists(tool => tool.Bands == strip)
                ? view with { Tool = Some<PictureTool>(new PictureTool.Strip(strip with { Filling = Some((band.Id, start)) })) } : view,
            (view, start) => view.Held<PictureTool.Strip>().Exists(tool => tool.Bands.Session == strip.Session && tool.Bands.Filling == Some((band.Id, start))),
            _ => Workspace.Of(doc).Read.Bind(states => states.Head.Bind(state => strip.Bands(state)
                .Find(held => held.Id == band.Id && held.Grade == band.Grade)
                .Map(held => IO.lift(held.Pick(state)).Bind(static run => run))).IfNone(unitIO)),
            static view => view with { Tool = None });

    private static IO<Unit> Filled(RhinoDoc doc, MotionLevel motion, Func<WorkspaceView, long, WorkspaceView> begin, Func<WorkspaceView, long, bool> filling,
        Func<WorkspaceView, IO<Unit>> pick, Func<WorkspaceView, WorkspaceView> end)
        => IO.lift(DarkroomPlugIn.Clock.GetTimestamp).Bind(start =>
            (from begun in Workspace.Write(doc, view => begin(view, start))
             from waited in PictureBands.Filled(DarkroomPlugIn.Clock, motion)
             from views in Workspace.ViewOf(doc).Read
             from picked in views.Head.Filter(view => filling(view, start)).Map(pick).IfNone(unitIO)
             select picked).Ensuring(Workspace.Write(doc, view => filling(view, start) ? end(view) : view))).OnMainThread;

    // --- [STEPS]

    private static Option<(Scale Scale, string Label)> MeasureStep(Effect effect, Property<Effect> property, Seq<TestBand> bands, QuantityFormat format)
        => from scale in property.Measure(effect)
           from center in property.Number(effect)
           let values = toSeq(bands.Choose(band => band.Chain.Bind(chain => chain.Find(effect.Id)).Bind(property.Number)).Distinct().Order())
           let lower = values.Filter(value => value < center).Last.Map(value => center - value)
           let upper = values.Find(value => value > center).Map(value => value - center)
           let steps = (lower || upper).IfNone(scale.Step)
           select (scale, (from left in lower
                           from right in upper
                           where !left.Equals(right)
                           select string.Join(" / ", format.Write(scale.Notation, left), format.Write(scale.Notation, right)))
               .IfNone(() => format.Write(scale.Notation, steps)));
}
