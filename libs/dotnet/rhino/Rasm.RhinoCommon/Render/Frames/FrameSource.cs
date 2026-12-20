using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Imaging.Warping;
using Rasm.Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Skia.Editing.Values;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RenderOwnerId(RenderWindow.StandardChannels Channel, ushort Id, Seq<Guid> Owners) {
    internal static Option<ushort> Decoded(float id) => id is >= 0f and <= ushort.MaxValue && float.IsInteger(id) ? Some((ushort)id) : None;

    internal static IO<HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>>> Capture(Option<RhinoDoc> document, Seq<GuideRole> guides) {
        Seq<RenderWindow.StandardChannels> channels = guides.Filter(static role => role == GuideRole.ObjectId || role == GuideRole.MaterialId).Map(static role => role.Channel.Channel).Strict();
        return document.Filter(_ => !channels.IsEmpty).Match(Some: doc => IO.lift(() => {
            Seq<RhinoObject> objects = FrameLayers.Objects(doc);
            return toHashMap(channels.Bind(channel => FrameLayers.Owners(doc, objects, channel).Map(owner => (Key: (channel, owner.Id), Owner: owner.Owner.Id)))
                .GroupBy(static row => row.Key, static row => row.Owner)
                .Select(static matches => (matches.Key, toSeq(matches.Distinct()).Strict())));
        }).OnMainThread, None: static () => IO.pure(HashMap<(RenderWindow.StandardChannels, ushort), Seq<Guid>>()));
    }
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

    // --- [SAMPLES]

    internal static FrameSample Read(FrameSource source, System.Drawing.Point pixel, Option<UnitsNet.Length> distance) {
        Gamut working = source.Working;
        Vector4 light = source.Light.View.Span[pixel.Y, pixel.X];
        Vector3 color = light.W > 0f && source.Light.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Associated
            ? light.AsVector3() / light.W : light.AsVector3();
        float luminance = Vector3.Dot(working.Luminance, color);
        Seq<Guid> objects = Candidates(GuideRole.ObjectId);
        Seq<Guid> materials = Candidates(GuideRole.MaterialId);
        return new FrameSample(new Unicolour(working.Configuration, ColourSpace.RgbLinear, color.X, color.Y, color.Z, light.W),
            luminance > 0f ? float.Log2(luminance / Metering.MiddleGray) : float.NegativeInfinity,
            distance, objects.Count is 1 ? objects.Head : None, materials.Count is 1 ? materials.Head : None) {
            ObjectCandidates = objects, MaterialCandidates = materials,
        };

        Seq<Guid> Candidates(GuideRole role)
            => source.Planes.Find(role).Map(plane => plane.View.Span[pixel.Y, pixel.X].X)
                .Bind(RenderOwnerId.Decoded).Bind(id => source.Owners.Find((role.Channel.Channel, id))).IfNone([]);
    }

    // --- [PICKING]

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
                            Material = Material || (hit.GeometryComponentIndex.Bind(index => Optional(found.GetRenderMaterial(index))).ToSeq() + FrameLayers.Materials(found))
                                .Map(static paint => paint.Id).Find(id => SharedMaterialId && MaterialCandidates.Exists(candidate => candidate == id)),
                        }).IfNone(this)).OnMainThread,
            None: () => IO.pure(this));
}

public sealed record FrameMetadata(FileMetadata File, Option<CameraView> Camera, Option<Rectangle> Region, Option<Seq<GuideRole>> Guides) {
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
           from guides in Field<Seq<GuideRole>>(file, nameof(GuideRole))
           select new FrameMetadata(file, view, region, guides);

    private static Fin<Option<T>> Field<T>(FileMetadata file, string key)
        => file.Fields.Find(key).Traverse(static text => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Decode(new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(text)))).As();
}

public sealed class FrameSource : IRenderedFrame {

    // --- [PLANES]

    private FrameSource(PixelFrame light, Seq<(GuideRole Role, PixelFrame Frame)> guides, Rectangle window,
        HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners) {
        (Light, Guides, Window, Owners, Planes) = (light, guides, window, owners, toHashMap(guides));
        Seq<RenderOwnerId> unique = CapturedOwnerIds.Filter(static row => row.Owners.Count is 1).Strict();
        RenderIds = toHashMap(unique.Map(static row => (row.Owners[0], row.Id)));
        Identifiable = toHashSet(unique.Map(static row => row.Channel));
    }

