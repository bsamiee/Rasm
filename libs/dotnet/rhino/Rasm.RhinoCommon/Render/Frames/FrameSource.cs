using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RenderOwnerId(RenderWindow.StandardChannels Channel, ushort Id, Seq<Guid> Owners) {
    internal static Option<ushort> Decoded(float id) => id is >= 0f and <= ushort.MaxValue && float.IsInteger(id) ? Some((ushort)id) : None;

    internal static IO<HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>>> Capture(Option<RhinoDoc> document, Seq<RenderGuide> guides) {
        Seq<RenderWindow.StandardChannels> channels = guides.Filter(static role => role == RenderGuide.ObjectId || role == RenderGuide.MaterialId).Map(static role => role.Channel.Channel).Strict();
        return document.Filter(_ => !channels.IsEmpty).Match(Some: doc => IO.lift(() => {
            Seq<RhinoObject> objects = SceneMember.Placed(doc);
            return toHashMap(channels.Bind(channel => FrameLayers.Owners(doc, objects, channel).Map(owner => (Key: (channel, owner.Id), Owner: owner.Owner.Id)))
                .GroupBy(static row => row.Key, static row => row.Owner)
                .Select(static matches => (matches.Key, toSeq(matches.Distinct()).Strict())));
        }).OnMainThread, None: static () => IO.pure(HashMap<(RenderWindow.StandardChannels, ushort), Seq<Guid>>()));
    }

    internal static HashMap<Guid, ushort> Unique(HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners)
        => toHashMap(Of(owners).Filter(static row => row.Owners.Count is 1).Map(static row => (row.Owners[0], row.Id)));

    internal static Seq<RenderOwnerId> Of(HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners)
        => toSeq(owners.AsIterable()).Map(static row => new RenderOwnerId(row.Key.Channel, row.Key.Id, row.Value));
}

public sealed record FrameSample(Unicolour Color, float Stops, Option<UnitsNet.Length> Distance, Option<Guid> Object, Option<Guid> Material) {
    public Seq<Guid> ObjectCandidates { get; init; }
    public Seq<Guid> MaterialCandidates { get; init; }
    public bool SharedObjectId => ObjectCandidates.Count > 1;
    public bool SharedMaterialId => MaterialCandidates.Count > 1;

    public Option<Vector3> SceneRgb {
        get {
            (double r, double g, double b) = Color.RgbLinear.Tuple;
            Vector3 rgb = new((float)r, (float)g, (float)b);
            return Conversions.Present(Color.Alpha.A > 0d && float.IsFinite(rgb.X) && float.IsFinite(rgb.Y) && float.IsFinite(rgb.Z), rgb);
        }
    }

    internal static FrameSample Read(FrameSource source, System.Drawing.Point pixel, Option<UnitsNet.Length> distance) {
        Gamut working = source.Working;
        Vector4 light = source.Light.View.Span[pixel.Y, pixel.X];
        Vector3 color = light.W > 0f && source.Light.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Associated
            ? light.AsVector3() / light.W : light.AsVector3();
        float luminance = Vector3.Dot(working.Luminance, color);
        Seq<Guid> objects = Candidates(RenderGuide.ObjectId);
        Seq<Guid> materials = Candidates(RenderGuide.MaterialId);
        return new FrameSample(new Unicolour(working.Configuration, ColourSpace.RgbLinear, color.X, color.Y, color.Z, light.W),
            luminance > 0f ? float.Log2(luminance / Metering.MiddleGray) : float.NegativeInfinity,
            distance, objects.Count is 1 ? objects.Head : None, materials.Count is 1 ? materials.Head : None) {
            ObjectCandidates = objects, MaterialCandidates = materials,
        };

        Seq<Guid> Candidates(RenderGuide role)
            => source.Planes.Find(role.Plane).Map(plane => plane.View.Span[pixel.Y, pixel.X].X)
                .Bind(RenderOwnerId.Decoded).Bind(id => source.Owners.Find((role.Channel.Channel, id))).IfNone([]);
    }

