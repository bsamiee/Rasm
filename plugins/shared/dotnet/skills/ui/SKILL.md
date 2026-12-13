---
name: ui
description: "Use when drawing or hosting .NET UI, covering Skia surfaces, shaped text, vector art, color, and Eto controls"
---

# [DOTNET_UI]

Covers drawn and hosted .NET UI in functional, expression-oriented C# from pixel contracts to platform handlers. Resolve Eto members from the assembly the host loads.

[REFERENCES]:
- [01]-[SKIA](references/skia.md): SkiaSharp API under a scene, with ownership, cost, or color behavior deciding each use
- [02]-[TEXT](references/text.md): HarfBuzz and RichTextKit API from code points to glyphs, with lifetime, cost, or index behavior deciding each use
- [03]-[ETO](references/eto.md): Eto API hosting a scene and native controls, with platform or timing behavior deciding each use

## [01]-[NATIVE_OVER_DRAWN]

Drawn surfaces sit where no native control can (viewport overlay, plot, tile gallery, color or curve editor, manipulated handle), and every other control is the host's and owns accessibility, IME, undo, focus order, and theme:

| [INDEX] | [NEED]                                         | [FORM]                                                           |
| :-----: | :--------------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | Text and number entry                          | `TextBox`, `TextArea`, `NumericStepper`, host unit-parsing field |
|  [02]   | Captions, readouts, row labels                 | `Label` cells in a `TableLayout`                                 |
|  [03]   | Lists, trees, grids                            | `TreeGridView`, `GridView` with `CellFormatting` for emphasis    |
|  [04]   | Sections, tabs, panes, progress                | `Expander`, `TabControl`, `Splitter`, `ProgressBar`              |
|  [05]   | Actions in menus, toolbars, popups             | One `Command` into `MenuBar`, `ToolBar`, `ContextMenu`           |
|  [06]   | Toolbar in a panel or window                   | Eto `ToolBar`, a drawn toolbar stands over a viewport alone      |
|  [07]   | Overlay, gallery, plot, swatch or curve editor | `Drawable` holding one scene                                     |

- Drawn scenes hold one typed tree of parts, projected once to accessibility and tooltips
- Accessibility roles, actions, and values map once per part kind in the platform file, one native element per tree element
- Native controls inside a drawn scene sit in a `PixelLayout` the scene moves on each reconcile
- Text entry inside a scene is a placed `TextBox`, and a drawn editor stands only in an overlay no native field can enter
- Modal dialogs run only when a person attends the session, and an unattended run answers `Errors.Cancelled`
- Native controls take theme through their own properties, and a scene reads one theme value projected per `ThemeChanged`
- Host theme colors enter that projection as `SKColorF`, with `SystemColors.Highlight` as accent
- Icon pairs derive from `Assembly.GetManifestResourceNames()`, and a `<name>_darkmode` resource beside `<name>` selects by theme
- Labels, undo names, and spoken values derive from the operation and its target in the host culture at realization

## [02]-[SURFACES]

One surface type per scene owns its pixels and its `SKImageInfo` contract (device size, color type, `SKAlphaType.Premul`, color space) fixed before the first draw. Host adapters forward input and blit a snapshot:
- Raster serves panel UI repainted by damage region, and GPU serves full-window animation, large images, and runtime shaders
- `SKSurface.Create` answers `null` for an info its backend refuses, and the factory returns that info in a `Refused` error
- `SKSurface.Create(info, pixels, rowBytes, releaseProc, context)` draws into host memory and releases it with the surface
- `SKPixmap(info, pointer, rowBytes)` views host bits without a copy, and `SKSurface.Create(pixmap, props)` draws into them
- `Flush(submit: true)` submits GPU work, and a raster surface draws synchronously
- GPU snapshots are texture images, and a per-frame CPU read of one blocks on `ReadPixels`
- Extended-range frames reach a screen through its platform's float-capable layer, and an 8-bit host bitmap clips them on the blit
- Frame clocks run while a scene animates and pause on the first idle frame
- `Snapshot()` runs once per frame after its last draw, and a snapshot alive during a later draw forces Skia to copy the surface
- Sources hold their color space, the destination holds the display space, and Skia converts on draw
- Destination `ColorSpace` left `null` disables conversion for every source, and a `null` source is read as sRGB
- Gamut tags derive from primaries through `SKColorSpacePrimaries.ToColorSpaceXyz(out toXyzD50)`, and a D65-relative matrix tags the wrong white
- Scene-referred work draws into `SKColorType.RgbaF16` tagged `SKColorSpace.CreateSrgbLinear()`, and values past 1.0 survive until the display blit
- Wide-gamut and float sources select an F16 target by `ColorSpace` and `ColorType` together
- Sample buffers become one `SKImage.FromPixelCopy` per content change, owned and disposed by their producer
- `SKPixmap.ReadPixels` converts buffer to buffer
- Canvas size is device pixels, `Scale(scale)` once per frame maps logical units, and strokes and font sizes stay logical
- Damage accumulates in an `SKRegion` through `Op(rect, SKRegionOperation.Union)`, `ClipRegion` restricts the repaint, and `SetEmpty` closes the frame
- `SKRectI.Ceiling(rect, outwards: true)` bounds damage and clips, and `SKRectI.Round(rect)` places a frame
- `ClipRegion` is device space and ignores the matrix, and the damage clip precedes `Scale`
- Scrollable scenes lay out and paint the visible rect alone, and a fitted height grown to content loads every tile
- `QuickReject(rect)` tests transformed geometry against the clip and skips a draw before its paint is built
- `SKSurfaceProperties(SKPixelGeometry)` enables LCD text on an opaque surface, and a cleared transparent surface takes grayscale edging
- Offscreen rasters take their size from the clip intersected with the draw bounds