    public PixelFrame Light { get; }
    public Rectangle Window { get; }
    public HashMap<GuideRole, PixelFrame> Planes { get; }
    public Seq<GuideRole> Roles => Guides.Map(static guide => guide.Role);
    public Gamut Working => Light.Content.Encoding.Map(static encoding => encoding.Gamut).IfNone(Gamut.StandardRgb);
    public Seq<RenderOwnerId> CapturedOwnerIds => toSeq(Owners.AsIterable()).Map(static row => new RenderOwnerId(row.Key.Channel, row.Key.Id, row.Value));
    public Seq<RenderChannel> Channels => ChannelsFor(Roles);
    public static Seq<RenderChannel> ChannelsFor(Seq<GuideRole> roles) => RenderChannel.Rgba.Cons(roles.Map<RenderChannel>(static role => role.Channel));
    internal Seq<(GuideRole Role, PixelFrame Frame)> Guides { get; }
    internal HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> Owners { get; }
    internal HashMap<Guid, ushort> RenderIds { get; }
    internal HashSet<RenderWindow.StandardChannels> Identifiable { get; }
    internal UInt128 Digest => TexturePool.Digest(Light);

    IO<Size> IRenderedFrame.Size => IO.pure(Light.Window.Size);
    IO<FrameChannels> IRenderedFrame.Channels => IO.pure(Available);

    public FrameChannels Available => FrameChannels.Of(Channels.Map(static channel => channel.Id).Strict(), Some(RenderChannel.Rgba.Id));

    public FramePixels Pixels(PixelExtent target) => new(target) { Frame = Light, Guides = Planes };

    public static Fin<FrameSource> Of(PixelFrame light, Seq<(GuideRole Role, PixelFrame Frame)> guides = default, Option<Rectangle> window = default,
        HashMap<(RenderWindow.StandardChannels Channel, ushort Id), Seq<Guid>> owners = default)
        => from distinct in Conversions.Unique(guides, static guide => guide.Role)
           let region = window.IfNone(() => new Rectangle(System.Drawing.Point.Empty, light.Window.Size))
           from valid in Fault.Unless(RenderRegion.Fits(region, light.Window.Size)
               && distinct.ForAll(guide => guide.Frame.Window == light.Window && guide.Frame.Extent == light.Extent),
               RhinoReason.Mismatched, (region, light.Window, light.Extent))
           select new FrameSource(light, distinct, region, owners);

    public static IO<FrameSource> Capture(IRenderedFrame frame, Gamut working, Option<Seq<GuideRole>> requested = default,
        Option<Rectangle> window = default, Option<RhinoDoc> document = default)
        => IO.lift(() => frame.Source).Bind(held => {
            Seq<GuideRole> roles = requested.IfNone(static () => toSeq(GuideRole.Items)).Distinct().Strict();
            return held is FrameSource captured ? IO.lift(captured.Selected(roles, window)) :
                from pixels in Read(held, FrameLayers.Light(working), roles)
                from owners in RenderOwnerId.Capture(document, pixels.Guides.Map(static guide => guide.Role))
                from opened in IO.lift(Of(pixels.Light, pixels.Guides, window, owners))
                select opened;
        });

    private static IO<(PixelFrame Light, Seq<(GuideRole Role, PixelFrame Frame)> Guides)> Read(IRenderedFrame frame, PixelContent content, Seq<GuideRole> roles,
        Option<Rectangle> region = default)
        => frame is RenderFrame live ? live.Capture(content, roles, region) :
           from size in frame.Size
           from area in IO.lift(RenderRegion.Within(size, region))
           from extent in IO.lift(PixelExtent.Validated(area.Width, area.Height))
           from channels in frame.Channels
           from light in FrameLayers.ReadPlane(frame, RenderChannel.Rgba, content, extent, extent, area)
           from guides in roles.Filter(role => channels.Holds(role.Channel)).MapM(role =>
               FrameLayers.ReadPlane(frame, role.Channel, new PixelContent.Values(), extent, extent, area).Map(guide => (role, guide)))
           select (light, guides);

    private Fin<FrameSource> Selected(Seq<GuideRole> roles, Option<Rectangle> window) {
        Seq<(GuideRole Role, PixelFrame Frame)> guides = roles.Choose(role => Planes.Find(role).Map(frame => (role, frame))).Strict();
        return guides == Guides && window.ForAll(area => area == Window) ? this :
            Of(Light, guides, window || Some(Window), Owners.Filter((key, _) => roles.Exists(role => role.Channel.Channel == key.Channel)));
    }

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
        => Planes.Find(GuideRole.Depth).Map(frame => frame.View.Span[pixel.Y, pixel.X].X).Filter(distance => IsDepth(distance, far));

    internal static bool IsDepth(float distance, double far) => distance is > 0f and < 1e9f && distance <= far;

    // --- [SIZING]

    public Fin<PixelExtent> Fitted(int longSide)
        => PixelExtent.Validated(int.Min(longSide, Light.Size.Width), int.Min(longSide, Light.Size.Height)).Map(Light.Size.Fitted);

