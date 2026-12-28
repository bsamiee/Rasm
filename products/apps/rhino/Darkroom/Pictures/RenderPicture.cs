using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Darkroom.Queue;
using Darkroom.Styles;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.AppKit;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Styling;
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
    private static readonly Fraction s_reachQuantile = Fraction.Clamped(0.96f);

    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private static readonly Unicolour s_white = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private static readonly Unicolour s_burn = new(ColourSpace.Rgb, 1d, 0.384d, 0.259d);
    private static readonly DifferenceAlpha s_filmAlpha = new(58f / byte.MaxValue, 248f / byte.MaxValue, 1.7f);

    // --- [IMAGES]

    public static Func<Size, IO<CameraFrame>> Shown(Workspace workspace, GradedFrame frame, PictureKind kind)
        => size => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                   from texture in Render(workspace, frame, kind, extent)
                   select Framed(texture, kind is PictureKind.Channel ? None : workspace.Picture.Tones);

    private static CameraFrame Framed(TextureLease texture, Option<ToneField.Grid> tones = default)
        => new(texture.Detached(), texture) { Tones = tones, ColorSpace = Some(s_srgb) };

    private static IO<TextureLease> Render(Workspace workspace, GradedFrame frame, PictureKind kind, PixelExtent extent, Option<Rectangle> crop = default)
        => kind switch {
            PictureKind.Graded graded => Displayed(frame, graded.Stack, extent, crop),
            PictureKind.Stops stops => frame.Run<Unit>(Contours, stops.Stack.Supplied(frame.Source.Roles), extent, crop: crop).Map(static ran => ran.Picture),
            PictureKind.Keyed keyed => frame.Run(keyed.Stack.Supplied(frame.Source.Roles), extent, MTLPixelFormat.RGBA32Float, crop, Some(ColorEncoding.Srgb), Some((keyed.Key, keyed.Against switch {
                CompareSide.Plain => Some<FramePicture>(EffectChain.Empty),
                CompareSide.Look look => Some<FramePicture>(ComparisonGrade(workspace, look.Id)),
                CompareSide.Prior => workspace.Picture.RegisteredPrevious.Map<FramePicture>(static prior => prior),
                CompareSide.Channel channel => Some<FramePicture>(channel.Source),
                CompareSide.Model => None,
            }))),
            PictureKind.Isolated isolated => frame.Run(graph => Isolated(graph, isolated), isolated.Stack.Supplied(frame.Source.Roles), extent, crop: crop, needs: isolated.Mask.Needs)
                .Map(static ran => ran.Picture),
            PictureKind.Film film => Differenced(workspace, frame, film, extent,
                static (texture, _) => IO.lift(() => texture.Retain().ToFin(Errors.Cancelled)), crop.Map(frame.Extent.Area)),
            PictureKind.Channel channel => frame.Run(channel.Source, extent, crop: crop, output: Some(ColorEncoding.Srgb)),
        };

    internal static Func<Size, IO<CameraFrame>> Compared(Workspace workspace, GradedFrame frame, CompareSide side)
        => side switch {
            CompareSide.Plain => Shown(workspace, frame, new PictureKind.Graded(EffectChain.Empty)),
            CompareSide.Look look => Shown(workspace, frame, new PictureKind.Graded(ComparisonGrade(workspace, look.Id))),
            CompareSide.Prior => workspace.Picture.RegisteredPrevious.Match(
                Some: prior => Shown(workspace, prior, new PictureKind.Graded(EffectChain.Empty)),
                None: () => _ => IO.fail<CameraFrame>(Fault.Of(FinishingReason.Missing, nameof(PictureReading.RegisteredPrevious)))),
            CompareSide.Channel channel => Shown(workspace, frame, new PictureKind.Channel(channel.Source)),
            CompareSide.Model model => size => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(bound =>
                Captured(workspace, new ViewportTarget.Id(model.Viewport), frame.Camera, model.Mode, frame.Extent.Fitted(bound))),
        };

    internal static EffectChain ComparisonGrade(Workspace workspace, Guid look)
        => workspace.Looks.Resolve(Some(look), workspace.Stack).IfFail(EffectChain.Empty);

    internal static IO<CameraFrame> Slice(Workspace workspace, GradedFrame frame, EffectChain stack, ComparisonPage page, Size size)
        => from bound in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let extent = frame.Extent.Fitted(bound)
           let key = new PictureKey(workspace.Picture.SourceId, workspace.Picture.Revision, new PictureKind.Graded(stack), UnitRect.Unit, extent) { Comparison = Some(page) }
           from texture in PictureCache.Of(workspace.Document).GetOrRender(key, () => Displayed(frame, stack, extent))
           select Framed(texture, workspace.Picture.Tones);

    private static IO<TextureLease> Displayed(GradedFrame frame, EffectChain stack, PixelExtent extent, Option<Rectangle> crop = default)
        => frame.Run(stack.Supplied(frame.Source.Roles), extent, crop: crop, output: Some(ColorEncoding.Srgb));

    internal static IO<CameraFrame> Styled(Workspace workspace, CameraView camera, ViewportComparison comparison, ViewportStyleChoice choice, Size size)
        => IO.lift((PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height), PixelExtent.Validated(size.Width, size.Height))
                .Apply(static (source, bound) => source.Fitted(bound)).As())
            .Bind(extent => Captured(workspace, comparison.Target, camera, choice.Id, extent,
                choice.Style.Map(style => (style.Mode, Some(comparison.Owner))), comparison.Comparison, comparison.Appearance(choice)));

    private static IO<CameraFrame> Captured(Workspace workspace, ViewportTarget target, CameraView camera, Guid mode, PixelExtent extent,
        Option<(DisplayModeDefinition Definition, Option<Guid> Owner)> style = default, Option<ComparisonPage> page = default, Option<StyleRevision> appearance = default) {
        ViewportCapture capture = new(target, camera with { Pixels = new Size(extent.Width, extent.Height) }, mode);
        return Captured(workspace, capture, renderer => (capture with { Style = style }).Whole(workspace.Document,
            tile => tile.Picture((view, _) => view.Upload(renderer.Textures))), page, appearance).Map(static texture => Framed(texture));
    }

    private static IO<TextureLease> Captured(Workspace workspace, ViewportCapture capture, Func<MetalRenderer, IO<Fin<TextureLease>>> drawn,
        Option<ComparisonPage> page = default, Option<StyleRevision> appearance = default)
        => from scene in workspace.Picture.SceneStamp.Match(Some: IO.pure, None: () => DocumentStamp.Of(workspace.Document))
           from texture in PictureCache.Of(workspace.Document).GetOrCapture(new CaptureKey(capture, scene, page, appearance), () =>
               from renderer in MetalRenderer.Default
               from pixels in drawn(renderer)
               from uploaded in IO.lift(pixels)
               select uploaded)
           select texture;

    public static IO<Rasm.Skia.Media.ImageSource> Film(Workspace workspace, Effect effect, DifferenceGain gain, bool lightTheme, SKSizeI size)
        => from frame in IO.lift(workspace.Picture.RequiredFrame)
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(workspace.Stack.Applied(new EffectEdit.Replace(effect)))
           from film in Backed(Render(workspace, frame, new PictureKind.Film(chain, effect.Id, gain, lightTheme), extent))
           select film;

    internal static IO<Rasm.Skia.Media.ImageSource> Proof(Workspace workspace, Fin<EffectChain> stack, Effect effect, SKSizeI size, Option<PixelExtent> analysis = default)
        => from frame in IO.lift(workspace.Picture.RequiredFrame)
           from chain in IO.lift(stack)
           from place in !effect.Kind.Fine && chain.Supplied(frame.Source.Roles).Find(effect.Id).Exists(static ready => ready.Runs)
               ? Differenced(workspace, frame, new PictureKind.Film(chain, effect.Id, Wording.FilmGain(hovered: false), LightTheme: false) {
                   Analysis = analysis,
               }, frame.Extent.Fitted(s_proxy), static (_, reach) => IO.pure(PictureReading.PlaceOf(reach)))
               : IO.pure(Option<UnitPoint>.None)
           from picture in Frame(workspace, chain, size, PatchArea(frame.Extent, effect.Kind.Fine, place.IfNone(workspace.View.Spot), size), effect.Kind.Fine)
           select picture;

    public static IO<Rasm.Skia.Media.ImageSource> Frame(Workspace workspace, Fin<EffectChain> stack, SKSizeI size, Option<UnitRect> crop = default, bool fine = false)
        => from frame in IO.lift(workspace.Picture.RequiredFrame)
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(stack)
           let area = crop.IfNone(UnitRect.Unit)
           let key = new PictureKey(workspace.Picture.SourceId, workspace.Picture.Revision, new PictureKind.Graded(chain), area, extent) { Fine = fine }
           from image in Backed(PictureCache.Of(workspace.Document).GetOrRender(key, () => fine ? Native(frame, chain, area, extent) : Proxy(frame, chain, extent, crop)))
           select image;

    internal static ItemPicture.Live Thumbnail(Workspace workspace, Fin<EffectChain> stack, Option<UnitRect> crop = default, Option<SKSizeI> pixels = default,
        bool fine = false)
        => new((workspace.Picture.Frame, workspace.Picture.Revision, stack, crop, pixels, fine), size => Frame(workspace, stack, pixels.IfNone(size), crop, fine));

    internal static IO<Rasm.Skia.Media.ImageSource> Channel(GradedFrame frame, RenderChannel channel, SKSizeI size)
        => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(extent => Backed(frame.Run(channel, extent, output: Some(ColorEncoding.Srgb))));

    public static IO<Rasm.Skia.Media.ImageSource> Entry(Workspace workspace, QueuedRender entry, int moment, IO<Option<KeptGeneration>> print, Option<EffectChain> grade, SKSizeI size) {
        PictureCache cache = PictureCache.Of(workspace.Document);
        return from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               from saved in print
               from picture in Backed(saved.Map(kept => Printed(kept, extent)).IfNone(() => Lines(extent)))
               select picture;

        IO<TextureLease> Printed(KeptGeneration kept, PixelExtent extent)
            => from chain in grade.Match(Some: IO.pure, None: () => IO.lift(entry.Stack(workspace.Looks, workspace.Stack)))
               let revision = chain.Needs.Shot ? KeptFrames.Revision(entry.Id).IfNone(kept.Generation) : kept.Generation
               from texture in cache.GetOrRender(new PictureKey(entry.Id, revision, new PictureKind.Graded(chain), UnitRect.Unit, extent) { Kept = Some(kept) },
                   () => cache.Kept(workspace.Document, kept, KeptSize.Picture, proxy => Proxy(proxy, chain, extent)))
               select texture;

        IO<TextureLease> Lines(PixelExtent extent)
            => from camera in entry.Camera(workspace.Document, moment)
               from sized in IO.lift(camera.Sized(new Size(extent.Width, extent.Height)))
               from texture in Captured(workspace, new ViewportCapture(new ViewportTarget.Active(), sized, DisplayModeDescription.WireframeId), renderer =>
                   LineWork.Read(workspace.Document, sized, DisplayModeDescription.WireframeId,
                       OverlayFeatures.Edges | OverlayFeatures.Isocurves | OverlayFeatures.Curves | OverlayFeatures.SectionBoundary, view => view.Upload(renderer.Textures)))
               select texture;
    }

    public static IO<Rasm.Skia.Media.ImageSource> Loupe(Workspace workspace, GradedFrame frame, PictureKind kind, UnitPoint center)
        => from extent in IO.lift(PixelExtent.Validated(LoupeSide, LoupeSide))
           let area = frame.Extent.Around(center, new Vector2(LoupeSide))
           from image in Backed(Render(workspace, frame, kind, extent, Some(area)))
           select image;

    // --- [RENDERING]

    private static IO<T> Differenced<T>(Workspace workspace, GradedFrame frame, PictureKind.Film film, PixelExtent extent,
        Func<TextureLease, PictureDifference, IO<T>> read, Option<UnitRect> crop = default) {
        PictureKey key = new(workspace.Picture.SourceId, workspace.Picture.Revision, film, crop.IfNone(UnitRect.Unit), extent);
        return PictureCache.Of(workspace.Document).Film(key, () => frame.Proxy(ProxySide, proxy => proxy.Run(graph => Difference(graph, film), film.Stack.Supplied(frame.Source.Roles), extent,
            crop: (crop || (extent == proxy.Extent ? None : Some(UnitRect.Unit))).Map(area => proxy.Extent.Pixels(area, least: 1)))), read);
    }

    private static Fin<(Picture Output, Reading<PictureDifference> Reading)> Difference(EffectGraph graph, PictureKind.Film film)
        => graph.Without(film.Effect).Map(bypassed => {
            Picture after = Display(graph);
            Picture before = ReferenceEquals(graph.Root, bypassed.Root) && graph.Context.Encoding == bypassed.Context.Encoding ? after : Display(bypassed);
            Measurement.Difference reach = new(before) { Quantile = s_reachQuantile, Analysis = film.Analysis };
            return ((Picture)new Picture.Positional(after, new PositionalOperation.Difference(reach, film.Gain) {
                Midpoint = (film.LightTheme ? 150f : 112f) / byte.MaxValue, Alpha = s_filmAlpha,
            }), after.Read(reach));

            static Picture Display(EffectGraph picture) => new Picture.Retained(picture.Root.Converted(picture.Context.Encoding, ColorEncoding.Srgb));
        });

    private static Fin<(Picture Output, Reading<Unit> Reading)> Contours(EffectGraph graph) {
        EffectContext context = graph.Context.Shown(DisplayDevice.Srgb);
        (Picture light, EffectContext scene) = graph.LightStep;
        Picture basePicture = graph.Root.Converted(graph.Context.Encoding, context.Encoding);
        return (new Picture.Positional(basePicture, new PositionalOperation.Overlay(
            light.Converted(scene.Encoding, ColorEncoding.Linear(context.Working)), context.Encoded(s_white), context.Working) {
            Reference = Metering.MiddleGray, Spacing = ScopeKind.ContourInterval, Above = context.Encoded(s_white),
            OriginWidth = 1.05f, LineWidth = 0.62f, LineOpacity = 0.86f, Saturation = 0.35f, Dim = 0.82f,
            Hatch = new OverlayHatch(context.Encoded(s_burn), ScopeKind.BurnStops, 9f, 0.55f) { Normal = UnitsNet.Angle.FromDegrees(-45d), Duty = Fraction.Clamped(0.29f), FilterWidth = 1f },
        }), Reading.Pure(unit).As());
    }

    private static Fin<(Picture Output, Reading<Unit> Reading)> Isolated(EffectGraph graph, PictureKind.Isolated isolated) {
        Picture original = graph.Steps.Head.Map(static step => step.Input).IfNone(graph.Root);
        Option<EffectStep> previous = isolated.Effect.Bind(id => {
            HashSet<Guid> earlier = toHashSet(isolated.Stack.Effects.TakeWhile(effect => effect.Id != id).Map(static effect => effect.Id));
            return graph.Steps.TakeWhile(step => earlier.Contains(step.Effect.Id)).Last;
        });
        return isolated.Mask.Plane(previous.Map(static step => step.Mixed).IfNone(original), previous.Map(static step => step.Context).IfNone(graph.Start))
            .Map(mask => (mask.Fold(graph.Root, (root, plane) => new Picture.Positional(root, new PositionalOperation.Overlay(
                plane, graph.Context.Encoded(isolated.Outline), graph.Context.Working) {
                Of = imaging_measure.red, Origin = PictureKind.Isolated.Boundary, KeptFrom = PictureKind.Isolated.Boundary, OriginWidth = 1.1f, LineOpacity = 0.95f,
                Saturation = isolated.DimOutside ? 0.45f : 1f, Dim = isolated.DimOutside ? 0.48f : 1f, Hatch = isolated.Hatch,
            }))
                .Converted(graph.Context.Encoding, ColorEncoding.Srgb), Reading.Pure(unit).As()));
    }

    private static IO<TextureLease> Proxy(GradedFrame frame, EffectChain chain, PixelExtent extent, Option<UnitRect> crop = default)
        => frame.Proxy(ProxySide, proxy => proxy.Run(chain.Supplied(frame.Source.Roles), extent, crop: crop.Map(area => proxy.Extent.Pixels(area, least: 1)), output: Some(ColorEncoding.Srgb)));

    private static IO<TextureLease> Native(GradedFrame frame, EffectChain chain, UnitRect crop, PixelExtent extent) {
        Rectangle area = frame.Extent.Pixels(crop, least: 1);
        int pad = int.Max(extent.Width, extent.Height) / 2;
        Rectangle padded = Rectangle.Intersect(new Rectangle(0, 0, frame.Extent.Width, frame.Extent.Height), Rectangle.Inflate(area, pad, pad));
        Rectangle inner = new(area.X - padded.X, area.Y - padded.Y, area.Width, area.Height);
        return frame.Run<Unit>(static graph => (graph.Root.Converted(graph.Context.Encoding, ColorEncoding.Srgb), Reading.Pure(unit).As()),
                chain.Supplied(frame.Source.Roles), extent, crop: Some(inner), window: Some(padded))
            .Map(static ran => ran.Picture);
    }

    private static IO<Rasm.Skia.Media.ImageSource> Backed(IO<TextureLease> texture) => texture.Bind(static lease => IO.lift(() => MetalImages.Backed(lease.Texture, lease, s_srgb)));

    // --- [CROPS]

    internal static Factor Aspect(PixelExtent extent) => Factor.Clamped((float)extent.Width / extent.Height);

    internal static UnitRect PatchArea(PixelExtent extent, bool fine, UnitPoint spot, SKSizeI size, Option<float> share = default) {
        (PixelExtent source, float patch) = fine ? (extent, 22f) : (extent.Fitted(s_proxy), 72f);
        float width = share.Map(part => source.Width * part).IfNone(patch);
        return source.Area(source.Around(spot, new Vector2(width, width * size.Height / size.Width)));
    }
}
