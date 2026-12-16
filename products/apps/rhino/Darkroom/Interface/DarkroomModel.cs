using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Mounting;
using Rhino;
using Rhino.Render;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomModel {
    private static readonly ConditionalWeakTable<GradedFrame, PictureProjection.Worn> s_projections = [];
    private static readonly WidgetPaint s_white = new Unicolour(ColourSpace.Rgb, 1d);
    private static readonly WidgetPaint s_clear = new WidgetPaint.Hsv(0d, 0d, 0d, 0d);

    public static Widget Of(WidgetState<DarkroomState> room)
        => room.Session.Filter(session => room.Value.View.CornerHeld || (session.Panel != PanelState.Closed &&
                (session.Hidden || (session.Tool != DarkroomInterface.Files && !room.Value.Walled))))
            .Map(session => {
                Widget active = room.Value.Picture.Frame.Map(frame => Picture(room, session, frame)).IfNone(Widget.Empty);
                return session.Hidden || room.Value.View.CornerHeld
                    ? active
                    : active + SunPath(room) + (session.Tool == DarkroomInterface.Views ? Assets(room.Value) : Widget.Empty);
            }).IfNone(Widget.Empty);

    private static Widget Picture(WidgetState<DarkroomState> room, SessionView session, GradedFrame frame) {
        DarkroomState state = room.Value;
        DarkroomView view = state.View;
        bool walking = state.Walking && !view.CornerHeld;
        bool editing = !session.Hidden && !view.CornerHeld && !walking && !view.Plain && session.Tool != DarkroomInterface.Views;
        Option<PictureTool> tool = view.Tool.Filter(_ => editing);
        if (tool.ToSeq() is [PictureTool.Strip strip]) return DarkroomStrip.Banded(room, frame, strip.Bands);

        (Widget handles, Option<PictureKind> preview) = tool.Exists(static active => active is PictureTool.Part or PictureTool.Vary)
            ? PicturePart.Of(room, frame) : (Widget.Empty, None);
        PictureKind kind = view.Preview.Filter(_ => editing).Map<PictureKind>(held => held switch {
            PicturePreview.Chain chain => chain.Difference.Map<PictureKind>(effect => new PictureKind.Film(chain.Stack, effect,
                DarkroomWords.FilmGain(hovered: true), room.Theme.Exists(static theme => !theme.Dark))).IfNone(() => new PictureKind.Graded(chain.Stack)),
            PicturePreview.Look => new PictureKind.Graded(state.EffectiveStack),
        }).IfNone(() => preview.IfNone(() => state.Shown(session)));
        PictureCache cache = PictureCache.Of(room.Document);
        CameraPicture active = new(frame.Camera, typeof(DarkroomModel), (state.Picture.SourceId, state.Picture.Revision, kind, state.Picture.Previous),
            RenderPicture.Shown(cache, state, frame, kind)) {
            Projection = walking
                ? s_projections.GetValue(frame, static held => new PictureProjection.Worn(held.Channels.Exists(static channel => channel == GuideRole.Depth.Channel)
                    ? Some<Func<IO<TextureLease>>>(() => IO.lift(() => held.GuideTexture(GuideRole.Depth).ToFin(Fault.Of(DarkroomReason.Missing, GuideRole.Depth))))
                    : None, 0.35f, 128, 96, 0.08f))
                : new PictureProjection.Matched(),
            Opacity = view.CornerHeld ? 0.9f : 1f,
        };
        Widget picture = new WidgetPart(active);
        return session.Hidden || view.CornerHeld ? picture
            : walking ? picture + Prints(state, cache)
            : !editing || view.Preview.IsSome ? picture
            : picture + tool.Map(current => current switch {
                PictureTool.Layers or PictureTool.Strip => Widget.Empty,
                PictureTool.Light => LightPoint.Of(room, frame, view.Spot),
                PictureTool.Part or PictureTool.Vary => handles,
                PictureTool.HuePick pick => Hue(room, frame.Camera.Sheet, pick.Effect),
                PictureTool.Compare compare => Compare(room, frame.Camera.Sheet, compare),
                PictureTool.Frame framing => Frame(room, frame.Camera, framing),
                PictureTool.Stops => new Widget(state.Picture.Levels.ToSeq().Bind(static levels => levels.StopLabels)
                    .Map(mark => new WidgetPart(new Primitive.Label(mark.Stops.ToString("+0;-0;0", LocalText.Culture), At(frame.Camera.Sheet, mark.At))) {
                        Role = WidgetRole.Tile,
                    })),
                PictureTool.Changes => Monoid.combine(toSeq(state.Picture.Changes.Objects.Keys).Map(id => Leader(state.Document, id,
                    state.OwnerName(id), s_white, None))),
            }).IfNone(() => state.LastOpen.Map(effect => effect.Read(new EffectHandles(room, frame))).IfNone(Widget.Empty) + Brackets(room, frame));
    }

    private static Widget Prints(DarkroomState state, PictureCache cache)
        => new(state.Queue.Entries.Filter(entry => entry.Id != state.Picture.SourceId && state.Run.Kept.Exists(id => id == entry.Id))
            .Choose(entry => state.Picture.Prints.Find(entry.Id).Map(camera => {
                EffectChain stack = entry.Stack(state.Looks, state.Stack);
                bool behind = state.Picture.LiveCamera.Exists(live => camera.Sheet.Plane.DistanceTo(live.Pose.Frame.Origin) < 0d);
                return new WidgetPart(new CameraPicture(camera, entry.Id, (camera, stack, state.Run.TakeOf(entry.Id)), size =>
                    cache.KeptProxy(state.Document, entry.Id, 0, saved => IO.lift(saved.ToFin(Fault.Of(DarkroomReason.Missing, entry.Id)))
                        .Bind(frame => RenderPicture.Shown(cache, state, frame, new PictureKind.Graded(stack))(size)))) {
                    Projection = new PictureProjection.Standing(),
                    Opacity = behind ? 0.45f : 1f,
                }) {
                    Tooltip = entry.Label, Input = new PartInput.Press(new StateEdit((_, _) => ViewRows.Stand(state, entry))),
                };
            })));

    internal static Widget Surface(Rectangle3d sheet, StateEdit click)
        => new WidgetPart(new Primitive.Path(toSeq(sheet.ToPolyline()).Take(4).Map(static corner => (ScalarPoint)corner)) { Closed = true }) {
            Input = new PartInput.Press(click),
            Style = new WidgetStyle { Fill = Some(s_clear), Stroke = Some(s_clear) },
        };

    private static Widget Hue(WidgetState<DarkroomState> room, Rectangle3d sheet, Guid id)
        => (from session in room.Session
            from at in session.Spot.Bind(room.Value.Picture.Projected)
            from sample in room.Value.Picture.Sample(at)
            let rgb = sample.Color.RgbLinear
            from effect in room.Value.Stack.Find(id)
            let light = new Vector3((float)rgb.R, (float)rgb.G, (float)rgb.B)
            from changed in EffectRows.AppliedHue(effect, light).ToOption()
            let replace = new EffectEdit.Replace(changed)
            let name = DarkroomWords.Undo(replace, room.Value.Stack, room.Document, RhinoQuantities.Of(room.Document))
            select Surface(sheet, room.Press(name, state => state.Stack.Applied(replace).Map(stack => state.Tooled(None) with { Stack = stack })))).IfNone(Widget.Empty);

    // --- [COMPARISON]

    private static Widget Compare(WidgetState<DarkroomState> room, Rectangle3d sheet, PictureTool.Compare tool) {
        CultureInfo culture = LocalText.Culture;
        string name = room.Value.BaseLook.Map(static look => look.Name).IfNone(room.Value.Now.Label);
        WidgetPart Caption(string text, double x, double y) => new(new Primitive.Label(text, sheet.PointAt(x, y))) { Role = WidgetRole.Tile };
        WidgetState<TKey> Keyed<TKey>() where TKey : FrameKey
            => room.Under<TKey>(
            static state => state.View.Held<PictureTool.Compare>().Bind(static held => held.By is TKey key ? Some(key) : None),
            static (state, key) => state.View.Held<PictureTool.Compare>().ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureTool.Compare)))
                .Map(held => state.Tooled(Some<PictureTool>(held with { By = key }))));
        return tool.By switch {
            FrameKey.Line line => Line(line),
            FrameKey.Light light => Light(light),
            FrameKey.Distance distance => Distance(distance),
        };

        Widget Line(FrameKey.Line line) {
            string side = tool.Against switch {
                CompareSide.Plain => DarkroomWords.Write(culture, "Pill.Render"),
                CompareSide.Prior => DarkroomWords.Write(culture, "Pill.Last"),
                CompareSide.Model => DarkroomWords.Write(culture, "Pill.Model"),
                CompareSide.Channel channel => DarkroomPanes.ChannelName(channel.Source, culture).IfNone(() => DarkroomWords.Write(culture, "Pill.Model")),
            };
            Bound<UnitLine> across = Keyed<FrameKey.Line>().Of(static key => key.Across);
            Bound<UnitPoint> middle = across.Focused(static ends => Some(new UnitPoint(
                Fraction.Clamped(((float)ends.From.X + (float)ends.To.X) / 2f), Fraction.Half)), static (ends, point) => {
                    float slope = ((float)ends.To.X - (float)ends.From.X) / 2f;
                    float at = float.Clamp((float)point.X, float.Abs(slope), 1f - float.Abs(slope));
                    return new UnitLine(ends.From with { X = Fraction.Clamped(at - slope) }, ends.To with { X = Fraction.Clamped(at + slope) });
                });
            double x = float.Lerp((float)line.Across.To.X, (float)line.Across.From.X, 0.05f);
            return sheet.Line(across) + sheet.Point(middle).Gripped(static grip => grip with {
                Readout = None,
                Style = grip.Style with { Extent = Some<Scalar>(15d), PickboxRadius = 15d },
            }) + Caption(name, double.Max(0d, x - 0.04d), 0.95d) + Caption(side, double.Min(1d, x + 0.04d), 0.95d);
        }

        Widget Light(FrameKey.Light light) {
            Bound<double> stops = Keyed<FrameKey.Light>().Of(Property.Of(static (FrameKey.Light key) => key.Stops)
                .Mapped(static value => (double)value, static value => (float)value) with { Domain = static _ => new Domain<double>.Measured(PicturePart.LightStops) });
            return PicturePart.LightBar(sheet, stops) + Caption(DarkroomWords.Write(culture, "Compare.WhereLight",
                ("look", name), ("stops", stops.Format.Write(PicturePart.LightStops.Notation, light.Stops))), 0.5d, 0.26d);
        }

        Widget Distance(FrameKey.Distance distance) {
            Bound<UnitsNet.Length> within = Keyed<FrameKey.Distance>().Of(Property.Of(static (FrameKey.Distance key) => key.Within) with {
                Domain = static _ => new Domain<UnitsNet.Length>.Measured(Scale.Length.Within(4d, 44d)),
            });
            Point3d left = sheet.PointAt(0.22d, 0.2d);
            Point3d right = sheet.PointAt(0.78d, 0.2d);
            return new WidgetPart(new Primitive.Path(left, right)) { Role = WidgetRole.Line }
                + Handles.Of(new Rasm.RhinoCommon.Widgets.Motion.Translate(within,
                    new Rhino.Geometry.Plane(left, sheet.Plane.XAxis), Axes.Z) { Spans = [(0d, left.DistanceTo(right))] })
                + Caption(DarkroomWords.Write(culture, "Compare.WithinDistance", ("look", name),
                    ("distance", within.Format.Write(Scale.Length.Notation, distance.Within.Meters.ToDouble()))), 0.5d, 0.26d);
        }
    }

    // --- [FRAME]

    private static Point3d At(Rectangle3d sheet, UnitPoint at) => sheet.PointAt((float)at.X, 1d - (float)at.Y);

    private static Widget Frame(WidgetState<DarkroomState> room, CameraView camera, PictureTool.Frame tool) {
        Rectangle3d sheet = camera.Sheet;
        UnitRect bounds = tool.Ratio.Area(camera.Pixels).IfNone(new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing));
        UnitRect area = room.Value.View.Region.IfNone(bounds);
        Vector2 low = area.Low.Vector;
        Vector2 high = area.High.Vector;
        Point3d Point(double x, double y) => sheet.PointAt(x, 1d - y);
        Primitive.Path Box(double x, double y, double right, double bottom) => new(Point(x, y), Point(right, y), Point(right, bottom), Point(x, bottom)) { Closed = true };
        Widget mask = new(new WidgetPart(
            Box(0d, 0d, 1d, low.Y), Box(0d, high.Y, 1d, 1d), Box(0d, low.Y, low.X, high.Y), Box(high.X, low.Y, 1d, high.Y)) {
            Style = new WidgetStyle { Fill = Some<WidgetPaint>(new WidgetPaint.Hsv(0d, 0d, 0d, 0.58d)), Stroke = Some(s_clear) },
        });
        Widget grid = new(Seq(1d / 3d, 2d / 3d).Map(step => {
            double x = double.Lerp(low.X, high.X, step);
            double y = double.Lerp(low.Y, high.Y, step);
            return new WidgetPart(new Primitive.Path(Point(x, low.Y), Point(x, high.Y)), new Primitive.Path(Point(low.X, y), Point(high.X, y))) {
                Style = new WidgetStyle { Opacity = Some<Scalar>(0.28d), Stroke = Some(s_white) },
            };
        }));
        using RenderSettings settings = room.Document.RenderSettings;
        using SafeFrame safe = settings.SafeFrame;
        Widget guides = new(Seq<RenderRegion>(new RenderRegion.Action(), new RenderRegion.Title()).Filter(_ => tool.SafeFrames)
            .Choose(region => region.Of(camera.Pixels, safe).ToOption()).Map(rect => new WidgetPart(Box(
                double.Lerp(low.X, high.X, (double)rect.Left / camera.Pixels.Width), double.Lerp(low.Y, high.Y, (double)rect.Top / camera.Pixels.Height),
                double.Lerp(low.X, high.X, (double)rect.Right / camera.Pixels.Width), double.Lerp(low.Y, high.Y, (double)rect.Bottom / camera.Pixels.Height))) {
                Role = WidgetRole.Guide,
            }));
        Widget tag = tool.Ratio is FrameRatio.Paper paper ? Paper(paper) : Widget.Empty;
        Bound<UnitRect> crop = room.Of(Property.Of(static (DarkroomState state) => state.View.Region)
            .Mapped(value => value.IfNone(bounds), static value => Some(value)));
        Bound<UnitPoint> position = crop.Focused(static rect => Some(Share((rect.Low.Vector + rect.High.Vector) / 2f)), static (rect, center) => {
            Vector2 span = rect.High.Vector - rect.Low.Vector;
            Vector2 start = Vector2.Clamp(center.Vector - span / 2f, Vector2.Zero, Vector2.One - span);
            return new UnitRect(Share(start), Share(start + span));
        });
        WidgetPart pan = new(Box(low.X, low.Y, high.X, high.Y)) {
            Style = new WidgetStyle { Fill = Some(s_clear), Stroke = Some(s_clear) },
            Input = sheet.Point(position).Grip.Input,
        };
        Bound<UnitRect> corners = crop.Focused(static rect => Some(rect), (prior, moved) => {
            Vector2 size = moved.High.Vector - moved.Low.Vector;
            if (size.X * camera.Pixels.Width < 1f || size.Y * camera.Pixels.Height < 1f) return prior;
            if (tool.Ratio is FrameRatio.Whole) return moved;

            Vector2 span = bounds.High.Vector - bounds.Low.Vector;
            Vector2 scales = size / span;
            Vector2 extent = span * float.Min(scales.X, scales.Y);
            return prior.Low == moved.Low
                ? new UnitRect(prior.Low, Share(prior.Low.Vector + extent))
                : new UnitRect(Share(prior.High.Vector - extent), prior.High);
        });
        return mask + grid + guides + pan + Corners(sheet, area, 24d) + sheet.Area(corners) + tag;

        static UnitPoint Share(Vector2 point) => new(Fraction.Clamped(point.X), Fraction.Clamped(point.Y));

        Widget Paper(FrameRatio.Paper paper) {
            (UnitsNet.Length wide, UnitsNet.Length tall) = paper.Orientation.Extent(paper.Size);
            (double printW, double printH, string unit) = paper.Metric
                ? (wide.Centimeters.ToDouble(), tall.Centimeters.ToDouble(), "cm")
                : (wide.Inches.ToDouble(), tall.Inches.ToDouble(), "in");
            string label = DarkroomWords.Write(LocalText.Culture, "Frame.PrintTag",
                ("w", paper.Pixels.Width), ("h", paper.Pixels.Height), ("printW", printW), ("printH", printH),
                ("unit", unit), ("dpi", paper.Dpi));
            return new WidgetPart(new Primitive.Label(label, Point((low.X + high.X) / 2d, low.Y))) { Role = WidgetRole.Tile };
        }
    }

    private static Widget Corners(Rectangle3d sheet, UnitRect area, double length)
        => new(Seq(area.Low, new UnitPoint(area.High.X, area.Low.Y), area.High, new UnitPoint(area.Low.X, area.High.Y)).Map(corner => {
            double x = corner.X == area.Low.X ? length : -length;
            double y = corner.Y == area.Low.Y ? -length : length;
            return new WidgetPart(new Primitive.Path(new ScalarPoint(x, 0d, 0d), new ScalarPoint(0d, 0d, 0d), new ScalarPoint(0d, y, 0d))) {
                Frame = new PartFrame.Sized(sheet.Plane with { Origin = At(sheet, corner) }),
                Style = new WidgetStyle { Width = Some<Scalar>(2d), Stroke = Some(s_white) },
            };
        }));

    private static Widget Brackets(WidgetState<DarkroomState> room, GradedFrame frame)
        => room.Hovered.Bind(key => {
            Option<Effect> film = room.Value.Stack.Effects.Find(effect => key.Within(DarkroomInterface.KeyOf(effect.Id)));
            bool track = LightPoint.IsJudgingKey(key) || key.Within(Effect.Setting(static (ContrastGrade grade) => grade.Amount).Key);
            return Some(room.Value.View.Spot).Filter(_ => film.IsSome || track).Map(at => {
                UnitPoint spot = film.Filter(static held => held.Kind.Scale == EffectScale.Broad)
                    .Bind(held => room.Value.Picture.SpotFor(held.Id, at)).IfNone(at);
                EffectScale scale = film.Map(static held => held.Kind.Scale).IfNone(EffectScale.Broad);
                return Corners(frame.Camera.Sheet, RenderPicture.PatchArea(frame.Extent, scale, spot, EffectRows.PatchSize), 9d);
            });
        }).IfNone(Widget.Empty);

    // --- [DOCUMENT]

    private static Widget Assets(DarkroomState state)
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
            WidgetPart locate = new(new Primitive.Label(DarkroomWords.Write(LocalText.Culture, "Check.Locate"), new ScalarPoint(44d, 20d, 0d))) {
                Frame = frame, Role = WidgetRole.Tile,
                Input = new PartInput.Press(new StateEdit((_, _) => CameraPose.Move(doc, new ViewportSet.One(new ViewportTarget.Active()),
                    _ => new CameraFit.Extents(box).Pose(doc, new ViewportTarget.Active()), new Redraw.AllViews()).Map(static _ => unit))),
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

    private static Widget SunPath(WidgetState<DarkroomState> room)
        => room.Value.Sun.Bind(window => {
            using Sun sun = room.Document.Lights.Sun;
            BoundingBox box = room.Document.Objects.BoundingBoxVisible;
            return SunSite.Read(sun).ToOption().Filter(_ => box.IsValid).Map(site => {
                Sphere dome = new(box.Center, box.Diagonal.Length / 2d);
                Widget path = new Manipulators.SunPath(room.Under<SunWindow>(static state => state.Sun,
                    static (state, next) => state with { Sun = Some(next) }).Of(static value => value), site, dome);
                return path + window.Frames.At(room.Value.View.Moment).Map<Widget>(at =>
                    new WidgetPart(new Primitive.Grip(dome.Center + dome.Radius * site.Direction(site.InstantOf(at)))) { Role = WidgetRole.Caught }).IfNone(Widget.Empty);
            });
        }).IfNone(Widget.Empty);

    // --- [HANDLES]

    private sealed record EffectHandles(WidgetState<DarkroomState> Room, GradedFrame Frame) : EffectReader<Widget> {
        public override Widget Read<T>(Effect<T> effect)
            => Spatial(effect) + Frame.Camera.Sheet.Each(Room.Under<T>(
                        room => room.Stack.Find(effect.Id).Bind(static held => held is Effect<T> own ? Some(own.State) : None),
                        (room, state) => room.Stack.Find(effect.Id).ToFin(Fault.Of(DarkroomReason.Missing, effect.Id))
                            .Bind(held => held is Effect<T> current ? room.Stack.Applied(new EffectEdit.Replace(current with { State = state }))
                                : Fault.Of(DarkroomReason.Missing, effect.Id))
                            .Map(stack => room with { Stack = stack }))
                    .Derived
                + Room.Under<FlareSource.Point>(
                        room => room.Stack.Find(effect.Id).Bind(static held => held switch {
                            Effect<LensFlare> { State.Source: FlareSource.Point point } => Some(point),
                            Effect<LightRays> { State.Source: FlareSource.Point point } => Some(point),
                            _ => None,
                        }),
                        (room, point) => room.Stack.Find(effect.Id).ToFin(Fault.Of(DarkroomReason.Missing, effect.Id))
                            .Bind(held => held switch {
                                Effect<LensFlare> flare => room.Stack.Applied(new EffectEdit.Replace(flare with { State = flare.State with { Source = point } })),
                                Effect<LightRays> rays => room.Stack.Applied(new EffectEdit.Replace(rays with { State = rays.State with { Source = point } })),
                                _ => Fault.Of(DarkroomReason.Missing, effect.Id),
                            })
                            .Map(stack => room with { Stack = stack }))
                    .Derived
                    .Filter(static bound => bound is Bound<Vector2> { Value.IsSome: true }))
                + Monoid.combine(effect.Where.Layers.Map((layer, at) => Placed(effect.Id, layer.Source, at)));

        private Widget Spatial(Effect effect)
            => effect switch {
                Effect<Vignette> { State: Vignette.Outline outline } => VignetteHandle(effect.Id, outline),
                Effect<Fog> { State: Fog.Depth } => DepthFogHandle(effect.Id),
                _ => Widget.Empty,
            };

        private Widget VignetteHandle(Guid id, Vignette.Outline outline) {
            Rectangle3d sheet = Frame.Camera.Sheet;
            WidgetState<Vignette.Outline> oval = Room.Under<Vignette.Outline>(
                state => state.Stack.Find(id).Bind(static held => held is Effect<Vignette> { State: Vignette.Outline current } ? Some(current) : None),
                (state, next) => state.Stack.Find(id).ToFin(Fault.Of(DarkroomReason.Missing, id))
                    .Bind(held => held is Effect<Vignette> vignette ? state.Stack.Applied(new EffectEdit.Replace(vignette with { State = next }))
                        : Fault.Of(DarkroomReason.Missing, id)).Map(stack => state with { Stack = stack }));
            Rhino.Geometry.Plane plane = sheet.Plane with { Origin = At(sheet, outline.Center) };
            WidgetPart cross = new(new Primitive.Path(new ScalarPoint(-8d, 0d, 0d), new ScalarPoint(8d, 0d, 0d)),
                new Primitive.Path(new ScalarPoint(0d, -8d, 0d), new ScalarPoint(0d, 8d, 0d))) {
                Frame = new PartFrame.Sized(plane),
                Style = new WidgetStyle { Stroke = Some(s_white) },
            };
            Handle edge = Handles.Radius(oval.Of(static value => value.Width), plane, 4d, 240d);
            return (Widget)sheet.Point(oval.Of(static value => value.Center)) + cross + edge.Gripped(grip => grip with {
                Primitives = grip.Primitives + toSeq(grip.Primitives.OfType<Primitive.Sector>()).Bind(static ring =>
                    Seq<Primitive>(new Primitive.Grip(new ScalarPoint(ring.Outer, 0d, 0d)), new Primitive.Grip(new ScalarPoint(0d, ring.Outer, 0d)),
                        new Primitive.Grip(new ScalarPoint(-ring.Outer, 0d, 0d)), new Primitive.Grip(new ScalarPoint(0d, -ring.Outer, 0d)))),
            });
        }

        private Widget DepthFogHandle(Guid id) {
            CameraPose pose = Frame.Camera.Pose;
            return Handles.Along(Room.Under<Fog.Depth>(
                state => state.Stack.Find(id).Bind(static held => held is Effect<Fog> { State: Fog.Depth depth } ? Some(depth) : None),
                (state, depth) => state.Stack.Find(id).ToFin(Fault.Of(DarkroomReason.Missing, id))
                    .Bind(held => held is Effect<Fog> fog ? state.Stack.Applied(new EffectEdit.Replace(fog with { State = depth }))
                        : Fault.Of(DarkroomReason.Missing, id))
                    .Map(stack => state with { Stack = stack })).Of(static depth => depth.Start), new Ray3d(pose.Frame.Origin, pose.Target - pose.Frame.Origin));
        }

        private Widget Placed(Guid effect, CoverageSource source, int at)
            => source switch {
                CoverageSource.Ramp => Frame.Camera.Sheet.Line(Sourced<CoverageSource.Ramp>(effect, at).Of(static ramp => ramp.Along)),
                CoverageSource.Shape => Frame.Camera.Sheet.Area(Sourced<CoverageSource.Shape>(effect, at).Under<UnitRect>(
                    shape => Some(shape.Region.Bounds(Frame.Extent)),
                    (shape, area) => shape.Region.Filling(area, Frame.Extent).Map(region => shape with { Region = region })).Of(static area => area)),
                CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light or CoverageSource.Color
                    or CoverageSource.Peaks or CoverageSource.Distance or CoverageSource.Elevation
                    or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => Widget.Empty,
            };

        private WidgetState<TSource> Sourced<TSource>(Guid effect, int at) where TSource : CoverageSource
            => Room.Under<TSource>(
                room => room.Stack.Find(effect).Bind(held => held.Where.Layers.At(at)).Bind(static layer => layer.Source is TSource own ? Some(own) : None),
                (room, source) => room.Stack.Find(effect).ToFin(Fault.Of(DarkroomReason.Missing, effect))
                    .Bind(held => room.Stack.Applied(new EffectEdit.Replace(held with {
                        Where = new Coverage(held.Where.Layers.Map((layer, index) => index == at ? layer with { Source = source } : layer)),
                    })))
                    .Map(stack => room with { Stack = stack }));
    }
}