    public IO<FrameSource> Resized(PixelExtent size)
        => size == Light.Size ? IO.pure(this) :
           from light in Scaled(Light, size, Sampling.Lanczos)
           from guides in Guides.MapM(guide => Scaled(guide.Frame, size, StackRun.Sampled(guide.Role)).Map(frame => (guide.Role, frame)))
           let extent = Light.Size
           select new FrameSource(light, guides, Rectangle.FromLTRB(
               (int)((long)Window.Left * size.Width / extent.Width), (int)((long)Window.Top * size.Height / extent.Height),
               (int)(((long)Window.Right * size.Width + extent.Width - 1) / extent.Width), (int)(((long)Window.Bottom * size.Height + extent.Height - 1) / extent.Height)), Owners);

    internal static IO<PixelFrame> Scaled(PixelFrame frame, PixelExtent size, Sampling sampling)
        => frame.Size == size ? IO.pure(frame) : PassEncoder.Rendered(StackRun.Scaled(PixelPass.Of(frame), frame.Size, size, sampling), size)
            .Map(rendered => rendered.As(rendered.Content.Encoded(frame.Content.Encoding)));

    // --- [PATCHES]

    public IO<FrameSource> Patched(IRenderedFrame patch, Rectangle region, int feather = 0, Option<RhinoDoc> document = default, Option<CameraView> camera = default)
        => from valid in IO.lift(Fault.Unless(feather >= 0 && RenderRegion.Fits(region, Light.Window.Size), RhinoReason.OutOfRange, (region, Light.Size, feather)))
           from held in IO.lift(() => patch.Source)
           from size in held.Size
           from aligned in IO.lift(Fault.Unless(size == region.Size || size == Light.Window.Size, RhinoReason.Mismatched, (size, region)))
           from view in IO.lift(camera.Traverse(target => size == region.Size ? target.Cropped(region) : target).As())
           from registered in IO.lift(Fault.Unless((held is not FrameSource source || source.Working == Working)
               && patch.View.ForAll(actual => view.ForAll(target => actual.SameFraming(target.In(actual.Unit)))),
               RhinoReason.Mismatched, (view, region)))
           from pixels in Read(held, Light.Content, Roles, Conversions.Present(size != region.Size, region))
           let missing = Roles.Filter(role => !pixels.Guides.Exists(guide => guide.Role == role))
           from complete in IO.lift(Fault.Unless(missing.IsEmpty && pixels.Light.Window.Size == region.Size,
               missing.IsEmpty ? RhinoReason.Mismatched : RhinoReason.Missing, (region, pixels.Light.Window, missing)))
           from mask in IO.lift(Conversions.Present(feather > 0, feather).Traverse(width => Feathered(pixels.Light.Size, width)).As())
           from blended in Spliced(Light, pixels.Light, region, mask)
           from guides in pixels.Guides.MapM(guide => Spliced(Planes[guide.Role], guide.Frame, region, guide.Role == GuideRole.Albedo ? mask : None)
               .Map(frame => (guide.Role, frame)))
           from owners in held is FrameSource captured
               ? IO.pure(captured.Owners.Filter((key, _) => Roles.Exists(role => role.Channel.Channel == key.Channel)))
               : RenderOwnerId.Capture(document, Roles)
           select new FrameSource(blended, guides, Window, Owners.Union(owners, static (_, earlier, added) => (earlier + added).Distinct().Strict()));

    private static Fin<Mask> Feathered(PixelExtent size, int feather) {
        Vector2 half = (new Vector2(size.Width, size.Height) - Vector2.One) / (2f * size.ShortSide);
        DistanceField inside = new DistanceField.Inverted(new DistanceField.Box(half, 0f));
        Matrix3x2 frame = DistanceField.Frame(size, size.Point(UnitPoint.Center.Vector), UnitsNet.Angle.Zero);
        PixelPass distance = new PixelPass.Generated(size, new ProceduralField.Focus(inside, frame, (float)feather / size.ShortSide, Power: 1, Cap: 1f));
        int steps = int.Clamp((size.ShortSide - 1) / 2, 1, feather);
        float[] weights = [.. Enumerable.Range(0, steps + 1).Select(inset => 0.5f * (1f - float.CosPi((float)inset / feather)))
            .SelectMany(static weight => Enumerable.Repeat(weight, 3))];
        return Lut1D.From(weights, Vector3.Zero, new Vector3((float)steps / feather)).Map(curve =>
            new Mask(MaskOperation.Multiply, new MaskKey.Lightness(Gamut.StandardRgb),
                Some<PixelPass>(new PixelPass.Point(distance, new ColorTransform.ChannelCurve(curve))), Inverted: false));
    }

