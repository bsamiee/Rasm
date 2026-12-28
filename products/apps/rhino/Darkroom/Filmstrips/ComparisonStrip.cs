using System.Globalization;
using Darkroom.Pictures;
using Darkroom.Styles;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;
using Rasm.Skia;
using Rasm.Traversals;
using Rhino.Display;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Filmstrips;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ComparisonStrip {
    private sealed record Slice(Key Id, string Label, bool Current, Fin<IO<Unit>> Pick, Func<CameraView, Option<CameraPicture>> Picture);

    private static readonly TimeSpan s_fillTime = TimeSpan.FromMilliseconds(300);
    private static readonly TimingCurve s_fillMotion = new TimingCurve.Eased(NodaTime.Duration.FromTimeSpan(s_fillTime),
        Easing.Validated(0.22d, 0.8d, 0.24d, 1d).ThrowIfFail());
    private static readonly TimingCurve s_bandMotion = new TimingCurve.Decay(NodaTime.Duration.FromSeconds(double.Log(0.5d) / (60d * double.Log(0.8d))));
    private static readonly Unicolour s_selected = new("#FFCE8C");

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
            Menu(title, state, Candidates(workspace, strip, bands, theme.Motion), hint),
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
            styles.Stands(workspace) ? Menu(title, state, Candidates(workspace, styles, motion))
                : Overlays.Said(title, Wording.Write(culture, "Views.StyleCompareMoved")),
            .. styles.Stands(workspace) && styles.Editing.IsNone ? Seq<Row<Workspace>>(Row.Run<Workspace>(
                Wording.Write(culture, "Style.Edit"), current => styles.Edit(current, Pointed(current)))) : [],
            Row.Run<Workspace>(Wording.Write(culture, "Strip.RenderLooks"), current => Workspace.Write(current.Document,
                view => (current with { View = view }).Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(new StripSource.Looks())))).View)),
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
                Role = TypeRole.Value, Style = new(StyleRole.Caption), VerticalAlignment = Fraction.Half,
            }),
            Row.Run<Workspace>(Wording.Write(culture, "Strip.NextPage"), _ => visit(page + 1)) with { Shown = _ => page + 1 < pages },
        ];

    private static Display<Workspace> Menu(string title, Snapshot<Workspace> state, Seq<Slice> bands, Option<string> hint = default) {
        Option<string> detail = state.Hovered.Bind(key => bands.Find(band => band.Id == key)).Map(static band => band.Label)
            || bands.Find(static band => band.Current).Map(static band => band.Label) || hint;
        return Overlays.MenuFor(new Key.Named(nameof(ComparisonStrip)), title, bands.Map<Row<Workspace>>((band, index) =>
            Row.Run<Workspace>(band.Label, _ => band.Pick) with {
                Key = band.Id,
                Emphasis = band.Current ? Emphasis.Primary : Emphasis.Standard,
                Keys = index < 9 && band.Pick.IsSucc ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None }) : None,
            }), state, detail);
    }

    private static Key Scope(Guid session, int page) => new Key.Ordinal((uint)page).Under(PanelInterface.KeyOf(session));

    private static Seq<Slice> Candidates(Workspace workspace, ViewportComparison styles, MotionLevel motion) {
        Key scope = Scope(styles.Session.IfNone(styles.ViewportId), styles.Page);
        return styles.Choices(workspace).Map(choice => new Slice(PanelInterface.KeyOf(choice.Id).Under(scope), choice.Name, choice.Id == styles.Current.Id,
            workspace.View.ViewportComparison.IsSome ? Pick(workspace, styles, choice, PanelInterface.KeyOf(choice.Id), motion) : styles.Apply(workspace, choice), camera => Conversions.Present(choice.Id != styles.Current.Id,
                new CameraPicture(camera, choice.Id, (camera, workspace.Picture.SceneStamp, styles.Appearance(choice)),
                    size => RenderPicture.Styled(workspace, camera, styles, choice, size)) {
                    Projection = new PictureProjection.Matched(Some(styles.ViewportId)),
                    FrameGroup = styles.Session.Map<object>(static id => id),
                }))).Strict();
    }

    private static Seq<Slice> Candidates(Workspace workspace, TestStrip strip, Seq<TestBand> bands, MotionLevel motion) {
        Key scope = Scope(strip.Session, strip.PageOf(workspace));
        return bands.Map(band => new Slice(band.Id.Under(scope), band.Label, band.Current,
            band.Grade.Map(_ => Pick(workspace.Document, motion, strip, band)), camera =>
                from stack in band.Chain
                from frame in workspace.Picture.Frame
                select new CameraPicture(camera, band.Id, (frame, workspace.Picture.Revision, stack),
                    size => RenderPicture.Slice(workspace, frame, stack, strip.Comparison, size)) {
                    FrameGroup = Some<object>(strip.Session),
                })).Strict();
    }

    public static Option<Widget> Shown(WidgetState<Workspace> workspace, ViewportComparison styles)
        => from camera in workspace.Value.Picture.LiveCamera.Filter(_ => styles.Stands(workspace.Value))
           let scope = Scope(styles.Session.IfNone(styles.ViewportId), styles.Page)
           from theme in workspace.Theme
           from drawn in DrawBands(workspace, camera, scope, Candidates(workspace.Value, styles, theme.Motion),
               styles.Filling.Map(fill => fill.Id.Under(scope)))
           select drawn;

    public static Option<Widget> Shown(WidgetState<Workspace> workspace, GradedFrame frame, TestStrip strip) {
        Workspace state = workspace.Value;
        Key scope = Scope(strip.Session, strip.PageOf(state));
        return workspace.Theme.Bind(theme => DrawBands(workspace, frame.Camera, scope, Candidates(state, strip, strip.Bands(state), theme.Motion),
            strip.Filling.Map(fill => fill.Id.Under(scope))));
    }

    private static Option<Widget> DrawBands(WidgetState<Workspace> workspace, CameraView camera, Key scope, Seq<Slice> bands, Option<Key> filling = default) {
        PictureReading picture = workspace.Value.Picture;
        Option<Key> hover = workspace.Hovered.Filter(key => filling.IsNone && bands.Exists(slice => slice.Id == key && slice.Pick.IsSucc));
        Option<(CameraView Viewer, Tolerances Tolerance)> live =
            from viewer in picture.LiveCamera
            from tolerance in picture.Tolerance
            select (viewer, tolerance);
        return from theme in workspace.Theme.Filter(_ => !bands.IsEmpty)
               from visible in live.Match(
                   Some: sample => camera.VisibleWindow(sample.Viewer, sample.Tolerance),
                   None: static () => Some(new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing)))
               select Drawn(theme, visible);

        Widget Drawn(SolvedTheme theme, UnitRect visible) {
            Fraction focus = Fraction.Clamped(float.Max(0.34f, 2f / (bands.Count + 1)));
            TrackPartition target = (filling | hover)
                .Bind(id => bands.Map((band, slot) => (band.Id, Slot: slot)).Find(item => item.Id == id))
                .Map(item => TrackPartition.Focused(bands.Count, item.Slot, filling.IsSome ? Fraction.MaxValue : focus))
                .IfNone(() => TrackPartition.Equal(bands.Count));
            TrackPartition layout = workspace.Sampled(scope, target, filling.IsSome ? s_fillMotion : s_bandMotion);
            Option<(float Origin, float Width, float Scale)> frame =
                from sample in live
                from window in sample.Viewer.VisibleWindow(camera, sample.Tolerance)
                from session in workspace.Session
                let stage = session.Stage
                let pixels = stage.Scale * stage.Active.Map(static region => region.Frame.Width).IfNone(stage.Bounds.Width)
                let viewport = picture.LiveRegion.Map(static region => (region.Left, region.Width)).IfNone((0f, 1f))
                let width = pixels * viewport.Width * ((float)window.High.X - (float)window.Low.X)
                where width is > 0f and < float.PositiveInfinity
                select (pixels * float.FusedMultiplyAdd((float)window.Low.X, viewport.Width, viewport.Left), width, stage.Scale);
            Seq<(float Start, float End)> edges = frame.Map(bounds => layout.PixelSpans(bounds.Origin, bounds.Width)).IfNone(layout.Spans);
            Seq<(Slice Band, float Left, float Right)> spans = bands.Zip(edges, static (band, span) => (band, span.Start, span.End)).Strict();
            Widget images = Monoid.combine(spans.Filter(span => span.Right > span.Left)
                .Map(span => Band(camera, span.Band,
                    new UnitRect(new UnitPoint(At(span.Left), visible.Low.Y), new UnitPoint(At(span.Right), visible.High.Y)), filling.IsSome)));
            return filling.IsSome ? images
                : images + Ruler(workspace, camera.Sheet.Cropped(visible), theme, spans, hover,
                    frame.Map(static region => region.Width / region.Scale).IfNone(float.PositiveInfinity));

            Fraction At(float offset) => visible.Low.X.Toward(visible.High.X, offset).IfNone(visible.Low.X);
        }
    }

    private static Widget Band(CameraView camera, Slice slice, UnitRect crop, bool filling) {
        Rectangle3d area = camera.Sheet.Cropped(crop);
        string failed = Wording.Write(LocalText.Culture, "Strip.Unavailable");
        return slice.Pick.Match(
            Succ: select => {
                StateEdit click = new((_, _) => select);
                return slice.Picture(camera).Match(
                    Some: picture => new WidgetPart(picture with {
                        Clip = Some(crop),
                        Unavailable = Some((Wording.Write(LocalText.Culture, "Strip.Loading"), failed)),
                    }) { Input = filling ? new PartInput.Passive() : new PartInput.Press(click) { Key = slice.Id } },
                    None: () => filling ? Widget.Empty : area.Pick(click, slice.Id));
            },
            Fail: error => crop.Low.X == crop.High.X ? Widget.Empty : new WidgetPart(
                area.Outline(),
                new Primitive.Label(failed, area.Center)) {
                Input = new PartInput.Passive(), Tooltip = error.Message,
                Role = WidgetRole.Content, Style = new WidgetStyle { Fill = Some<WidgetPaint>(Overlays.Black.Color), OccludedOpacity = 1d },
            });
    }

    private static Widget Ruler(WidgetState<Workspace> workspace, Rectangle3d area, SolvedTheme theme,
        Seq<(Slice Band, float Left, float Right)> spans, Option<Key> hover, double width) {
        Plane plane = area.Plane with { Origin = area.PointAt(0d, 0d) };
        WidgetPart anchor = WidgetPart.Anchored(area.Center);
        Scalar point = new Scalar.PointAt(anchor);
        double gap = theme.Points(Gap.Cell);
        Scalar tick = (gap * point).Min(area.Width / 4d);
        Scalar baseline = ((2d * theme.Control + 2d * theme.Points(Gap.Float)) * point).Min(area.Height / 3d);
        Scalar fade = (3d * baseline).Min(area.Height);
        ColorBinding.Set black = new(Overlays.Black.Color);
        WidgetPart shade = new(new Primitive.Path(At(0d, 0d), At(area.Width, 0d), At(area.Width, fade), At(0d, fade)) {
            Closed = true,
            Fill = new Gradient(At(0d, fade), At(0d, 0d), GradientType.Linear, [
                new GradientStop(0d, black.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0d))),
                new GradientStop(0.45d, black.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0.56d))),
                new GradientStop(1d, black.With(new ColorModifier.Adjust(ColorChannel.Alpha, 0.74d))),
            ]),
        }) {
            Role = WidgetRole.Content, Style = new WidgetStyle { Fill = Some<WidgetPaint>(black) },
        };
        WidgetPaint ink = Overlays.White.Color;
        WidgetStyle mark = new() {
            Stroke = Some(ink), OccludedOpacity = 1d, HaloWidth = 0d, Opacity = Some<Scalar>(0.72d),
        };
        WidgetPart rule = new(new Primitive.Path(At(0d, baseline), At(area.Width, baseline))) {
            Role = WidgetRole.Trace, Style = mark,
        };
        Seq<(double At, bool Lit)> seams = spans.Zip(spans.Tail, (first, next) =>
            (At: area.Width * first.Right, Lit: hover == Some(first.Band.Id) || hover == Some(next.Band.Id))).Strict();
        WidgetPart ticks = new([Slash(tick), .. seams.Map(seam => Slash(seam.At)), Slash(area.Width - tick)]) {
            Role = WidgetRole.Tick, Style = mark,
        };
        WidgetPaint selected = s_selected;
        return new Widget([anchor, shade, rule, ticks,
            .. seams.Map(seam => new WidgetPart(new Primitive.Path(At(seam.At, area.Height), At(seam.At, baseline))) {
                Role = WidgetRole.Trace, Style = mark with { Opacity = Some<Scalar>(seam.Lit ? 0.95d : 0.4d) },
            }),
            .. spans.Map(Label),
        ]);

        ScalarPoint At(Scalar x, Scalar y) => ScalarPoint.On(plane, x, y);

        Primitive.Path Slash(Scalar x) => new(At((x - tick).Max(0d), baseline - tick), At((x + tick).Min(area.Width), baseline + tick));

        WidgetPart Label((Slice Band, float Left, float Right) span) {
            (Slice band, float left, float right) = span;
            bool emphasized = hover.IsSome ? hover == Some(band.Id) : band.Current;
            double size = theme.Typed(emphasized ? TypeRole.Heading : TypeRole.Body).Size;
            WidgetStyle lettering = new() {
                FontSize = Some<Scalar>(size), Weight = emphasized ? Rhino.DocObjects.Font.FontWeight.Medium : Rhino.DocObjects.Font.FontWeight.Normal,
                Ink = Some(emphasized ? selected : ink),
            };
            double advance = workspace.Width(band.Label, size, lettering);
            bool upright = advance + 2d * gap > width * (right - left);
            (double across, double up) = upright ? (size, advance) : (advance, size);
            return new WidgetPart(new Primitive.Label(band.Label, At(area.Width * (left + right) / 2d, baseline + (2d * gap + up / 2d) * point)) {
                Along = Some(upright ? plane.YAxis : plane.XAxis),
            }) {
                Role = WidgetRole.Content, Style = lettering,
                Shown = Some((area.Width * (right - left) > (across + 2d * gap) * point)
                    * (area.Height > baseline + (up + 4d * gap) * point)),
            };
        }
    }

    private static IO<Unit> Pick(Workspace workspace, ViewportComparison styles, ViewportStyleChoice choice, Key key, MotionLevel motion)
        => IO.lift(DarkroomPlugIn.Clock.GetTimestamp).Bind(start => {
            bool Active(ViewportComparison current) => current.Session == styles.Session
                && current.Filling.Exists(fill => fill.Id == key && fill.Started == start);
            IO<Fraction> tick = MainLoop.Turn.Bind(_ => IO.lift(() =>
                Fraction.Clamped((float)(DarkroomPlugIn.Clock.GetElapsedTime(start) / s_fillTime))));
            return (from filling in Workspace.Write(workspace.Document, view => view.ViewportComparison == Some(styles)
                        ? view with { ViewportComparison = Some(styles with { Filling = Some((key, start)) }) } : view)
                    from waited in when(motion == MotionLevel.Full,
                        MainLoop.Continuous(repeatUntil(tick, static progress => progress == Fraction.MaxValue).Map(static _ => unit))).As()
                    from current in Workspace.ViewOf(workspace.Document).Read
                    from applied in current.Head.Bind(view => view.ViewportComparison.Filter(Active)
                        .Map(comparison => comparison.Apply(workspace with { View = view }, choice))).IfNone(unitIO)
                    select applied).Ensuring(Workspace.Write(workspace.Document, view => view.ViewportComparison.Exists(Active)
                        ? view with { ViewportComparison = view.ViewportComparison.Map(static comparison => comparison with { Filling = None }) } : view));
        }).OnMainThread;

    private static IO<Unit> Pick(RhinoDoc doc, MotionLevel motion, TestStrip strip, TestBand band) {
        return IO.lift(DarkroomPlugIn.Clock.GetTimestamp).Bind(Fill).OnMainThread;

        IO<Unit> Fill(long start) {
            bool Active(WorkspaceView view) => view.Held<PictureTool.Strip>().Exists(tool =>
                tool.Bands.Session == strip.Session && tool.Bands.Filling.Exists(fill => fill.Id == band.Id && fill.Started == start));
            IO<Fraction> tick = MainLoop.Turn.Bind(_ => IO.lift(() => Fraction.Clamped((float)(DarkroomPlugIn.Clock.GetElapsedTime(start) / s_fillTime))));
            return (from opened in Workspace.Write(doc, view => view.Held<PictureTool.Strip>().Exists(tool => tool.Bands == strip)
                        ? view with { Tool = Some<PictureTool>(new PictureTool.Strip(strip with { Filling = Some((band.Id, start)) })) }
                        : view)
                    from waited in when(motion == MotionLevel.Full,
                        MainLoop.Continuous(repeatUntil(tick, static progress => progress == Fraction.MaxValue).Map(static _ => unit))).As()
                    from current in Workspace.Of(doc).Read
                    from picked in current.Head.Filter(state => Active(state.View)).Bind(state => strip.Bands(state)
                        .Find(choice => choice.Id == band.Id && choice.Grade == band.Grade)
                        .Map(choice => IO.lift(choice.Pick(state)).Bind(static run => run))).IfNone(unitIO)
                    select picked).Ensuring(Workspace.Write(doc, view => Active(view) ? view with { Tool = None } : view));
        }
    }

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
