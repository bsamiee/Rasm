using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Darkroom.Grading;
using Darkroom.Queue;
using Darkroom.Styles;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.AppKit;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Media;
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

    internal const int LoupeSide = 21;
    private const int PieceSide = 512;
    private static readonly Fraction s_reachQuantile = Fraction.Clamped(0.96f);

    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private static readonly PixelContent s_shown = new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.Srgb));
    private static readonly Unicolour s_white = new(ColourSpace.Rgb, 1d, 1d, 1d);
    private static readonly Unicolour s_burn = new(ColourSpace.Rgb, 1d, 0.384d, 0.259d);
    private static readonly DifferenceAlpha s_filmAlpha = new(58f / byte.MaxValue, 248f / byte.MaxValue, 1.7f);

    // --- [IMAGES]

    [Description("A picture for a viewport, with the tones that keep what lies over it legible, read as it is drawn")]
    public static Func<Size, IO<CameraFrame>> Shown(Workspace workspace, GradedFrame frame, PictureKind kind)
        => size => from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                   from drawn in Render(workspace, frame, kind, extent)
                   from followed in (kind switch {
                       PictureKind.Graded graded => Some(graded.Stack),
                       PictureKind.Stops stops => Some(stops.Stack),
                       PictureKind.Keyed keyed => Some(keyed.Stack),
                       PictureKind.Isolated or PictureKind.Film or PictureKind.Channel => None,
                   }).Filter(_ => workspace.Picture.Frame.Exists(held => ReferenceEquals(held, frame))).Traverse(stack => PictureReading.Drew(workspace.Document, stack)).As()
                   select Framed(drawn.Picture, drawn.Tones);

    private static CameraFrame Framed(TextureLease texture, Option<ToneField.Grid> tones = default)
        => new(texture.Detached(), texture) { Tones = tones, ColorSpace = Some(s_srgb) };

    private static IO<(TextureLease Picture, Option<ToneField.Grid> Tones)> Render(Workspace workspace, GradedFrame frame, PictureKind kind, PixelExtent extent, Option<Rectangle> crop = default) {
        return kind switch {
            PictureKind.Graded graded => Drawn(graded.Stack.Supplied(frame.Source.Roles)),
            PictureKind.Channel channel => Drawn(channel.Source),
            PictureKind.Keyed keyed => Drawn(keyed.Stack.Supplied(frame.Source.Roles), MTLPixelFormat.RGBA32Float, Some((keyed.Key, Under(workspace, frame, keyed.Against)))),
            PictureKind.Stops stops => frame.Run(static graph => Fin.Succ(Read(Contours(graph))), stops.Stack.Supplied(frame.Source.Roles), extent, crop: crop),
            PictureKind.Isolated isolated => frame.Run(graph => Isolated(graph, isolated).Map(Read), isolated.Stack.Supplied(frame.Source.Roles), extent, crop: crop, needs: isolated.Mask.Needs),
            PictureKind.Film film => Differenced(workspace, frame, film, extent, static (texture, _) => IO.lift(() => texture.Retain().ToFin(Errors.Cancelled)))
                .Map(static texture => (texture, Option<ToneField.Grid>.None)),
        };

        IO<(TextureLease, Option<ToneField.Grid>)> Drawn(FramePicture picture, MTLPixelFormat format = MTLPixelFormat.RGBA16Float, Option<(FrameKey, Option<FramePicture>)> keyed = default)
            => frame.Run(picture, extent, PictureReading.Legible, format, crop, Some(ColorEncoding.Srgb), keyed);

        static (Picture, Reading<Option<ToneField.Grid>>) Read(Picture drawn) => (drawn, PictureReading.Legible(drawn));
    }

    internal static Func<Size, IO<CameraFrame>> Compared(Workspace workspace, GradedFrame frame, CompareSide side)
        => size => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(bound => side is CompareSide.Model model
            ? Captured(workspace, model.Viewport, frame.Camera, model.Mode, frame.Extent.Fitted(bound))
            : from under in IO.lift(Under(workspace, frame, side).ToFin(Fault.Of(FinishingReason.Missing, side)))
              from texture in frame.Run(under, bound, output: Some(ColorEncoding.Srgb))
              select Framed(texture));

    private static Option<FramePicture> Under(Workspace workspace, GradedFrame frame, CompareSide side)
        => side switch {
            CompareSide.Plain => Some<FramePicture>(EffectChain.Empty),
            CompareSide.Look look => Some<FramePicture>(ComparisonGrade(workspace, look.Id).Supplied(frame.Source.Roles)),
            CompareSide.Prior => workspace.Picture.RegisteredPrevious.Map<FramePicture>(static prior => prior),
            CompareSide.Channel channel => Some<FramePicture>(channel.Source),
            CompareSide.Model => None,
        };

    internal static EffectChain ComparisonGrade(Workspace workspace, Guid look)
        => workspace.Looks.Resolve(Some(look), workspace.Stack).IfFail(EffectChain.Empty);

    internal static IO<CameraFrame> Slice(Workspace workspace, GradedFrame frame, EffectChain stack, ComparisonPage page, Size size)
        => from bound in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           let extent = frame.Extent.Fitted(bound)
           let key = new PictureKey(workspace.Picture.SourceId, workspace.Picture.Revision, new PictureKind.Graded(stack), UnitRect.Unit, extent) { Comparison = Some(page) }
           from texture in PictureCache.Of(workspace.Document).GetOrRender(key, () => frame.Run(stack.Supplied(frame.Source.Roles), extent, output: Some(ColorEncoding.Srgb)))
           select Framed(texture);

    internal static IO<CameraFrame> Styled(Workspace workspace, CameraView camera, ViewportComparison comparison, ViewportStyleChoice choice, Size size)
        => IO.lift((PixelExtent.Validated(camera.Pixels.Width, camera.Pixels.Height), PixelExtent.Validated(size.Width, size.Height))
                .Apply(static (source, bound) => source.Fitted(bound)).As())
            .Bind(extent => Captured(workspace, comparison.Target, camera, choice.Id, extent,
                choice.Style.Map(style => (style.Mode, Some(comparison.Owner))), comparison.Comparison, comparison.Appearance(choice)));

    private static IO<CameraFrame> Captured(Workspace workspace, ViewportTarget target, CameraView camera, Guid mode, PixelExtent extent,
        Option<(DisplayModeDefinition Definition, Option<Guid> Owner)> style = default, Option<ComparisonPage> page = default, Option<StyleRevision> appearance = default) {
        ViewportCapture capture = new(target) { Cameras = [camera with { Pixels = new Size(extent.Width, extent.Height) }], Mode = mode, IncludesPlugInDrawing = false };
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

    public static IO<ImageSource> Film(Workspace workspace, Effect effect, DifferenceGain gain, bool lightTheme, SKSizeI size)
        => from frame in IO.lift(workspace.Picture.RequiredFrame)
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(workspace.Stack.Applied(new EffectEdit.Replace(effect)))
           from film in Backed(Render(workspace, frame, new PictureKind.Film(chain, effect.Id, gain, lightTheme), extent).Map(static drawn => drawn.Picture))
           select film;

    internal static IO<ImageSource> Proof(Workspace workspace, Fin<EffectChain> stack, Effect effect, SKSizeI size, Option<PixelExtent> analysis = default)
        => from frame in IO.lift(workspace.Picture.RequiredFrame)
           from chain in IO.lift(stack)
           from place in !effect.Kind.Fine && chain.Supplied(frame.Source.Roles).Find(effect.Id).Exists(static ready => ready.Runs)
               ? Differenced(workspace, frame, new PictureKind.Film(chain, effect.Id, Wording.FilmGain(hovered: false), LightTheme: false) {
                   Analysis = analysis,
               }, frame.Extent.Fitted(s_proxy), static (_, reach) => IO.pure(PictureReading.PlaceOf(reach)))
               : IO.pure(Option<UnitPoint>.None)
           from picture in Frame(workspace, chain, size, PatchArea(frame.Extent, effect.Kind.Fine, place.IfNone(workspace.View.Spot), size), effect.Kind.Fine)
           select picture;

    public static IO<ImageSource> Frame(Workspace workspace, Fin<EffectChain> stack, SKSizeI size, Option<UnitRect> crop = default, bool fine = false)
        => from frame in IO.lift(workspace.Picture.RequiredFrame)
           from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
           from chain in IO.lift(stack)
           let area = crop.IfNone(UnitRect.Unit)
           let key = new PictureKey(workspace.Picture.SourceId, workspace.Picture.Revision, new PictureKind.Graded(chain), area, extent) { Fine = fine }
           from image in Backed(PictureCache.Of(workspace.Document).GetOrRender(key, () => fine ? frame.Part(chain.Supplied(frame.Source.Roles), frame.Extent.Pixels(area, least: 1), extent, ColorEncoding.Srgb) : Proxy(frame, chain, extent, crop)))
           select image;

    internal static ItemPicture.Live Thumbnail(Workspace workspace, Fin<EffectChain> stack, Option<UnitRect> crop = default, Option<SKSizeI> pixels = default,
        bool fine = false)
        => new((workspace.Picture.Frame, workspace.Picture.Revision, stack, crop, pixels, fine), size => Frame(workspace, stack, pixels.IfNone(size), crop, fine));

    internal static IO<ImageSource> Channel(GradedFrame frame, RenderChannel channel, SKSizeI size)
        => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(extent => Backed(frame.Run(channel, extent, output: Some(ColorEncoding.Srgb))));

    public static IO<ImageSource> Entry(Workspace workspace, QueuedRender entry, int moment, IO<Option<KeptGeneration>> print, Option<EffectChain> grade, SKSizeI size) {
        PictureCache cache = PictureCache.Of(workspace.Document);
        return from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               from saved in print
               from picture in Backed(saved.Map(kept => Printed(kept, extent)).IfNone(() => Lines(extent)))
               select picture;

        IO<TextureLease> Printed(KeptGeneration kept, PixelExtent extent)
            => from chain in grade.Match(Some: IO.pure, None: () => IO.lift(entry.Stack(workspace.Looks, workspace.Grade.Stack)))
               let revision = SolvedMatter.Returns + (chain.Needs.Shot ? KeptFrames.Revision(entry.Id).IfNone(kept.Generation) : kept.Generation)
               from texture in cache.GetOrRender(new PictureKey(entry.Id, revision, new PictureKind.Graded(chain), UnitRect.Unit, extent) { Kept = Some(kept) },
                   () => cache.Kept(workspace.Document, kept, KeptSize.Picture, proxy => Proxy(proxy, chain, extent)))
               select texture;

        IO<TextureLease> Lines(PixelExtent extent)
            => from camera in entry.Camera(workspace.Document, moment)
               from sized in IO.lift(camera.Sized(new Size(extent.Width, extent.Height)))
               from texture in Captured(workspace, new ViewportCapture(ViewportTarget.Active) { Cameras = [sized], Mode = DisplayModeDescription.WireframeId }, renderer =>
                   ViewportCapture.Lines(workspace.Document, sized, DisplayModeDescription.WireframeId,
                       OverlayFeatures.Edges | OverlayFeatures.Isocurves | OverlayFeatures.Curves | OverlayFeatures.SectionBoundary, view => view.Upload(renderer.Textures)))
               select texture;
    }

    [Description("Pixels around a place. A picture small enough to draw at once is drawn at its own size and kept, so the place moves over it without another drawing. Of a larger one, such as an A0 sheet, a piece around the place is drawn")]
    public static IO<ImageSource> Loupe(Workspace workspace, GradedFrame frame, PictureKind kind, UnitPoint center) {
        Rectangle lens = frame.Extent.Around(center, new Vector2(LoupeSide));
        return Backed((
            from renderer in MetalRenderer.Default
            let whole = WindowedPicture.Fits(frame.Extent, renderer)
            let piece = whole ? new Rectangle(0, 0, frame.Extent.Width, frame.Extent.Height)
                : new Rectangle(Start(lens.X, frame.Extent.Width), Start(lens.Y, frame.Extent.Height), int.Min(PieceSide, frame.Extent.Width), int.Min(PieceSide, frame.Extent.Height))
            from size in IO.lift(PixelExtent.Validated(piece.Width, piece.Height))
            from drawn in use(PictureCache.Of(workspace.Document).GetOrRender(
                new PictureKey(workspace.Picture.SourceId, workspace.Picture.Revision, kind, frame.Extent.Area(piece), size) { Native = true },
                () => !whole && kind is PictureKind.Graded graded ? frame.Part(graded.Stack.Supplied(frame.Source.Roles), piece, size, ColorEncoding.Srgb)
                    : Render(workspace, frame, kind, size, Conversions.Present(!whole, piece)).Map(static drawn => drawn.Picture)))
            from pixels in renderer.Rendered(new Picture.Filtered(Picture.Of(drawn, s_shown), new ImageFilter.Crop(lens with { X = lens.X - piece.X, Y = lens.Y - piece.Y })))
            from lease in IO.lift(renderer.Textures.Leased(pixels))
            select lease).Bracket());

        static int Start(int at, int length) => int.Clamp(at / (PieceSide / 2) * (PieceSide / 2), 0, int.Max(0, length - PieceSide));
    }

    // --- [RENDERING]

    private static IO<T> Differenced<T>(Workspace workspace, GradedFrame frame, PictureKind.Film film, PixelExtent extent,
        Func<TextureLease, PictureDifference, IO<T>> read)
        => PictureCache.Of(workspace.Document).Film(new PictureKey(workspace.Picture.SourceId, workspace.Picture.Revision, film, UnitRect.Unit, extent),
            () => frame.Proxy(ProxySide, proxy => proxy.Run(graph => Difference(graph, film), film.Stack.Supplied(frame.Source.Roles), extent,
                crop: Conversions.Present(extent != proxy.Extent, proxy.Extent.Pixels(UnitRect.Unit, least: 1)))), read);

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

    private static Picture Contours(EffectGraph graph) {
        EffectContext context = graph.Context.Shown(DisplayDevice.Srgb);
        (Picture light, EffectContext scene) = graph.LightStep;
        Picture basePicture = graph.Root.Converted(graph.Context.Encoding, context.Encoding);
        return new Picture.Positional(basePicture, new PositionalOperation.Overlay(
            light.Converted(scene.Encoding, ColorEncoding.Linear(context.Working)), context.Encoded(s_white), context.Working) {
            Reference = Metering.MiddleGray, Spacing = ScopeKind.ContourInterval, Above = context.Encoded(s_white),
            OriginWidth = 1.05f, LineWidth = 0.62f, LineOpacity = 0.86f, Saturation = 0.35f, Dim = 0.82f,
            Hatch = new OverlayHatch(context.Encoded(s_burn), ScopeKind.BurnStops, 9f, 0.55f) { Normal = UnitsNet.Angle.FromDegrees(-45d), Duty = Fraction.Clamped(0.29f), FilterWidth = 1f },
        });
    }

    private static Fin<Picture> Isolated(EffectGraph graph, PictureKind.Isolated isolated) {
        Picture original = graph.Steps.Head.Map(static step => step.Input).IfNone(graph.Root);
        Option<EffectStep> previous = isolated.Effect.Bind(id => {
            HashSet<Guid> earlier = toHashSet(isolated.Stack.Effects.TakeWhile(effect => effect.Id != id).Map(static effect => effect.Id));
            return graph.Steps.TakeWhile(step => earlier.Contains(step.Effect.Id)).Last;
        });
        return isolated.Mask.Plane(previous.Map(static step => step.Mixed).IfNone(original), previous.Map(static step => step.Context).IfNone(graph.Start))
            .Map(mask => mask.Fold(graph.Root, (root, plane) => new Picture.Positional(root, new PositionalOperation.Overlay(
                plane, graph.Context.Encoded(isolated.Outline), graph.Context.Working) {
                Of = PixelMeasure.Red, Origin = PictureKind.Isolated.Boundary, KeptFrom = PictureKind.Isolated.Boundary, OriginWidth = 1.1f, LineOpacity = 0.95f,
                Saturation = isolated.DimOutside ? 0.45f : 1f, Dim = isolated.DimOutside ? 0.48f : 1f, Hatch = isolated.Hatch,
            })).Converted(graph.Context.Encoding, ColorEncoding.Srgb));
    }

    private static IO<TextureLease> Proxy(GradedFrame frame, EffectChain chain, PixelExtent extent, Option<UnitRect> crop = default)
        => frame.Proxy(ProxySide, proxy => proxy.Run(chain.Supplied(frame.Source.Roles), extent, crop: crop.Map(area => proxy.Extent.Pixels(area, least: 1)), output: Some(ColorEncoding.Srgb)));

    private static IO<ImageSource> Backed(IO<TextureLease> texture) => texture.Bind(static lease => IO.lift(() => MetalImages.Backed(lease.Texture, lease, s_srgb)));

    // --- [CROPS]

    internal static Factor Aspect(PixelExtent extent) => Factor.Clamped((float)extent.Width / extent.Height);

    internal static UnitRect PatchArea(PixelExtent extent, bool fine, UnitPoint spot, SKSizeI size, Option<float> share = default) {
        (PixelExtent source, float patch) = fine ? (extent, 22f) : (extent.Fitted(s_proxy), 72f);
        float width = share.Map(part => source.Width * part).IfNone(patch);
        return source.Area(source.Around(spot, new Vector2(width, width * size.Height / size.Width)));
    }
}