    public IO<FrameSample> Resolved(Option<RhinoDoc> document, CameraView camera, UnitPoint point)
        => document.Filter(_ => SharedObjectId || SharedMaterialId).Match(
            Some: doc => Viewports.With(doc, new ViewportTarget.Active(), row =>
                from tolerances in Tolerances.Read(doc, Some(Viewports.SpaceIn(Some(row.Viewport))))
                from info in use(() => new ViewportInfo(row.Viewport))
                from pose in IO.lift(CameraPose.Of(info))
                let view = camera.In(Viewports.Units(doc, Some(row.Viewport)))
                let size = row.Viewport.Size
                let client = from matched in Conversions.Present(view.Pose.Matches(pose, tolerances), view)
                             let at = row.Viewport.WorldToClient(matched.Sheet.PointAt((float)point.X, 1d - (float)point.Y))
                             where at.IsValid && at.X >= 0d && at.X < size.Width && at.Y >= 0d && at.Y < size.Height
                             select new System.Drawing.Point((int)at.X, (int)at.Y)
                from hits in client.Match(
                    Some: at => Picks.Find(doc, new PickRequest(new PickRegion.At(at)) {
                        PickMode = Some(Rhino.Input.Custom.PickMode.Shaded), SubObjectSelectionEnabled = Some(value: true),
                    }),
                    None: static () => IO.pure(Seq<PickCapture>()))
                let picked = hits.Filter(hit => ObjectCandidates.IsEmpty || ObjectCandidates.Exists(id => id == hit.ObjectId))
                    .AsEnumerable().MinBy(hit => hit.SelectionPoint.Map(location => location.DistanceTo(view.Pose.Frame.Origin)).IfNone(double.PositiveInfinity))
                select (from hit in Optional(picked)
                        from found in Optional(doc.Objects.FindId(hit.ObjectId))
                        select this with {
                            Object = Object || Conversions.Present(SharedObjectId, found.Id),
                            Material = Material || Contents.Materials(found, Some(hit.GeometryComponentIndex.IfNone(ComponentIndex.Unset)))
                                .Map(static paint => paint.Id).Find(id => SharedMaterialId && MaterialCandidates.Exists(candidate => candidate == id)),
                        }).IfNone(this)).OnMainThread,
            None: () => IO.pure(this));
}

public sealed record FrameMetadata(FileMetadata File, Option<CameraView> Camera, Option<Rectangle> Region, Option<Seq<RenderGuide>> Guides) {
    public Option<Seq<RenderChannel>> Channels => Guides.Map(FrameSource.ChannelsFor);
    public Fin<Option<DocumentStamp>> Stamp => Field<DocumentStamp>(File, nameof(DocumentStamp));
    public Fin<Option<CameraView>> PreviousCamera => Field<CameraView>(File, nameof(StackRun.PreviousCamera));
    public Fin<Option<NodaTime.Duration>> Time => Field<NodaTime.Duration>(File, nameof(StackRun.Time));
    public Fin<Option<Seq<RenderOwnerId>>> OwnerIds => Field<Seq<RenderOwnerId>>(File, nameof(FrameSource.CapturedOwnerIds));

    public static IO<FrameMetadata> Read(FilePath layers, Option<CameraView> camera = default)
        => Imaging.Files.ImageFile.Metadata(layers).Bind(file => IO.lift(Of(file, camera)));

    public static Fin<FrameMetadata> Of(FileMetadata file, Option<CameraView> camera = default)
        => from view in camera.IsSome ? camera : Field<CameraView>(file, nameof(CameraView))
           from region in Field<Rectangle>(file, nameof(RenderSession.DataWindow))
           from guides in Field<Seq<RenderGuide>>(file, nameof(RenderGuide))
           select new FrameMetadata(file, view, region, guides);

    private static Fin<Option<T>> Field<T>(FileMetadata file, string key)
        => file.Fields.Find(key).Traverse(static text => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))).As();
}

public sealed class FrameSource : IRenderedFrame {
    private FrameSource(PixelFrame light, Seq<(RenderGuide Role, PixelFrame Frame)> guides, Rectangle window,
        HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners) {
        (Light, Guides, Window, Owners, Planes) = (light, guides, window, owners, toHashMap(guides.Map(static guide => (guide.Role.Plane, guide.Frame))));
        RenderIds = RenderOwnerId.Unique(owners);
        Identifiable = toHashSet(CapturedOwnerIds.Filter(static row => row.Owners.Count is 1).Map(static row => row.Channel));
    }

