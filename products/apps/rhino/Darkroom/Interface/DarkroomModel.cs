using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Render;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record EffectHandles(WidgetState<DarkroomState> Room, GradedFrame Frame) : EffectReader<Widget> {
    public override Widget Read<T>(Effect<T> effect)
        => Frame.Camera.Sheet.Each(Room.Under<T>(
                    room => room.Stack.Find(effect.Id).Bind(static held => held is Effect<T> own ? Some(own.State) : None),
                    (room, state) => room.Stack.Applied(new EffectEdit.Replace(effect with { State = state })).Map(stack => room with { Stack = stack }))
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
            + effect.Where.Layers.Map((layer, at) => Placed(effect.Id, layer.Source, at)).Fold(Widget.Empty, static (widget, placed) => widget + placed);

    private Widget Placed(Guid effect, CoverageSource source, int at)
        => source switch {
            CoverageSource.Ramp => Frame.Camera.Sheet.Line(Sourced<CoverageSource.Ramp>(effect, at).Of(static ramp => ramp.Along)),
            CoverageSource.Shape => Frame.Camera.Sheet.Area(Sourced<CoverageSource.Shape>(effect, at).Under<UnitRect>(
                shape => Some(shape.Region.Bounds(Frame.Extent)),
                (shape, area) => shape.Region.Filling(area, Frame.Extent).Map(region => shape with { Region = region })).Of(static area => area)),
            CoverageSource.Clouds or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Light or CoverageSource.Color or CoverageSource.Peaks or CoverageSource.Distance or CoverageSource.Elevation
                or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject => Widget.Empty,
        };

    private WidgetState<TSource> Sourced<TSource>(Guid effect, int at) where TSource : CoverageSource
        => Room.Under<TSource>(
            room => room.Stack.Find(effect).Bind(held => held.Where.Layers.At(at)).Bind(static layer => layer.Source is TSource own ? Some(own) : None),
            (room, source) => room.Stack.Find(effect).ToFin(Fault.Of(DarkroomReason.Missing, effect))
                .Bind(held => room.Stack.Applied(new EffectEdit.Replace(held with { Where = new Coverage(held.Where.Layers.Map((layer, index) => index == at ? layer with { Source = source } : layer)) })))
                .Map(stack => room with { Stack = stack }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DarkroomModel {
    public static Widget Of(WidgetState<DarkroomState> room)
        => room.Value.Picture.Frame.Filter(_ => room.Value.View.Picture).Map(frame => Pictured(room, frame)
                + room.Value.View.Tool.Map(tool => tool switch {
                    PictureTool.Strip { Bands: var bands } => Banded(room, frame, bands),
                    PictureTool.Light { At: var at } => Gumball(room, frame.Camera.Sheet, at),
                    PictureTool.Compare or PictureTool.Stops or PictureTool.Frame => Widget.Empty,
                }).IfNone(Widget.Empty)
                + Fogged(room, frame.Camera))
            .IfNone(Widget.Empty)
            + Framed(room)
            + Marked(room.Value.Run.Findings, room.Value.View.Checks)
            + room.Value.Sun.Bind(_ => Sited(room.Document).ToOption())
                .Map<Widget>(site => new Manipulators.SunPath(
                    room.Under<SunWindow>(static state => state.Sun, static (state, window) => state with { Sun = Some(window) }).Of(static window => window),
                    site,
                    new Sphere(room.Document.Objects.BoundingBoxVisible.Center, room.Document.Objects.BoundingBoxVisible.Diagonal.Length / 2d)))
                .IfNone(Widget.Empty);

    private static Widget Pictured(WidgetState<DarkroomState> room, GradedFrame frame)
        => new WidgetPart(new CameraPicture(frame.Camera, nameof(Pictured), (frame, room.Value.Stack, room.Value.Shown), RenderPicture.Shown(room.Value, frame, room.Value.Shown)))
            + room.Value.View.Held<PictureTool.Compare>()
                .Map(compare => compare.By switch {
                    FrameKey.Line => frame.Camera.Sheet.Line(Keyed<FrameKey.Line>(room).Of(static held => held.Across)),
                    FrameKey.Distance => Ranged(room, frame.Camera),
                    FrameKey.Light => Widget.Empty,
                })
                .IfNone(Widget.Empty)
            + room.Value.View.Region.Map(_ => frame.Camera.Sheet.Area(room.Of(static state => state.View.Region, static area => area))).IfNone(Widget.Empty)
            + room.Value.Effect.Map(effect => effect.Read(new EffectHandles(room, frame))).IfNone(Widget.Empty);

    private static Widget Ranged(WidgetState<DarkroomState> room, CameraView camera)
        => (Widget)Handles.Along(
            Keyed<FrameKey.Distance>(room)
                .Of(static distance => distance.Within),
            Sighted(camera));

    private static WidgetState<TKey> Keyed<TKey>(WidgetState<DarkroomState> room) where TKey : FrameKey
        => room.Under<TKey>(
            static state => state.View.Held<PictureTool.Compare>().Bind(static held => Optional(held.By as TKey)),
            static (state, key) => state.View.Held<PictureTool.Compare>()
                .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureTool.Compare)))
                .Map(held => state.Tooled(Some<PictureTool>(held with { By = key }))));

    private static Widget Banded(WidgetState<DarkroomState> room, GradedFrame frame, TestStrip bands) {
        Seq<(string Name, EffectChain Stack)> listed = (bands switch {
            TestStrip.Values values => room.Value.Stack.Find(values.Effect)
                .Map(effect => values.Steps(effect).Map(step => (step.Kind.Name, Stack: room.Value.Stack.Applied(new EffectEdit.Replace(step)))))
                .IfNone(Seq<(string Name, Fin<EffectChain> Stack)>()),
            TestStrip.Looks => room.Value.Looks.Looks.Map(look => (look.Name, Stack: look.On(room.Value.Stack))),
            TestStrip.Family { Of: var family } => EffectCatalog.Standard.Kinds.Filter(kind => kind.Family == family)
                .Map(kind => (kind.Name, Stack: room.Value.Stack.Applied(new EffectEdit.Insert(kind.First with { Id = Guid.CreateVersion7() })))),
        })
            .Choose(static band => band.Stack.ToOption().Map(stack => (band.Name, Stack: stack)))
            .Strict();
        return listed.Map((band, index) => (band.Name, band.Stack, Index: index, Edge: Fraction.Clamped((index + 1f) / listed.Count)))
            .Rev()
            .Fold(Widget.Empty, (widget, band) => widget + new WidgetPart(new CameraPicture(frame.Camera, (nameof(Banded), band.Index), (frame, band.Stack), RenderPicture.Shown(room.Value with { Stack = band.Stack }, frame, new PictureKind.Graded())) {
                Side = new UnitLine(new UnitPoint(band.Edge, Fraction.MaxValue), new UnitPoint(band.Edge, Fraction.MinValue)),
            }) {
                Input = new PartInput.Press(room.Press("Apply grade", state => state.Tooled(None) with { Stack = band.Stack })),
                Tooltip = band.Name,
            });
    }

    private static Widget Gumball(WidgetState<DarkroomState> room, Rectangle3d sheet, UnitPoint at) {
        Point3d origin = sheet.Plane.PointAt(sheet.X.T0 + (float)at.X * sheet.X.Length, sheet.Y.T1 - (float)at.Y * sheet.Y.Length);
        double reach = double.Min(sheet.Width, sheet.Height) / 4d;
        return sheet.Point(room.Under<PictureTool.Light>(static state => state.View.Held<PictureTool.Light>(), static (state, held) => PicturePicks.Moved(state, held.At)).Of(static held => held.At))
            + PicturePicks.Arrows.Zip(Seq(sheet.Plane.XAxis, sheet.Plane.YAxis, sheet.Plane.ZAxis)).Fold(Widget.Empty, (widget, arrow) => widget + Handles.Along(
                room.Under<Effect>(
                        state => state.Stack.Effects.Find(effect => effect.Kind.Id == arrow.First.Kind.Id) || Some(arrow.First.Kind.First),
                        static (state, effect) => state.Stack.Applied(state.Stack.Find(effect.Id).Match(
                                Some: _ => (EffectEdit)new EffectEdit.Replace(effect),
                                None: () => new EffectEdit.Insert(effect)))
                            .Map(stack => state with { Stack = stack }))
                    .Of(arrow.First.Setting),
                Right<Ray3d, Curve>(new LineCurve(origin - arrow.Second * reach / 2d, origin + arrow.Second * reach / 2d))));
    }

    private static Widget Framed(WidgetState<DarkroomState> room)
        => room.Value.Picture.Frame.Bind(frame => room.Value.View.Held<PictureTool.Frame>().Map(tool => (frame.Camera, Tool: tool)))
            .Map(held => new Widget(toSeq(held.Camera.Sheet.ToPolyline()).Take(4).Map(corner => new WidgetPart(
                        new Primitive.Path(held.Camera.Pose.Frame.Origin, corner),
                        new Primitive.Label(Readout.Of($"{(Scalar)held.Camera.Pose.Frame.Origin.DistanceTo(corner)}"), corner)) { Role = WidgetRole.Guide }))
                + new Widget(held.Tool.SafeFrames switch {
                    true => Seq<RenderRegion>(new RenderRegion.Action(), new RenderRegion.Title())
                        .Choose(region => Guided(room.Document, region, held.Camera.Pixels).ToOption())
                        .Map(area => Outlined(held.Camera.Sheet, Shared(area, held.Camera.Pixels))),
                    false => [],
                })
                + new Widget(held.Tool.Ratio.Area(held.Camera.Pixels).Map(area => Outlined(held.Camera.Sheet, area)).ToSeq()))
            .IfNone(Widget.Empty);

    private static Widget Fogged(WidgetState<DarkroomState> room, CameraView camera)
        => room.Value.Stack.Effects.Choose(static effect => effect is Effect<Fog> { State: Fog.Depth } ? Some(effect.Id) : None).Head
            .Map(id => (Widget)Handles.Along(
                room.Under<Fog.Depth>(
                        state => state.Stack.Find(id).Bind(static effect => effect is Effect<Fog> { State: Fog.Depth depth } ? Some(depth) : None),
                        (state, depth) => state.Stack.Find(id).ToFin(Fault.Of(DarkroomReason.Missing, id))
                            .Bind(effect => effect is Effect<Fog> fog ? state.Stack.Applied(new EffectEdit.Replace(fog with { State = depth })) : Fault.Of(DarkroomReason.Missing, id))
                            .Map(stack => state with { Stack = stack }))
                    .Of(static depth => depth.Start),
                Sighted(camera)))
            .IfNone(Widget.Empty);

    private static Widget Marked(RenderFindings findings, bool shown)
        => shown switch {
            true => new Widget(findings.Found.Bind(static finding => finding.Objects.Map(id => new WidgetPart(new Primitive.Object(id)) {
                Role = WidgetRole.Modified,
                Readout = Some<Readout>(finding.Reason.Message),
                Tooltip = finding.Reason.Message,
            }))),
            false => Widget.Empty,
        };

    private static Ray3d Sighted(CameraView camera) => new(camera.Pose.Frame.Origin, camera.Pose.Target - camera.Pose.Frame.Origin);

    private static Fin<SunSite> Sited(RhinoDoc doc) {
        using Sun sun = doc.Lights.Sun;
        return SunSite.Read(sun);
    }

    private static Fin<System.Drawing.Rectangle> Guided(RhinoDoc doc, RenderRegion region, System.Drawing.Size pixels) {
        using RenderSettings settings = doc.RenderSettings;
        using SafeFrame safe = settings.SafeFrame;
        return region.Of(pixels, safe);
    }

    private static UnitRect Shared(System.Drawing.Rectangle area, System.Drawing.Size pixels)
        => new(
            new UnitPoint(Fraction.Clamped((float)area.Left / pixels.Width), Fraction.Clamped((float)area.Top / pixels.Height)),
            new UnitPoint(Fraction.Clamped((float)area.Right / pixels.Width), Fraction.Clamped((float)area.Bottom / pixels.Height)));

    private static WidgetPart Outlined(Rectangle3d sheet, UnitRect area)
        => new(new Primitive.Path(
            Seq(area.Low, new UnitPoint(area.High.X, area.Low.Y), area.High, new UnitPoint(area.Low.X, area.High.Y))
                .Map(at => (ScalarPoint)sheet.Plane.PointAt(sheet.X.T0 + (float)at.X * sheet.X.Length, sheet.Y.T1 - (float)at.Y * sheet.Y.Length))) { Closed = true }) {
            Role = WidgetRole.Guide,
        };
}
