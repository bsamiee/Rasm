using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Darkroom.Grading;
using Darkroom.Queue.Frames;
using Darkroom.Queue.Planning;
using Darkroom.Styles;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI.Panes;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rhino.Display;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class RenderPicture {
    internal const int ProxySide = 480;
    private static readonly PixelExtent s_proxy = PixelExtent.Validated(ProxySide, ProxySide).ThrowIfFail();

    private const int LoupeSide = 21;
    private const float ReachQuantile = 0.96f;

    private static readonly UnitRect s_whole = new(UnitPoint.Start, UnitPoint.BottomTrailing);
    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private static readonly Unicolour s_white = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private static readonly Unicolour s_burn = new(ColourSpace.Rgb, 1d, 0.384d, 0.259d);
    private static readonly DifferenceAlpha s_filmAlpha = new(58f / byte.MaxValue, 248f / byte.MaxValue, 1.7f);

    // --- [IMAGES]

    public static Func<Size, IO<CameraFrame>> Shown(PictureCache cache, Workspace workspace, GradedFrame frame, PictureKind kind)
        => size => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                   from texture in Render(cache, workspace, frame, kind, extent)
                   select new CameraFrame(texture) { Tones = kind is PictureKind.Channel ? None : workspace.Picture.Tones, ColorSpace = Some(s_srgb) };

    private static IO<TextureLease> Render(PictureCache cache, Workspace workspace, GradedFrame frame, PictureKind kind, PixelExtent extent,
        Option<Rectangle> crop = default)
        => kind switch {
            PictureKind.Graded graded => Displayed(frame, graded.Stack, extent, crop),
            PictureKind.Plain => Displayed(frame, EffectChain.Empty, extent, crop),
            PictureKind.Stops stops => IO.lift(AvailableGrade(frame, stops.Stack)).Bind(grade =>
                frame.Run(graph => Contours(graph, stops), grade, extent, crop: crop)).Map(static ran => ran.Picture),
            PictureKind.Keyed keyed => IO.lift(AvailableGrade(frame, keyed.Stack)).Bind(grade => frame.Run(grade, extent, keyed.Key, keyed.Against switch {
                CompareSide.Plain => Some<FramePicture>(EffectChain.Empty),
                CompareSide.Look look => Some<FramePicture>(ComparisonGrade(workspace, look.Id)),
                CompareSide.Prior => workspace.Picture.RegisteredPrevious.Map<FramePicture>(static prior => prior),
                CompareSide.Channel channel => Some<FramePicture>(channel.Source),
                CompareSide.Model => None,
            }, crop: crop, output: Some(ColorEncoding.Srgb))).Map(static ran => ran.Picture),
            PictureKind.Isolated isolated => IO.lift(AvailableGrade(frame, isolated.Stack)).Bind(grade =>
                frame.Run(graph => Isolated(graph, isolated), grade, extent, crop: crop, needs: isolated.Mask.Needs)).Map(static ran => ran.Picture),
            PictureKind.Film film => Differenced(cache, workspace.Picture, frame, film, extent,
                static (texture, _) => IO.lift(() => texture.Retain().ToFin(Errors.Cancelled)), crop.Map(area => Normalized(frame.Extent, area))),
            PictureKind.Channel channel => frame.Shown(channel.Source, extent, output: Some(ColorEncoding.Srgb), crop: crop),
            PictureKind.ModelCapture model => Model(cache, workspace, workspace.Picture.SourceId, model, extent),
        };

    internal static Func<Size, IO<CameraFrame>> Compared(PictureCache cache, Workspace workspace, GradedFrame frame, CompareSide side)
        => side switch {
            CompareSide.Plain => Shown(cache, workspace, frame, new PictureKind.Plain()),
            CompareSide.Look look => Shown(cache, workspace, frame, new PictureKind.Graded(ComparisonGrade(workspace, look.Id))),
            CompareSide.Prior => workspace.Picture.RegisteredPrevious.Match(
                Some: prior => Shown(cache, workspace, prior, new PictureKind.Plain()),
                None: () => _ => IO.fail<CameraFrame>(Fault.Of(FinishingReason.Missing, nameof(PictureReading.RegisteredPrevious)))),
            CompareSide.Channel channel => Shown(cache, workspace, frame, new PictureKind.Channel(channel.Source)),
            CompareSide.Model model => size => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(bound =>
                Captured(workspace, new ViewportCapture(new ViewportTarget.Id(model.Viewport), frame.Camera, model.Mode), frame.Extent.Fitted(bound))),
        };

    internal static EffectChain ComparisonGrade(Workspace workspace, Guid look)
        => workspace.Looks.Resolve(Some(look), workspace.Stack).IfFail(EffectChain.Empty);

    internal static IO<CameraFrame> Slice(Workspace workspace, GradedFrame frame, EffectChain stack, ComparisonPage page, Size size)
        => from bound in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let extent = frame.Extent.Fitted(bound)
           let key = new PictureKey(workspace.Picture.SourceId, workspace.Picture.Revision, new PictureKind.Graded(stack), s_whole, extent) { Comparison = Some(page) }
           from texture in PictureCache.Of(workspace.Document).GetOrRender(key, () => Displayed(frame, stack, extent))
           select new CameraFrame(texture) { Tones = workspace.Picture.Tones, ColorSpace = Some(s_srgb) };

    private static IO<TextureLease> Displayed(GradedFrame frame, EffectChain stack, PixelExtent extent, Option<Rectangle> crop = default)
        => IO.lift(AvailableGrade(frame, stack)).Bind(grade => frame.Run(grade, extent, crop: crop,
            output: Some(ColorEncoding.Srgb))).Map(static ran => ran.Picture);

    internal static IO<CameraFrame> Styled(Workspace workspace, CameraView camera, ViewportComparison comparison, ViewportStyleChoice choice, Size size)
        => IO.lift((PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height), PixelExtent.Validated(size.Width, size.Height))
                .Apply(static (source, bound) => source.Fitted(bound)).As())
            .Bind(extent => Captured(workspace, new ViewportCapture(comparison.Target, camera, choice.Id), extent,
                choice.Style.Map(style => (comparison.Owner, style.Mode)), comparison.Comparison, comparison.Appearance(choice)));

    private static IO<CameraFrame> Captured(Workspace workspace, ViewportCapture request, PixelExtent extent,
        Option<(Guid Owner, DisplayModeDefinition Style)> draft = default, Option<ComparisonPage> page = default, Option<StyleRevision> appearance = default)
        => from scene in workspace.Picture.SceneStamp.Match(Some: IO.pure, None: () => DocumentEvents.Stamp(workspace.Document))
           let capture = request with { Camera = request.Camera with { Pixels = new Size(extent.Width, extent.Height) } }
           from texture in PictureCache.Of(workspace.Document).GetOrCapture(new ViewportStyleKey(capture, scene, page, appearance), () =>
               from registration in CaptureRegistration.Open(workspace.Document, capture.Target, capture.Camera)
               let registered = new ViewportCapture(registration, capture.Mode)
               from renderer in MetalRenderer.Default
               from pixels in draft.Match(
                   Some: held => registered.Read(workspace.Document, held.Owner, held.Style, view => view.Upload(renderer.Textures)),
                   None: () => registered.Read(workspace.Document, view => view.Upload(renderer.Textures)))
               from uploaded in IO.lift(pixels)
               select uploaded)
           select new CameraFrame(texture) { ColorSpace = Some(s_srgb) };

    public static IO<(Rasm.Skia.Media.ImageSource Image, MeasuredValue.Reach Reach)> Film(PictureCache cache,
        Workspace workspace, Effect effect, DifferenceGain gain, bool lightTheme, SKSizeI size)
        => from frame in IO.lift(workspace.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(workspace.Stack.Applied(new EffectEdit.Replace(effect)))
           from film in Differenced(cache, workspace.Picture, frame, new PictureKind.Film(chain, effect.Id, gain, lightTheme), extent,
               static (texture, reach) => IO.lift(() => MetalImages.Backed(texture, s_srgb).Map(image => (image, reach))))
           select film;

    public static IO<Rasm.Skia.Media.ImageSource> Patch(PictureCache cache, Workspace workspace, Fin<EffectChain> stack, EffectScale scale, UnitPoint spot, SKSizeI size)
        => Printed(cache, workspace.Picture, stack, size, scale, frame => Some(PatchArea(frame.Extent, scale, spot, size)));

    internal static IO<Rasm.Skia.Media.ImageSource> Proof(PictureCache cache, Workspace workspace, Fin<EffectChain> stack, Effect effect, SKSizeI size,
        Option<PixelExtent> analysis = default)
        => from frame in IO.lift(workspace.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from chain in IO.lift(stack)
           from available in IO.lift(AvailableGrade(frame, chain))
           from place in effect.Kind.Scale == EffectScale.Broad && available.Find(effect.Id).Exists(static ready => ready.Runs)
               ? Differenced(cache, workspace.Picture, frame, new PictureKind.Film(chain, effect.Id, Wording.FilmGain(hovered: false), LightTheme: false) {
                   Analysis = analysis,
               }, frame.Extent.Fitted(s_proxy),
                   (_, reach) => IO.pure(reach.Peak > 0f ? reach.Place : workspace.View.Spot))
               : IO.pure(workspace.View.Spot)
           from picture in Patch(cache, workspace, chain, effect.Kind.Scale, place, size)
           select picture;

    public static IO<Rasm.Skia.Media.ImageSource> GalleryTile(PictureCache cache, Workspace workspace,
        Fin<(EffectEdit.Insert Edit, EffectChain Stack)> candidate, SKSizeI size)
        => IO.lift(candidate).Bind(trial => Proof(cache, workspace, trial.Stack, trial.Edit.Effect, size, PixelExtent.Validated(size.Width, size.Height).ToOption()));

    public static IO<Rasm.Skia.Media.ImageSource> Frame(PictureCache cache, Workspace workspace, Fin<EffectChain> stack, Option<UnitRect> crop, SKSizeI size)
        => Printed(cache, workspace.Picture, stack, size, EffectScale.Broad, _ => crop);

    internal static ItemPicture.Live Thumbnail(Workspace workspace, Fin<EffectChain> stack, Option<UnitRect> crop = default, Option<SKSizeI> pixels = default,
        EffectScale? scale = null)
        => new((workspace.Picture.Frame, workspace.Picture.Revision, stack, crop, pixels, scale),
            size => Printed(PictureCache.Of(workspace.Document), workspace.Picture, stack, pixels.IfNone(size), scale ?? EffectScale.Broad, _ => crop));

    private static IO<Rasm.Skia.Media.ImageSource> Printed(PictureCache cache, PictureReading picture, Fin<EffectChain> stack, SKSizeI size,
        EffectScale scale, Func<GradedFrame, Option<UnitRect>> selectCrop)
        => from frame in IO.lift(picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(stack)
           let crop = selectCrop(frame)
           let key = new PictureKey(picture.SourceId, picture.Revision, new PictureKind.Graded(chain), crop.IfNone(s_whole), extent) { Scale = scale }
           from image in Backed(cache.GetOrRender(key, () => scale == EffectScale.Fine ? Native(frame, chain, crop.IfNone(s_whole), extent) : Proxy(frame, chain, crop, extent)))
           select image;

    internal static IO<Rasm.Skia.Media.ImageSource> Channel(GradedFrame frame, RenderChannel channel, SKSizeI size)
        => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(extent => Backed(frame.Shown(channel, extent, output: Some(ColorEncoding.Srgb))));

    public static IO<Rasm.Skia.Media.ImageSource> Entry(PictureCache cache, Workspace workspace, QueuedRender entry, Option<EffectChain> overrideStack, SKSizeI size,
        bool allowKept = true, Option<KeptGeneration> print = default)
        => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let moment = workspace.View.Entry.Filter(id => id == entry.Id).Map(_ => workspace.View.Moment).IfNone(0)
           from saved in allowKept ? print.Map(static kept => IO.pure(Some(kept))).IfNone(() => KeptFrames.At(entry.Id, moment))
               : IO.pure(Option<KeptGeneration>.None)
           from picture in saved.Match(
               Some: kept => overrideStack.Match(
                       Some: IO.pure,
                       None: () => IO.lift(entry.Stack(workspace.Looks, workspace.Stack)))
                   .Bind(chain => Backed(cache.GetOrRender(new PictureKey(entry.Id, kept.Generation, new PictureKind.Graded(chain), s_whole, extent) {
                       Moment = moment, Kept = Some(kept),
                   }, () => cache.Kept(workspace.Document, kept, KeptSize.Picture, proxy => Proxy(proxy, chain, None, extent))))),
               None: () => entry.Camera(workspace.Document, moment)
                   .Bind(camera => Backed(Model(cache, workspace, entry.Id, new PictureKind.ModelCapture(camera, DisplayModeDescription.WireframeId), extent))))
           select picture;

    public static IO<Rasm.Skia.Media.ImageSource> Loupe(Workspace workspace, GradedFrame frame, PictureKind kind, UnitPoint center)
        => from extent in IO.lift(PixelExtent.Validated(LoupeSide, LoupeSide))
           let area = Pixels(frame.Extent, Window(frame.Extent, center, LoupeSide, LoupeSide))
           from image in Backed(Render(PictureCache.Of(workspace.Document), workspace, frame, kind, extent, Some(area)))
           select image;

    // --- [RENDERING]

    private static IO<T> Differenced<T>(PictureCache cache, PictureReading picture, GradedFrame frame, PictureKind.Film film, PixelExtent extent,
        Func<TextureLease, MeasuredValue.Reach, IO<T>> read, Option<UnitRect> crop = default) {
        PictureKey key = new(picture.SourceId, picture.Revision, film, crop.IfNone(s_whole), extent);
        return cache.Film(key, () => IO.lift(AvailableGrade(frame, film.Stack))
                .Bind(grade => frame.Proxy(ProxySide, proxy => proxy.Run(graph => Difference(graph, film, proxy.Extent), grade, extent,
                    crop: (crop || (extent == proxy.Extent ? None : Some(s_whole))).Map(area => Pixels(proxy.Extent, area)))))
                .Bind(ran => Scopes.Transfer(IO.pure(ran.Picture), lease =>
                    IO.lift(ran.Measured.Find(ran.Value).Bind(static value => value is MeasuredValue.Reach reach ? Some(reach) : None)
                        .ToFin(Fault.Of(RhinoReason.Missing, ran.Value.Measurement)).Map(reach => (lease, reach))))), read);
    }

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, PixelPass.Measured Value)> Difference(EffectGraph graph, PictureKind.Film film, PixelExtent extent)
        => graph.Without(film.Effect).Map(bypassed => {
            PixelPass after = Display(graph);
            PixelPass before = ReferenceEquals(graph.Root, bypassed.Root) && graph.Context.Encoding == bypassed.Context.Encoding ? after : Display(bypassed);
            DifferenceGain gain = film.Gain switch {
                DifferenceGain.Fixed fixedGain => fixedGain,
                DifferenceGain.Scaled scaled => scaled with { Analysis = Some(extent.Fitted((film.Analysis || scaled.Analysis).IfNone(extent))) },
            };
            Measurement.Reach reach = gain switch {
                DifferenceGain.Fixed => new(before, ReachQuantile, Analysis: Some(extent.Fitted(film.Analysis.IfNone(extent)))),
                DifferenceGain.Scaled scaled => new(before, scaled.Quantile, scaled.Window, scaled.Analysis, scaled.Interior),
            };
            PixelPass.Measured measured = new(after, reach);
            return ((PixelPass)new PixelPass.Positional(after, new PositionalOperation.Difference(before, gain,
                (film.LightTheme ? 150f : 112f) / byte.MaxValue, Some(s_filmAlpha))), Seq(measured), measured);

            static PixelPass Display(EffectGraph picture) => new PixelPass.Retained(picture.Root.Converted(picture.Context.Encoding, ColorEncoding.Srgb));
        });

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, Unit Value)> Contours(EffectGraph graph, PictureKind.Stops stops) {
        EffectContext context = graph.Context.Shown(DisplayDevice.Srgb);
        (PixelPass light, EffectContext scene) = graph.LightStep;
        PixelPass basePicture = graph.Root.Converted(graph.Context.Encoding, context.Encoding);
        return (new PixelPass.Positional(basePicture, new PositionalOperation.Contours(light.Converted(scene.Encoding, new ColorEncoding(context.Working, new Transfer.Linear())),
            context.Working, context.Encoded(stops.Above), context.Encoded(s_white), context.Encoded(s_burn), stops.Step,
            Saturation: 0.35f, Dim: 0.82f, LineWidth: 0.62f, ZeroWidth: 1.05f, LineOpacity: 0.86f, HatchPitch: 9f, BurnOpacity: 0.55f,
            BurnStops: Some(stops.BurnStops)) {
            Hatch = HatchGeometry.Default with { Normal = UnitsNet.Angle.FromDegrees(-45d), Duty = Fraction.Clamped(0.29f), FilterWidth = 1f },
        }), Seq<PixelPass.Measured>(), unit);
    }

    private static Fin<(PixelPass Output, Seq<PixelPass.Measured> Readings, Unit Value)> Isolated(EffectGraph graph, PictureKind.Isolated isolated) {
        PixelPass original = graph.Steps.Head.Map(static step => step.Input).IfNone(graph.Root);
        Option<EffectStep> previous = isolated.Effect.Bind(id => {
            HashSet<Guid> earlier = toHashSet(isolated.Stack.Effects.TakeWhile(effect => effect.Id != id).Map(static effect => effect.Id));
            return graph.Steps.TakeWhile(step => earlier.Contains(step.Effect.Id)).Last;
        });
        return isolated.Mask.Plane(previous.Map(static step => step.Mixed).IfNone(original), previous.Map(static step => step.Context).IfNone(graph.Start))
            .Map(mask => (mask.Fold(graph.Root, (root, plane) => new PixelPass.Positional(root, new PositionalOperation.Isolation(
                plane, graph.Context.Working, graph.Context.Encoded(isolated.Outline), isolated.DimOutside ? 0.45f : 1f,
                isolated.DimOutside ? 0.48f : 1f, LineWidth: 1.1f, OutlineOpacity: 0.95f, isolated.Hatch)))
                .Converted(graph.Context.Encoding, ColorEncoding.Srgb), Seq<PixelPass.Measured>(), unit));
    }

    internal static Fin<EffectChain> AvailableGrade(GradedFrame frame, EffectChain stack) {
        HashSet<RenderChannel> channels = toHashSet(frame.Channels);
        Seq<EffectEdit> unsupported = stack.Effects.Filter(effect => effect.Runs && effect.Needs.Guides.Exists(guide => !channels.Contains(guide.Channel)))
            .Map<EffectEdit>(static effect => new EffectEdit.Replace(effect with { On = false })).Strict();
        return unsupported.IsEmpty ? stack : stack.Applied(unsupported);
    }

    private static IO<TextureLease> Proxy(GradedFrame frame, EffectChain chain, Option<UnitRect> crop, PixelExtent extent)
        => IO.lift(AvailableGrade(frame, chain)).Bind(grade => frame.Proxy(ProxySide, proxy =>
            proxy.Run(grade, extent, crop: crop.Map(area => Pixels(proxy.Extent, area)), output: Some(ColorEncoding.Srgb))
                .Map(static ran => ran.Picture)));

    private static IO<TextureLease> Native(GradedFrame frame, EffectChain chain, UnitRect crop, PixelExtent extent) {
        Rectangle area = Pixels(frame.Extent, crop);
        int pad = int.Max(extent.Width, extent.Height) / 2;
        Rectangle padded = Rectangle.Intersect(new Rectangle(0, 0, frame.Extent.Width, frame.Extent.Height), Rectangle.Inflate(area, pad, pad));
        Rectangle inner = new(area.X - padded.X, area.Y - padded.Y, area.Width, area.Height);
        return IO.lift(AvailableGrade(frame, chain)).Bind(grade => frame.Run<Unit>(static graph =>
                (graph.Root.Converted(graph.Context.Encoding, ColorEncoding.Srgb), Seq<PixelPass.Measured>(), unit),
                grade, extent, crop: Some(inner), window: Some(padded)))
            .Map(static ran => ran.Picture);
    }

    private static IO<TextureLease> Model(PictureCache cache, Workspace workspace, Guid source, PictureKind.ModelCapture model, PixelExtent extent)
        => workspace.Picture.SceneStamp.Match(Some: IO.pure, None: () => DocumentEvents.Stamp(workspace.Document))
            .Bind(stamp => cache.GetOrRender(new PictureKey(source, workspace.Picture.Revision, model, s_whole, extent) { Scene = stamp }, () =>
                from sized in IO.lift(model.Camera.Sized(new Size(extent.Width, extent.Height)))
                from renderer in MetalRenderer.Default
                from texture in FrameOverlay.Upload(workspace.Document, sized, model.Mode,
                    OverlayFeatures.Edges | OverlayFeatures.Isocurves | OverlayFeatures.Curves | OverlayFeatures.SectionBoundary, renderer.Textures)
                select texture));

    private static IO<Rasm.Skia.Media.ImageSource> Backed(IO<TextureLease> texture) => use(texture).Bind(lease => IO.lift(() => MetalImages.Backed(lease, s_srgb))).Bracket();

    // --- [CROPS]

    internal static Factor Aspect(PixelExtent extent) => Factor.Clamped((float)extent.Width / extent.Height);

    internal static UnitRect PatchArea(PixelExtent extent, EffectScale scale, UnitPoint spot, SKSizeI size) {
        float width = scale == EffectScale.Fine ? 22f : 72f;
        PixelExtent source = scale == EffectScale.Fine ? extent : extent.Fitted(s_proxy);
        return Window(source, spot, width, width * size.Height / size.Width);
    }

    internal static UnitRect StrengthArea(PixelExtent extent, EffectScale scale, UnitPoint spot, SKSizeI size) {
        PixelExtent source = scale == EffectScale.Fine ? extent : extent.Fitted(s_proxy);
        float width = source.Width * 0.62f;
        return Window(source, spot, width, width * size.Height / size.Width);
    }

    private static UnitRect Window(PixelExtent extent, UnitPoint center, float width, float height) {
        float fit = float.Min(1f, float.Min(extent.Width / width, extent.Height / height));
        int across = int.Clamp((int)float.Round(width * fit, MidpointRounding.AwayFromZero), 1, extent.Width);
        int down = int.Clamp((int)float.Round(height * fit, MidpointRounding.AwayFromZero), 1, extent.Height);
        int left = int.Clamp((int)((float)center.X * extent.Width) - across / 2, 0, extent.Width - across);
        int top = int.Clamp((int)((float)center.Y * extent.Height) - down / 2, 0, extent.Height - down);
        Vector2 whole = new(extent.Width, extent.Height);
        return new(UnitPoint.Clamped(new Vector2(left, top) / whole), UnitPoint.Clamped(new Vector2(left + across, top + down) / whole));
    }

    private static UnitRect Normalized(PixelExtent extent, Rectangle area) {
        Vector2 whole = new(extent.Width, extent.Height);
        return new(UnitPoint.Clamped(new Vector2(area.Left, area.Top) / whole), UnitPoint.Clamped(new Vector2(area.Right, area.Bottom) / whole));
    }

    private static Rectangle Pixels(PixelExtent extent, UnitRect area) {
        int left = int.Clamp((int)float.Round(extent.Width * (float)area.Low.X, MidpointRounding.AwayFromZero), 0, extent.Width - 1);
        int top = int.Clamp((int)float.Round(extent.Height * (float)area.Low.Y, MidpointRounding.AwayFromZero), 0, extent.Height - 1);
        return Rectangle.FromLTRB(left, top,
            int.Clamp((int)float.Round(extent.Width * (float)area.High.X, MidpointRounding.AwayFromZero), left + 1, extent.Width),
            int.Clamp((int)float.Round(extent.Height * (float)area.High.Y, MidpointRounding.AwayFromZero), top + 1, extent.Height));
    }
}