    public PixelFrame Light { get; }
    public Rectangle Window { get; }
    public HashMap<PlaneRole, PixelFrame> Planes { get; }
    public Seq<PlaneRole> Roles => Guides.Map(static guide => guide.Role.Plane);
    public Gamut Working => Light.Content.Encoding.Map(static encoding => encoding.Gamut).IfNone(Gamut.StandardRgb);
    public Seq<RenderOwnerId> CapturedOwnerIds => RenderOwnerId.Of(Owners);
    public Seq<RenderChannel> Channels => ChannelsFor(Captured);
    public static Seq<RenderChannel> ChannelsFor(Seq<RenderGuide> roles) => RenderChannel.Rgba.Cons(roles.Map<RenderChannel>(static role => role.Channel));
    internal Seq<(RenderGuide Role, PixelFrame Frame)> Guides { get; }
    private Seq<RenderGuide> Captured => Guides.Map(static guide => guide.Role);
    internal HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> Owners { get; }
    internal HashMap<Guid, ushort> RenderIds { get; }
    internal HashSet<RenderWindow.StandardChannels> Identifiable { get; }
    internal UInt128 Digest => Light.Digest;

    IO<Size> IRenderedFrame.Size => IO.pure(Light.Window.Size);
    IO<FrameChannels> IRenderedFrame.Channels => IO.pure(Available);

    public FrameChannels Available => FrameChannels.Of(Channels.Map(static channel => channel.Id).Strict(), Some(RenderChannel.Rgba.Id));

    // --- [CAPTURE]

    public static Fin<FrameSource> Of(PixelFrame light, Seq<(RenderGuide Role, PixelFrame Frame)> guides = default, Option<Rectangle> window = default,
        HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners = default)
        => from distinct in Conversions.Unique(guides, static guide => guide.Role)
           let region = window.IfNone(() => new Rectangle(System.Drawing.Point.Empty, light.Window.Size))
           from valid in Fault.Unless(Viewports.Fits(region, light.Window.Size)
               && distinct.ForAll(guide => guide.Frame.Window == light.Window && guide.Frame.Extent == light.Extent),
               RhinoReason.Mismatched, (region, light.Window, light.Extent))
           select new FrameSource(light, distinct, region, owners);

    public static IO<FrameSource> Capture(IRenderedFrame frame, Gamut working, Option<Seq<RenderGuide>> requested = default,
        Option<Rectangle> window = default, Option<RhinoDoc> document = default)
        => IO.lift(() => frame.Source).Bind(held => {
            Seq<RenderGuide> roles = requested.IfNone(static () => toSeq(RenderGuide.Items)).Distinct().Strict();
            return held is FrameSource captured ? IO.lift(captured.Selected(roles, window)) :
                from pixels in Read(held, FramePlanes.Light(held.Working.IfNone(working)), roles)
                from owners in held is FrameArchive archive ? IO.pure(archive.Owners) : RenderOwnerId.Capture(document, pixels.Guides.Map(static guide => guide.Role))
                from opened in IO.lift(Of(pixels.Light, pixels.Guides, window, owners))
                select opened;
        });

    private static IO<(PixelFrame Light, Seq<(RenderGuide Role, PixelFrame Frame)> Guides)> Read(IRenderedFrame frame, PixelContent content, Seq<RenderGuide> roles,
        Option<Rectangle> region = default)
        => frame is RenderFrame live ? live.Read(reader =>
               from area in RenderRegion.Within(reader.Size, region)
               from light in reader.Plane(RenderChannel.Rgba, content, area)
               from guides in roles.Filter(role => reader.Holds(role.Channel)).Traverse(role =>
                   reader.Plane(role.Channel, new PixelContent.Values(), area).Map(guide => (role, guide.Rebased()))).As()
               select (light.Rebased(), guides)) :
           from channels in frame.Channels
           from light in frame.Plane(RenderChannel.Rgba, content, region)
           from guides in roles.Filter(role => channels.Holds(role.Channel)).MapM(role =>
               frame.Plane(role.Channel, new PixelContent.Values(), region).Map(guide => (role, guide.Rebased())))
           select (light.Rebased(), guides);

    private Fin<FrameSource> Selected(Seq<RenderGuide> roles, Option<Rectangle> window) {
        Seq<(RenderGuide Role, PixelFrame Frame)> guides = roles.Choose(role => Planes.Find(role.Plane).Map(frame => (role, frame))).Strict();
        return guides == Guides && window.ForAll(area => area == Window) ? this :
            Of(Light, guides, window || Some(Window), Owners.Filter((key, _) => roles.Exists(role => role.Channel.Channel == key.Channel)));
    }

    // --- [PLANES]

    public FramePixels Pixels(PixelExtent target) => new(target) { Frame = Light, Guides = Planes };

