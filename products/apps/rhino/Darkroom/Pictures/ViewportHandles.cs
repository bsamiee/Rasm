using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Grading.Masks;
using Darkroom.Grading;
using Darkroom.Lighting;
using Darkroom.Output.Proofs;
using Darkroom.Queue.Frames;
using Darkroom.Queue;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Mounting;
using Rasm.Skia.Styling;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewportHandles {
    private sealed record EffectHandles(WidgetState<Workspace> Room, GradedFrame Frame) : EffectReader<Widget> {
        public override Widget Read<T>(Effect<T> effect)
            => Spatial(effect)
                + Frame.Camera.Sheet.Each(Focus(effect.Id,
                        static held => held is Effect<T> own ? Some(own.State) : None,
                        static Fin<Effect> (held, state) => held is Effect<T> current ? current with { State = state } : Fault.Of(FinishingReason.Missing, held.Id)).Derived
                    + Focus(effect.Id,
                        static held => held switch {
                            Effect<LensFlare> { State.Source: FlareSource.Point point } => Some(point),
                            Effect<LightRays> { State.Source: FlareSource.Point point } => Some(point),
                            _ => None,
                        },
                        static Fin<Effect> (held, point) => held switch {
                            Effect<LensFlare> flare => flare with { State = flare.State with { Source = point } },
                            Effect<LightRays> rays => rays with { State = rays.State with { Source = point } },
                            _ => Fault.Of(FinishingReason.Missing, held.Id),
                        }).Derived.Filter(static bound => bound is Bound<Vector2> { Value.IsSome: true }))
                + Monoid.combine(effect.Where.Layers.Map((layer, at) => Placed(effect.Id, layer.Source, at)));

        private WidgetState<TPart> Focus<TPart>(Guid id, Func<Effect, Option<TPart>> read, Func<Effect, TPart, Fin<Effect>> write) where TPart : notnull
            => Room.Under(workspace => workspace.Stack.Find(id).Bind(read), (workspace, part) => workspace.Edited(id, held => write(held, part)));

        private Widget Spatial(Effect effect)
            => effect switch {
                Effect<Vignette> { State: Vignette.Outline outline } => VignetteHandle(effect.Id, outline),
                Effect<Fog> { State: Fog.Depth } => DepthFogHandle(effect.Id),
                _ => Widget.Empty,
            };

        private Widget VignetteHandle(Guid id, Vignette.Outline outline) {
            Rectangle3d sheet = Frame.Camera.Sheet;
            WidgetState<Vignette.Outline> oval = Focus(id,
                static held => held is Effect<Vignette> { State: Vignette.Outline current } ? Some(current) : None,
                static Fin<Effect> (held, next) => held is Effect<Vignette> vignette ? vignette with { State = next } : Fault.Of(FinishingReason.Missing, held.Id));
            return outline.Boundary(Frame.Extent).ToOption()
                    .Map(boundary => sheet.Contour(Frame.Extent, boundary, new WidgetStyle { Stroke = Some(s_white) })).IfNone(Widget.Empty)
                + sheet.Sized(oval.Of(static value => value.Center), (oval.Of(static value => value.Width), oval.Of(static value => value.Height)));
        }

        private Widget DepthFogHandle(Guid id)
            => Handles.Along(Focus(id,
                static held => held is Effect<Fog> { State: Fog.Depth depth } ? Some(depth) : None,
                static Fin<Effect> (held, depth) => held is Effect<Fog> fog ? fog with { State = depth } : Fault.Of(FinishingReason.Missing, held.Id))
                .Of(static depth => depth.Start), new Ray3d(Frame.Camera.Pose.Frame.Origin, Frame.Camera.Pose.Target - Frame.Camera.Pose.Frame.Origin));

        private Widget Placed(Guid effect, CoverageSource source, int at)
            => source switch {
                CoverageSource.Ramp => Frame.Camera.Sheet.Line(Sourced<CoverageSource.Ramp>(effect, at).Of(static ramp => ramp.Along)),
                CoverageSource.Shape => Frame.Camera.Sheet.Area(Sourced<CoverageSource.Shape>(effect, at).Under(
                    shape => Some(shape.Region.Bounds(Frame.Extent)),
                    (shape, area) => shape.Region.Filling(area, Frame.Extent).Map(region => shape with { Region = region })).Of(static area => area)),
                CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light or CoverageSource.Color
                    or CoverageSource.Peaks or CoverageSource.Distance or CoverageSource.Elevation
                    or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => Widget.Empty,
            };

        private WidgetState<TSource> Sourced<TSource>(Guid effect, int at) where TSource : CoverageSource
            => Focus(effect,
                held => held.Where.Layers.At(at).Bind(static layer => layer.Source is TSource own ? Some(own) : None),
                (held, source) => held with { Where = new Coverage(held.Where.Layers.Map((layer, index) => index == at ? layer with { Source = source } : layer)) });
    }

    private static readonly ConditionalWeakTable<GradedFrame, PictureProjection.Worn> s_projections = [];
    private static readonly WidgetPaint s_white = new Unicolour(ColourSpace.Rgb, 1d);
    private static readonly WidgetPaint s_clear = new WidgetPaint.Hsv(0d, 0d, 0d, 0d);
    private static readonly WidgetPaint s_comparisonShade = new WidgetPaint.Hsv(0d, 0d, 0d, 0.72d);
    private static readonly WidgetStyle s_brackets = new() { Width = Some<Scalar>(2d), Stroke = Some(s_white) };

    // --- [PICTURES]

    public static Widget Of(WidgetState<Workspace> workspace)
        => workspace.Session.Filter(session => !workspace.Value.View.PlacingCamera && (workspace.Value.View.CornerHeld || (session.Panel != PanelState.Closed &&
                (session.Hidden || ((session.Tool != PanelInterface.Files || !ProofRows.HasProof(workspace.Value, session)) && !workspace.Value.Walled)))))
            .Map(session => workspace.Value.View.ViewportComparison.Filter(_ => !session.Hidden && !workspace.Value.View.CornerHeld)
                .Match(
                    Some: styles => ComparisonStrip.Shown(workspace, styles).IfNone(Widget.Empty),
                    None: () => {
                        bool lighting = !session.Hidden && !workspace.Value.View.CornerHeld && session.Tool == PanelInterface.Render
                            && !workspace.Value.RenderingPreview && SceneLighting.InModel(workspace.Document) && SceneLighting.Focused(workspace.Value).IsSome;
                        Widget active = workspace.Value.Picture.Frame
                            .Filter(_ => workspace.Value.View.CornerHeld || (workspace.Value.View.CameraPlayback.IsNone &&
                                !lighting &&
                                (session.Tool != PanelInterface.Views || !workspace.Value.View.ShowViewport)
                                && (session.Tool != PanelInterface.Picture || !workspace.Value.ShowingModel
                                    || workspace.Value.View.Tool.IsSome || workspace.Value.View.Proof.IsSome)))
                            .Map(frame => Picture(workspace, session, frame)).IfNone(Widget.Empty);
                        return session.Hidden || workspace.Value.View.CornerHeld
                            ? active
                            : active + (lighting ? SceneLightHandles.Of(workspace) : SunPath(workspace))
                                + (session.Tool == PanelInterface.Views ? Assets(workspace.Value) + CameraPath(workspace) : Widget.Empty);
                    })).IfNone(Widget.Empty);

    private static Widget Picture(WidgetState<Workspace> workspace, SessionView session, GradedFrame frame) {
        Workspace state = workspace.Value;
        WorkspaceView view = state.View;
        bool walking = state.Walking && !view.CornerHeld;
        bool editing = !session.Hidden && !view.CornerHeld && !walking && !view.Plain && session.Tool == PanelInterface.Picture;
        Option<PictureTool> tool = view.Tool.Filter(_ => editing);
        (Widget handles, Option<PictureKind> preview) = tool.Match(
            Some: active => active switch {
                PictureTool.Part mask => state.Stack.Find(mask.Effect).Map(effect => MaskTool.Drawn(workspace, frame, mask, effect)).IfNone((Widget.Empty, None)),
                PictureTool.Vary vary => (state.Stack.Find(vary.Effect).Map(effect => VariationTool.Drawn(workspace, frame, vary.Setting, effect)).IfNone(Widget.Empty), None),
                PictureTool.Light or PictureTool.Strip or PictureTool.Compare or PictureTool.Stops or PictureTool.Frame
                    or PictureTool.HuePick or PictureTool.Changes or PictureTool.Layers => (Widget.Empty, None),
            },
            None: static () => (Widget.Empty, None));
        PictureKind kind = view.Proof.Filter(_ => editing).Map<PictureKind>(held => held is PicturePreview.Layer { Id: var effect, Mode: LayerProof.Difference }
            && state.EffectiveStack.Find(effect).IsSome
            ? new PictureKind.Film(state.EffectiveStack, effect, Wording.FilmGain(hovered: true), workspace.Theme.Exists(static theme => !theme.Dark))
            : new PictureKind.Graded(state.EffectiveStack)).IfNone(() => preview.IfNone(() => state.Shown(session)));
        PictureCache cache = PictureCache.Of(workspace.Document);
        Option<PictureProjection> screen = session.Stage.Active.Filter(_ => view.CornerHeld).Bind(static region =>
            region.Key is Key.Ordinal seat ? Some<PictureProjection>(new PictureProjection.Screen(seat.Index)) : None);
        CameraPicture active = new(frame.Camera, typeof(ViewportHandles), (state.Picture.SourceId, state.Picture.Revision, kind, state.Picture.Previous),
            RenderPicture.Shown(cache, state, frame, kind)) {
            Projection = screen.IfNone(() => walking
                ? s_projections.GetValue(frame, static held => new PictureProjection.Worn(IO.lift(() => held.GuideTexture(GuideRole.Depth)), 0.35f, 128, 96, 0.08f))
                : new PictureProjection.Matched()),
            Opacity = view.CornerHeld ? 0.9f : 1f,
        };
        Widget picture = kind switch {
            PictureKind.Keyed { Key: FrameKey.Line line } keyed when editing => Compared(keyed, Some(line.Across)),
            PictureKind.Keyed { Against: CompareSide.Model } keyed when editing => Compared(keyed, None),
            PictureKind.Graded or PictureKind.Plain or PictureKind.Stops or PictureKind.Keyed or PictureKind.Isolated or PictureKind.Film
                or PictureKind.Channel or PictureKind.ModelCapture => new WidgetPart(active),
        };

        Widget Compared(PictureKind.Keyed keyed, Option<UnitLine> seam) {
            object group = (typeof(CompareSide), state.Picture.SourceId, frame.Camera);
            object reference = keyed.Against switch {
                CompareSide.Model => (keyed.Against, state.Picture.SceneStamp),
                CompareSide.Prior => (keyed.Against, state.Picture.RegisteredPrevious),
                CompareSide.Look look => (keyed.Against, RenderPicture.ComparisonGrade(state, look.Id)),
                CompareSide.Plain or CompareSide.Channel => (keyed.Against, state.Picture.Revision),
            };
            CameraPicture backdrop = new(frame.Camera, typeof(CompareSide), reference, RenderPicture.Compared(cache, state, frame, keyed.Against)) {
                Projection = active.Projection,
                FrameGroup = Some(group),
                Side = seam.Map(static edge => new UnitLine(edge.To, edge.From)),
            };
            return new WidgetPart(backdrop) + new WidgetPart(active with {
                FrameGroup = Some(group),
                Side = seam,
                Content = seam.IsSome ? (state.Picture.SourceId, state.Picture.Revision, new PictureKind.Graded(keyed.Stack)) : active.Content,
                Render = seam.IsSome ? RenderPicture.Shown(cache, state, frame, new PictureKind.Graded(keyed.Stack)) : active.Render,
            });
        }

        Widget composed = session.Hidden || view.CornerHeld ? picture
            : walking ? picture + Prints(state, cache)
            : !editing || view.Proof.IsSome ? picture
            : picture + tool.Map(current => current switch {
                PictureTool.Layers or PictureTool.Strip => Widget.Empty,
                PictureTool.Light => LightPoint.Of(workspace, frame, view.Spot),
                PictureTool.Part or PictureTool.Vary => handles,
                PictureTool.HuePick pick => Hue(workspace, frame, pick),
                PictureTool.Compare compare => kind is PictureKind.Keyed ? Compare(workspace, frame.Camera.Sheet, compare) : Widget.Empty,
                PictureTool.Frame framing => Frame(workspace, frame.Camera, framing),
                PictureTool.Stops => Levels(workspace, frame.Camera.Sheet) + WaveformGuide(state, frame.Camera.Sheet) + WaveformProbe(workspace, frame),
                PictureTool.Changes => Monoid.combine(toSeq(state.Picture.Changes.Objects.Keys).Map(id => Leader(state.Document, id,
                    state.OwnerName(id), s_white, None))),
            }).IfNone(() => state.LastOpen.Map(effect => effect.Read(new EffectHandles(workspace, frame))).IfNone(Widget.Empty) + Brackets(workspace, frame));
        Widget refusal = state.StackFor(session).Match(
            Succ: static _ => Widget.Empty,
            Fail: error => new WidgetPart(new Primitive.Label(Wording.Refusal(error, RhinoQuantities.Of(state.Document), LocalText.Culture),
                frame.Camera.Sheet.PointAt(UnitPoint.Bottom)) { Places = LabelPlace.Near }) {
                Role = WidgetRole.Label,
                Style = new WidgetStyle { Ink = Some(s_white), Reveal = WidgetReveal.Always },
            });
        return view.Held<PictureTool.Strip>().Filter(_ => editing).Bind(strip => ComparisonStrip.Shown(workspace, frame, strip.Bands)).IfNone(composed + refusal);
    }

    private static Widget Levels(WidgetState<Workspace> workspace, Rectangle3d sheet) {
        Option<WidgetPaint> warm = workspace.Theme.Map(static theme => (WidgetPaint)theme.Over(Tier.Tag, None).Mark);
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        Notation.Number signed = new(0) { Signed = true };
        return new Widget(workspace.Value.Picture.Levels.ToSeq().Bind(static levels => levels.StopLabels)
            .Map(mark => new WidgetPart(new Primitive.Label(format.Write(signed, mark.Stops), sheet.PointAt(mark.At)) {
                Places = LabelPlace.Near,
                Priority = mark.Stops is 0 ? 1 : 0,
            }) {
                Role = WidgetRole.Label,
                Style = new WidgetStyle {
                    Ink = warm.Filter(_ => mark.Stops > 0),
                    Weight = mark.Stops is 0 ? Font.FontWeight.Semibold : Font.FontWeight.Normal,
                },
            }));
    }

    private static Widget WaveformProbe(WidgetState<Workspace> workspace, GradedFrame frame)
        => workspace.Value.View.Scope == ScopeKind.Waveform
            ? PickSurface(workspace, frame, new Key.Named(nameof(WorkspaceView.ScopeColumn)), Wording.Write(LocalText.Culture, "Levels.Waveform"),
                static (state, at) => state.View.Scope != ScopeKind.Waveform ? state : state with {
                    View = state.View with {
                        Spot = at,
                        ScopeColumn = state.Picture.Levels.Filter(_ => !state.Picture.LevelsPending)
                            .Bind(levels => ToneScope.WaveformAt(levels, state.View.Waveform, at)),
                    },
                })
            : Widget.Empty;

    private static Widget WaveformGuide(Workspace state, Rectangle3d sheet)
        => (from levels in state.Picture.Levels.Filter(_ => !state.Picture.LevelsPending && state.View.Scope == ScopeKind.Waveform)
            from held in state.View.ScopeColumn.Filter(cell => state.View.Waveform == cell.Signal)
            from cell in held.FromPicture
                ? ToneScope.WaveformAt(levels, held.Signal, state.View.Spot)
                : ToneScope.WaveformAt(levels, held.Signal, held.Index)
            select cell).Map(cell => {
                WidgetStyle style = new() { Stroke = Some(s_white), Reveal = WidgetReveal.Always, OccludedOpacity = 1d };
                Seq<WidgetPart> boundaries = Seq(cell.Left, cell.Right).Distinct().Map(edge => new WidgetPart(
                    new Primitive.Path(sheet.PointAt((float)edge, 0d), sheet.PointAt((float)edge, 1d))) {
                    Role = WidgetRole.Guide,
                    Style = style,
                });
                return new Widget(boundaries + cell.Footprints.Map(area => new WidgetPart(sheet.Cropped(area).Outline()) {
                    Role = WidgetRole.Guide,
                    Style = style with { Fill = Some<WidgetPaint>(new WidgetPaint.Hsv(0d, 0d, 1d, 0.14d)) },
                }));
            }).IfNone(Widget.Empty);

    private static Widget Prints(Workspace state, PictureCache cache)
        => new(state.Queue.Entries.Filter(entry => entry.Id != state.Picture.SourceId && state.Run.Kept.ContainsKey(entry.Id))
            .Choose(entry =>
                from print in state.Picture.Prints.Find(entry.Id)
                from stack in entry.Stack(state.Looks, state.Stack).ToOption()
                let camera = print.Camera
                let behind = state.Picture.LiveCamera.Exists(live => camera.Sheet.Plane.DistanceTo(live.Pose.Frame.Origin) < 0d)
                select new WidgetPart(new CameraPicture(camera, entry.Id, (print, stack), size =>
                    cache.Kept(state.Document, print.Source, KeptSize.Picture, frame => RenderPicture.Shown(cache, state, frame, new PictureKind.Graded(stack))(size))) {
                    Projection = new PictureProjection.Standing(),
                    Opacity = behind ? 0.45f : 1f,
                }) {
                    Tooltip = entry.Label, Input = new PartInput.Press(new StateEdit((_, _) => ViewRows.Stand(state, entry, Some(print.Source.Moment.To())))),
                }));

    internal static Widget PickSurface(WidgetState<Workspace> workspace, GradedFrame frame, Key key, string name,
        Func<Workspace, UnitPoint, Fin<Workspace>> picked) {
        Rectangle3d sheet = frame.Camera.Sheet;
        Option<PictureTool> tool = workspace.Value.View.Tool;
        return sheet.Pick(new StateEdit((_, point) => workspace.Press(name, state =>
            (from at in sheet.CoordinatesAt(point)
             where state.View.Tool == tool && state.Picture.Frame.Exists(live => ReferenceEquals(live, frame))
             select picked(state, at)).IfNone(state)).Ran([], point)), key);
    }

    private static Widget Hue(WidgetState<Workspace> workspace, GradedFrame frame, PictureTool.HuePick pick) {
        CultureInfo culture = LocalText.Culture;
        string name = Wording.Write(culture, "Part.SampleHue");
        Widget surface = PickSurface(workspace, frame, pick.Setting.Under(PanelInterface.KeyOf(pick.Effect)), name, (state, at) =>
            SceneHue(frame, at).Map(rgb => state.Edited(pick.Effect, effect => EffectParameters.AppliedHue(effect, rgb))
                .Map(static updated => updated.Tooled(None))).IfNone(state));
        return surface + (from session in workspace.Session
                          from at in session.Spot.Bind(workspace.Value.Picture.Projected)
                          let word = SceneHue(frame, at).IsSome ? name : Wording.Write(culture, "Part.NoHue")
                          select MaskTool.PickCaption(word, "", frame.Camera.Sheet.PointAt(at))).IfNone(Widget.Empty);
    }

    internal static Option<Vector3> SceneHue(GradedFrame frame, UnitPoint point)
        => frame.At(point).Bind(static sample => sample.SceneRgb).Filter(static rgb => HueRange.HasHue(rgb));

    private static Widget Compare(WidgetState<Workspace> workspace, Rectangle3d sheet, PictureTool.Compare tool) {
        CultureInfo culture = LocalText.Culture;
        string name = workspace.Value.BaseLook.Map(static look => look.Name).IfNone(workspace.Value.Now.Label);
        WidgetPart Caption(string text, double x, double y) => new(new Primitive.Label(text, sheet.PointAt(x, y))) { Role = WidgetRole.Tile };
        WidgetState<TKey> Keyed<TKey>() where TKey : FrameKey
            => workspace.Under<TKey>(
            static state => state.View.Held<PictureTool.Compare>().Bind(static held => held.By is TKey key ? Some(key) : None),
            static (state, key) => state.View.Held<PictureTool.Compare>().ToFin(Fault.Of(FinishingReason.Missing, nameof(PictureTool.Compare)))
                .Map(held => state.Tooled(Some<PictureTool>(held with { By = key }))));
        return tool.By switch {
            FrameKey.Line line => Line(line),
            FrameKey.Light light => Light(light),
            FrameKey.Distance distance => Distance(distance),
        };

        Widget Line(FrameKey.Line line) {
            string side = tool.Against switch {
                CompareSide.Plain => Wording.Write(culture, "Pill.Render"),
                CompareSide.Prior => Wording.Write(culture, "Pill.Last"),
                CompareSide.Look look => workspace.Value.Looks.FindStack(look.Id).Map(held => held.DisplayName(culture))
                    .IfNone(() => Wording.Write(culture, "Pill.Render")),
                CompareSide.Model => Wording.Write(culture, "Pill.Model"),
                CompareSide.Channel channel => CompareControls.ChannelName(channel.Source, culture).IfNone(() => Wording.Write(culture, "Pill.Model")),
            };
            Bound<UnitLine> across = Keyed<FrameKey.Line>().Of(static key => key.Across);
            bool vertical = PictureTool.Compare.IsVertical(line);
            float Along(UnitPoint point) => (float)(vertical ? point.X : point.Y);
            UnitPoint Moved(UnitPoint point, float at) => vertical ? point with { X = Fraction.Clamped(at) } : point with { Y = Fraction.Clamped(at) };
            float offset = (Along(line.Across.To) - Along(line.Across.From)) / 2f;
            float limit = float.Abs(offset);
            Bound<double> middle = across.Focused(ends => Some(((double)Along(ends.From) + Along(ends.To)) / 2d), (ends, point) => {
                float slope = (Along(ends.To) - Along(ends.From)) / 2f;
                float at = float.Clamp((float)point, float.Abs(slope), 1f - float.Abs(slope));
                return new UnitLine(Moved(ends.From, at - slope), Moved(ends.To, at + slope));
            }).Within(limit, 1d - limit);
            Scalar PointX(Scalar u) => sheet.X.T0 + u * sheet.Width;
            ScalarPoint Place(Scalar along, Scalar across) => ScalarPoint.On(sheet.Plane, PointX(vertical ? along : across),
                sheet.Y.T0 + (vertical ? across : along) * sheet.Height);
            ScalarPoint center = Place(middle.Number(), 0.5d);
            double control = workspace.Theme.Map(static theme => theme.Control).IfNone(28f);
            double radius = control / 2d;
            double inset = workspace.Theme.Map(static theme => theme.Points(Gap.Cell)).IfNone(5f);
            double text = workspace.Theme.Map(static theme => theme.Typed(TypeRole.Label).Size).IfNone(12f);
            double Across(UnitPoint point) => (float)(vertical ? point.Y : point.X);
            LineCurve track = vertical ? new LineCurve(sheet.PointAt(limit, 0.5d), sheet.PointAt(1d - limit, 0.5d))
                : new LineCurve(sheet.PointAt(0.5d, 1d - limit), sheet.PointAt(0.5d, limit));
            PartInput input = Handles.Along(middle, track).Grip.Input;
            WidgetStyle strokes = new() {
                Stroke = Some(s_white), Halo = Some(s_comparisonShade), HaloWidth = 1.5d,
                Width = Some<Scalar>(1.25d), OccludedOpacity = 1d, Reveal = WidgetReveal.Always,
            };
            WidgetPart seam = new(new Primitive.Path(Place(middle.Number() - offset, Across(line.Across.From)),
                Place(middle.Number() + offset, Across(line.Across.To)))) {
                Input = input, Style = strokes with { PickboxRadius = radius / 2d },
            };
            WidgetPart grip = new(new Primitive.Grip(ScalarPoint.Origin)) {
                Frame = new PartFrame.Facing(center), Input = input,
                Role = WidgetRole.Handle,
                Style = strokes with {
                    Fill = Some(s_comparisonShade),
                    Extent = Some<Scalar>(control),
                    PickboxRadius = radius,
                    States = HashMap(
                        (WidgetStyleState.Hover, new WidgetStyle { Extent = Some<Scalar>(control), Width = Some<Scalar>(1.8d) }),
                        (WidgetStyleState.Pressed, new WidgetStyle { Extent = Some<Scalar>(control), Stroke = Some(s_white), Fill = Some(s_comparisonShade) })),
                },
            };
            ScalarPoint ArrowPoint(double along, double across) => new(vertical ? along : across, vertical ? across : along, 0d);
            Primitive.Path Arrow(double direction) => new(ArrowPoint(direction * inset, inset),
                ArrowPoint(direction * inset * 2d, 0d), ArrowPoint(direction * inset, -inset));
            WidgetPart arrows = new(Arrow(-1d), Arrow(1d)) { Frame = grip.Frame, Style = strokes with { HaloWidth = 0d } };
            Scalar point = new Scalar.PointAt(grip);
            Scalar drop = (control + inset) * point;
            WidgetPart Label(string label, bool leading) {
                WidgetStyle style = new() {
                    Fill = Some(s_clear), Ink = Some(s_white), Halo = Some(s_comparisonShade), HaloWidth = 1.5d,
                    FontSize = Some<Scalar>(text), Weight = Font.FontWeight.Semibold, OccludedOpacity = 1d,
                };
                Scalar width = workspace.Width(label, text, style) * point;
                Scalar range = vertical ? sheet.Height : sheet.Width;
                Scalar along = middle.Number() - offset + 2d * offset * drop / range;
                Scalar pad = (vertical ? inset : inset + text) * point / (vertical ? sheet.Width : sheet.Height);
                Scalar edge = along + (leading ? -pad : pad);
                return new WidgetPart(new Primitive.Label(label, Place(edge, drop / range)) {
                    Places = [new LabelPlace(Vector2d.Zero) {
                        Horizontal = vertical && leading ? TextHorizontalAlignment.Right : TextHorizontalAlignment.Left,
                    }],
                }) {
                    Role = WidgetRole.Label, Style = style,
                    Shown = Some(vertical ? (leading ? PointX(edge) - width > sheet.X.T0 : PointX(edge) + width < sheet.X.T1)
                        : (leading ? edge > 0d : edge < 1d)),
                };
            }

            return seam + grip + arrows + Label(name, leading: true) + Label(side, leading: false);
        }

        Widget Light(FrameKey.Light light) {
            Bound<double> stops = Keyed<FrameKey.Light>().Of(Property.Of(static (FrameKey.Light key) => key.Stops)
                .Mapped(static value => (double)value, static value => (float)value) with { Domain = static _ => new Domain<double>.Measured(CoverageControls.LightStops) });
            return CoverageControls.LightBar(sheet, stops) + Caption(Wording.Write(culture, "Compare.WhereLight",
                ("look", name), ("stops", stops.Format.Write(CoverageControls.LightStops.Notation, light.Stops))), 0.5d, 0.26d);
        }

        Widget Distance(FrameKey.Distance distance) => workspace.Value.Picture.Frame.Bind(static frame => frame.DepthRange).Map(depth => {
            Bound<UnitsNet.Length> within = Keyed<FrameKey.Distance>().Of(Property.Of(static (FrameKey.Distance key) => key.Within) with {
                Domain = _ => new Domain<UnitsNet.Length>.Measured(Scale.Length.Within(0d, depth.Far.Meters.ToDouble())),
            });
            LineCurve rail = new(sheet.PointAt(0.22d, 0.2d), sheet.PointAt(0.78d, 0.2d));
            double far = Quantities.As(depth.Far, workspace.Units.Length);
            return new WidgetPart(new Primitive.Ruler(new Rail(rail, 0d, far), Graduation.Linear(workspace.Units)) { Ends = false }) { Role = WidgetRole.Tick }
                + Handles.Along(within, rail)
                + Caption(Wording.Write(culture, "Compare.WithinDistance", ("look", name),
                    ("distance", workspace.Units.Format(distance.Within))), 0.5d, 0.26d);
        }).IfNone(Widget.Empty);
    }

    // --- [FRAME]

    private static Widget Frame(WidgetState<Workspace> workspace, CameraView camera, PictureTool.Frame tool) {
        Rectangle3d sheet = camera.Sheet;
        UnitRect bounds = tool.Ratio.Area(camera.Pixels).IfNone(new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing));
        UnitRect area = tool.Ratio is FrameRatio.Whole ? bounds : workspace.Value.View.Region.IfNone(bounds);
        Vector2 low = area.Low.Vector;
        Vector2 high = area.High.Vector;
        Point3d Point(double x, double y) => sheet.PointAt(x, 1d - y);
        Primitive.Path Box(double x, double y, double right, double bottom) => new(Point(x, y), Point(right, y), Point(right, bottom), Point(x, bottom)) { Closed = true };
        Widget grid = new(Seq(1d / 3d, 2d / 3d).Map(step => {
            double x = double.Lerp(low.X, high.X, step);
            double y = double.Lerp(low.Y, high.Y, step);
            return new WidgetPart(new Primitive.Path(Point(x, low.Y), Point(x, high.Y)), new Primitive.Path(Point(low.X, y), Point(high.X, y))) {
                Style = new WidgetStyle { Opacity = Some<Scalar>(0.28d), Stroke = Some(s_white) },
            };
        }));
        using RenderSettings settings = workspace.Document.RenderSettings;
        using SafeFrame configured = settings.SafeFrame;
        using SafeFrame safe = new(configured) { Enabled = true, ActionFrameOn = true, TitleFrameOn = true };
        Widget guides = new(Seq<RenderRegion>(new RenderRegion.Action(), new RenderRegion.Title()).Filter(_ => tool.SafeFrames)
            .Choose(region => region.Of(camera.Pixels, safe).ToOption()).Map(rect => new WidgetPart(Box(
                double.Lerp(low.X, high.X, (double)rect.Left / camera.Pixels.Width), double.Lerp(low.Y, high.Y, (double)rect.Top / camera.Pixels.Height),
                double.Lerp(low.X, high.X, (double)rect.Right / camera.Pixels.Width), double.Lerp(low.Y, high.Y, (double)rect.Bottom / camera.Pixels.Height))) {
                Role = WidgetRole.Guide,
            }));
        Bound<UnitRect> crop = workspace.Of(Property.Of(static (Workspace state) => state.View.Region)
            .Mapped(value => value.IfNone(bounds), static value => Some(value)));
        Bound<UnitPoint> position = crop.Focused(static rect => Some(rect.Center), static (rect, center) => rect.Centered(center));
        Rectangle3d cropped = sheet.Cropped(area);
        WidgetPart pan = new(cropped.Outline()) {
            Style = new WidgetStyle { Fill = Some(s_clear), Stroke = Some(s_clear) },
            Input = sheet.Point(position).Grip.Input,
        };
        Widget grips = new(sheet.Corners(crop, (prior, anchor, moved) => tool.Ratio.Resized(prior, anchor, moved, camera.Pixels))
            .Map(static hand => hand.Grip with { Style = hand.Grip.Style with { PickboxRadius = 10d, Reveal = WidgetReveal.Always } }));
        Widget mask = new(new WidgetPart(
            Box(0d, 0d, 1d, low.Y), Box(0d, high.Y, 1d, 1d), Box(0d, low.Y, low.X, high.Y), Box(high.X, low.Y, 1d, high.Y)) {
            Style = new WidgetStyle { Fill = Some<WidgetPaint>(new WidgetPaint.Hsv(0d, 0d, 0d, 0.58d)), Stroke = Some(s_clear) },
        });
        return tool.Ratio is FrameRatio.Whole
            ? grid + guides
            : mask + grid + guides + pan + cropped.Brackets(24d, s_brackets) + grips;
    }

    private static Widget Brackets(WidgetState<Workspace> workspace, GradedFrame frame)
        => workspace.Hovered.Bind(key => {
            Option<Effect> film = workspace.Value.Stack.Effects.Find(effect => key.Within(PanelInterface.KeyOf(effect.Id)));
            bool track = LightPoint.IsJudgingKey(key) || key.Within(Effect.Setting(static (ContrastGrade grade) => grade.Amount).Key);
            Option<UnitRect> strip = from effect in film
                                     where key.Within(new Key.Named(nameof(StripContent.Strengths)))
                                     from layout in workspace.Session.Bind(StripLayout.Of)
                                     from crop in Filmstrip.StrengthCrop(workspace.Value, layout, effect)
                                     select crop;
            Option<UnitRect> detail = (film.Map(effect => (Spot: EffectRows.Spot(workspace.Value, effect), effect.Kind.Scale))
                || Conversions.Present(track, (workspace.Value.View.Spot, Scale: EffectScale.Broad)))
                .Map(held => RenderPicture.PatchArea(frame.Extent, held.Scale, held.Spot, EffectRows.PatchSize));
            return (strip || detail).Map(crop => frame.Camera.Sheet.Cropped(crop).Brackets(9d, s_brackets));
        }).IfNone(Widget.Empty);

    // --- [DOCUMENT]

    private static Widget Assets(Workspace state)
        => Monoid.combine(state.Run.MissingAssets.Bind(finding => {
            string caption = string.Join(" · ", finding.Owner.ToSeq() + finding.Asset.ToSeq());
            return finding.Objects.Map(id => Leader(state.Document, id, caption, WidgetStyleSheet.Refused, finding.Remedy));
        }));

    private static Widget Leader(RhinoDoc doc, Guid id, string label, WidgetPaint ink, Option<Remedy> remedy)
        => Optional(doc.Objects.FindId(id)).Map(item => {
            BoundingBox box = item.Geometry.GetBoundingBox(accurate: false);
            PartFrame.Facing frame = new(box.Center);
            ScalarPoint end = new(44d, 44d, 0d);
            WidgetStyle color = new() { Stroke = Some(ink), Ink = Some(ink) };
            WidgetPart locate = new(new Primitive.Label(Wording.Write(LocalText.Culture, "Check.Locate"), new ScalarPoint(44d, 20d, 0d))) {
                Frame = frame, Role = WidgetRole.Tile,
                Input = new PartInput.Press(new StateEdit((_, _) => new CameraFit.Extents(box)
                    .Apply(doc, new ViewportSet.One(new ViewportTarget.Active()), new Redraw.AllViews()).Map(static _ => unit))),
            };
            return new Widget([
                new WidgetPart(new Primitive.Object(id)) { Role = WidgetRole.Modified, Style = color, Tooltip = label },
                new WidgetPart(new Primitive.Path(new ScalarPoint(0d, 0d, 0d), end)) { Frame = frame, Style = color },
                new WidgetPart(new Primitive.Label(label, end)) { Frame = frame, Style = color, Role = WidgetRole.Tile },
                locate,
                .. remedy.Map(action => new WidgetPart(new Primitive.Label(action.Caption, new ScalarPoint(106d, 20d, 0d))) {
                    Frame = frame, Role = WidgetRole.Tile, Input = new PartInput.Press(new StateEdit((_, _) => action.Run)),
                }).ToSeq(),
            ]);
        }).IfNone(Widget.Empty);

    private static Widget CameraPath(WidgetState<Workspace> state) {
        Workspace workspace = state.Value;
        return workspace.Chosen.Filter(_ => workspace.View.ShowViewport && workspace.View.CameraPlayback.IsNone).Map(entry => {
            Option<KeyPlanSnapshot> plan = KeyPlanSnapshot.Held(workspace);
            return CameraGuides.RailHandles(state, entry, guides: plan.ForAll(static snapshot => snapshot.Tracks.IsEmpty)) + plan.Map(snapshot =>
                CameraGuides.Traces(snapshot.Tracks) + CameraGuides.CueStations(workspace, entry, snapshot.Cues)
                + snapshot.Displayed(workspace.View).Find(camera => camera.Entry == workspace.View.Entry)
                    .Filter(camera => !workspace.Picture.LiveCamera.Exists(live => camera.Camera.SameProjection(live)))
                    .Map(static camera => CameraGuides.Frustum(camera.Camera)).IfNone(Widget.Empty)).IfNone(Widget.Empty);
        }).IfNone(Widget.Empty);
    }

    private static Widget SunPath(WidgetState<Workspace> workspace)
        => workspace.Value.Sun.Bind(window => {
            using Sun sun = workspace.Document.Lights.Sun;
            BoundingBox box = workspace.Document.Objects.BoundingBoxVisible;
            return SunSite.Read(sun).ToOption().Filter(_ => box.IsValid).Map(site => {
                Sphere dome = new(box.Center, box.Diagonal.Length / 2d);
                Widget path = new Manipulators.SunPath(workspace.Under(static state => state.Sun,
                    static (state, next) => state with { Sun = Some(next) }).Of(static value => value), site, dome);
                return path + window.Frames.At(workspace.Value.View.Moment).Map<Widget>(at =>
                    new WidgetPart(new Primitive.Grip(dome.Center + dome.Radius * site.Direction(site.InstantOf(at)))) { Role = WidgetRole.Caught }).IfNone(Widget.Empty);
            });
        }).IfNone(Widget.Empty);
}
