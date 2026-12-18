using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using Darkroom.Output;
using Darkroom.Queue;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Hosting;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Accessibility;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rhino;
using Rhino.Display;
using SkiaSharp;
using SuperLinq;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record ViewAddition {
    internal sealed record ThisCamera : ViewAddition;
    internal sealed record Placed : ViewAddition;
    internal sealed record Existing(RenderView View) : ViewAddition;
    internal sealed record Animated(Rhino.DocObjects.AnimationProperties.CaptureTypes Kind, Option<AnimationSequence> Sequence) : ViewAddition;
}

internal sealed record KeyPlanCamera(Option<Guid> Entry, Vector2 Position, Seq<Vector2> Footprint, CameraView Camera) {
    internal Option<double> HorizontalAngle => Camera.Pose.Lens is CameraLens.Parallel ? None
        : Some(double.Atan2(Camera.Window.Right, Camera.Window.Near) - double.Atan2(Camera.Window.Left, Camera.Window.Near));

    internal Vector2 Direction { get; init; }
    internal Option<UnitsNet.Length> Focal { get; init; }
}

internal sealed record KeyPlanSnapshot(Option<byte[]> Lines, Seq<KeyPlanCamera> Cameras, DocumentUnits Units) {

    // --- [CAPTURE]

    private static readonly ConditionalWeakTable<RhinoDoc, Atom<Option<(object Key, KeyPlanSnapshot Plan)>>> s_plans = [];

    internal static Size Points { get; } = new(264, 196);
    internal static Size Pixels { get; } = new(Points.Width * 2, Points.Height * 2);
    internal static Factor Aspect { get; } = Factor.Clamped((float)Points.Width / Points.Height);

    private static Option<CameraView> Current(DarkroomState room)
        => room.Picture.Frame.Map(static frame => frame.Camera) || room.Picture.LiveCamera;

    internal static object KeyOf(DarkroomState room)
        => (room.Document.RuntimeSerialNumber, room.Picture.Changes, room.Picture.Revision, Current(room), room.Queue.Entries, room.Run.Kept);

    public static IO<KeyPlanSnapshot> Read(DarkroomState room) {
        Atom<Option<(object Key, KeyPlanSnapshot Plan)>> cache = Cache(room.Document);
        object key = KeyOf(room);
        return cache.ValueIO.Bind(prior => prior.Filter(held => Equals(held.Key, key)).Map(static held => IO.pure(held.Plan))
            .IfNone(() => Capture(room)
                .Bind(plan => cache.SwapIO(_ => Some<(object, KeyPlanSnapshot)>((key, plan))).Map(_ => plan))));
    }

    internal static Option<KeyPlanSnapshot> Held(DarkroomState room)
        => Cache(room.Document).Value.Filter(held => Equals(held.Key, KeyOf(room))).Map(static held => held.Plan);

    private static Atom<Option<(object Key, KeyPlanSnapshot Plan)>> Cache(RhinoDoc doc) => s_plans.GetValue(doc, static _ => Atom(Option<(object Key, KeyPlanSnapshot Plan)>.None));