    public Fin<PixelFrame> Plane(RenderWindow.StandardChannels channel)
        => channel == RenderChannel.Rgba.Channel
            ? Light : Guides.Find(guide => guide.Role.Channel.Channel == channel).Map(static guide => guide.Frame).ToFin(Fault.Of(RhinoReason.Missing, channel));

    public IO<Memory2D<float>> Read(RenderWindow.StandardChannels channel, Option<Rectangle> region = default)
        => IO.lift(() => from frame in Plane(channel)
                         from window in RenderRegion.Within(frame.Window.Size, region)
                         select Copied(frame, window));

    public IO<Unit> Write(FrameSave save, FilePath path) => save.Written(this, path);

    private static Memory2D<float> Copied(PixelFrame frame, Rectangle window) {
        float[] samples = GC.AllocateUninitializedArray<float>(checked(window.Width * window.Height * 4));
        frame.View.Slice(window.Y, window.X, window.Height, window.Width).Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(samples.AsSpan()));
        return new Memory2D<float>(samples, window.Height, window.Width * 4);
    }

    // --- [SAMPLES]

    public Option<FrameSample> At(UnitPoint point, Option<CameraView> camera = default)
        => Pixel(point).Map(pixel => FrameSample.Read(this, pixel, camera.Bind(view => Distance(pixel, view))));

    public Option<UnitsNet.Length> DistanceAt(UnitPoint point, CameraView camera) => Pixel(point).Bind(pixel => Distance(pixel, camera));

    public Option<Point3d> SurfaceAt(UnitPoint point, CameraView camera)
        => from pixel in Pixel(point)
           from depth in Depth(pixel, camera.Window.Far)
           where depth >= camera.Window.Near
           select camera.SheetAt(depth).PointAt((pixel.X + 0.5d) / Light.Size.Width, 1d - (pixel.Y + 0.5d) / Light.Size.Height);

    private Option<System.Drawing.Point> Pixel(UnitPoint point) {
        Vector2 at = Light.Size.Point(point.Vector);
        System.Drawing.Point pixel = new(int.Clamp((int)at.X, 0, Light.Size.Width - 1), int.Clamp((int)at.Y, 0, Light.Size.Height - 1));
        return Conversions.Present(Window.Contains(pixel), pixel);
    }

    private Option<UnitsNet.Length> Distance(System.Drawing.Point pixel, CameraView camera)
        => Depth(pixel, camera.Window.Far).Map(distance => Quantities.From((double)distance, camera.Unit));

    private Option<float> Depth(System.Drawing.Point pixel, double far)
        => Planes.Find(PlaneRole.Depth).Map(frame => frame.View.Span[pixel.Y, pixel.X].X).Filter(distance => IsDepth(distance, far));

    internal static bool IsDepth(float distance, double far) => distance is > 0f and < 1e9f && distance <= far;

    // --- [SIZING]

    public Fin<PixelExtent> Fitted(int longSide)
        => PixelExtent.Validated(int.Min(longSide, Light.Size.Width), int.Min(longSide, Light.Size.Height)).Map(Light.Size.Fitted);

    public IO<FrameSource> Resized(PixelExtent size)
        => size == Light.Size ? IO.pure(this) :
           from light in Scaled(Light, size, Sampling.Lanczos)
           from guides in Guides.MapM(guide => Scaled(guide.Frame, size, StackRun.Sampled(guide.Role.Plane)).Map(frame => (guide.Role, frame)))
           select new FrameSource(light, guides, FrameArchive.Placed(Window, Light.Size, size), Owners);

    internal static IO<PixelFrame> Scaled(PixelFrame frame, PixelExtent size, Sampling sampling)
        => frame.Size == size ? IO.pure(frame) : MetalRenderer.Default.Bind(renderer => renderer.Rendered(StackRun.Scaled(Picture.Of(frame), frame.Size, size, sampling), size))
            .Map(rendered => rendered.As(rendered.Content.Encoded(frame.Content.Encoding)));

    // --- [PATCHES]

    public IO<FrameSource> Patched(IRenderedFrame patch, Rectangle region, int feather = 0, Option<RhinoDoc> document = default, Option<CameraView> camera = default)
        => from valid in IO.lift(Fault.Unless(feather >= 0 && Viewports.Fits(region, Light.Window.Size), RhinoReason.OutOfRange, (region, Light.Size, feather)))
           from held in IO.lift(() => patch.Source)
           from size in held.Size
           from aligned in IO.lift(Fault.Unless(size == region.Size || size == Light.Window.Size, RhinoReason.Mismatched, (size, region)))
           from view in IO.lift(camera.Traverse(target => size == region.Size ? target.Cropped(region) : target).As())
           from registered in IO.lift(Fault.Unless((held is not FrameSource source || source.Working == Working)
               && patch.View.ForAll(actual => view.ForAll(target => actual.SameFraming(target.In(actual.Unit)))),
               RhinoReason.Mismatched, (view, region)))
           from pixels in Read(held, Light.Content, Captured, Conversions.Present(size != region.Size, region))
           let missing = Captured.Filter(role => !pixels.Guides.Exists(guide => guide.Role == role))
           from complete in IO.lift(Fault.Unless(missing.IsEmpty && pixels.Light.Window.Size == region.Size,
               missing.IsEmpty ? RhinoReason.Mismatched : RhinoReason.Missing, (region, pixels.Light.Window, missing)))
           from mask in IO.lift(Conversions.Present(feather > 0, feather).Traverse(width => Feathered(pixels.Light.Size, width)).As())
           from blended in Spliced(Light, pixels.Light, region, mask)
           from guides in pixels.Guides.MapM(guide => Spliced(Planes[guide.Role.Plane], guide.Frame, region, guide.Role == RenderGuide.Albedo ? mask : None)
               .Map(frame => (guide.Role, frame)))
           from owners in held is FrameSource captured
               ? IO.pure(captured.Owners.Filter((key, _) => Captured.Exists(role => role.Channel.Channel == key.Channel)))
               : RenderOwnerId.Capture(document, Captured)
           select new FrameSource(blended, guides, Window, Owners.Union(owners, static (_, earlier, added) => (earlier + added).Distinct().Strict()));

    private static Fin<Mask> Feathered(PixelExtent size, int feather) {
        Vector2 half = (new Vector2(size.Width, size.Height) - Vector2.One) / (2f * size.ShortSide);
        DistanceField inside = new DistanceField.Inverted(new DistanceField.Box(half, 0f));
        Matrix3x2 frame = DistanceField.Frame(size, size.Point(UnitPoint.Center.Vector), UnitsNet.Angle.Zero);
        Picture distance = new Picture.Generated(size, new ProceduralField.Focus(inside, frame, (float)feather / size.ShortSide, Power: 1, Cap: 1f));
        int steps = int.Clamp((size.ShortSide - 1) / 2, 1, feather);
        float[] weights = [.. Enumerable.Range(0, steps + 1).Select(inset => 0.5f * (1f - float.CosPi((float)inset / feather)))
            .SelectMany(static weight => Enumerable.Repeat(weight, 3))];
        return Lut1D.From(weights, Vector3.Zero, new Vector3((float)steps / feather)).Map(curve =>
            new Mask(MaskOperation.Multiply, MaskKey.Lightness(Gamut.StandardRgb),
                Some<Picture>(new Picture.Point(distance, new ColorTransform.ChannelCurve(curve))), Inverted: false));
    }

    private static IO<PixelFrame> Spliced(PixelFrame prior, PixelFrame patch, Rectangle area, Option<Mask> mask)
        => from tile in mask.Traverse(matte => {
            Picture incoming = Picture.Of(patch.As(prior.Content));
            Picture original = new Picture.Filtered(Picture.Of(prior), new ImageFilter.Crop(area));
            return MetalRenderer.Default.Bind(renderer => renderer.Rendered(BlendingMode.Normal.Mixed(original, incoming, 1f, [matte]).IfNone(incoming), patch.Size));
        }).As()
           select new PixelFrame(prior.Origin, prior.Size, prior.Extent, prior.Content, pixels => {
               prior.Block.CopyTo(pixels);
               tile.IfNone(patch).View.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels).AsSpan2D(prior.Size.Height, prior.Size.Width)
                   .Slice(area.Y, area.X, area.Height, area.Width));
           });

    // --- [ARCHIVES]

    public static IO<(StackRun Run, CameraView Camera, FrameSource Source, Option<DocumentStamp> Stamp)> Open(StackRun run, FilePath layers)
        => FrameArchive.Open(layers, archive => Capture(archive, archive.Working, Some(archive.Guides), Some(archive.Window)).Map(source => (run with {
            Camera = Some(archive.Camera),
            Working = archive.Working,
            Time = run.Time || archive.Time,
            PreviousCamera = run.PreviousCamera || archive.PreviousCamera,
        }, archive.Camera, source, archive.Stamp)), run.Camera, run.Document);
}