```csharp
internal sealed record Refused(SKImageInfo Info) : Expected($"{Info.Width}x{Info.Height} {Info.ColorType} surface is refused", 3_001);

internal sealed class Frame : IDisposable {
    private readonly SKSurface surface;
    private readonly SKRegion damage;

    private Frame(SKSurface surface, SKRectI bounds) => (this.surface, damage) = (surface, new SKRegion(bounds));

    public static Fin<Frame> From(SKImageInfo info, SKSurfaceProperties properties) =>
        Optional(SKSurface.Create(info, properties)).ToFin(new Refused(info)).Map(surface => new Frame(surface, info.Rect));

    public void Damage(float scale, SKRect logical) =>
        damage.Op(SKRectI.Ceiling(SKMatrix.CreateScale(scale, scale).MapRect(logical), outwards: true), SKRegionOperation.Union);

    public IO<SKImage> Paint(float scale, Action<SKCanvas> draw) =>
        from painted in (from scope in use(() => new SKAutoCanvasRestore(surface.Canvas, doSave: true))
                         from clipped in IO.lift(() => surface.Canvas.ClipRegion(damage))
                         from scaled in IO.lift(() => surface.Canvas.Scale(scale))
                         from drawn in IO.lift(() => draw(surface.Canvas))
                         select drawn).Bracket()
        from emptied in IO.lift(() => damage.SetEmpty())
        from image in IO.lift(() => surface.Snapshot())
        select image;

    public void Dispose() => Seq<IDisposable>(damage, surface).Iter(static held => held.Dispose());
}
```

## [03]-[PAINT]