    private static IO<KeyPlanSnapshot> Capture(DarkroomState room) {
        RhinoDoc doc = room.Document;
        Seq<QueuedRender> views = room.Queue.Entries;
        return from saved in room.Run.Kept.MapM(static entry => (KeptFrames.Metadata<CameraView>(entry, 0, KeptSize.Picture, nameof(CameraView))
                       | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                           static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<CameraView>.None)))
                   .Map(camera => camera.Map(view => (Entry: entry, View: view))))
               .Map(static rows => toHashMap(rows.Somes()))
               from cameras in views.Filter(entry => !saved.ContainsKey(entry.Id)).Map(static entry => entry.View).Distinct()
                   .MapM(view => (new CameraSource.Rendered(Some(view)).Read(doc).Map(Some)
                       | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<CameraView>.None)))
                   .Map(found => found.Map(camera => (view, camera)))).Map(static rows => toHashMap(rows.Somes()))
               let stations = views.Choose(entry => (saved.Find(entry.Id) || cameras.Find(entry.View).Map(camera =>
                   entry.Size is RenderSize.Fixed { Pixels: var pixels } && pixels != camera.Pixels
                       ? camera.Sized(pixels).IfFail(camera)
                       : camera)).Map(camera => (Entry: Some(entry.Id), Camera: camera)))
               let located = stations.IsEmpty ? Current(room).Map(static camera => (Entry: Option<Guid>.None, Camera: camera)).ToSeq() : stations
               from units in DocumentUnits.Read(doc)
               from model in IO.lift(() => doc.Objects.BoundingBoxVisible).OnMainThread
               let marks = located.Map(station => (station.Entry,
                   Camera: LengthUnit.IsNone(station.Camera.Unit) || LengthUnit.IsNone(units.Length)
                       ? station.Camera : station.Camera.In(units.Length)))
                   .Map(static station => (station.Entry, station.Camera,
                       Footprint: station.Camera.Footprint(Rhino.Geometry.Plane.WorldXY, new Rhino.Geometry.Interval(0d, station.Camera.TargetDepth))
                           .IfFail([]).Map(point => new Point3d(point.X, point.Y, station.Camera.Pose.Target.Z)))).Strict()
               let box = BoundingBox.Union(model, new BoundingBox(marks.Bind(static mark =>
                   mark.Footprint.Add(mark.Camera.Pose.Frame.Origin).Add(mark.Camera.Pose.Target))))
               from plan in box.IsValid ? Fitted(doc, box).Map(Some) : IO.pure(Option<CameraView>.None)
               from drawn in plan.Traverse(camera => (FrameOverlay.Draw(doc, camera, DisplayModeDescription.WireframeId,
                           OverlayFeatures.Edges | OverlayFeatures.Curves, new OverlayFormat.Coverage()).Map(static raster => {
                               byte[] flat = GC.AllocateUninitializedArray<byte>(checked(raster.Width * raster.Height));
                               raster.CopyTo(flat.AsMemory());
                               return Some(flat);
                           })
                       | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled),
                           static error => IO.lift(() => Session.Failed(error)).Map(static _ => Option<byte[]>.None)))
                   .Map(lines => Placed(camera, marks, lines, units)))
                   .As()
               select drawn.IfNone(() => new KeyPlanSnapshot(None, [], units));
    }

    private static IO<CameraView> Fitted(RhinoDoc doc, BoundingBox model)
        => (from view in use(static () => Rhino.DocObjects.ViewportInfo.DefaultTop)
            from accepted in IO.lift(() => {
                view.ScreenPort = new Rectangle(System.Drawing.Point.Empty, Pixels);
                view.FrustumAspect = (double)Pixels.Width / Pixels.Height;
                Transform coordinates = view.GetXform(Rhino.DocObjects.CoordinateSystem.World, Rhino.DocObjects.CoordinateSystem.Camera);
                BoundingBox fit = model;
                return Fault.Unless(coordinates.IsValid && fit.Transform(coordinates) && view.DollyExtents(fit, 1.15d), DarkroomReason.Unplanned, model);
            })
            from camera in new CameraSource.Projected(view, Pixels).Read(doc)
            select camera).Bracket().OnMainThread;

    private static KeyPlanSnapshot Placed(CameraView plan,
        Seq<(Option<Guid> Entry, CameraView Camera, Seq<Point3d> Footprint)> views, Option<byte[]> lines, DocumentUnits units) {
        Rectangle3d sheet = plan.Sheet;
        Point3d corner = sheet.Corner(0);
        Vector2 At(Point3d point)
            => new((float)(Vector3d.Multiply(point - corner, sheet.Plane.XAxis) / sheet.Width * Points.Width),
                (float)((1d - Vector3d.Multiply(point - corner, sheet.Plane.YAxis) / sheet.Height) * Points.Height));
        return new(lines, views.Map(row => Projected(row.Entry, row.Camera, row.Footprint.Map(At).Strict())).Strict(), units);

        KeyPlanCamera Projected(Option<Guid> entry, CameraView camera, Seq<Vector2> footprint) {
            Point3d origin = camera.Pose.Frame.Origin;
            Vector2 position = At(origin);
            Vector2 forward = At(origin - camera.Pose.Frame.ZAxis * camera.TargetDepth) - position;
            float travel = forward.Length();
            float reach = Points.Height / 4f;
            Seq<Vector2> coverage = camera.Pose.Lens switch {
                CameraLens.Parallel when travel > reach => camera.Footprint(Rhino.Geometry.Plane.WorldXY,
                    new Rhino.Geometry.Interval(0d, camera.TargetDepth * (reach / travel)))
                    .Map(points => points.Map(point => At(new Point3d(point.X, point.Y, origin.Z))).Strict()).IfFail(footprint),
                CameraLens.Perspective or CameraLens.TwoPoint when footprint.Map(at => Vector2.Distance(position, at)).Max(0f) is var extent && extent > reach
                    => footprint.Map(at => position + (at - position) * (reach / extent)).Strict(),
                CameraLens.Parallel or CameraLens.Perspective or CameraLens.TwoPoint => footprint,
            };
            return new(entry, position, coverage, camera) {
                Direction = camera.Pose.Lens is CameraLens.Parallel ? forward : At(camera.Sheet.Center) - position,
                Focal = camera.Pose.Lens is CameraLens.Parallel ? None : camera.Projection().ToOption().Bind(static projection => {
                    using (projection)
                        return Conversions.Present(projection.Camera35mmLensLength).Filter(static amount => amount > 0d)
                            .Map(static millimeters => UnitsNet.Length.FromMillimeters(millimeters));
                }),
            };
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ViewRows {

    // --- [VIEWS]

    private static readonly Seq<(Rhino.DocObjects.AnimationProperties.CaptureTypes Kind, string Key)> s_animations = [
        (Rhino.DocObjects.AnimationProperties.CaptureTypes.DaySunStudy, "AddView.Sun"),
        (Rhino.DocObjects.AnimationProperties.CaptureTypes.SeasonalSunStudy, "AddView.SeasonalSun"),
        (Rhino.DocObjects.AnimationProperties.CaptureTypes.Turntable, "AddView.Turntable"),
        (Rhino.DocObjects.AnimationProperties.CaptureTypes.Flythrough, "AddView.FlyThrough"),
        (Rhino.DocObjects.AnimationProperties.CaptureTypes.Path, "AddView.Path"),
    ];

    private static readonly Field<DarkroomState, Option<Key>> s_chosen = new(
        Property.Of(static (DarkroomState room) => room.View.Entry)
            .Mapped(static id => id.Map(DarkroomInterface.KeyOf), static key => key.Traverse(DarkroomInterface.IdOf).As()));

    public static Command<DarkroomState> Settings { get; } =
        Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "Views.Settings"), static room => DarkroomSettings.Page.Show(room.Document));

    public static Command<DarkroomState> AddView { get; } = Row.Run<DarkroomState>(DarkroomWords.Write(LocalText.Culture, "AddView.Open"), static room => Added(room));

    public static Items<DarkroomState, QueuedRender> Entries { get; } = Row.Each(static (DarkroomState room) => room.Queue.Entries) with {
        Arrangement = new Arrangement.List { ExpandSelection = true },
        Selected = s_chosen,
        Identity = Some<Func<QueuedRender, Key>>(static entry => DarkroomInterface.KeyOf(entry.Id)),
        Added = AddView,
        Face = Entry,
        Activated = Some<Func<DarkroomState, QueuedRender, IO<Unit>>>(Stand),
        Renamed = Some(Renamed),
        Removable = false,
    };

    private static Item<QueuedRender> Proof(DarkroomState room, QueuedRender entry)
        => new(entry.Label) {
            Picture = Picture(room, entry),
            Progress = (room.Run.Missing(entry.Id) || room.Run.Skipped(entry.Id)).Map<Progress>(static reason => new Progress.Failed(Error.New(reason))),
        };

    private static Item<QueuedRender> Entry(DarkroomState room, QueuedRender entry)
        => Proof(room, entry) with {
            Actions = [
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Stand"), held => Stand(room, held)),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, entry.Active ? "Strip.Omit" : "Strip.Include"),
                    held => Changed(room, held with { Active = !held.Active }, DarkroomWords.Write(LocalText.Culture, held.Active ? "Strip.Omit" : "Strip.Include"))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Size"), held => Asked(room, held, SizeField(room),
                    next => DarkroomWords.Write(LocalText.Culture, "Undo.View.Size", ("view", held.Label), ("size", SizeOf(room, next.Size))))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.CustomSize"), held =>
                    (held.Size switch {
                        RenderSize.Fixed { Pixels: var pixels } => IO.pure(pixels),
                        RenderSize.Viewport => new CameraSource.Rendered(Some(held.View)).Read(room.Document).Map(static view => view.Pixels),
                    }).Bind(dimensions => DarkroomPanel.Asked(room.Document, new Question<Size>(DarkroomWords.Write(LocalText.Culture, "Views.CustomSize"), dimensions,
                           new Group<Size>(
                               Dimension(DarkroomWords.Write(LocalText.Culture, "Views.Width"), static size => size.Width, static (size, width) => new Size(width, size.Height)),
                               Dimension(DarkroomWords.Write(LocalText.Culture, "Views.Height"), static size => size.Height,
                                   static (size, height) => new Size(size.Width, height)))) {
                           Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
                       }, pixels => Changed(room, held with { Size = new RenderSize.Fixed(pixels) },
                           DarkroomWords.Write(LocalText.Culture, "Undo.View.Size", ("view", held.Label), ("size", SizeOf(room, new RenderSize.Fixed(pixels)))))))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Clay"), held => ClayFor(room, held)),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Overscan"), held => Asked(room, held, Row.Of(static (QueuedRender item) => item.Overscan),
                    static _ => DarkroomWords.Write(LocalText.Culture, "Views.Overscan"))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Series"), held => SeriesFor(room, held)),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Look"), held =>
                    Chosen(room, "Views.Look", held.Look,
                           [None, .. room.Looks.Stacks.Map(static look => Some(look.Id))],
                           id => new Item<Option<Guid>>(id.Bind(room.Looks.Find).Map(static look => look.Name)
                               .IfNone(DarkroomWords.Write(LocalText.Culture, "Views.DocumentLook"))),
                           id => Changed(room, held with { Look = id },
                               id.Bind(room.Looks.Find).Map(look => DarkroomWords.Write(LocalText.Culture, "Undo.View.Look", ("view", held.Label), ("look", look.Name)))
                                   .IfNone(DarkroomWords.Write(LocalText.Culture, "Undo.View.DocLook", ("view", held.Label)))))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Duplicate"),
                    held => Edited(room, DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", held.Label)), queue => queue.Duplicated(held.Id))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Remove"),
                    held => Edited(room, DarkroomWords.Write(LocalText.Culture, "Undo.View.Removed", ("view", held.Label)), queue => queue.Removed(held.Id))),
                Row.Run<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.RenderAgain"), held => QueueRun.Act(room.Document, new RunAct.Now(held))),
            ],
        };

    private static Field<QueuedRender, RenderSize> SizeField(DarkroomState room) {
        Seq<(RenderSize Size, string Label)> papers = FrameRatio.Regional(FrameRatio.RegionOf(LocalText.Culture))
            .Map(static paper => (Size: (RenderSize)paper.RenderSize, Label: DarkroomWords.Write(LocalText.Culture, "Views.PaperSize", ("sheet", paper.Size.Name)))).Strict();
        return new Field<QueuedRender, RenderSize>(Property.Of(static (QueuedRender held) => held.Size) with {
            Domain = entry => {
                Option<double> aspect = entry.Size switch {
                    RenderSize.Fixed { Pixels: var pixels } => Some((double)pixels.Width / pixels.Height),
                    RenderSize.Viewport => (room.Picture.Prints.Find(entry.Id) || room.Picture.LiveCamera).Map(static camera => camera.Window.Aspect),
                };
                Seq<RenderSize> sizes = [entry.Size, .. aspect.ToSeq().Bind(FrameRatio.Presets), .. room.Queue.Sizes, .. papers.Map(static paper => paper.Size)];
                return new Domain<RenderSize>.Offered(sizes.Distinct());
            },
        }) {
            Face = (_, value) => new Item<RenderSize>(papers.Find(paper => paper.Size == value).Map(static paper => paper.Label).IfNone(() => SizeOf(room, value))),
            Control = ControlForm.Menu,
        };
    }

    private static Field<Size, int> Dimension(string name, Func<Size, int> read, Func<Size, int, Size> write)
        => new(new Property<Size, int>(new Key.Named(name), name, size => Some(read(size))) {
            Write = Some<Func<Size, int, Fin<Size>>>((size, dimension) => write(size, dimension)),
            Domain = static _ => new Domain<int>.Measured(Scale.Count.Within(1d, int.MaxValue)),
        });

    private static string SizeOf(DarkroomState room, RenderSize size)
        => (size switch {
            RenderSize.Viewport => room.Picture.LiveCamera.Map(static view => view.Pixels),
            RenderSize.Fixed { Pixels: var pixels } => Some(pixels),
        }).Map(pixels => DarkroomWords.Write(LocalText.Culture, "Views.PixelSize", ("w", pixels.Width), ("h",
            pixels.Height))).IfNone(DarkroomWords.Write(LocalText.Culture, "Views.Viewport"));

    private static IO<Unit> Asked<T>(DarkroomState room, QueuedRender entry, Field<QueuedRender, T> field, Func<QueuedRender, string> commit) where T : notnull
        => DarkroomPanel.Asked(room.Document,
            new Question<QueuedRender>(field.Member.Name, entry, new Group<QueuedRender>(field)) { Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")) },
            next => Changed(room, next, commit(next)));

    private static IO<Unit> ClayFor(DarkroomState room, QueuedRender entry)
        => DarkroomPanel.Asked(room.Document, new Question<QueuedRender>(DarkroomWords.Write(LocalText.Culture, "Views.Clay"), entry,
               new Group<QueuedRender>([
                   new Field<QueuedRender, bool>(Property.Of(static (QueuedRender held) => held.Clay)
                       .Mapped(static clay => clay.IsSome, enabled => Conversions.Present(enabled, entry.Clay.IfNone(static () => new Clay())))),
                   .. Group.Derived<Clay>().Map(static fields => fields.Under<QueuedRender>(
                       static held => held.Clay, static (held, clay) => held with { Clay = Some(clay) }))])) {
            Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
        }, next => Changed(room, next, DarkroomWords.Write(LocalText.Culture, "Views.Clay")));

    private static IO<Unit> SeriesFor(DarkroomState room, QueuedRender entry)
        => entry.Series.Map(series =>
               DarkroomPanel.Asked(room.Document, new Question<Queue.Series>(DarkroomWords.Write(LocalText.Culture,
                   "Views.Series"), series, Group.Derived<Queue.Series>()) {
                   Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")),
               }, next => Changed(room, entry with { Series = Some(next) }, DarkroomWords.Write(LocalText.Culture, "Views.Series"))))
           .IfNone(() => Added(room));

    private static IO<Unit> Renamed(DarkroomState room, QueuedRender entry, Edit<string> edit)
        => when(edit.Phase == EditPhase.Commit, IO.lift(edit.From(Some(entry.Label)).Map(static name => name.Trim()))
            .Bind(name => Changed(room, entry with { Name = Conversions.Present(name) }, DarkroomWords.Write(LocalText.Culture, "Undo.View.Renamed", ("after", name))))).As();

    private static IO<Unit> Changed(DarkroomState room, QueuedRender entry, string commit) => Edited(room, commit, queue => queue.Replaced(entry));

    private static IO<Unit> Edited(DarkroomState room, string commit, Func<RenderQueue, Fin<RenderQueue>> change) => RenderQueue.Of(room.Document).Write(new Commit<RenderQueue>(commit, change));

    // --- [ADDITION]

    private static IO<Unit> Added(DarkroomState room)
        => from animations in s_animations.MapM(row => (AnimationSequence.Read(room.Document, Some(row.Kind))
                   | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<AnimationSequence>.None)))
               .Map<ViewAddition>(sequence => new ViewAddition.Animated(row.Kind, sequence)))
           let current = new ViewAddition.ThisCamera()
           from added in Chosen(room, "AddView.Open", current,
               [current, new ViewAddition.Placed(), .. room.Queue.Offered.Filter(static view => view is not RenderView.Active)
               .Map<ViewAddition>(static view => new ViewAddition.Existing(view)), .. animations], Addition, view => Added(room, view))
           select added;

    private static Item<ViewAddition> Addition(ViewAddition addition)
        => addition switch {
            ViewAddition.ThisCamera => new(DarkroomWords.Write(LocalText.Culture, "AddView.ThisCamera")),
            ViewAddition.Placed => new(DarkroomWords.Write(LocalText.Culture, "AddView.PlaceCamera")),
            ViewAddition.Existing { View: var view } => new(view switch {
                RenderView.Active => DarkroomWords.Write(LocalText.Culture, "AddView.ThisCamera"),
                RenderView.Specific { Viewport: var name } => name,
                RenderView.Named { View: var name } => name,
                RenderView.Snapshot { State: var name } => name,
            }),
            ViewAddition.Animated { Kind: var kind, Sequence: var sequence } =>
                new(s_animations.Find(row => row.Kind == kind).Map(row => DarkroomWords.Write(LocalText.Culture,
                    row.Key)).IfNone(DarkroomWords.Write(LocalText.Culture, "Views.Series"))) {
                    Note = sequence.Map(static animation => animation.Kind switch {
                        AnimationKind.Sun { Window: var window } => DarkroomWords.Write(LocalText.Culture, "AddView.SunRange",
                        ("start", window.Start.ToString("g", LocalText.Culture)), ("end", window.End.ToString("g", LocalText.Culture))),
                        AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough
                            => DarkroomWords.Write(LocalText.Culture, "AddView.Frames", ("count", animation.Frames)),
                    }) || Some(DarkroomWords.Write(LocalText.Culture, "AddView.UseRhinoSettings")),
                },
        };

    private static IO<Unit> Added(DarkroomState room, ViewAddition addition)
        => addition switch {
            ViewAddition.ThisCamera => SavedCamera(room, new ViewportTarget.Active(), None),
            ViewAddition.Placed => IO.lift(() => ignore(Session.StartAsync(PlacedCamera(room).Bracket(), nameof(PlacedCamera)))),
            ViewAddition.Existing { View: var view } =>
                from entry in IO.lift(() => QueuedRender.Of(view))
                from queued in Edited(room, DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), queue => queue.Added(entry))
                from selected in Select(room, room.Queue.Equivalent(entry).IfNone(entry))
                select unit,
            ViewAddition.Animated { Kind: var kind } => RenderQueue.AddedAnimation(room.Document, kind, QueuedRender.Of(new RenderView.Active())),
        };

    private static IO<Unit> PlacedCamera(DarkroomState room)
        => from focus in IO.lift(() => RhinoApp.SetFocusToMainWindow(room.Document)).OnMainThread
           from source in Viewports.With(room.Document, new ViewportTarget.Active(), row => IO.lift(() =>
               Fault.Unless(Viewports.SpaceIn(row.Viewport) == Space.Model, RhinoReason.Unsupported, row.Viewport.Id)
                   .Map(_ => new ViewportTarget.Id(row.Viewport.Id)))).OnMainThread
           from camera in new CameraSource.Port(source).Read(room.Document)
           from pose in DarkroomState.PickingCamera(room.Document,
               from location in PickedCameraPoint(room.Document, "AddView.CameraLocation")
               from target in PickedCameraPoint(room.Document, "AddView.CameraTarget", Some(location))
               from aimed in IO.lift(camera.Pose.Aimed(location, target, Vector3d.ZAxis))
               select aimed)
           from saved in SavedCamera(room, source, Some(pose))
           select unit;

    private static IO<Point3d> PickedCameraPoint(RhinoDoc doc, string prompt, Option<Point3d> start = default)
        => Prompt.Of(DarkroomWords.Write(LocalText.Culture, prompt), new PointRequest {
            Base = start,
            Guide = new() { Elevator = ElevatorMode.FromPlane },
        }, pick => Viewports.With(doc, pick.View.Map(static view => view.Viewport).IfNone(static () => new ViewportTarget.Active()), row =>
            IO.lift(() => Fault.Unless(Viewports.SpaceIn(row.Viewport) == Space.Model && pick.Point.IsValid
                   && start.ForAll(origin => origin.DistanceTo(pick.Point) > doc.ModelAbsoluteTolerance), RhinoReason.Invalid, pick.Point)
                .Map(_ => pick.Point)))).Ask(doc);

    private static IO<Unit> SavedCamera(DarkroomState room, ViewportTarget source, Option<CameraPose> pose)
        => from named in NamedViews.Table.Entries(room.Document).OnMainThread
           let basis = DarkroomWords.Write(LocalText.Culture, pose.IsSome ? "AddView.CameraName" : "AddView.ThisCamera")
           from name in IO.lift(StateName.Validated(NextName(named, basis)))
           let entry = QueuedRender.Of(new RenderView.Named(name))
           let label = DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label))
           let view = new NamedViewState(name, source) {
               Stage = (copy, _) => pose.Traverse(placed => IO.lift(() => placed.Write(copy))).As().Map(unit),
           }
           from committed in Commits.Commit(room.Document, label,
               NamedStates.Apply(room.Document, [view]) >> Edited(room, label, queue => queue.Added(entry)), echo: true)
           from selected in Select(room, entry)
           select unit;

    private static string NextName(Seq<NamedEntry> named, string basis)
        => Enumerable.InfiniteSequence(2, 1).Select(index => string.Create(LocalText.Culture, $"{basis} {index}")).Prepend(basis)
            .First(name => !named.Exists(entry => NamedViews.Table.Comparer.Equals(entry.Name, name)));

    private static IO<Unit> Chosen<T>(DarkroomState room, string message, T initial, Seq<T> options, Func<T, Item<T>> face, Func<T, IO<Unit>> accepted)
        where T : notnull {
        string caption = DarkroomWords.Write(LocalText.Culture, message);
        return DarkroomPanel.Asked(room.Document, new Question<T>(caption, initial, new Group<T>(
            new Field<T, T>(new Property<T, T>(new Key.Named(message), caption, Some) {
                Write = Some<Func<T, T, Fin<T>>>(static (_, value) => value), Domain = _ => new Domain<T>.Offered(options.Distinct()),
            }) { Face = (_, item) => face(item), Control = ControlForm.Menu })) { Accept = Some(DarkroomWords.Write(LocalText.Culture, "Views.Apply")) },
            accepted);
    }

    internal static IO<Unit> Stand(DarkroomState room, QueuedRender entry)
        => IO.lift(() => ignore(Session.StartAsync(
            (from stored in KeptFrames.Metadata<CameraView>(entry.Id, 0, KeptSize.Picture, nameof(CameraView))
             from camera in stored.Match(Some: IO.pure, None: () => new CameraSource.Rendered(Some(entry.View)).Read(room.Document))
             from stood in Stand(room.Document, camera)
             from selected in Select(room, entry)
             select unit).Bracket(), nameof(Stand))));

    internal static IO<Unit> Stand(RhinoDoc doc, CameraView camera) {
        ViewportTarget.Active target = new();
        ViewportSet.One viewports = new(target);
        TimingCurve.Eased timing = DarkroomInterface.Move;
        return from shown in DarkroomPanel.Interface.Show(doc)
               from mount in shown.Session.Mounted
               from here in new CameraSource.Port(target).Read(doc)
               from destination in IO.lift(camera.In(here.Unit).Sized(here.Pixels))
               from moved in when(mount.Theme.Motion == MotionLevel.Full, new CameraMove(viewports, destination.Pose, timing.Length,
                   share => timing.Easing.At(Fraction.Clamped((float)share)).Map(static at => at.Progress).IfNone(share),
                   new Redraw.AllViews()) { Clock = DarkroomPlugIn.Clock }.Drive(doc).Bind(static motion => motion.Completed)).As()
               from set in Viewports.Edit(doc, viewports, viewport =>
                   from projection in use(IO.lift(destination.Projection()))
                   from accepted in IO.lift(() => Fault.Unless(viewport.SetViewProjection(projection, updateTargetLocation: true), RhinoReason.Declined, viewport.Id))
                   select unit, new Redraw.AllViews())
               select unit;
    }

    private static IO<Unit> Select(DarkroomState room, QueuedRender entry) => DarkroomState.Write(room.Document, view => view with { Entry = Some(entry.Id), Moment = 0 });

    // --- [PANEL]

    private static readonly ColorValue s_ink = new ColorValue.Ink(Ink.Strong);
    private static readonly ColorValue s_failure = new ColorValue.Hue(PaletteHue.Failed);
    private static readonly StyleRole s_band = new();
    private static readonly StyleRole s_line = new();

    internal static View Stage((PhysicalAxis Axis, float Height) layout, View heading, Seq<View> sections, Seq<View> controls, Option<string> hint = default) {
        (PhysicalAxis axis, float height) = layout;
        bool wide = axis == PhysicalAxis.Horizontal;
        View title = heading with {
            BoxSizing = new BoxSizing(wide ? DarkroomInterface.Fixed(262f) : Sizing.Fill, DarkroomInterface.Fixed(wide ? 54f : height < 730f ? 47f : 52f)),
        };
        ViewStyle clear = ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Points(0f)), (StyleLength.Inset, new Metric.Points(0f))] };
        ViewStyle linked = new() { Strokes = Seq(new Stroke(s_ink)) };
        ViewStyle outlined = clear with {
            Text = s_ink,
            Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.31f)))),
            Lengths = [(StyleLength.Extent, new Metric.Points(34f)), (StyleLength.Radius, new Metric.Points(5f))],
            States = [(StyleState.Hovered, new ViewStyle { Strokes = Seq(new Stroke(s_ink)) }),
                (StyleState.Pressed, new ViewStyle { Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.145f)))) })],
        };
        View body = new View.Flex(axis, title.Cons(wide ? sections.Map(static section => section.BoxSizing.Width is Sizing.Fixed ? section
            : new View.Scroll(PhysicalAxis.Vertical, section.Stretched(PhysicalAxis.Horizontal)) {
                BoxSizing = new BoxSizing(DarkroomInterface.Fixed(294f), Sizing.Fill),
            }) : sections)) { Align = UnitPoint.Start, Style = Spacing(wide ? 18f : 5f) }.Stretched(axis.Cross);
        return new View.Flex(PhysicalAxis.Vertical, [
            new View.Scroll(axis, body).Grown(),
            Rule,
            new View.Flex(PhysicalAxis.Horizontal, controls.Map(static control => control.Stretched(PhysicalAxis.Horizontal))) {
                Style = Spacing(10f) with { Rules = Spacing(10f).Rules.Combine(new StyleSheet([(StyleRole.Button, outlined)])) },
            }.Stretched(PhysicalAxis.Horizontal),
            .. hint.Map<View>(Note).ToSeq()]) {
            Align = UnitPoint.Center,
            Style = new(s_band) {
                Rules = new([
                (s_band, clear with { Lengths = [(StyleLength.Gap, new Metric.Points(8f))] }),
                (StyleRole.ListRow, clear with {
                    Within = [(StyleRole.Well, ViewStyle.Unpainted with { Clip = Clipping.Content, Lengths = [(StyleLength.Radius, new Metric.Points(2f))] })],
                    States = [
                        (StyleState.Chosen, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Highlighted, clear with { Within = [(StyleRole.Well, linked)] }),
                        (StyleState.Hovered, clear),
                        (StyleState.Refused, clear with { Text = s_ink, Within = [(StyleRole.Caption, new ViewStyle { Text = s_failure })] }),
                    ],
                }),
                (StyleRole.Button, clear with { Text = s_ink, Lengths = [(StyleLength.Extent, new Metric.Points(25f))] }),
                (StyleRole.Toggle, outlined with { Lengths = [(StyleLength.Extent, new Metric.Points(12f)), (StyleLength.Radius, new Metric.Points(2f))],
                    States = [(StyleState.Chosen, clear with { Strokes = Seq(new Stroke(s_ink)), Text = s_ink })], }),
                (StyleRole.Checkmark, new ViewStyle { Lengths = [(StyleLength.Icon, new Metric.Points(12f))] }),
            ]),
            },
        }.Grown();
    }

    internal static View Heading(string title, string summary, params Seq<View> end)
        => new View.Flex(PhysicalAxis.Horizontal, [
            new View.Flex(PhysicalAxis.Vertical, new View.Text(title) {
                Role = TypeRole.Title, MaxLines = 1, Spoken = Accessible.Derived with { Role = AccessRole.Heading },
            }, Note(summary)) { Style = Spacing(0f) }.Stretched(PhysicalAxis.Horizontal),
            .. end,
        ]) { Align = UnitPoint.Leading };

    internal static View Line(string caption, View value, TypeRole? role = null, float height = 25f) {
        Key label = new Key.Named(caption).Caption();
        return new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(caption) { Key = label, Role = role ?? TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
            value.LabelledBy(label)) {
            Align = UnitPoint.Leading,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(Some<Metric>(new Metric.Points(height)), None) }),
        };
    }

    internal static View Section(string caption, Seq<View> rows, Option<View> reading = default)
        => new View.Flex(PhysicalAxis.Vertical, [
            Rule, Line(caption, reading.IfNone(static () => new View.Layers()), TypeRole.Heading, 30f), .. rows,
        ]) { Style = Spacing(0f) }.Stretched(PhysicalAxis.Horizontal);

    private static View Rule { get; } = DarkroomInterface.Rule(PhysicalAxis.Horizontal);

    internal static Look Spacing(float gap) => new(s_line) { Rules = new([(s_line, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(gap))] })]) };

    internal static View.Layers Button(string name, Option<IO<Unit>> run, Option<string> help = default)
        => new(new View.Text(name) { Role = TypeRole.Body, MaxLines = 1 }) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Button) { States = run.IsSome ? [] : [StyleState.Disabled] },
            Behavior = Behavior.None with { Part = run.Map<Part>(work => new Part.Press(_ => work)), Help = help.Map<View>(Note) },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name },
        };

    internal static View Setting<T>(string name, T current, Seq<T> choices, Func<T, string> label, Func<T, IO<Unit>> update) where T : notnull {
        Seq<T> options = choices.Add(current).Distinct().Strict();
        Bound<T> selected = new(new Key.Named(name), name, Some(current), edit =>
            edit.Phase == EditPhase.Commit ? IO.lift(edit.Change(current)).Bind(update) : unitIO) { Settable = true };
        return Line(name, options.Count is 1 ? new View.Text(label(current)) : new Rasm.UI.Controls.Choice<T>(new Chosen<T>.One(selected)) {
            Form = ControlForm.Menu,
            Offered = Some(options),
            Face = value => new Item<T>(label(value)),
        });
    }

    // --- [VIEWS]

    internal static View Body(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form)
        => room.Run.Running || room.Run.Paused || room.MorningWall ? SessionPage(room, layout, form) : Planned(room, layout, form);

    internal static Arrangement.List Thumbnails(float width, float height)
        => new() { Thumbnail = Some(new BoxSizing(DarkroomInterface.Fixed(width), DarkroomInterface.Fixed(height))), Separators = true };

    private static View Planned(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        RunReading run = room.Run;
        HashMap<Guid, Seq<RenderFinding>> issues = run.Refusals;
        Seq<QueuedRender> entries = room.Queue.Entries;
        Seq<QueuedRender> chosen = entries.Filter(entry => entry.Active && !issues.ContainsKey(entry.Id)).Strict();
        Instant now = DarkroomPlugIn.Now;
        Instant start = run.Work.Filter(static work => work.Status is WorkStatus.Ready).Map(static work => work.VisibleAt)
            .IfNone(() => now + QueueRun.Delay(room.Queue.Starts, now, run.OtherDocument.Bind(static other => other.Finish)).IfNone(NodaTime.Duration.Zero));
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans = chosen.Map(entry => (Entry: entry, Time: run.Time(entry), Share: 1f)).Strict();
        Option<Instant> end = spans.IsEmpty ? None : spans.Traverse(static span => span.Time).As()
            .Map(times => times.Fold(start, static (at, time) => at + time));
        int count = chosen.Count;
        Option<string> estimate = Conversions.Present(count is 0, DarkroomWords.Write(LocalText.Culture, "Views.AllOff"))
            || end.Map(at => Span(at - start));
        Option<QueuedRender> At(Key key) => entries.Find(entry => DarkroomInterface.KeyOf(entry.Id) is var station && (station == key || CameraCoverage(station) == key));
        Option<QueuedRender> indicated = form.State.Hovered.Bind(At) || room.Chosen || entries.Head;
        Option<Guid> linked = indicated.Map(static entry => entry.Id);
        View time = Timeline(room, form.State, spans, linked, estimate, start, end);
        bool wide = layout.Axis == PhysicalAxis.Horizontal;
        View camera = new Plan(room) {
            Linked = linked, Hover = form.State.Hovered,
            BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) }
        };
        IO<Unit> chooseStyle = ViewportComparison.Read(room.Document).Bind(comparison =>
            Chosen(room, "Views.ViewportStyle", comparison.Current, comparison.Current.Cons(comparison.Styles),
                static choice => new Item<ViewportStyleChoice>(choice.Name), choice => comparison.Apply(room, choice)));
        View overview = new View.Flex(PhysicalAxis.Vertical, Rule,
            camera,
            time.Stretched(PhysicalAxis.Horizontal),
            Button(DarkroomWords.Write(LocalText.Culture, "Views.CompareStyles"), Some(ViewportComparison.Open(room))).Stretched(PhysicalAxis.Horizontal),
            new View.Flex(PhysicalAxis.Horizontal, [
                Button(DarkroomWords.Write(LocalText.Culture, "Views.ViewportStyle"), Some(chooseStyle)).Stretched(PhysicalAxis.Horizontal),
                .. Conversions.Present(room.View.ShowViewport && room.Picture.Frame.IsSome,
                    Button(DarkroomWords.Write(LocalText.Culture, "Views.ShowPicture"), Some(DarkroomState.Write(room.Document,
                        static view => view with { ShowViewport = false }))).Stretched(PhysicalAxis.Horizontal)).ToSeq(),
            ]) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal),
            Rule) {
            Gap = Gap.Inner,
            BoxSizing = new BoxSizing(wide ? DarkroomInterface.Fixed(205f) : Sizing.Fill, Sizing.Content),
        };
        Field<QueuedRender, RenderSize> sizes = SizeField(room);
        CollectionView<QueuedRender> views = new(Entries.Member.In(form.State), entry => {
            Seq<RenderFinding> blocked = issues.Find(entry.Id).IfNone([]);
            Seq<Remedy> remedies = toSeq(blocked.Where(static issue => issue.Remedy.IsSome).DistinctBy(static issue => issue.Asset))
                .Choose(static finding => finding.Remedy).Strict();
            Item<QueuedRender> face = Entry(room, entry);
            string name = DarkroomPanes.CameraName(room, Some(entry));
            return face with {
                Name = name,
                On = blocked.IsEmpty ? Some(Row.Of(static (QueuedRender held) => held.Active) with { Control = ControlForm.Check, Name = name }) : None,
                Value = blocked.IsEmpty ? Some<Field<QueuedRender>>(sizes) : None,
                Omitted = !entry.Active || !blocked.IsEmpty,
                Reading = (blocked.IsEmpty, entry.Active) switch {
                    (true, true) => run.Time(entry).Map(Span),
                    (true, false) => Some(DarkroomWords.Write(LocalText.Culture, "Views.Off")),
                    (false, _) => Some(DarkroomWords.Write(LocalText.Culture, "Views.LeftOut")),
                },
                Note = blocked.IsEmpty ? entry.Series.Map(series => DarkroomWords.Write(LocalText.Culture, "AddView.Frames", ("count", series.Count)))
                    : blocked.Count > 1 ? Some(DarkroomWords.Write(LocalText.Culture, "Check.MissingFiles", ("count", blocked.Count)))
                    : blocked.Head.Map(issue => Finding(room, issue).Name),
                Progress = blocked.Head.Map<Progress>(static finding => new Progress.Failed(finding.Reason)),
                Actions = remedies.Head.Map(first => (Command<QueuedRender>)Row.Run<QueuedRender>(remedies.Count is 1 ? first.Caption
                    : DarkroomWords.Write(LocalText.Culture, "Check.FindThem"), _ => remedies.MapM(static step => step.Run).Map(static _ => unit)) with {
                    Emphasis = Emphasis.Primary,
                }).ToSeq() + face.Actions,
            };
        }, static entry => DarkroomInterface.KeyOf(entry.Id)) {
            Find = form.Filter, Pictures = form.Pictures, Removable = false,
            Arrangement = Thumbnails(62f, 40f) with { ScrollChosenIntoView = true },
            Hover = form.State.Hovered,
            Chosen = Some(new Bound<Selection>(Entries.Member.Key, Entries.Member.Name, Some<Selection>(new Selection.One(room.View.Entry.Map(DarkroomInterface.KeyOf))),
                edit => edit.Phase == EditPhase.Commit
                    ? IO.lift(edit.Change(new Selection.One(room.View.Entry.Map(DarkroomInterface.KeyOf))))
                        .Bind(selection => selection.Lead.Bind(key => entries.Find(entry => key == DarkroomInterface.KeyOf(entry.Id)))
                            .Map(entry => Stand(room, entry)).IfNone(unitIO))
                    : unitIO) { Settable = true }),
            Activated = Some<Func<QueuedRender, IO<Unit>>>(entry => Stand(room, entry)),
            Renamed = Some<Func<QueuedRender, Edit<string>, IO<Unit>>>((entry, edit) => Renamed(room, entry, edit)),
        };
        View.Layers compare = Button(DarkroomWords.Write(LocalText.Culture, "Views.Compare"), Some(DarkroomState.Write(room.Document, view =>
            view.Wall is WallState.Every ? (room with { View = view }).ShutWall().View : view with { Wall = new WallState.Every(view.Wall.Seen) })));
        View title = Heading(DarkroomWords.Write(LocalText.Culture, "Views.CountTitle"), DarkroomWords.Write(LocalText.Culture,
            "Views.Count", ("tonight", count), ("total", entries.Count)),
            compare with { Views = DarkroomPanes.IconFor("Wall").Map<View>(static icon => new View.Glyph(icon)).ToSeq() },
            Button(DarkroomWords.Write(LocalText.Culture, "AddView.Open"), Some(Added(room))) with {
                Views = DarkroomPanes.IconFor("Add").Map<View>(static icon => new View.Glyph(icon)).ToSeq(),
            });
        bool waiting = run.Work.Exists(static work => work.Status is WorkStatus.Ready);
        Option<string> hint = run.Summary(DarkroomPlugIn.Zone)
            || run.SpaceShortage.Map(shortage => DarkroomWords.Write(LocalText.Culture, "Night.NoRoom", ("frames", shortage.MissingFrames),
                ("missing", DarkroomWords.FormatBytes(shortage.MissingBytes, LocalText.Culture))))
            || Conversions.Present(count is 0, DarkroomWords.Write(LocalText.Culture, "Night.NoViewOn"))
            || run.OtherDocument.Map(_ => DarkroomWords.Write(LocalText.Culture, "Night.AfterReady", ("start", Clock(start)),
                ("ready", end.Map(Clock).IfNone(() => DarkroomWords.Write(LocalText.Culture, "Night.Unknown")))));
        string verb = count is 0 ? DarkroomWords.Write(LocalText.Culture, "Night.RenderViews")
            : run.OtherDocument.Map(other => DarkroomWords.Write(LocalText.Culture, "Night.RenderAfter", ("doc", Path.GetFileNameWithoutExtension(other.DocumentName))))
                .IfNone(() => DarkroomWords.Write(LocalText.Culture, entries.Exists(entry => entry.Active
                    && issues.ContainsKey(entry.Id)) ? "Night.RenderOther" : "Night.RenderCount", ("count", count)));
        Option<IO<Unit>> render = Conversions.Present(count > 0 && run.SpaceShortage.IsNone,
            run.OtherDocument.IsSome ? QueueRun.QueueAfterOther(room.Document, room.Queue) : QueueRun.Act(room.Document, new RunAct.Start(room.Queue.Target)));
        return Stage(layout, title, [
            .. run.OtherDocument.Map(other => Other(other, form)).ToSeq(),
            overview, views,
            .. run.Findings.Found.IsEmpty && room.View.Region.IsNone ? Seq<View>() : Seq<View>(form with { Groups = [Checks, Region] }),
            Schedule(room),
        ], waiting ? [Button(DarkroomWords.Write(LocalText.Culture, "Run.Stop"), Some(QueueRun.Act(room.Document, new RunAct.Stop())))]
            : [Button(verb, render), .. Conversions.Present(run.Interrupted,
                Button(DarkroomWords.Write(LocalText.Culture, "Run.Resume"), Some(QueueRun.Act(room.Document, new RunAct.Resume())))).ToSeq()], hint);
    }

    private static CollectionView<OtherRunSummary> Other(OtherRunSummary other, Form<DarkroomState> form) {
        Key key = DarkroomInterface.KeyOf(other.ActiveView.Id);
        ItemPicture.Live picture = new((other.DocumentSerial, other.ActiveView, other.Completed), size =>
            from doc in IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(other.DocumentSerial), subject: other.DocumentSerial)).OnMainThread
            from states in DarkroomState.Of(doc).Read
            from state in IO.lift(states.Head.ToFin(Fault.Of(DarkroomReason.Missing, other.DocumentSerial)))
            from image in RenderPicture.Entry(PictureCache.Of(doc), state, other.ActiveView, None, size)
            select image);
        IO<Unit> show = QueueRun.ActivateOther(other.DocumentSerial);
        return new(new Bound<Seq<OtherRunSummary>>(key, other.DocumentName, Some(Seq(other)), static _ => unitIO),
            held => new Item<OtherRunSummary>(held.DocumentName) {
                Picture = Some<ItemPicture>(picture),
                Reading = held.Finish.Map(Clock),
                Note = Some(DarkroomWords.Write(LocalText.Culture, "Night.OtherFrame", ("view", held.ActiveView.Label), ("done", held.Completed), ("total", held.Total))),
                Progress = Some<Progress>(new Progress.Running(Some((Done: held.Completed, held.Total)))),
                Actions = [Row.Run<OtherRunSummary>(DarkroomWords.Write(LocalText.Culture, "Night.ShowIt"), _ => show) with { Emphasis = Emphasis.Primary }],
            }, _ => key) {
            Arrangement = Thumbnails(62f, 40f),
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = Some<Func<OtherRunSummary, IO<Unit>>>(_ => show),
        };
    }

    private static Group<DarkroomState> Region { get; } = new(
        Row.Change(DarkroomWords.Write(LocalText.Culture, "Views.AddRegion"), static (DarkroomState room) =>
            room with { Queue = room.Queue.Added(room.Now with { Id = Guid.CreateVersion7() }) }),
        Row.Change(DarkroomWords.Write(LocalText.Culture, "Views.ClearRegion"), static (DarkroomState room) => room with { View = room.View with { Region = None } })) {
        Shown = static room => room.View.Region.IsSome,
    };

    public static Seq<Group<DarkroomState>> Groups => [new(Entries), Checks, Region];

    // --- [SCHEDULE]

    private static View Schedule(DarkroomState room) {
        QueueSettings settings = room.Run.Settings;
        NoticeSettings notice = settings.Notices;
        string start = DarkroomWords.Write(LocalText.Culture, "Night.Start");
        LocalTime shown = room.Queue.Starts.IfNone(() => DarkroomPlugIn.Now.InZone(DarkroomPlugIn.Zone).TimeOfDay);
        Bound<LocalTime> clock = new(new Key.Named(nameof(RenderQueue.Starts)), start, Some(shown),
            edit => edit.Phase == EditPhase.Commit ? IO.lift(edit.Change(shown)).Bind(at => SetStart(Some(at))) : unitIO) {
            Settable = true,
        };
        IO<Unit> SetStart(Option<LocalTime> at) => Edited(room, start, queue => queue with { Starts = at });
        View Preference<T>(string key, T value, Seq<T> choices, Func<T, string> label, Func<QueueSettings, T, QueueSettings> change) where T : notnull
            => room.Run.Running || room.Run.Paused ? Line(DarkroomWords.Write(LocalText.Culture, key), new View.Text(label(value)))
                : Setting(DarkroomWords.Write(LocalText.Culture, key), value, choices, label, next =>
                    from prior in DarkroomSettings.Stored.Read
                    from saved in DarkroomSettings.Stored.Write(prior with { Queue = change(prior.Queue, next) })
                    from shown in DarkroomPanel.Interface.Show(room.Document)
                    from refreshed in shown.Session.Show(identity)
                    select unit);

        bool locked = room.Run.Running || room.Run.Paused;
        string place = DarkroomWords.Write(LocalText.Culture, "Night.RunIn");
        View target = locked ? Line(place, new View.Text(PlaceText(room.Queue.Target)))
            : Setting(place, room.Queue.Target, QueueTarget.All(room.Queue.Output), PlaceText,
                next => Edited(room, place, queue => queue with { Target = next }));
        View failure = Preference("Night.OnFailure", settings.Failure,
            [new TakeFailure.Skip(), new TakeFailure.Last(), new TakeFailure.Stop()],
            static failure => DarkroomWords.Write(LocalText.Culture, failure switch {
                TakeFailure.Skip => "Night.Failure.Skip",
                TakeFailure.Last => "Night.Failure.Last",
                TakeFailure.Stop => "Night.Failure.Stop",
            }),
            static (held, value) => held with { Failure = value });
        View after = Preference("Night.Afterwards", settings.After,
            [None, Some<MachinePower>(new MachinePower.Sleep()), Some<MachinePower>(new MachinePower.ShutDown(NodaTime.Duration.FromMinutes(1)))],
            static choice => DarkroomWords.Write(LocalText.Culture, choice.Map(static power => power switch {
                MachinePower.Sleep => "Night.After.Sleep",
                MachinePower.ShutDown => "Night.After.ShutDown",
            }).IfNone("Night.After.StayOn")),
            static (held, value) => held with { After = value });
        View notify = Preference("Night.Notify", notice,
            [notice with { Here = true, Phone = false }, notice with { Here = false, Phone = false },
                .. Conversions.Present(notice.Topic.IsSome, notice with { Here = true, Phone = true }).ToSeq()],
            static settings => DarkroomWords.Write(LocalText.Culture,
                settings.Phone && settings.Topic.IsSome ? "Night.Tells.Phone" : settings.Here ? "Night.Tells.Rhino" : "Night.Tells.Nobody"),
            static (held, value) => held with { Notices = value });
        return Section(DarkroomWords.Write(LocalText.Culture, locked ? "Night.Session" : "Night.Schedule"), [
            .. locked ? Seq<View>() : Seq(Line(start, new View.Opening(
                new View.Flex(PhysicalAxis.Horizontal, new View.Text(DarkroomWords.StartText(room.Queue.Starts, LocalText.Culture)),
                    new View.Layers { Style = new(StyleRole.Chevron) { States = [StyleState.Chosen] } }) { Align = UnitPoint.Center },
                new Lazy<View>(() => new View.Flex(PhysicalAxis.Vertical,
                    Button(DarkroomWords.Write(LocalText.Culture, "Night.Start.Now"), Some(SetStart(None))),
                    Button(DarkroomWords.Write(LocalText.Culture, "Night.Midnight"), Some(SetStart(Some(LocalTime.Midnight)))),
                    new DateField<LocalTime>(clock)))))),
            target, failure, after, notify,
        ]) with {
            Behavior = Behavior.None with {
                Menu = [
            Row.Run<Unit>(DarkroomWords.Write(LocalText.Culture, "Views.Settings"), _ => DarkroomSettings.Page.Show(room.Document)),
            Row.Run<Unit>(DarkroomWords.Write(LocalText.Culture, "Night.Priority"), _ => Priority(room)),
                ],
            },
        };
    }

    private static IO<Unit> Priority(DarkroomState room)
        => DarkroomPanel.Asked(room.Document, new Question<RenderQueue>(DarkroomWords.Write(LocalText.Culture, "Night.Priority"), room.Queue,
               new Group<RenderQueue>(Row.Of(static (RenderQueue queue) => queue.Priority))),
           next => Edited(room, DarkroomWords.Write(LocalText.Culture, "Night.Priority"), queue => queue with { Priority = next.Priority }));

    private static Group<DarkroomState> Checks { get; } = new(
        new Items<DarkroomState, RenderFinding>(new Property<DarkroomState, Seq<RenderFinding>>(new Key.Named(nameof(Checks)),
            DarkroomWords.Write(LocalText.Culture, "Check.BeforeTonight"),
            static room => Some(room.Run.MissingAssets + room.Run.Findings.Found.Filter(static finding => finding.Asset.IsNone)))) {
            Ordered = false,
            Removable = false,
            Arrangement = new Arrangement.List(),
            Face = Finding,
        }) { Name = DarkroomWords.Write(LocalText.Culture, "Check.BeforeTonight"), Shown = static room => !room.Run.Findings.Found.IsEmpty };

    private static Item<RenderFinding> Finding(DarkroomState room, RenderFinding finding) {
        Seq<Guid> affected = finding.Asset.Bind(room.Run.Affected.Find).IfNone([]);
        Seq<string> names = room.Queue.Entries.Filter(entry => affected.Exists(id => id == entry.Id))
            .Map(entry => DarkroomPanes.CameraName(room, Some(entry)));
        bool block = (finding.Reason.AsIterable() + finding.Reason.Inner.ToSeq().AsIterable())
            .Exists(static error => !error.FoldM(static leaf => guard<Seq>(leaf is Fault<RhinoReason> fault
                && (fault.Reason == Some(RhinoReason.Unreadable) || fault.Reason == Some(RhinoReason.Mismatched)))).As().IsEmpty);
        string title = finding.Asset.Map(path =>
            DarkroomWords.Write(LocalText.Culture, block ? "Check.MovedBlock" : "Check.MissingTexture", ("file", Path.GetFileName(path)))).IfNone(finding.Reason.Message);
        return new Item<RenderFinding>(title) {
            Note = names.IsEmpty ? finding.Owner.Filter(owner => !string.Equals(owner, title, StringComparison.Ordinal))
                : Some(DarkroomWords.Write(LocalText.Culture, "Check.InViews", ("owner", finding.Owner
                    .IfNone(finding.Reason.Message)), ("views", DarkroomWords.FormatList(names, LocalText.Culture)))),
            Actions = finding.Remedy.Map(remedy => (Command<RenderFinding>)Row.Run<RenderFinding>(
                finding.Asset.IsSome ? DarkroomWords.Write(LocalText.Culture, block ? "Check.Locate" : "Check.FindIt") : remedy.Caption, _ => remedy.Run)).ToSeq()
                + Conversions.Present(!finding.Objects.IsEmpty, (Command<RenderFinding>)Row.Run<RenderFinding>(DarkroomWords.Write(LocalText.Culture, "Check.SelectObjects"),
                    held => IO.lift(() => ignore(room.Document.Objects.Select(held.Objects))).OnMainThread)).ToSeq(),
        };
    }

    private static string PlaceText(QueueTarget target)
        => DarkroomWords.Write(LocalText.Culture, target switch {
            QueueTarget.Here => "Night.Place.Here",
            QueueTarget.OtherRhino { Quits: true } => "Night.Place.OtherQuit",
            QueueTarget.OtherRhino => "Night.Place.Other",
            QueueTarget.JobFile => "Night.Place.JobFile",
        });

    // --- [NIGHT]

    public static Items<DarkroomState, QueuedRender> NightEntries { get; } = Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named(nameof(NightEntries)), DarkroomWords.Write(LocalText.Culture, "Night.Title"),
            static room => room.Run.Work.Map(static item => item.Data.Entries)),
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("Rendering"), DarkroomWords.Write(LocalText.Culture, "Night.Title"),
            static room => Some(room.Run.Rendering.Map(DarkroomInterface.KeyOf)))),
        Weight = Some<Func<DarkroomState, QueuedRender, float>>(static (room, entry) =>
            room.Run.Skipped(entry.Id).IsSome ? 0f : (float)room.Run.Time(entry).Map(static span => span.TotalSeconds).IfNone(entry.Frames)),
        Face = static (room, entry) => new Item<QueuedRender>(entry.Label) { Picture = Picture(room, entry), Progress = room.Run.Of(entry.Id) },
        Added = None,
        Ordered = false,
        Renamed = None,
    };

    internal static View.Flex Bar(DarkroomState room, QueuedRender entry, Sizing width, Fraction share, Option<Guid> chosen) {
        bool selected = chosen == Some(entry.Id);
        bool failed = (room.Run.Running || room.Run.Paused || room.MorningWall) && room.Run.Skipped(entry.Id).IsSome;
        ColorValue color = failed ? s_failure : DarkroomInterface.Inked(selected ? Fraction.MaxValue : Fraction.Create(0.55f));
        string name = DarkroomPanes.CameraName(room, Some(entry));
        string time = room.Run.Time(entry).Map(Span).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Views.NoTime"));
        return new(PhysicalAxis.Horizontal, new View.Layers {
            Style = new(StyleRole.Accent) { Rules = new([(StyleRole.Accent, new ViewStyle { Fills = Seq<Material>(new Material.Solid(color)) })]) },
            BoxSizing = new BoxSizing(new Sizing.Share(share), Sizing.Fill),
        }) {
            Key = DarkroomInterface.KeyOf(entry.Id), Align = UnitPoint.Leading,
            BoxSizing = new BoxSizing(width, Sizing.Fill),
            Behavior = Behavior.None with {
                Part = new Part.Press(_ => Stand(room, entry)),
                Help = Note($"{name} · {time}"),
            },
            Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = name, Help = time },
            Style = new(StyleRole.Well) {
                Rules = new([(StyleRole.Well, new ViewStyle {
                Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.12f)))),
                Strokes = selected ? Seq(new Stroke(s_ink)) : Seq<Stroke>(),
            })]),
            },
        };
    }

    private static View Timeline(DarkroomState room, Snapshot<DarkroomState> state,
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans, Option<Guid> chosen, Option<string> estimate, Instant start, Option<Instant> end) {
        bool timed = spans.ForAll(static span => span.Time.IsSome);
        Seq<View> bars = spans.Map<View>(span => {
            float weight = timed ? span.Time.Map(static time => (float)time.TotalSeconds).IfNone(0f) : span.Entry.Frames;
            return Bar(room, span.Entry, new Sizing.Grow(Factor.Clamped(weight)), Fraction.Clamped(span.Share),
                state.Hovered == Some(DarkroomInterface.KeyOf(span.Entry.Id)) ? Some(span.Entry.Id) : chosen);
        });
        string caption = DarkroomWords.Write(LocalText.Culture, room.Run.Running || room.Run.Paused ? "Run.Queue" : "Views.RenderTime");
        return new View.Flex(PhysicalAxis.Vertical,
            new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text(caption) { Role = TypeRole.Label, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
                .. estimate.Map<View>(Note).ToSeq(),
            ]) { Align = UnitPoint.Leading },
            new View.Flex(PhysicalAxis.Horizontal, bars) {
                Style = Spacing(2f), BoxSizing = new BoxSizing(Sizing.Fill, new Sizing.Fixed(new Metric.Controls(0.25f))),
            },
            new View.Flex(PhysicalAxis.Horizontal, [Note(Clock(start)).Stretched(PhysicalAxis.Horizontal),
                Note(end.Map(Clock).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Night.NoEstimate")))]) {
                Align = UnitPoint.Leading,
            }) { Gap = Gap.Inner }.Stretched(PhysicalAxis.Horizontal);
    }

    private static View SessionPage(DarkroomState room, (PhysicalAxis Axis, float Height) layout, Form<DarkroomState> form) {
        RunReading run = room.Run;
        bool morning = room.MorningWall && !run.Running && !run.Paused;
        Instant now = DarkroomPlugIn.Now;
        Instant start = run.Work.Bind(static work => work.Checkpoint).Map(static checkpoint => checkpoint.Started).IfNone(now);
        Option<(NodaTime.Duration Remaining, Instant Finish)> forecast = run.Estimate.Bind(static estimate => estimate.Prediction);
        Option<Instant> end = morning ? run.Work.Map(static work => work.UpdatedAt) : forecast.Filter(_ => !run.Paused).Map(static time => time.Finish);
        Seq<QueuedRender> entries = morning ? WallEntries.Member.Read(room).IfNone([]) : NightEntries.Member.Read(room).IfNone([]);
        HashSet<Guid> available = toHashSet(room.Prints.Map(static entry => entry.Id));
        HashSet<Guid> selected = available.Except(room.View.LeftOut);
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> spans = entries.Map(entry => {
            Option<TakeProgress> take = run.TakeOf(entry.Id);
            float share = take.Exists(static progress => progress.FinishedAt.IsSome || progress.SkippedAt.IsSome) || morning ? 1f :
                take.Map(progress => (float)progress.Frames.Count / entry.Frames).IfNone(0f);
            return (Entry: entry, Time: run.Time(entry), Share: share);
        }).Strict();
        int saved = entries.Count(entry => morning ? available.Contains(entry.Id) : run.TakeOf(entry.Id).Exists(static take => take.FinishedAt.IsSome));
        string title = DarkroomWords.Write(LocalText.Culture, morning ? "Morning.Title" : run.Paused ? "Run.Paused" : "Night.Title");
        string summary = DarkroomWords.Write(LocalText.Culture, morning ? "Morning.Ready" : "Run.Saved", ("done", saved), ("total", entries.Count));
        string estimate = morning ? end.Map(at => Span(at - start)).IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Night.Unknown"))
            : forecast.Map(time => DarkroomWords.Write(LocalText.Culture, "Run.Left", ("span", Span(time.Remaining))))
                .IfNone(() => DarkroomWords.Write(LocalText.Culture, "Night.Unknown"));
        Seq<(QueuedRender Entry, Option<NodaTime.Duration> Time, float Share)> pending = spans.Filter(static span => span.Share < 1f);
        HashMap<Guid, (Option<Instant> Start, Option<Instant> Finish)> due = toHashMap(pending.Zip(pending.Scan(Some(now),
            static (at, span) => at.Bind(start => span.Time.Map(time => start + time * (1d - span.Share)))))
            .Map(static pair => (pair.First.Entry.Id, (pair.Second, pair.Second.Bind(at =>
                pair.First.Time.Map(time => at + time * (1d - pair.First.Share)))))));
        HashMap<Guid, long> sizes = room.Delivery.Plan.Map(plan => toHashMap(plan.Files.OfType<PlannedFile.Print>().GroupBy(static file => file.View)
            .Select(static group => (group.Key, group.Sum(static file => file.WrittenBytes.IfNone(file.EstimatedBytes)))))).IfNone([]);
        Option<long> Size(QueuedRender entry)
            => sizes.Find(entry.Id) || room.Picture.Prints.Find(entry.Id)
                .Bind(camera => Rasm.Imaging.Pixels.PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height).ToOption())
                .Map(extent => {
                    int effects = entry.Stack(room.Looks, room.Stack).Effects.Count(static effect => effect.On);
                    return room.Queue.Output.Targets.Sum(target => target.EstimatedBytes(extent, effects)) * entry.Frames;
                });

        long bytes = Enumerable.Sum(entries.Filter(entry => selected.Contains(entry.Id)).Choose(Size));
        string figure = morning ? selected.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Morning.None") : DarkroomWords.FormatBytes(bytes, LocalText.Culture)
            : run.Estimate.Filter(static estimate => estimate.Total > 0).Map(static estimate =>
                double.Floor(100d * estimate.Completed / estimate.Total) / 100d).IfNone(0d).ToString("P0", LocalText.Culture);
        Seq<QueuedRender> kept = entries.Map(entry => entry with { Active = selected.Contains(entry.Id) }).Strict();
        Bound<Seq<QueuedRender>> rows = morning
            ? new(WallEntries.Member.Key, WallEntries.Member.Name, Some(kept), edit => edit.Phase == EditPhase.Commit
                ? IO.lift(edit.Change(kept)).Bind(next => DarkroomState.Write(room.Document, view => view.Kept(available, next)))
                : unitIO) { Settable = true }
            : NightEntries.Member.In(form.State);
        CollectionView<QueuedRender> list = new(rows, entry => {
            Option<TakeProgress> take = run.TakeOf(entry.Id);
            Option<string> failure = run.Skipped(entry.Id) || Conversions.Present(morning && !available.Contains(entry.Id),
                DarkroomWords.Write(LocalText.Culture, "Morning.Missing"));
            bool active = run.Rendering == Some(entry.Id);
            Option<string> savedAt = take.Bind(static progress => progress.FinishedAt).Map(at => DarkroomWords.Write(LocalText.Culture,
                morning && take.Exists(static held => held.PriorFailure.IsSome) ? "Morning.SecondTry" : "Run.RowSaved", ("clock", Clock(at))));
            bool retrying = run.Retrying.Exists(ids => ids.Contains(entry.Id));
            string retry = morning ? run.Time(entry).Map(time => DarkroomWords.Write(LocalText.Culture, "Morning.AnotherTry", ("span", Span(time))))
                .IfNone(static () => DarkroomWords.Write(LocalText.Culture, "Morning.Retry"))
                : DarkroomWords.Write(LocalText.Culture, retrying ? "Run.Queued" : "Run.RetryLast");
            return new Item<QueuedRender>(entry.Label) {
                Picture = Picture(room, entry),
                Omitted = morning && !selected.Contains(entry.Id),
                On = Conversions.Present(morning && available.Contains(entry.Id), Row.Of(static (QueuedRender held) => held.Active) with {
                    Control = ControlForm.Check,
                    Name = entry.Label,
                }),
                Reading = failure.IsSome ? Some(DarkroomWords.Write(LocalText.Culture, "Views.LeftOut"))
                    : morning ? Size(entry).Map(bytes => DarkroomWords.FormatBytes(bytes, LocalText.Culture))
                    : savedAt || due.Find(entry.Id).Filter(_ => !run.Paused).Bind(static time => time.Finish)
                        .Map(at => DarkroomWords.Write(LocalText.Culture, "Run.RowAbout", ("clock", Clock(at)))),
                Note = (morning, active, failure) switch {
                    (_, _, { IsSome: true }) => failure.Map(reason => take.Bind(static progress => progress.SkippedAt)
                        .Map(at => DarkroomWords.Write(LocalText.Culture, "Run.Reason", ("reason", reason), ("clock", Clock(at)))).IfNone(reason)),
                    (true, _, _) => savedAt || Some(SizeOf(room, entry.Size)),
                    (_, true, _) when entry.Frames > 1 => Some(DarkroomWords.Write(LocalText.Culture, "Run.RowFrame",
                        ("current", int.Min(entry.Frames, take.Map(static progress => progress.Frames.Count).IfNone(0) + 1)), ("total", entry.Frames))),
                    (_, true, _) => room.Picture.Active.Map(held => DarkroomWords.Write(LocalText.Culture, "Run.Elapsed", ("span", Span(held.State.Elapsed)))),
                    _ => due.Find(entry.Id).Filter(_ => !run.Paused).Bind(static time => time.Start)
                        .Map(at => DarkroomWords.Write(LocalText.Culture, "Run.RowStarts", ("clock", Clock(at)))) || run.Time(entry).Map(Span),
                },
                Progress = failure.Map<Progress>(static reason => new Progress.Failed(Error.New(reason)))
                    || take.Filter(_ => active).Map<Progress>(progress => new Progress.Running(Some((Done: (long)progress.Frames.Count, Total: (long)entry.Frames)))),
                Actions = failure.Map(_ => (Command<QueuedRender>)Row.Run<QueuedRender>(retry, held => Conversions.Present(!retrying && (morning || run.Retrying.IsSome),
                    QueueRun.Act(room.Document, run.Skipped(held.Id).IsSome ? new RunAct.Retry(held.Id) : new RunAct.Now(held)))
                    .ToFin(Fault.Of(DarkroomReason.Busy, held.Id))) with { Emphasis = Emphasis.Primary }).ToSeq(),
            };
        }, static entry => DarkroomInterface.KeyOf(entry.Id)) {
            Arrangement = Thumbnails(70f, 48f),
            Chosen = Some(new Bound<Selection>(NightEntries.Member.Key, NightEntries.Member.Name,
                Some<Selection>(new Selection.One(run.Rendering.Map(DarkroomInterface.KeyOf))), static _ => unitIO)),
            Hover = form.State.Hovered,
            Pictures = form.Pictures, Ordered = false, Removable = false,
            Activated = Some(Pick),
        };
        IO<Unit> Pick(QueuedRender entry)
            => morning ? available.Contains(entry.Id) ? DarkroomState.Write(room.Document, view => view with {
                LeftOut = view.LeftOut.SymmetricExcept([entry.Id]),
            }) : unitIO : Stand(room, entry);
        bool clear = !selected.IsEmpty && selected.Count == available.Count;
        View prints = morning ? Section(DarkroomWords.Write(LocalText.Culture, "Files.Prints"), [list],
            Some<View>(Button(DarkroomWords.Write(LocalText.Culture, clear ? "Morning.Clear" : "Morning.All"),
                Conversions.Present(!available.IsEmpty, DarkroomState.Write(room.Document, view => view with {
                    LeftOut = clear ? view.LeftOut.Union(available) : view.LeftOut.Except(available),
                }))))) : list;
        View heading = Heading(title, summary, new View.Text(figure) { Role = morning ? TypeRole.Title : TypeRole.Figure });
        return Stage(layout, heading, [
            new View.Flex(PhysicalAxis.Vertical, Rule, Timeline(room, form.State, spans, run.Rendering, Some(estimate), start, end)) {
                BoxSizing = new BoxSizing(layout.Axis == PhysicalAxis.Horizontal ? DarkroomInterface.Fixed(210f) : Sizing.Fill, Sizing.Content),
            },
            prints, .. morning ? Seq<View>() : Seq(Schedule(room)),
        ], morning ? [
            Button(selected.IsEmpty ? DarkroomWords.Write(LocalText.Culture, "Files.Choose")
                : DarkroomWords.Write(LocalText.Culture, "Morning.Deliver", ("count", selected.Count)),
                Conversions.Present(!selected.IsEmpty, Page(room, DarkroomInterface.Files))),
        ] : [
            Button(DarkroomWords.Write(LocalText.Culture, run.Paused ? "Run.Resume" : "Run.Pause"),
                Some(QueueRun.Act(room.Document, run.Paused ? new RunAct.Continue() : new RunAct.Pause()))),
            Button(DarkroomWords.Write(LocalText.Culture, "Run.Stop"), Some(QueueRun.Act(room.Document, new RunAct.Stop()))),
        ], morning ? Conversions.Present(selected.IsEmpty, DarkroomWords.Write(LocalText.Culture, "Morning.Choose"))
            : Some(DarkroomWords.Write(LocalText.Culture, run.Paused ? "Run.Held" : run.CanPause ? "Run.PauseHonest" : "Run.PauseRestart")));
    }

    // --- [WALL]

    public static Items<DarkroomState, QueuedRender> WallEntries { get; } = Entries with {
        Member = new Property<DarkroomState, Seq<QueuedRender>>(new Key.Named("Prints"), DarkroomWords.Write(LocalText.Culture, "Morning.Title"), static room => Some(
            room.MorningWall ? room.Proofs : room.Queue.Entries)),
        Selected = new Field<DarkroomState, Option<Key>>(new Property<DarkroomState, Option<Key>>(new Key.Named("PrintTarget"),
            DarkroomWords.Write(LocalText.Culture, "Morning.Title"),
            static room => Some(room.View.Wall is WallState.Every { Target: var target } ? target.Map(DarkroomInterface.KeyOf) : None)) {
            Write = Some<Func<DarkroomState, Option<Key>, Fin<DarkroomState>>>(static (room, key) => key.Traverse(DarkroomInterface.IdOf).As().Map(id => room.MorningWall
                ? id.Filter(key => room.Prints.Exists(print => print.Id == key)).Fold(room, static (held,
                    entry) => held with { View = held.View with { LeftOut = held.View.LeftOut.SymmetricExcept([entry]) } })
                : room.View.Wall is WallState.Every every ? room with { View = room.View with { Wall = every with { Target = every.Target == id ? None : id } } } : room)),
        }),
        Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new Metric.Points(320f)), FillOdd = false, Spacing = Some<Metric>(new Metric.Points(20f)) },
        Face = WallRow,
        Added = None,
        Activated = Some<Func<DarkroomState, QueuedRender, IO<Unit>>>(static (room, entry) => Stand(room, entry) >> Page(room, DarkroomInterface.Picture)),
        Renamed = None,
        Ordered = false,
    };

    public static Group<DarkroomState> Wall { get; } = new() {
        Content = static (snapshot, session, theme, _) => snapshot.Targets.Head.Map(room => {
            int count = WallEntries.Member.Read(room).Map(static entries => entries.Count).IfNone(0);
            float height = session.Stage.Regions.Head.Map(static region => region.Frame.Height).IfNone(session.Stage.Bounds.Height);
            float available = float.Max(theme.Control, height - (room.MorningWall ? 46f : 148f));
            return Seq<Row<DarkroomState>>(WallEntries with {
                Arrangement = new Arrangement.Gallery {
                    FillOdd = false,
                    Spacing = Some<Metric>(new Metric.Points(count > 20 ? 8f : 20f)),
                    Fit = Some<(Metric Height, Factor Aspect, Metric Caption)>((new Metric.Points(available),
                        Factor.Clamped(1080f / 735f), new Metric.Points(count > 30 ? 0f : 25f))),
                },
            });
        }).IfNone([]),
    };

    private static Item<QueuedRender> WallRow(DarkroomState room, QueuedRender entry)
        => Proof(room, entry) with {
            Omitted = room.MorningWall && (room.View.LeftOut.Contains(entry.Id) || room.Run.Skipped(entry.Id).IsSome),
            Note = room.Run.Skipped(entry.Id).Map(static _ => DarkroomWords.Write(LocalText.Culture, "Views.LeftOut")) || (room.MorningWall
                ? room.Run.TakeOf(entry.Id).Bind(static take => take.FinishedAt).Map(at =>
                    DarkroomWords.Write(LocalText.Culture, "Morning.PrintDetails", ("size", SizeOf(room, entry.Size)), ("clock", Clock(at)))) || Some(SizeOf(room, entry.Size))
                : Conversions.Present(room.View.Wall is WallState.Every { Target: var target } && target == Some(entry.Id), DarkroomWords.Write(LocalText.Culture, "Wall.PickLook"))
                    || entry.Look.Bind(room.Looks.Find).Map(look => DarkroomWords.Write(LocalText.Culture, "Wall.Wears", ("look", look.Name)))),
        };

    internal static ItemPicture.Live Picture(DarkroomState room, QueuedRender entry)
        => new((room.Stack, room.Looks, room.View.Preview, entry, room.Run.TakeOf(entry.Id),
            Moment: room.View.Entry == Some(entry.Id) ? room.View.Moment : 0,
            Revision: room.Picture.SourceId == entry.Id ? room.Picture.Revision : 0L),
            size => RenderPicture.Entry(PictureCache.Of(room.Document), room, entry, room.View.Preview.Map(preview => preview switch {
                PicturePreview.Look { Id: var look } => room.Looks.Resolve(Some(look), room.Stack),
                PicturePreview.Chain { Stack: var stack } => stack,
            }), size));

    internal static IO<Unit> Page(DarkroomState room, Key page)
        => from shown in DarkroomPanel.Interface.Show(room.Document, expand: true)
           from closed in DarkroomState.Write(room.Document, view => (room with { View = view }).ShutWall().View)
           from opened in shown.Session.Show(state => state with { Layout = state.Layout with { Tool = page } })
           select unit;

    // --- [KEY_PLAN]

    private static Key.Path CameraCoverage(Key station) => new([station, new Key.Named(nameof(CameraCoverage))]);

    internal sealed record Plan(DarkroomState Room) : View.Component {
        internal Option<Guid> Linked { get; init; } = Room.View.Entry;
        internal Option<Key> Hover { get; init; }
        internal static Sizing Width { get; } = new Sizing.Fixed(new Metric.Controls(2.5f));

        private static readonly PlotPlane s_plane = new PlotPlane.Cartesian(
            new Axis.Linear(AxisRange.Validated(0f, KeyPlanSnapshot.Points.Width).ThrowIfFail()),
            new Axis.Linear(AxisRange.Validated(KeyPlanSnapshot.Points.Height, 0f).ThrowIfFail()));
        private static readonly StyleRole s_coverage = new();
        private static readonly StyleRole s_station = new();
        private static readonly Key s_liveStation = new Key.Named(nameof(KeyPlanCamera));

        public override View Drawn(Context context)
            => new LivePicture(new ItemPicture.Live((KeyPlanSnapshot.KeyOf(Room), context.Theme.Dark),
                size => KeyPlanSnapshot.Read(Room).Bind(snapshot => IO.lift(() => Painted(size, snapshot, context.Theme))))) {
                Presentation = Some<Func<Content<ImageSource>, View>>(content => content.Drawn(image =>
                    KeyPlanSnapshot.Held(Room).Map(snapshot => Drawn(image, snapshot, context.Theme.Timing.Tone)).IfNone(() => new Image(image).Grown()))),
                BoxSizing = BoxSizing == BoxSizing.Content
                    ? new BoxSizing(Width, Sizing.Content) { Aspect = Some(KeyPlanSnapshot.Aspect) }
                    : BoxSizing,
            };

        private bool Chosen(KeyPlanCamera camera)
            => camera.Entry.IsNone || (Room.View.Entry || Room.Queue.Entries.Head.Map(static entry => entry.Id)) == camera.Entry;

        private View Drawn(ImageSource image, KeyPlanSnapshot snapshot, TimingCurve timing) {
            HashMap<Guid, QueuedRender> entries = toHashMap(Room.Queue.Entries.Map(static entry => (entry.Id, entry)));
            bool interactive = Behavior.Part.IsNone;
            bool SameStation(KeyPlanCamera first, KeyPlanCamera second)
                => snapshot.Units.Tolerances.Matches(first.Camera.Pose.Frame, second.Camera.Pose.Frame);
            Seq<(KeyPlanCamera Camera, Seq<QueuedRender> Entries)> stations = (
                from first in snapshot.Cameras.Fold(Seq<KeyPlanCamera>(), (kept, camera) => kept.Exists(prior => SameStation(prior, camera)) ? kept : kept.Add(camera))
                let coincident = snapshot.Cameras.Filter(other => SameStation(first, other)).Strict()
                select ((coincident.Find(camera => Linked == camera.Entry) || coincident.Find(Chosen)).IfNone(first),
                    coincident.Choose(other => other.Entry.Bind(entries.Find)).Strict())).Strict();
            Seq<Pinned> coverage = stations.Filter(static station => station.Camera.Footprint.Count >= 3)
                .Map(station => Covered(station.Camera, interactive, timing));
            Seq<Pinned> marks = stations.Map(station => Station(station.Camera, station.Entries, snapshot.Units, interactive, timing));
            return new Layers(new Image(image).Grown(), new Plotted(s_plane, coverage + marks) {
                BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
            }).Grown();
        }

        private static Key KeyOf(KeyPlanCamera camera) => camera.Entry.Map(DarkroomInterface.KeyOf).IfNone(s_liveStation);

        private bool Hovered(KeyPlanCamera camera) => Hover.Exists(key => KeyOf(camera) is var station && (key == station || key == CameraCoverage(station)));

        private Pinned Covered(KeyPlanCamera camera, bool interactive, TimingCurve timing) {
            GradientShape fade = camera.Direction.LengthSquared() switch {
                > 0f => new GradientShape.Linear(float.RadiansToDegrees(float.Atan2(camera.Direction.Y, camera.Direction.X))),
                _ => new GradientShape.Radial(UnitPoint.Center),
            };
            return new(s_plane.Center, new Mark(new Figure.Path(camera.Footprint) { Closed = true }) {
                Key = Conversions.Present<Key>(interactive, CameraCoverage(KeyOf(camera))),
                Style = new Look(s_coverage) {
                    Opacity = Fraction.Create(Hovered(camera) ? 1f : Chosen(camera) ? 0.30f : 0.14f),
                    Rules = new([(s_coverage, ViewStyle.Unpainted with {
                        Fills = Seq<Material>(new Material.Gradient(new ColorRamp.Smooth([
                            new Stop(DarkroomInterface.Inked(Fraction.Create(0.25f)), Fraction.MinValue),
                            new Stop(DarkroomInterface.Inked(Fraction.Create(0.10f)), Fraction.Create(0.5f)),
                            new Stop(DarkroomInterface.Inked(Fraction.MinValue), Fraction.MaxValue),
                        ]), fade)),
                        Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.10f)))),
                        Lengths = [(StyleLength.Stroke, new Metric.Stems(0.5f))],
                        Transition = timing,
                    })]),
                },
            });
        }

        private Pinned Station(KeyPlanCamera camera, Seq<QueuedRender> station, DocumentUnits units, bool interactive, TimingCurve timing) {
            Mark mark = new(new Figure.Points([camera.Position])) {
                Style = new(s_station) {
                    Opacity = Fraction.Create(Hovered(camera) ? 0.90f : Chosen(camera) ? 0.72f : 0.46f),
                    Rules = new([(s_station, ViewStyle.Unpainted with {
                        Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))),
                        Lengths = [(StyleLength.Stroke, new Metric.Points(3.5f)), (StyleLength.Reach, new Metric.Points(6f))],
                        Transition = timing,
                    })]),
                },
            };
            Mark Inspectable() {
                Option<QueuedRender> entry = camera.Entry.Bind(id => station.Find(queued => queued.Id == id));
                string caption = DarkroomPanes.CameraName(Room, entry);
                QuantityFormat format = new(LocalText.Culture);
                string distance = Distance(camera.Camera.Pose.Frame.Origin.DistanceTo(camera.Camera.Pose.Target));
                string lens = camera.HorizontalAngle.Map(angle => {
                    (string figure, Option<string> unit) = format.Parts(new Notation.Angle { Places = Some(1) }, angle);
                    return DarkroomWords.Write(format.Culture, "Views.CameraAngle", ("angle", unit.Fold(figure, static (text, symbol) => text + symbol)));
                }).IfNone(() => DarkroomWords.Write(format.Culture, "Views.CameraWidth",
                    ("width", Distance(camera.Camera.Window.Right - camera.Camera.Window.Left))));
                Seq<string> details = [
                    lens,
                    .. camera.Focal.Map(focal => DarkroomWords.Write(format.Culture, "Views.CameraFocal",
                        ("lens", format.Write(new Notation.Physical(UnitsNet.UnitKey.ForUnit(UnitsNet.Units.LengthUnit.Millimeter)) { Places = Some(1) }, focal.Meters.ToDouble())))).ToSeq(),
                    DarkroomWords.Write(format.Culture, "Views.CameraTarget", ("distance", distance)),
                ];
                return mark with {
                    Key = KeyOf(camera),
                    Behavior = Behavior.None with {
                        Part = entry.Map<Part>(queued => new Part.Press(_ => Stand(Room, queued))),
                        Menu = station.Count > 1 ? station.Map<Command<Unit>>(queued =>
                            Row.Run<Unit>(DarkroomWords.Write(format.Culture, "Views.CameraEntry",
                                ("view", queued.Label), ("size", SizeOf(Room, queued.Size))), _ => Stand(Room, queued))) : [],
                        Help = new Flex(PhysicalAxis.Vertical, [
                            new Text(caption) { Role = TypeRole.Label }, .. details.Map<View>(Note),
                        ]) { Gap = Gap.Inner },
                    },
                    Spoken = Accessible.Derived with { Role = entry.IsSome ? AccessRole.Button : AccessRole.Image, Label = caption, Help = string.Join(". ", details) },
                };

                string Distance(double value) => format.Write(new Notation.Number(units.Precision) {
                    Suffix = LengthUnit.IsNone(camera.Camera.Unit) ? "" : $" {camera.Camera.Unit.DisplaySymbol}",
                }, value);
            }

            return new(s_plane.Center, interactive ? Inspectable() : mark);
        }

        private static Fin<ImageSource> Painted(SKSizeI size, KeyPlanSnapshot snapshot, SolvedTheme theme) {
            Wacton.Unicolour.Rgb line = theme.Over(Tier.Panel, None).Inked(Ink.Soft).Rgb;
            SKImageInfo info = new(size.Width, size.Height, SKColorType.Rgba8888, SKAlphaType.Premul);
            using SKSurface? surface = SKSurface.Create(info);
            return Optional(surface).ToFin(Fault.Of(UIReason.Refused, info)).Bind(canvas => {
                canvas.Canvas.Clear(SKColors.Transparent);
                return snapshot.Lines.Traverse(coverage => {
                    SKImageInfo mask = new(KeyPlanSnapshot.Pixels.Width, KeyPlanSnapshot.Pixels.Height, SKColorType.Alpha8, SKAlphaType.Premul);
                    using SKImage? lines = SKImage.FromPixelCopy(mask, coverage);
                    return Optional(lines).ToFin(Fault.Of(UIReason.Refused, mask)).Map(image => {
                        using SKPaint paint = new() { IsAntialias = true, ColorF = new SKColorF((float)line.R, (float)line.G, (float)line.B, 0.55f) };
                        canvas.Canvas.DrawImage(image, SKRect.Create(size.Width, size.Height), new SKSamplingOptions(SKFilterMode.Linear), paint);
                        return unit;
                    });
                }).As().Bind(_ => Optional(canvas.Snapshot()).ToFin(Fault.Of(UIReason.Refused, info))).Map<ImageSource>(static image => new ImageSource.Still(image));
            });
        }
    }

    // --- [WORDS]

    private static View.Text Note(string text) => new(text) { Role = TypeRole.Note };

    private static string Clock(Instant instant) => DarkroomWords.FormatClock(instant, DarkroomPlugIn.Zone, LocalText.Culture);

    private static string Span(NodaTime.Duration duration) => DarkroomWords.FormatSpan(duration, LocalText.Culture);
}
