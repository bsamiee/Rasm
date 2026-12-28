using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using Darkroom.Cameras;
using Darkroom.Filmstrips;
using Darkroom.Grading;
using Darkroom.Grading.Masks;
using Darkroom.Output.Proofs;
using Darkroom.Queue;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets.Styling;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.UI;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewportHandles {
    private sealed record EffectHandles(WidgetState<Workspace> Room, GradedFrame Frame) : EffectReader<Widget> {
        public override Widget Read<T>(Effect<T> effect)
            => Spatial(effect)
                + Frame.Camera.Sheet.Each(State<T, T>(effect.Id).Derived
                    + (effect is Effect<FlareScene> { State.Lamps: var lamps } ? lamps : []).Map((_, at) => Focus(effect.Id,
                        held => held is Effect<FlareScene> { State.Lamps: var placed } ? placed.At(at).Bind(static lamp => lamp.Place is LampPlace.Seen seen ? Some(seen) : None) : None,
                        Fin<Effect> (held, seen) => held is Effect<FlareScene> flare
                            ? flare with { State = flare.State with { Lamps = flare.State.Lamps.Map((lamp, index) => index == at ? lamp with { Place = seen } : lamp).Strict() } }
                            : Fault.Of(FinishingReason.Missing, held.Id)).Derived.Filter(static bound => bound is Bound<Vector2> { Value.IsSome: true })).Flatten())
                + Monoid.combine(Focus(effect.Id, static held => Some(held.Where), static (held, where) => held with { Where = where })
                    .Each(static where => where.Layers, static (_, layers) => new Coverage(layers))
                    .Filter(static layer => layer.Value.Source is CoverageSource.Ramp or CoverageSource.Shape)
                    .Map(layer => CoverageControls.In(LocalText.Culture).Drawn(layer, Frame, static (at, _) => at, static (_, _) => Widget.Empty)));

        private WidgetState<TPart> Focus<TPart>(Guid id, Func<Effect, Option<TPart>> read, Func<Effect, TPart, Fin<Effect>> write) where TPart : notnull
            => Room.Under(workspace => workspace.Stack.Find(id).Bind(read), (workspace, part) => workspace.Edited(id, held => write(held, part)));

        private WidgetState<TState> State<T, TState>(Guid id) where T : class, IEffect<T> where TState : notnull, T
            => Focus(id, static held => held is Effect<T> { State: TState state } ? Some(state) : None,
                static Fin<Effect> (held, state) => held is Effect<T> current ? current with { State = state } : Fault.Of(FinishingReason.Missing, held.Id));

        private Widget Spatial(Effect effect)
            => effect switch {
                Effect<Vignette> { State: Vignette.Outline outline } => VignetteHandle(effect.Id, outline),
                Effect<Fog> { State: Fog.Depth } => Handles.Along(State<Fog, Fog.Depth>(effect.Id).Of(static depth => depth.Start),
                    new Ray3d(Frame.Camera.Frame.Origin, Frame.Camera.Target - Frame.Camera.Frame.Origin)),
                Effect<VolumeScene> => Monoid.combine(State<VolumeScene, VolumeScene>(effect.Id)
                    .Each(static scene => scene.Volumes, static (scene, volumes) => scene with { Volumes = volumes })
                    .Filter(static volume => volume.Value.Form is not VolumeForm.Sprites).Map(VolumeBox)),
                Effect<Sky> => Monoid.combine(State<Sky, Sky>(effect.Id).Each(static sky => sky.Clouds, static (sky, decks) => sky with { Clouds = decks })
                    .Filter(static deck => deck.Value.Body is CloudVolume).Map(CloudBox)),
                Effect<Sea> => Handles.Along(State<Sea, Sea>(effect.Id).Of(static sea => sea.Level), new Ray3d(new Point3d(Frame.Camera.Target.X, Frame.Camera.Target.Y, 0d), Vector3d.ZAxis)),
                _ => Widget.Empty,
            };

        // --- [BOXES]

        [Description("The middle of the floor of a volume, with the box about it once it has a size. A box is widened about its middle and raised from its floor")]
        private static Widget VolumeBox(WidgetState<Volume> volume) {
            double unit = Quantities.As(UnitsNet.Length.FromMeters(1d), volume.Units.Length);
            Volume held = volume.Value;
            Vector3 across = Vector3.Transform(Vector3.UnitX, held.Turn);
            Vector3 along = Vector3.Transform(Vector3.UnitY, held.Turn);
            Rhino.Geometry.Plane floor = new(Placed(held.Floor), new Vector3d(across.X, across.Y, across.Z), new Vector3d(along.X, along.Y, along.Z));
            Widget middle = Handles.Point(volume.Of(Property.Of(static (Volume box) => box.Floor)
                .Mapped<Point3d>(Placed, at => new Vector3((float)(at.X / unit), (float)(at.Y / unit), (float)(at.Z / unit)))));
            return held.SizeY == UnitsNet.Length.Zero ? middle
                : Box(floor, (held.SizeX, held.SizeZ, held.SizeY), unit, middle, volume.Of(static box => box.SizeX), volume.Of(static box => box.SizeZ), volume.Of(static box => box.SizeY));

            Point3d Placed(Vector3 at) => new(unit * at.X, unit * at.Y, unit * at.Z);
        }

        [Description("The box of a solved cloud, from the base of its deck through its depth")]
        private static Widget CloudBox(WidgetState<CloudDeck> deck) {
            double unit = Quantities.As(UnitsNet.Length.FromMeters(1d), deck.Units.Length);
            WidgetState<CloudVolume> volume = deck.Under(static held => held.Body is CloudVolume body ? Some(body) : None, static (held, body) => held with { Body = body });
            Bound<Point3d> middle = deck.Of(new Property<CloudDeck, Point3d>(new Key.Named(nameof(Volume.Floor)), Wording.Write(LocalText.Culture, "Solved.Middle"), held => Some(Base(held))) {
                Write = Some<Func<CloudDeck, Point3d, Fin<CloudDeck>>>((held, at) => held with {
                    CenterX = UnitsNet.Length.FromMeters(at.X / unit),
                    CenterZ = UnitsNet.Length.FromMeters(-at.Y / unit),
                    BaseHeight = UnitsNet.Length.FromMeters(double.Max(0d, at.Z / unit)),
                }),
            });
            (double sine, double cosine) = double.SinCos(deck.Value.Body is CloudVolume { Turn: var turn } ? turn.Radians.ToDouble() : 0d);
            return deck.Value.Body is CloudVolume box
                ? Box(new Rhino.Geometry.Plane(Base(deck.Value), new Vector3d(cosine, -sine, 0d), new Vector3d(sine, cosine, 0d)), (box.SizeX, box.SizeZ, deck.Value.Depth), unit, Handles.Point(middle),
                    volume.Of(static held => held.SizeX), volume.Of(static held => held.SizeZ), deck.Of(static held => held.Depth))
                : Widget.Empty;

            Point3d Base(CloudDeck held) => new(unit * held.CenterX.Meters.ToDouble(), -unit * held.CenterZ.Meters.ToDouble(), unit * held.BaseHeight.Meters.ToDouble());
        }

        private static Widget Box(Rhino.Geometry.Plane floor, (UnitsNet.Length Across, UnitsNet.Length Along, UnitsNet.Length Up) size, double unit, Widget middle,
            Bound<UnitsNet.Length> across, Bound<UnitsNet.Length> along, Bound<UnitsNet.Length> up) {
            Seq<(double X, double Y)> corners = [(-0.5d, -0.5d), (0.5d, -0.5d), (0.5d, 0.5d), (-0.5d, 0.5d)];
            return new Widget(new WidgetPart([
                    new Primitive.Path(corners.Map(corner => At(corner, 0d))) { Closed = true }, new Primitive.Path(corners.Map(corner => At(corner, 1d))) { Closed = true },
                    .. corners.Map<Primitive>(corner => new Primitive.Path(At(corner, 0d), At(corner, 1d))),
                ]) { Role = WidgetRole.Guide, Style = new WidgetStyle { Stroke = Some(s_white) } })
                + middle + Handles.Along(across, new Ray3d(floor.Origin, floor.XAxis), share: 0.5d) + Handles.Along(along, new Ray3d(floor.Origin, floor.YAxis), share: 0.5d)
                + Handles.Along(up, new Ray3d(floor.Origin, floor.ZAxis));

            ScalarPoint At((double X, double Y) corner, double rise)
                => floor.PointAt(unit * size.Across.Meters.ToDouble() * corner.X, unit * size.Along.Meters.ToDouble() * corner.Y, unit * size.Up.Meters.ToDouble() * rise);
        }

        private Widget VignetteHandle(Guid id, Vignette.Outline outline) {
            Rectangle3d sheet = Frame.Camera.Sheet;
            WidgetState<Vignette.Outline> oval = State<Vignette, Vignette.Outline>(id);
            return outline.Boundary(Frame.Extent).ToOption()
                    .Map(boundary => sheet.Contour(Frame.Extent, boundary, new WidgetStyle { Stroke = Some(s_white) })).IfNone(Widget.Empty)
                + sheet.Sized(oval.Of(static value => value.Center), (oval.Of(static value => value.Width), oval.Of(static value => value.Height)));
        }
    }

    private static readonly ConditionalWeakTable<GradedFrame, PictureProjection.Worn> s_projections = [];
    private static readonly WidgetPaint s_white = new Unicolour(ColourSpace.Rgb, 1d);
    private static readonly WidgetStyle s_brackets = new() { Width = Some<Scalar>(2d), Stroke = Some(s_white) };

    // --- [PICTURES]

    public static Widget Of(WidgetState<Workspace> workspace) {
        Workspace state = workspace.Value;
        WorkspaceView view = state.View;
        return workspace.Session.Filter(session => !view.PlacingCamera && (view.CornerHeld || (session.Panel != PanelState.Closed
                && (session.Hidden || ((session.Tool != PanelInterface.Files || !ProofRows.HasProof(state, session)) && !state.ShowsSheet)))))
            .Map(session => {
                bool bare = session.Hidden || view.CornerHeld;
                bool lighting = !bare && session.Tool == PanelInterface.Render && !state.RenderingPreview
                    && SceneLighting.InModel(workspace.Document) && SceneLighting.Focused(state).IsSome;
                return view.ViewportComparison.Filter(_ => !bare).Match(
                    Some: styles => ComparisonStrip.Shown(workspace, styles).IfNone(Widget.Empty) + (lighting ? SceneLighting.Handles(workspace) : Widget.Empty),
                    None: () => {
                        Widget picture = state.Picture.Frame.Filter(_ => view.CornerHeld || (view.CameraPlayback.IsNone && !lighting && !state.ShowsModel(session)))
                            .Map(frame => Picture(workspace, session, frame, bare)).IfNone(Widget.Empty);
                        return bare ? picture : picture + (lighting ? SceneLighting.Handles(workspace) : SunPath(workspace))
                            + (session.Tool == PanelInterface.Views ? Assets(state) + CameraPath(workspace) : Widget.Empty);
                    });
            }).IfNone(Widget.Empty);
    }

    private static Widget Picture(WidgetState<Workspace> workspace, SessionView session, GradedFrame frame, bool bare) {
        Workspace state = workspace.Value;
        WorkspaceView view = state.View;
        Rectangle3d sheet = frame.Camera.Sheet;
        bool walking = state.Walking && !view.CornerHeld;
        bool editing = !bare && !walking && !view.Plain && session.Tool == PanelInterface.Picture;
        PictureKind shown = state.Shown(session);
        (Widget handles, Option<PictureKind> preview) = !editing || view.Proof.IsSome ? (Widget.Empty, None) : view.Tool.Match(
            Some: tool => tool switch {
                PictureTool.Part mask => state.Stack.Find(mask.Effect).Map(effect => MaskTool.Drawn(workspace, frame, mask, effect)).IfNone((Widget.Empty, None)),
                PictureTool.Vary vary => (state.Stack.Find(vary.Effect).Map(effect => VariationTool.Drawn(workspace, frame, vary.Setting, effect)).IfNone(Widget.Empty), None),
                PictureTool.Light => (BaseAdjustments.Drawn(workspace, frame, view.Spot), None),
                PictureTool.HuePick pick => (Hue(workspace, frame, pick), None),
                PictureTool.Compare compare => (shown is PictureKind.Keyed ? Compare(workspace, frame, compare) : Widget.Empty, None),
                PictureTool.Frame framing => (Frame(workspace, frame.Camera, framing), None),
                PictureTool.Stops => (Levels(workspace, sheet) + Waveform(workspace, frame), None),
                PictureTool.Changes => (Monoid.combine(toSeq(state.Picture.Changes.Objects.Keys).Map(id => Leader(state.Document, id, state.OwnerName(id), s_white, None))), None),
                PictureTool.Layers or PictureTool.Strip or PictureTool.Styles or PictureTool.Sheet or PictureTool.Results => (Widget.Empty, None),
            },
            None: () => (state.LastOpen.Map(effect => effect.Read(new EffectHandles(workspace, frame))).IfNone(Widget.Empty) + Brackets(workspace, frame), None));
        PictureKind kind = (view.Proof.Bind(held => editing && held is PicturePreview.Layer { Id: var effect, Mode: LayerProof.Difference } && state.EffectiveStack.Find(effect).IsSome
                ? Some<PictureKind>(new PictureKind.Film(state.EffectiveStack, effect, Wording.FilmGain(hovered: true), workspace.Theme.Exists(static theme => !theme.Dark))) : None)
            || preview).IfNone(shown);
        Widget place = editing && view.Loupe && view.Tool.ForAll(tool => tool is PictureTool.Compare or PictureTool.Layers or PictureTool.Changes || (tool is PictureTool.Stops && view.Scope.Plane.IsNone))
            ? Placed(workspace, frame) : Widget.Empty;
        PictureProjection projection = session.Stage.Active.Filter(_ => view.CornerHeld).Bind(static region =>
                region.Key is Key.Ordinal seat ? Some<PictureProjection>(new PictureProjection.Screen(seat.Index)) : None)
            .IfNone(() => walking
                ? s_projections.GetValue(frame, static held => new PictureProjection.Worn(
                    IO.lift(() => held.GuideTexture(PlaneRole.Depth).Map(static depth => new CameraFrame(depth.Detached(), depth))), 0.35f, 128, 96, 0.08f))
                : new PictureProjection.Matched());
        Widget picture = editing && kind is PictureKind.Keyed keyed && (keyed.Key is FrameKey.Line || keyed.Against is CompareSide.Model) ? Compared(keyed) : new WidgetPart(Pictured(kind));
        Widget refusal = state.StackFor(session).Match(
            Succ: static _ => Widget.Empty,
            Fail: error => new WidgetPart(new Primitive.Label(Wording.Refusal(error, RhinoQuantities.Of(state.Document), LocalText.Culture), sheet.PointAt(UnitPoint.Bottom)) {
                Places = LabelPlace.Near,
            }) {
                Role = WidgetRole.Label,
                Style = new WidgetStyle { Ink = Some(s_white), Reveal = WidgetReveal.Always },
            });
        return view.Held<PictureTool.Strip>().Filter(_ => editing).Bind(strip => ComparisonStrip.Shown(workspace, frame, strip.Bands))
            .IfNone(picture + (walking && !bare ? Prints(state) : place + handles) + refusal);

        CameraPicture Pictured(PictureKind drawn)
            => new(frame.Camera, typeof(ViewportHandles), (state.Picture.SourceId, state.Picture.Revision, drawn, state.Picture.Previous), RenderPicture.Shown(state, frame, drawn)) {
                Projection = projection,
                Opacity = view.CornerHeld ? 0.9f : 1f,
            };

        Widget Compared(PictureKind.Keyed keyed) {
            object group = (typeof(CompareSide), state.Picture.SourceId, frame.Camera);
            CameraPicture against = new(frame.Camera, typeof(CompareSide), (keyed.Against, state.Picture.Revision, state.Picture.SceneStamp, state.Picture.RegisteredPrevious,
                keyed.Against is CompareSide.Look look ? RenderPicture.ComparisonGrade(state, look.Id) : EffectChain.Empty), RenderPicture.Compared(state, frame, keyed.Against)) {
                Projection = projection,
            };
            (CameraPicture front, CameraPicture back) = keyed.Key is FrameKey.Line { Across: var seam }
                ? Pictured(new PictureKind.Graded(keyed.Stack)).Divided(seam, against, group)
                : (Pictured(keyed) with { FrameGroup = Some(group) }, against with { FrameGroup = Some(group) });
            return new WidgetPart(back) + new WidgetPart(front);
        }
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

    private static Widget Waveform(WidgetState<Workspace> workspace, GradedFrame frame) {
        Workspace state = workspace.Value;
        Rectangle3d sheet = frame.Camera.Sheet;
        WidgetStyle style = new() { Stroke = Some(s_white), Reveal = WidgetReveal.Always, OccludedOpacity = 1d };
        return state.View.Scope.Plane.IsNone ? Widget.Empty
            : (from levels in state.Picture.Levels
               from held in state.View.Held<PictureTool.Stops>().Bind(static stops => stops.Cell).Filter(cell => state.View.Scope == cell.Scope)
               from cell in ToneScope.WaveformAt(levels, held.Scope, (cells, plane) => held.FromPicture ? cells.At(state.View.Spot, plane) : held.Index)
               select new Widget(Seq(cell.Left, cell.Right).Distinct().Map(edge =>
                       new WidgetPart(new Primitive.Path(sheet.PointAt((float)edge, 0d), sheet.PointAt((float)edge, 1d))) { Role = WidgetRole.Guide, Style = style })
                   + cell.Footprints.Map(area => new WidgetPart(sheet.Cropped(area).Outline()) {
                       Role = WidgetRole.Guide,
                       Style = style with { Fill = Some<WidgetPaint>(WidgetPaint.Of(0d, 0d, 1d, 0.14d)) },
                   }))).IfNone(Widget.Empty)
                + PickSurface(workspace, frame, new Key.Named(nameof(PictureTool.Stops)), Wording.Write(LocalText.Culture, "Levels.Waveform"),
                    static (held, at) => held with {
                        View = held.View with {
                            Spot = at,
                            Tool = Some<PictureTool>(new PictureTool.Stops(from levels in held.Picture.Levels
                                                                           from cell in ToneScope.WaveformAt(levels, held.View.Scope, (cells, plane) => cells.At(at, plane))
                                                                           select cell with { FromPicture = true })),
                        },
                    });
    }

    private static Widget Prints(Workspace state)
        => new(state.Queue.Entries.Filter(entry => entry.Id != state.Picture.SourceId && state.Run.Kept.ContainsKey(entry.Id))
            .Choose(entry =>
                from print in state.Picture.Prints.Find(entry.Id)
                from stack in entry.Stack(state.Looks, state.Grade.Stack).ToOption()
                let camera = print.Camera
                let behind = state.Picture.Viewer.Exists(viewer => camera.Sheet.Plane.DistanceTo(viewer.Camera.Frame.Origin) < 0d)
                select new WidgetPart(new CameraPicture(camera, entry.Id, (print, stack), size =>
                    PictureCache.Of(state.Document).Kept(state.Document, print.Source, KeptSize.Picture, frame => RenderPicture.Shown(state, frame, new PictureKind.Graded(stack))(size))) {
                    Projection = new PictureProjection.Standing(),
                    Opacity = behind ? 0.45f : 1f,
                }) {
                    Tooltip = entry.Label, Input = new PartInput.Press(new StateEdit((_, _) => ViewRows.Stand(state, entry, Some(print.Source.Moment.To())))),
                }));

    [Description("Takes a click in the picture as the place that is held")]
    internal static Widget Placed(WidgetState<Workspace> workspace, GradedFrame frame)
        => PickSurface(workspace, frame, new Key.Named(nameof(WorkspaceView.Spot)), Wording.Write(LocalText.Culture, "Rail.Hold"), static (held, at) => Overlays.At(held, at));

    internal static Widget PickSurface(WidgetState<Workspace> workspace, GradedFrame frame, Key key, string name,
        Func<Workspace, UnitPoint, Fin<Workspace>> picked, Func<UnitPoint, Option<(string Action, Option<string> Detail)>>? caption = null) {
        Rectangle3d sheet = frame.Camera.Sheet;
        Option<PictureTool> tool = workspace.Value.View.Tool;
        return sheet.Pick(new StateEdit((_, point) => workspace.Press(name, state =>
                (from at in sheet.CoordinatesAt(point)
                 where state.View.Tool == tool && state.Picture.Frame.Exists(live => ReferenceEquals(live, frame))
                 select picked(state, at)).IfNone(state)).Ran([], point)), key)
            + (from read in Optional(caption)
               from session in workspace.Session
               from at in session.Spot.Bind(workspace.Value.Picture.Projected)
               from words in read(at)
               select Pointed(words, sheet.PointAt(at))).IfNone(Widget.Empty);

        static Widget Pointed((string Action, Option<string> Detail) words, Point3d at) {
            Readout heading = ((Readout)words.Action).Weighted(Font.FontWeight.Semibold);
            return new WidgetPart(new Primitive.Grip(at) { Marker = Some(GripUserInterfaceObjectShape.Circle) }) { Role = WidgetRole.Handle }
                + new WidgetPart(new Primitive.Label(words.Detail.Map(detail => heading + $"\n{detail}").IfNone(heading), at) { Places = LabelPlace.Beside }) { Role = WidgetRole.Label };
        }
    }

    private static Widget Hue(WidgetState<Workspace> workspace, GradedFrame frame, PictureTool.HuePick pick) {
        CultureInfo culture = LocalText.Culture;
        string name = Wording.Write(culture, "Part.SampleHue");
        return PickSurface(workspace, frame, new Key.Named(nameof(PictureTool.HuePick)).Under(PanelInterface.KeyOf(pick.Effect)), name, (state, at) =>
            SceneHue(frame, at).Map(rgb => state.Edited(pick.Effect, effect => effect.AroundHue().ToFin(Fault.Of(FinishingReason.Missing, effect.Kind.Key)).Bind(around => around(rgb)))
                .Map(static updated => updated.Tooled(None))).IfNone(state), at => (SceneHue(frame, at).IsSome ? name : Wording.Write(culture, "Part.NoHue"), Option<string>.None));
    }

    internal static Option<Vector3> SceneHue(GradedFrame frame, UnitPoint point)
        => frame.At(point).Bind(static sample => sample.SceneRgb).Filter(static rgb => HueRange.HasHue(rgb));

    private static Widget Compare(WidgetState<Workspace> workspace, GradedFrame frame, PictureTool.Compare tool) {
        CultureInfo culture = LocalText.Culture;
        Rectangle3d sheet = frame.Camera.Sheet;
        string name = workspace.Value.BaseLook.Map(look => look.DisplayName(culture)).IfNone(workspace.Value.Now.Label);
        return tool.By switch {
            FrameKey.Line => sheet.Divider(workspace, Keyed<FrameKey.Line>().Of(static key => key.Across), (name, tool.Against.Title(workspace.Value, culture))),
            FrameKey.Light light => Light(light),
            FrameKey.Distance { Within: var within } => frame.Camera.Depths(Keyed<FrameKey.Distance>().Of(Property.Of(static (FrameKey.Distance key) => key.Within)
                    .Mapped(static at => (Near: at, Far: at), static ends => ends.Near)), (Wording.Write(culture, "Pill.Distance"), Wording.Write(culture, "Pill.Distance")),
                (at, _) => workspace.Units.Format(at), frame.DepthRange.Map(static range => range.Far))
                + Caption("Compare.WithinDistance", ("distance", workspace.Units.Format(within))),
        };

        Widget Light(FrameKey.Light light) {
            Bound<double> stops = Keyed<FrameKey.Light>().Of(Property.Of(static (FrameKey.Light key) => key.Stops)
                .Mapped(static value => (double)value, static value => (float)value) with { Domain = static _ => new Domain<double>.Measured(CoverageControls.LightStops) });
            return CoverageHandles.LightBar(CoverageControls.LightStops, sheet, (stops, None)) + Caption("Compare.WhereLight", ("stops", stops.Format.Write(CoverageControls.LightStops.Notation, light.Stops)));
        }

        WidgetPart Caption(string key, (string Name, MessageValue Value) reading)
            => new(new Primitive.Label(Wording.Write(culture, key, ("look", name), reading), sheet.PointAt(0.5d, 0.26d))) { Role = WidgetRole.Tile };

        WidgetState<TKey> Keyed<TKey>() where TKey : FrameKey
            => workspace.Under<TKey>(
                static state => state.View.Held<PictureTool.Compare>().Bind(static held => held.By is TKey key ? Some(key) : None),
                static (state, key) => state.View.Held<PictureTool.Compare>().ToFin(Fault.Of(FinishingReason.Missing, nameof(PictureTool.Compare)))
                    .Map(held => state.Tooled(Some<PictureTool>(held with { By = key }))));
    }

    // --- [FRAME]

    private static Widget Frame(WidgetState<Workspace> workspace, CameraView camera, PictureTool.Frame tool) {
        UnitRect bounds = tool.Ratio.Area(camera.Pixels).IfNone(UnitRect.Unit);
        Bound<UnitRect> crop = workspace.Of(Property.Of(static (Workspace state) => state.View.Region)
            .Mapped(value => value.IfNone(bounds), static value => Some(value)));
        return camera.Sheet.Crop(tool.Ratio is FrameRatio.Whole ? Bound.ReadOnly(crop.Key, crop.Name, bounds) : crop, new Vector2(camera.Pixels.Width, camera.Pixels.Height),
            tool.Ratio.Aspect, tool.SafeFrames ? SafeAreas(workspace.Document, camera.Pixels) : []);
    }

    private static Seq<UnitRect> SafeAreas(RhinoDoc doc, System.Drawing.Size pixels) {
        using RenderSettings settings = doc.RenderSettings;
        using SafeFrame configured = settings.SafeFrame;
        using SafeFrame safe = new(configured) { Enabled = true, ActionFrameOn = true, TitleFrameOn = true };
        return PixelExtent.Validated(pixels.Width, pixels.Height).ToOption().ToSeq().Bind(extent => Seq(RenderRegion.ActionFrame, RenderRegion.TitleFrame)
            .Choose(region => region.Of(pixels, safe).ToOption()).Map(extent.Area)).Strict();
    }

    private static Widget Brackets(WidgetState<Workspace> workspace, GradedFrame frame)
        => workspace.Hovered.Bind(key => {
            Option<Effect> film = workspace.Value.Stack.Effects.Find(effect => key.Within(PanelInterface.KeyOf(effect.Id)));
            bool track = BaseAdjustments.IsMain(key);
            Option<UnitRect> strip = from effect in film
                                     where key.Within(new Key.Named(nameof(StripSource.Strengths)))
                                     from layout in workspace.Session.Bind(StripLayout.Of)
                                     from crop in Filmstrip.StrengthCrop(workspace.Value, layout, effect)
                                     select crop;
            Option<UnitRect> detail = (film.Map(effect => (Spot: EffectRows.Spot(workspace.Value, effect), effect.Kind.Fine))
                || Conversions.Present(track, (workspace.Value.View.Spot, Fine: false)))
                .Map(held => RenderPicture.PatchArea(frame.Extent, held.Fine, held.Spot, EffectRows.PatchSize));
            return (strip || detail).Map(crop => frame.Camera.Sheet.Cropped(crop).Brackets(9d, s_brackets));
        }).IfNone(Widget.Empty);

    // --- [DOCUMENT]

    private static Widget Assets(Workspace state)
        => Monoid.combine(state.Run.MissingAssets.Bind(finding => {
            string caption = string.Join(" · ", finding.Owner.ToSeq() + finding.Asset.ToSeq());
            return finding.Objects.Map(id => Leader(state.Document, id, caption, WidgetStyleSheet.Refused, finding.Remedy));
        }));

    private static Widget Leader(RhinoDoc doc, Guid id, string label, WidgetPaint ink, Option<(string Caption, IO<Unit> Run)> remedy)
        => Optional(doc.Objects.FindId(id)).Map(item => {
            BoundingBox box = item.Geometry.GetBoundingBox(accurate: false);
            PartFrame.Facing frame = new(box.Center);
            ScalarPoint end = new(44d, 44d, 0d);
            WidgetStyle color = new() { Stroke = Some(ink), Ink = Some(ink) };
            WidgetPart locate = new(new Primitive.Label(Wording.Write(LocalText.Culture, "Check.Locate"), new ScalarPoint(44d, 20d, 0d))) {
                Frame = frame, Role = WidgetRole.Tile,
                Input = new PartInput.Press(new StateEdit((_, _) => CameraView.Fit(doc, ViewportTarget.Active, new CameraFit.Extents(box), new Redraw.AllViews()).Map(static _ => unit))),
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
                Monoid.combine(snapshot.Tracks.Map(static trace => CameraHandles.Rail(new CameraPath.FromPoints(trace.Points), trace.Aim))) + CameraGuides.CueStations(workspace, entry, snapshot.Cues)
                + snapshot.Displayed(workspace.View).Find(camera => camera.Key == PanelInterface.KeyOf(entry.Id))
                    .Filter(camera => !workspace.Picture.LiveCamera.Exists(live => camera.Camera.SameProjection(live)))
                    .Map(static camera => CameraHandles.Frustum(camera.Camera)).IfNone(Widget.Empty)).IfNone(Widget.Empty);
        }).IfNone(Widget.Empty);
    }

    private static Widget SunPath(WidgetState<Workspace> workspace)
        => workspace.Value.Sun.Bind(window => {
            using Sun sun = workspace.Document.Lights.Sun;
            BoundingBox box = workspace.Document.Objects.BoundingBoxVisible;
            return SunSite.Read(sun).ToOption().Filter(_ => box.IsValid).Map(site => {
                Sphere dome = new(box.Center, box.Diagonal.Length / 2d);
                Widget path = Manipulators.SunPath(workspace.Under(static state => state.Sun,
                    static (state, next) => state with { Sun = Some(next) }).Of(static value => value), site, dome);
                return path + window.Frames.At(workspace.Value.View.Moment).Map<Widget>(at =>
                    new WidgetPart(new Primitive.Grip(dome.Center + dome.Radius * site.Direction(site.InstantOf(at)))) { Role = WidgetRole.Caught }).IfNone(Widget.Empty);
            });
        }).IfNone(Widget.Empty);
}