Paints are style objects built once, every effect on one is a reference-counted handle the building scope owns, and a frame's draws allocate nothing:
- Geometry is `SKRect`, `SKRoundRect`, `SKRegion`, and `SKMatrix`
- One outline (`SKRoundRect` or `SKPath`) per layout feeds fill, stroke, clip, shadow, focus ring, backdrop, and `Contains` hit test
- Strokes draw on the outline deflated by half the width, and corners stay concentric where a path offset distorts them
- `SKRoundRect.SetRectRadii` scales over-long radii, and `Inflate` and `Deflate` grow a rim or spread
- Continuous corners are a hand path, as `SKPathEffect.CreateCorner` rounds with circular arcs
- `SKMatrix.TryInvert` runs once per matrix change, and mapped points read the held inverse
- `SaveLayer(limit, paint)` serves group alpha, a blend mode over a group, or an image filter
- Layers drop LCD text unless `SKCanvasSaveLayerRecFlags.PreserveLcdText` is set
- `SKCanvasSaveLayerRec.Backdrop` filters what its canvas already holds, and a picture or offscreen holds its own recording alone
- Image filters on a paint run on an offscreen sized by their reach, and one draw's blur is a mask blur running on coverage in place
- Shadows are one `SKImageFilter` graph per (shadow, color) applied through a bounded layer around the outline draw
- Inset shadows invert an outline's alpha through a color matrix, then offset, blur, and clip to its shape through `CreateBlendMode(SrcIn)`
- Drop shadow spread re-outlines the shape through `Inflate`, as `CreateDilate` grows square corners
- Blur takes sigma, `SKMaskFilter.ConvertRadiusToSigma` maps a radius, and `SKMatrix.MapRadius` scales a sigma under the transform
- Filters on a layer paint map sigma, offset, and morphology through the CTM
- `CreateDropShadowOnly` and `SKColorFilter.CreateBlendMode` quantize to `SKColor`, and a float color enters `CreateColorMatrix` in its last column
- `SKPaint.GetFastBounds` over the filter handle answers a filtered draw's reach
- `ClipRoundRect` costs less than `ClipPath` over one shape, `antialias: true` buys a coverage mask, and a device-snapped rect clips without one
- `IsDither` removes 8-bit banding in gradients
- Pictures record once per content change and replay per frame, and `SKImage.FromPicture` rasterizes one when its replay cost leads
- Outline keys hold corners, smoothing, and size, and shadow keys add offset, sigma, and color
- Raster keys hold content, scale, color type, and color space, one key field per pixel input
- Scroll edge fades draw a `DstIn` gradient over the children's layer, one `SaveLayer` per faded container
- Placed native controls punch their frame with `SKBlendMode.Clear`, and the host control fills the hole
- Series strokes take `SKPathEffect.CreateDash` rhythms scaled by the pen width, one effect per series per layout
- Rasters and scaled text blobs rebuild on a scale change, and pictures, outlines, parsed art, and laid text survive it
- Reuse keys on content equality, as a node holding delegates or handle references compares unequal every build
- Animated colors enter through a layer paint or a color filter and stay out of raster keys

```csharp
internal sealed class Outline(SKRoundRect shape, SKRoundRect rim, SKPath path) : IDisposable {
    public static IO<Outline> From(float radius, float strokeWidth, SKRect frame) =>
        (from builder in use(() => new SKPathBuilder())
         let shape = new SKRoundRect(frame, radius)
         from added in IO.lift(() => builder.AddRoundRect(shape))
         select new Outline(
             shape,
             new SKRoundRect(SKRect.Inflate(frame, -strokeWidth / 2f, -strokeWidth / 2f), float.Max(radius - (strokeWidth / 2f), 0f)),
             builder.Detach())).Bracket();

    public void Fill(SKPaint paint, SKCanvas canvas) => canvas.DrawRoundRect(shape, paint);
    public void Stroke(SKPaint paint, SKCanvas canvas) => canvas.DrawRoundRect(rim, paint);
    public void Clip(SKCanvas canvas) => canvas.ClipRoundRect(shape, antialias: true);
    public bool Hit(SKPoint point) => path.Contains(point.X, point.Y);

    public void Dispose() => Seq<IDisposable>(path, rim, shape).Iter(static held => held.Dispose());
}
```

## [04]-[VECTOR_ART]

Vector art loads once through Svg.Skia into an `SKPicture` and draws at any scale, with tint and theme entering at load and the loader running at realization off the paint path:
- `SvgService.Open(stream, parameters)` parses one document, and `SKSvg.ToPicture(fragment, model, loader)` renders it through a shared `SkiaModel`
- `SkiaModel(SKSvgSettings)` and `SkiaSvgAssetLoader(model)` build once per target, and `SKSvgSettings.Srgb` and `SrgbLinear` hold its color space
- `SKSvg.ReLoad(parameters)` rebuilds from the kept source when the static `SKSvg.CacheOriginalStream` is set, and throws otherwise
- `SKSvg.Draw(canvas, fragment, model, loader)` paints a one-shot export with no picture kept
- `SvgParameters(Entities, Css, CurrentColor, LoadOptions)` fills XML entities and injects a stylesheet before render
- Art holding its own colors takes its tint through `CurrentColor` at load
- Monochrome art tints as `SKShader.CreatePicture` under `CreateColorFilter(CreateColorMatrix)`, one shader per (asset, tint) drawn as a rect
- `SKColorFilter.CreateBlendMode(tint, SrcIn)` quantizes the tint to 8 bits, and a paint on `DrawPicture` opens a layer per draw
- `SKSvgSettings.TypefaceProviders` resolves fonts named in art, and `StandaloneViewport` resolves percentage sizes of a root with no viewport
- Picture caches key on (asset, parameters), and raster caches on (asset, parameters, scale) through `SKImage.FromPicture(picture, size)`
- `SKImage.FromPicture` tags sRGB alone, and an F16 or wide-gamut raster of a picture draws it on an explicit surface
- Pictures that leave the scene stay cached until memory pressure
- `SvgService.GetDimensions(fragment, viewport)` reads intrinsic size and `viewBox`
- `HitTestElements(point, canvasMatrix)` and `HitTestTopmostElement(point, canvasMatrix)` hit test loaded art on an `SKSvg`
- Missing, unparsable, or empty art fails its load with an error naming the asset
- Host icons rasterize once per (asset, scale, theme) into an Eto `Icon(scale, bitmap)`, and a retheme disposes the previous icon