    private static IO<PixelFrame> Spliced(PixelFrame prior, PixelFrame patch, Rectangle area, Option<Mask> mask)
        => from tile in mask.Traverse(matte => {
            PixelPass incoming = PixelPass.Of(patch.As(prior.Content));
            PixelPass original = new PixelPass.Filtered(PixelPass.Of(prior), new ImageFilter.Crop(area));
            return PassEncoder.Rendered(BlendingMode.Normal.Mixed(original, incoming, 1f, [matte]).IfNone(incoming), patch.Size);
        }).As()
           select new PixelFrame(prior.Origin, prior.Size, prior.Extent, prior.Content, pixels => {
               prior.Block.CopyTo(pixels);
               tile.IfNone(patch).View.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels).AsSpan2D(prior.Size.Height, prior.Size.Width)
                   .Slice(area.Y, area.X, area.Height, area.Width));
           });

    // --- [ARCHIVES]

    public static IO<(StackRun Run, CameraView Camera, FrameSource Source, Option<DocumentStamp> Stamp)> Open(StackRun run, FilePath layers)
        => from metadata in FrameMetadata.Read(layers, run.Camera)
           from camera in IO.lift(metadata.Camera.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(CameraView)))))
           from roles in IO.lift(metadata.Guides.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(GuideRole)))))
           from window in IO.lift(metadata.Region.ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(RenderSession.DataWindow)))))
           from stamp in IO.lift(metadata.Stamp)
           from previous in IO.lift(metadata.PreviousCamera)
           from time in IO.lift(metadata.Time)
           from owners in IO.lift(metadata.OwnerIds)
           from light in Imaging.Files.ImageFile.Read(layers, Some(RenderChannel.Rgba.Channel.ToString()))
           from working in IO.lift(light.Content.Encoding.Map(static encoding => encoding.Gamut).ToFin(Fault.Of(RhinoReason.Missing, (layers, nameof(StackRun.Working)))))
           from guides in roles.MapM(role => Imaging.Files.ImageFile.Read(layers, Some(role.Channel.Channel.ToString())).Map(frame => (role, frame)))
           from ids in owners.Match(Some: static rows => IO.pure(toHashMap(rows.Map(static row => ((row.Channel, row.Id), row.Owners)))),
               None: () => RenderOwnerId.Capture(run.Document, roles))
           from source in IO.lift(Of(light, guides, window, ids))
           select (run with { Camera = Some(camera), Working = working, Time = run.Time || time, PreviousCamera = run.PreviousCamera || previous }, camera, source, stamp);

    public IO<Unit> Keep(TimeProvider clock, FilePath layers, StackRun run, CameraView camera, Option<DocumentStamp> stamp = default)
        => from software in IO.lift(static () => Session.PlugIn.Map(static plugIn => plugIn.Name))
           from density in run.Document.Map(static doc => RenderSettingsSource.Read(doc, static settings => IO.lift(() => settings.ImageDpi)))
               .IfNone(static () => use(static () => new RenderSettings()).Map(static settings => settings.ImageDpi).Bracket())
           from fields in IO.lift(Seq(
               Encoded(nameof(CameraView), Some(camera with { Pixels = Light.Window.Size })), Encoded(nameof(GuideRole), Some(Roles)),
               Encoded(nameof(RenderSession.DataWindow), Some(Window)), Encoded(nameof(FrameSource.CapturedOwnerIds), Some(CapturedOwnerIds.Strict())),
               Encoded(nameof(DocumentStamp), stamp), Encoded(nameof(StackRun.PreviousCamera), run.PreviousCamera), Encoded(nameof(StackRun.Time), run.Time))
               .Traverse(identity).As().Map(static entries => toMap(entries.Somes())))
           let metadata = new FileMetadata(software, clock.GetUtcNow(), density, fields)
           let color = new ExrLayer<PixelFrame>(RenderChannel.Rgba.Channel.ToString(), Light, ExrChannels.Rgba)
           let planes = Guides.Map(static guide => new ExrLayer<PixelFrame>(guide.Role.Channel.Channel.ToString(), guide.Frame, ChannelNaming.Layout(guide.Role)))
           let file = new Imaging.Files.ImageFile.Exr(color.Cons(planes), OutputDepth.Float32, ExrCompression.Zip, Multipart: !planes.IsEmpty)
           from written in FilePublication.Write(layers, stream => file.Write(metadata, stream))
           select unit;

    private static Fin<Option<(string, string)>> Encoded<T>(string name, Option<T> value)
        => value.Traverse(held => new StoreCodec<T>.Json(DictionaryCodec.Info<T>()).Encode(held).Map(encoded => (name, Encoding.UTF8.GetString(encoded.Bytes.Span)))).As();

}
