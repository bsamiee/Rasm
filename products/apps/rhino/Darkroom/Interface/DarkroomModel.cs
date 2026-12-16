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

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record EffectHandles(WidgetState<DarkroomState> Room, Rectangle3d Sheet) : EffectReader<Widget> {
    public override Widget Read<T>(Effect<T> effect)
        => Sheet.Each(Room.Under<T>(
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
                .Filter(static bound => bound is Bound<Vector2> { Value.IsSome: true }));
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
            + room.Value.Sun.Bind(_ => room.Document.Lights.Sun.Using(SunSite.Read).ToOption())
                .Map(site => (Widget)new Manipulator.SunPath(
                    room.Under<SunWindow>(static state => state.Sun, static (state, window) => state with { Sun = Some(window) }).Of(static window => window),
                    site,
                    new Sphere(room.Document.Objects.BoundingBoxVisible.Center, room.Document.Objects.BoundingBoxVisible.Diagonal.Length / 2d)))
                .IfNone(Widget.Empty);

    private static Widget Pictured(WidgetState<DarkroomState> room, GradedFrame frame)
        => new WidgetPart(new CameraPicture(frame.Camera, (room.Value.Stack, room.Value.Shown), RenderPicture.Shown(room.Value, frame, room.Value.Shown)))
            + room.Value.View.Held<PictureTool.Compare>()
                .Map(compare => compare.By switch {
                    CompareBy.Line { Across: var line } => Sided(room, frame, compare.Against, line),
                    CompareBy.Keyed { Key: FrameKey.Distance } => Ranged(room, frame.Camera),
                    CompareBy.Keyed { Key: FrameKey.Light } => Widget.Empty,
                })
                .IfNone(Widget.Empty)
            + room.Value.View.Region.Map(_ => frame.Camera.Sheet.Area(room.Of(static state => state.View.Region, static area => area))).IfNone(Widget.Empty)
            + room.Value.Effect.Map(effect => effect.Read(new EffectHandles(room, frame.Camera.Sheet))).IfNone(Widget.Empty);

    private static Widget Sided(WidgetState<DarkroomState> room, GradedFrame frame, CompareSide against, UnitLine line)
        => (against switch {
            CompareSide.Plain => Some<PictureKind>(new PictureKind.Plain()),
            CompareSide.Channel { Source: var channel } => Some<PictureKind>(new PictureKind.Channel(channel)),
            CompareSide.Model => None,
        })
            .Map(kind => (Widget)new WidgetPart(new CameraPicture(frame.Camera, (room.Value.Stack, kind), RenderPicture.Shown(room.Value, frame, kind)) {
                Side = new UnitLine(line.To, line.From),
            }))
            .IfNone(Widget.Empty)
            + frame.Camera.Sheet.Line(room.Under<CompareBy.Line>(
                    static state => state.View.Held<PictureTool.Compare>().Bind(static held => Optional(held.By as CompareBy.Line)),
                    static (state, across) => Compared(state, across))
                .Of(static held => held.Across));

    private static Widget Ranged(WidgetState<DarkroomState> room, CameraView camera)
        => (Widget)Handles.Along(
            room.Under<FrameKey.Distance>(
                    static state => state.View.Held<PictureTool.Compare>().Bind(static Option<FrameKey.Distance> (held) => held.By switch {
                        CompareBy.Keyed { Key: FrameKey.Distance distance } => Some(distance),
                        CompareBy.Keyed or CompareBy.Line => None,
                    }),
                    static (state, distance) => Compared(state, new CompareBy.Keyed(distance)))
                .Of(Property.Of(static (FrameKey.Distance distance) => distance.Within.Meters, static (distance, meters) => distance with { Within = UnitsNet.Length.FromMeters(meters) })),
            Left(Metered(camera)));

    private static Fin<DarkroomState> Compared(DarkroomState state, CompareBy by)
        => state.View.Held<PictureTool.Compare>().ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureTool.Compare))).Map(held => state.Tooled(Some<PictureTool>(held with { By = by })));

    private static Widget Banded(WidgetState<DarkroomState> room, GradedFrame frame, TestStrip bands) {
        Seq<(string Name, EffectChain Stack)> listed = (bands switch {
            TestStrip.Values { Effect: var id } => room.Value.Stack.Find(id)
                .Map(effect => effect.Kind.Around(effect, 5).Map(step => (Name: step.Kind.Name, Stack: room.Value.Stack.Applied(new EffectEdit.Replace(step)))))
                .IfNone(Seq<(string Name, Fin<EffectChain> Stack)>()),
            TestStrip.Looks => room.Value.Looks.Looks.Map(look => (look.Name, Stack: look.On(room.Value.Stack))),
            TestStrip.Family { Of: var family } => EffectCatalog.Standard.Kinds.Filter(kind => kind.Family == family)
                .Map(kind => (Name: kind.Name, Stack: room.Value.Stack.Applied(new EffectEdit.Insert(kind.First with { Id = Guid.CreateVersion7() })))),
        })
            .Choose(static band => band.Stack.ToOption().Map(stack => (band.Name, Stack: stack)))
            .Strict();
        return listed.Map((band, index) => (band.Name, band.Stack, Edge: Fraction.Clamped((index + 1f) / listed.Count)))
            .Rev()
            .Fold(Widget.Empty, (widget, band) => widget + new WidgetPart(new CameraPicture(frame.Camera, (band.Stack, band.Name), RenderPicture.Shown(room.Value with { Stack = band.Stack }, frame, new PictureKind.Graded())) {
                Side = new UnitLine(new UnitPoint(band.Edge, Fraction.MaxValue), new UnitPoint(band.Edge, Fraction.MinValue)),
            }) {
                Input = new PartInput.Press(room.Press(state => state.Tooled(None) with { Stack = band.Stack })),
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
                        .Choose(region => room.Document.RenderSettings.Using(settings => settings.SafeFrame.Using(safe => region.Of(held.Camera.Pixels, safe))).ToOption())
                        .Map(area => Outlined(held.Camera.Sheet, Shared(area, held.Camera.Pixels))),
                    false => [],
                })
                + new Widget(Outlined(held.Camera.Sheet, held.Tool.Ratio.Area(held.Camera.Pixels))))
            .IfNone(Widget.Empty);

    private static Widget Fogged(WidgetState<DarkroomState> room, CameraView camera)
        => room.Value.Stack.Effects.Choose(static effect => effect is Effect<Fog> { State: Fog.Depth } ? Some(effect.Id) : None).Head
            .Map(id => (Widget)Handles.Along(
                room.Under<Fog.Depth>(
                        state => state.Stack.Find(id).Bind(static effect => effect is Effect<Fog> { State: Fog.Depth depth } ? Some(depth) : None),
                        (state, depth) => state.Stack.Find(id).ToFin(Fault.Of(DarkroomReason.Missing, id))
                            .Bind(effect => effect is Effect<Fog> fog ? state.Stack.Applied(new EffectEdit.Replace(fog with { State = depth })) : Fault.Of(DarkroomReason.Missing, id))
                            .Map(stack => state with { Stack = stack }))
                    .Of(Property.Of(static (Fog.Depth depth) => depth.Start.Meters, static (depth, meters) => depth with { Start = UnitsNet.Length.FromMeters(meters) })),
                Left(Metered(camera))))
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

    private static Ray3d Metered(CameraView camera)
        => new(camera.Pose.Frame.Origin, (camera.Pose.Target - camera.Pose.Frame.Origin) / camera.Pose.Frame.Origin.DistanceTo(camera.Pose.Target) * LengthUnit.Scale(LengthUnit.Meters, camera.Unit));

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