## [05]-[COLOR]

Unicolour states every color fact at design scale (swatch, palette, theme color, LUT bake) under one `Configuration`. Skia receives `SKColorF` with an `SKColorSpace`, and a pixel pass bakes a matrix or curve once:
- `Configuration(rgbConfig, xyzConfig, ybrConfig, camConfig, dynamicRange, iccConfig)` fixes primaries, transfer, white, adaptation, viewing, range
- `ConvertToConfiguration` adapts the white point and re-encodes under the target primaries
- `RgbConfiguration.StandardRgb`, `DisplayP3`, `Rec2020`, `Rec2100Pq`, `Rec2100Hlg`, `Acescg` hold primaries, white, and transfer
- `DynamicRange.Standard` and `High` set the luminance PQ and HLG encode against
- `Unicolour` constructs from a `ColourSpace` triplet, a hex string, `Chromaticity` with luminance, a CCT with `Locus`, a `Temperature`, or an `Spd`
- Instances allocate and evaluate representations on first read, one per swatch, style step, or table entry and none per pixel or frame
- Interaction ramps are one `Palette(other, space, count)` at style time indexed per frame
- `Contrast(other)` is the WCAG ratio, and a legibility floor lifts `Oklch.L` until the ratio holds and keeps hue and chroma
- Dark appearance derives from `Oklch.L` of the window fill below the window text
- `Difference(reference, DeltaE.Ok)` orders perceptual distance, and `Ciede2000` and `Itp` serve print and HDR
- `MapToRgbGamut(GamutMap.OklchChromaReduction)` keeps hue and lightness, `RgbClipping` shifts both, `WxyPurityReduction` keeps dominant wavelength
- `Temperature` on an instance answers `Cct` and `Duv` with `IsValid` within the locus distance
- `Simulate(Cvd, severity)` previews deficiency
- `Colourmaps.Viridis.Map(x)` and `Palette(count)` sample a perceptual map from `Wacton.Unicolour.Datasets`
- `Css.FromName(name)` answers a named color or `null`
- Pixel passes derive a matrix from `RgbLinear` and `Xyz` of primaries and white, luma from `YbrConfiguration`, into `Vector4` lanes or a uniform
- Transfer tables derive from `RgbConfiguration.ToLinear(value, dynamicRange)`
- Style colors are a typed union (fixed, host role, data series, mix, contrast, relative) declared in code beside the style that reads them
- Paint boundary: `SKColorF` from `Rgb` with the sRGB tag or from `RgbLinear` with the linear tag, `SKColor` from `Rgb.Byte255`
- `Unicolour.Hex` and `Rgb.Byte255.Hex` write `#RRGGBB` and answer `-` outside the RGB gamut, and `MapToRgbGamut` precedes them

```csharp
internal static class Swatches {
    public static SKColorF Srgb(Unicolour color) => new((float)color.Rgb.R, (float)color.Rgb.G, (float)color.Rgb.B, (float)color.Alpha.A);

    public static SKColorF Over(Unicolour ground, Unicolour color) => Srgb(color.Blend(ground, BlendMode.Normal).MapToRgbGamut(GamutMap.OklchChromaReduction));

    public static Seq<SKColorF> Ramp(int steps, Unicolour resting, Unicolour active) => toSeq(resting.Palette(active, ColourSpace.Oklab, steps)).Map(Srgb);
}
```

## [06]-[TEXT]

Text becomes pixels through one measured block per text, sealed style, and width. RichTextKit itemizes, shapes, breaks, lays out, and paints, HarfBuzz shapes a run that needs features or axes, and `SKFont` rasterizes:
- Laid `TextBlock` instances cache per key and paint per frame, and a block is device-free and survives a scale change
- Max-content is `MeasuredWidth` at `MaxWidth = null`, and min-content uses UAX #14 line breaks
- Every `Layout` reshapes every run, and the wrapped block replaces the unbounded one when the resolved width differs
- `Style.Seal()` fixes a style for sharing across blocks, and `StyleManager.FromStyle` returns one instance for equal styles
- `TextPaintOptions` derives its edging and hinting from surface properties and changes no layout
- `ConfigurePaint` sets a float color, shader, or filter on each run's text and halo paint, and `Style.TextColor` and `HaloColor` are 8-bit
- Features, axes, and language enter shaping before line breaking, and RichTextKit exposes no supported shaping hook
- Blocks hold one paragraph of one `Alignment`, and the host culture decides `BaseDirection`
- `TextBlock.MeasuredOverhang` grows the invalidation rect, as glyphs past the advance box repaint with it
- One HarfBuzz `Font` per face and axis set, scaled at `UnitsPerEm`, serves every size through one multiply by `Size / UnitsPerEm`

```csharp
internal sealed class Blocks(SKSurfaceProperties raster) {
    private readonly StyleManager styles = new();
    private readonly AtomHashMap<(string Text, IStyle Face, Option<float> Width), TextBlock> laid = AtomHashMap<(string Text, IStyle Face, Option<float> Width), TextBlock>();

    public IO<TextBlock> Laid(Option<float> width, Style face, string text) =>
        IO.lift(() => styles.FromStyle(face)).Bind(shared => laid.Find((text, shared, width)).Map(static block => IO.pure(block)).IfNone(() => Built(width, shared, text)));

    private IO<TextBlock> Built(Option<float> width, IStyle shared, string text) =>
        from block in IO.lift(() => new TextBlock { MaxWidth = width.ToNullable() })
        from added in IO.lift(() => block.AddText(text, shared))
        select laid.FindOrAdd((text, shared, width), block);

    public TextPaintOptions Colored(SKColorF color) =>
        new() {
            Edging = raster.PixelGeometry switch { SKPixelGeometry.Unknown => SKFontEdging.Antialias, _ => SKFontEdging.SubpixelAntialias },
            Hinting = raster.IsUseDeviceIndependentFonts ? SKFontHinting.None : SKFontHinting.Slight,
            ConfigurePaint = (paint, _, _) => paint.ColorF = color,
        };
}
```

## [07]-[HOST_SEAM]

Eto hosts the scene through one handler interface per capability, implemented in full per platform and resolved once at construction. Native casts sit inside one platform file:
- Platforms missing a member fail the build, as the compiler holds each platform to the interface
- Platform file alone reads `Platform.Instance.IsMac`, `ControlObject`, `NativeHandle`, and `ToNative()`, and shared code reads the seam member
- Native behavior is a view subclass a handler installs from its platform file
- Pixel order derives from the host: `BitmapData.TranslateArgbToData` of opaque red answers red in the low byte for `SKColorType.Rgba8888`
- `Bgra8888` answers red in bits 16 to 23, and alpha type derives from `BitmapData.PremultipliedAlpha`
- Rasters cross Skia, Eto, and System.Drawing over locked pixels (`Bitmap.Lock`, `LockBits`) in one `Bgra8888` pair
- Constructors build the control tree, and one `Lifetime` over `LoadComplete` and `UnLoad` owns every host subscription and re-acquires on a reload
- Device scale is the control's `ParentWindow.LogicalPixelSize`
- `LogicalPixelSizeChanged` on the window rebuilds device-sized caches and backings, and `SizeChanged` alone misses a monitor move
- `Drawable.Height` written from a preferred size runs once per content change, as each write relayouts the parent

`Latest` holds one native resource under its key and disposes the predecessor, and `Pixels.Info` reads color type and alpha type from the locked `BitmapData`:

```csharp
internal sealed class Latest<K, V>(Func<K, V> make) : IDisposable where K : IEquatable<K> where V : IDisposable {
    private readonly Atom<Option<(K Key, V Value)>> held = Atom(Option<(K Key, V Value)>.None);

    public IO<V> At(K key) =>
        held.ValueIO.Bind(prior => prior.Filter(at => at.Key.Equals(key)).Map(static at => IO.pure(at.Value)).IfNone(() => Replaced(prior, key)));

    public void Dispose() => held.Value.Iter(static at => at.Value.Dispose());

    private IO<V> Replaced(Option<(K Key, V Value)> prior, K key) =>
        from made in IO.lift(() => make(key))
        from kept in held.SwapIO(_ => Some((key, made)))
        from released in prior.Traverse(static at => IO.lift(at.Value.Dispose)).As()
        select made;
}

internal sealed class SceneCanvas(Action<SKCanvas> draw) : Drawable {
    private readonly Latest<Size, Bitmap> backing = new(static pixels => new Bitmap(pixels, PixelFormat.Format32bppRgba));

    protected override void OnPaint(PaintEventArgs e) => Painted(ParentWindow.LogicalPixelSize, e).Run();

    protected override void Dispose(bool disposing) =>
        (from released in when(disposing, IO.lift(backing.Dispose)).As()
         from disposed in IO.lift(() => base.Dispose(disposing))
         select disposed).Run();

    private IO<Unit> Painted(float scale, PaintEventArgs e) =>
        from target in backing.At(Size.Ceiling(Size * scale))
        from drawn in (from data in use(() => target.Lock())
                       from surface in use(() => SKSurface.Create(Pixels.Info(data, target.Size), data.Data, data.ScanWidth))
                       from scaled in IO.lift(() => surface.Canvas.Scale(scale))
                       from painted in IO.lift(() => draw(surface.Canvas))
                       select painted).Bracket()
        from sharp in IO.lift(() => e.Graphics.ImageInterpolation = ImageInterpolation.None)
        from blitted in IO.lift(() => e.Graphics.DrawImage(target, new RectangleF(PointF.Empty, Size)))
        from raised in IO.lift(() => base.OnPaint(e))
        select raised;
}
```

## [08]-[ANTI_PATTERNS]

| [INDEX] | [WRONG_FORM]                                                        | [CORRECT_FORM]                                                |
| :-----: | :------------------------------------------------------------------ | :------------------------------------------------------------ |
|  [01]   | Inset shadow drawn as a drop shadow clipped `Difference`            | Inverted-alpha outline offset, blurred, and clipped `SrcIn`   |
|  [02]   | `SaveLayer()` around every group, or `DrawPicture` with a paint     | `SaveLayer(limit, paint)` for an effect, `null` picture paint |
|  [03]   | `ClipPath(path, antialias: true)` per child on a plain rounded rect | `ClipRoundRect` once around the children                      |
|  [04]   | `WithLocalMatrix` on a built shader, or `CreateShader` per frame    | `ToShader(uniforms, children, localMatrix)` on a held effect  |
|  [05]   | Gradient colors as `SKColor` on a linear target                     | `SKColorF[]` tagged with their `SKColorSpace`                 |
|  [06]   | PNG round trip between Skia, Eto, and System.Drawing                | Locked pixels in one color type and alpha type                |
|  [07]   | Hand alpha composite, white point adaptation, or CCT fit            | `Blend`, `ConvertToConfiguration`, `Unicolour.Temperature`    |
|  [08]   | `Copy` and `ApplyStyle`, or a layer paint, to recolor laid text     | `TextPaintOptions.ConfigurePaint` over the laid block         |
|  [09]   | Whitespace scan or `Split(' ')` for wrap and word points            | `WordBoundaryIndicies`, `LineIndicies`                        |
|  [10]   | `SKShaper.Shape` followed by a second shape for features            | One `Font.Shape(buffer, features)`                            |
|  [11]   | `Platform.Add<TDelegate>` per fact, `Find<T>()` at each call site   | One `IHandler` per capability, `CreateShared<T>()` once       |
|  [12]   | Pixel order as a registered per-platform constant                   | `TranslateArgbToData` of opaque red on the locked data        |
|  [13]   | Runtime class swap on a toolkit-owned native view                   | Native view subclass in the platform file                     |
|  [14]   | `BitmapData` held for the bitmap's life, drawn while locked         | Lock, draw through Skia, dispose, then `Graphics.DrawImage`   |
|  [15]   | Device scale as the largest over `Screen.Screens`                   | `LogicalPixelSize` of the control's window                    |
|  [16]   | `UITimer` as an animation frame clock                               | Display link behind the seam, `UITimer` for cadence           |
|  [17]   | One `Command` per menu item, button, and context item               | One `Command` converted to `MenuItem` and `ToolItem`          |
|  [18]   | Shortcut dispatched by hand in `KeyDown`                            | `Command.Shortcut`, `MapPlatformCommand` for edit commands    |
|  [19]   | `Graphics` plots, captions, or glyphs beside a Skia scene           | One Skia scene in the `Drawable`, `Graphics` blits alone      |
