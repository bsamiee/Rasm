# [SKIA]

Covers SkiaSharp beneath a drawn scene, from handle ownership to documents.

## [01]-[OWNERSHIP]

SkiaSharp types distinguish owned handles, borrowed handles, and values.

| [INDEX] | [FAMILY]                                                                      | [OWNERSHIP]          | [REUSE]                          |
| :-----: | :---------------------------------------------------------------------------- | :------------------- | :------------------------------- |
|  [01]   | `SKImage`, `SKPicture`, `SKShader`, `SKColorFilter`, `SKImageFilter`          | Reference counted    | Shared across paints and frames  |
|  [02]   | `SKMaskFilter`, `SKPathEffect`, `SKTypeface`, `SKTextBlob`, `SKDrawable`      | Reference counted    | Shared across paints and frames  |
|  [03]   | `SKColorSpace`, `SKData`, `SKSurface`, `SKDocument`, `SKRuntimeEffect`        | Reference counted    | One static per fixed value       |
|  [04]   | `SKPaint`, `SKPath`, `SKPathBuilder`, `SKRoundRect`, `SKRegion`, `SKFont`     | Single owner         | Built per style, reused per draw |
|  [05]   | `SKPixmap`, `SKBitmap`, `SKCodec`, `SKPictureRecorder`, `SKTextBlobBuilder`   | Single owner         | One per buffer or recording      |
|  [06]   | `SKAutoCanvasRestore`, `SKRuntimeEffectUniforms`, `SKRuntimeEffectChildren`   | Single owner, scoped | One per scope or build           |
|  [07]   | `SKImageInfo`, `SKMatrix`, `SKColorSpaceXyz`, `SKColorF`, `SKSamplingOptions` | Struct               | Copied by value, no disposal     |

- Paints and recordings retain assigned handles, and the scope that built a handle disposes it after the assignment
- `SKImageInfo` borrows its `SKColorSpace` wrapper for every native call
- `SKColorSpace.CreateSrgb()`, `CreateSrgbLinear()`, `SKFontManager.Default`, `SKTypeface.Default`, `SKData.Empty` are dispose-protected singletons
- `SKColorSpace.CreateRgb`, `CreateIcc`, and `CreateCicp` return owned handles, and one static per fixed space holds them for the process
- `SKSurface.Canvas` belongs to the surface and dies with it, and `new SKCanvas(bitmap)` is the one canvas a scope owns
- `Save` and `Restore` track matrix and clip alone, and a scene keeps prebuilt paints in place of mutating one between draws
- `SKGraphics` limits and purges CPU caches, and `GRContext` the GPU ones

```csharp
internal static class Spaces {
    public static SKColorSpace LinearP3 { get; } = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Linear, SKColorSpaceXyz.DisplayP3);
}

internal sealed class Fill(SKPaint paint) : IDisposable {
    public static IO<Fill> From(SKColorF color, SKColorSpace space) =>
        use(() => SKShader.CreateColor(color, space)).Map(static shader => new Fill(new SKPaint { IsAntialias = true, Shader = shader })).Bracket();

    public void Draw(SKCanvas canvas, SKPath outline) => canvas.DrawPath(outline, paint);

    public void Dispose() => paint.Dispose();
}
```

## [02]-[COLOR_MANAGEMENT]

Skia converts a source to its destination on draw (unpremultiply, linearize, one gamut matrix, encode, premultiply). Transfer steps hold the cost, and tags decide whether any step runs:
- `SKColorSpace.CreateRgb(SKColorSpaceTransferFn, SKColorSpaceXyz)` builds any matrix-TRC space from a transfer and a gamut matrix to XYZ D50
- `SKColorSpaceXyz.Concat(a, b)` and `Invert()` compose gamut to gamut, and a conversion's gamut step is one such product
- `CreateIcc(bytes)` reads a matrix-TRC profile, `ToProfile()` writes one, and `CreateCicp(primaries, transfer)` reads H.273 codes for video
- `GetNumericalTransferFunction(out fn)` and `ToColorSpaceXyz(out matrix)` read a space back, and PQ and HLG have no numerical function
- `ToLinearGamma()` and `ToSrgbGamma()` keep the gamut and swap the transfer
- `SKColorSpace.Equal(left, right)` compares content, and handles of one space from separate factories are equal
- `SKColorType.RgbaF16` is extended range, `RgbaF16Clamped` assumes 0..1, `RgbaF32` doubles the bytes, and `AlphaF16` holds one float channel
- `SKAlphaType.Premul` is what Skia draws into, `Unpremul` is interchange, and an 8-bit round trip loses low-alpha precision that F16 keeps
- `SKPaint.SetColor(SKColorF, SKColorSpace)` states a solid color in a named space, and `Color` and `ColorF` without a space are sRGB
- Gradient overloads taking `SKColorF[]` with an `SKColorSpace` tag the stops, and a `null` space is sRGB
- Gradient interpolation runs in the destination space, and a linear blend needs a linear-tagged target
- `SKColorFilter.CreateSrgbToLinearGamma()` and `CreateLinearToSrgbGamma()` bracket a color matrix that must run in linear light on an sRGB target
- Color matrices and filter constants apply in the destination's working space, and a bake converts sRGB constants once per target space
- `SKPixmap.GetPixelColorF(x, y)` unpremultiplies `Premul` content, and a zero-alpha pixel loses its color
- `SKImage.ReadPixels(info, pointer)` converts across color type, alpha type, and color space on the copy out, and answers `false` on refusal

```csharp
internal sealed class SceneSpace(SKColorSpaceXyz gamut) : IDisposable {
    private readonly SKColorSpace space = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Linear, gamut);

    public SKImageInfo Frame(SKSizeI pixels) => new(pixels.Width, pixels.Height, SKColorType.RgbaF16, SKAlphaType.Premul, space);

    public IO<float[]> Samples(SKImage frame) =>
        (from linear in IO.pure(frame.Info.WithColorType(SKColorType.RgbaF32).WithAlphaType(SKAlphaType.Unpremul).WithColorSpace(space))
         from bitmap in use(() => new SKBitmap(linear))
         from read in IO.lift(() => guard<Error>(frame.ReadPixels(linear, bitmap.GetPixels()), () => new Refused(linear)).ToFin())
         select MemoryMarshal.Cast<byte, float>(bitmap.GetPixelSpan()).ToArray()).Bracket();

    public void Dispose() => space.Dispose();
}
```

## [03]-[LAYERS_CLIPS_AND_FILTERS]

One draw assembles one program (geometry coverage, clip coverage, shader tree, color filter tree, blend, color conversion). Nested shaders, color filters, and blenders add no pass, and an image filter or a layer adds an offscreen:
- `SKPaint` stages run in order: `PathEffect`, `MaskFilter`, `Shader`, `ColorFilter`, `BlendMode` or `Blender`, `ImageFilter`
- `SaveLayer(limit, paint)` allocates an offscreen, `limit` hints the size, and a `ClipRect` bounds it
- Layer paints apply alpha, color filter, image filter, and blend on `Restore`, and path effects and mask filters belong on the draws inside
- `SKCanvasSaveLayerRec.Flags`: `InitializeWithPrevious` copies prior pixels, `F16ColorType` makes the layer F16
- Pass a paint layer's bounds hint through `SaveLayer(SKRect, SKPaint)`. A record binding that returns a pointer to a local bounds value can outlive it
- Use a saved clip and an unset `SKCanvasSaveLayerRec.Bounds` when a backdrop or layer flags need the record form
- `ClipRoundRect` and `ClipPath` take `antialias`, and `ClipRegion` is aliased
- `LocalClipBounds` inverse-transforms device bounds with an antialias margin. Both bounds are rectangles enclosing the clip
- Image filter `input` at `null` reads the layer, or the image under `ApplyImageFilter`
- `cropRect` on a filter equals a `CreateCrop(rect, SKShaderTileMode.Decal, input)` node
- Select crop and tile mode from the input domain. An output clip restricts compositing but a blur still samples outside it
- `CreateDropShadow` keeps the source, and `CreateDropShadowOnly` omits it for composition under content
- `CreateBlur` defaults to decal edges
- `SKMaskFilter.ConvertRadiusToSigma` maps a radius under one pixel to sigma 0
- `CreateBlendMode(mode, background, foreground)` composites both filter outputs, and `SrcIn` keeps the foreground where the background has alpha
- `CreateDilate` and `CreateErode` are rectangular morphology
- `SKImage.ApplyImageFilter` runs a chain offline without the CTM, its `GRContext` overload on the GPU, and `outOffset` places the grown result
- `SKMaskFilter.CreateBlur(style, sigma, respectCTM)` blurs the A8 coverage of one draw with no layer
- `SKBlurStyle.Normal`, `Solid`, `Outer`, and `Inner` select which side keeps coverage
- `SKColorFilter.CreateColorMatrix` is a 4×5 row-major matrix over unpremultiplied RGBA, and `CreateHslaColorMatrix` runs over HSLA
- `CreateLumaColor` moves luminance into alpha
- `CreateHighContrast` has its own weights, and CSS `grayscale()`, `sepia()`, `invert()`, `contrast()` are hand matrices

```csharp
internal sealed record Shadow(SKPoint Offset, float Sigma, SKColorF Color) {
    public IO<SKImageFilter> Drop() => Colored(alpha: Color.Alpha, bias: 0f);

    public IO<SKImageFilter> Inset() =>
        use(Colored(alpha: -Color.Alpha, bias: Color.Alpha))
            .Map(static inverted => SKImageFilter.CreateBlendMode(SKBlendMode.SrcIn, background: null, foreground: inverted))
            .Bracket();

    private IO<SKImageFilter> Colored(float alpha, float bias) =>
        (from moved in use(() => SKImageFilter.CreateOffset(Offset.X, Offset.Y))
         from blurred in use(() => SKImageFilter.CreateBlur(Sigma, Sigma, moved))
         from tinted in use(() => SKColorFilter.CreateColorMatrix([
             0f, 0f, 0f, 0f, Color.Red,
             0f, 0f, 0f, 0f, Color.Green,
             0f, 0f, 0f, 0f, Color.Blue,
             0f, 0f, 0f, alpha, bias,
         ]))
         select SKImageFilter.CreateColorFilter(tinted, blurred)).Bracket();
}

internal static class Layers {
    public static IO<int> Backdrop(float sigma, SKCanvas canvas) =>
        use(() => SKImageFilter.CreateBlur(sigma, sigma, SKShaderTileMode.Clamp)).Map(blur => canvas.SaveLayer(new SKCanvasSaveLayerRec { Backdrop = blur })).Bracket();
}
```

## [04]-[RUNTIME_EFFECTS]

Compile an effect at material realization and reuse it across draws. Keep mutable builder storage local to a bind sequence or one owner thread.

- `BuildShader` compiles `half4 main(float2 p)` returning premultiplied color
- `BuildColorFilter` expects `half4 main(half4 c)`, and `BuildBlender` expects `half4 main(half4 src, half4 dst)`
- `Build*` throws `SKRuntimeEffectBuilderException` with the compiler text, and `CreateShader` answers `null` with `out errors`
- Builders hold zero-initialized uniforms and dispose their `Effect`
- Match uniform types and arities before writing. A same-size value of the wrong type can write valid bytes with the wrong meaning
- `Build(localMatrix)` reads the builder's storage, and `Effect.ToShader(uniforms, children, localMatrix)` binds per-use storage
- Coordinates passed to `main` are shader-local after the local matrix, and image children sample in pixel coordinates through `child.eval(coord)`
- Destination space is the working space, child inputs convert into it, and plain uniforms stay as written
- `layout(color)` uniforms are read as unpremultiplied extended sRGB and convert into the working space
- `toLinearSrgb` and `fromLinearSrgb` move between the working space and linear sRGB, and on an untagged destination both return their input
- Use `float` for coordinate math and retain `half` for colors when the target precision permits it
- Image shaders return premultiplied color, and `SKImage.ToRawShader` skips conversion and premultiplication for data images

```csharp
internal sealed record Desaturation(SKShader Image, float Strength, SKPoint3 Luma) {
    private const string Source = $$"""
        uniform half {{nameof(Strength)}};
        uniform half3 {{nameof(Luma)}};
        uniform shader {{nameof(Image)}};
        half4 main(float2 p) {
            half4 c = {{nameof(Image)}}.eval(p);
            return half4(mix(c.rgb, half3(dot(c.rgb, {{nameof(Luma)}})), {{nameof(Strength)}}), c.a);
        }
        """;
    private static readonly SKRuntimeEffect Effect = SKRuntimeEffect.CreateShader(Source, out string? errors)
        ?? throw new InvalidOperationException(errors);

    public IO<SKShader> Placed(SKMatrix placement) =>
        (from uniforms in use(() => new SKRuntimeEffectUniforms(Effect) { [nameof(Strength)] = Strength, [nameof(Luma)] = Luma })
         from children in use(() => new SKRuntimeEffectChildren(Effect) { [nameof(Image)] = Image })
         select Effect.ToShader(uniforms, children, placement)).Bracket();
}
```

## [05]-[PICTURES_AND_RETAINED_SCENES]

Scenes decide per subtree between picture replay, rasterization, and immediate drawing:
- Drawing outside the `cullRect` of `BeginRecording` is undefined
- R-tree replay under a clip visits the ops intersecting it alone, and a damage-clipped replay of a large scene pays for visible ops
- `EndRecordingAsDrawable()` keeps live `SKDrawable` references
- `SKDrawable.NotifyDrawingChanged()` bumps `GenerationId` when the drawable would draw differently, and `Bounds` covers every state
- `DrawPicture(picture, in matrix, paint)` with a paint draws through a layer, and a `null` paint replays direct
- `ApproximateBytesUsed` excludes images, which a picture holds by reference
- `SKImage.FromPicture(picture, dimensions, matrix, paint)` is a lazy image rasterized on first use and cached
- `SKPicture.ToShader(tmx, tmy, filterMode, localMatrix, tile)` tiles a picture as a pattern
- `Serialize()` and `Deserialize(data)` round-trip within one Skia build
- Record static runs between animated or edited children so replay retains stacking order without traversing static geometry
- `SKNoDrawCanvas` and `SKSurface.CreateNull(width, height)` measure and warm up without pixels
- `SKRegion` is a run-length rectangle set, and `IsComplex` and `Bounds` tell when to collapse it

```csharp
internal static class Pictures {
    public static IO<SKPicture> Recorded(SKRect cull, Action<SKCanvas> draw) =>
        (from recorder in use(() => new SKPictureRecorder())
         from drawn in IO.lift(() => draw(recorder.BeginRecording(cull, useRTree: true)))
         select recorder.EndRecording()).Bracket();

    public static SKImage Rasterized(float scale, SKPicture picture) =>
        Rasterized(scale, picture, SKRectI.Ceiling(SKMatrix.CreateScale(scale, scale).MapRect(picture.CullRect), outwards: true));

    private static SKImage Rasterized(float scale, SKPicture picture, SKRectI device) =>
        SKImage.FromPicture(picture, device.Size, SKMatrix.CreateScaleTranslation(scale, scale, -device.Left, -device.Top));
}
```

## [06]-[SURFACES_IMAGES_AND_GPU]

Raster and GPU backends differ in snapshot cost, thread affinity, and read-back:
- `SKSurface.Create(GRContext, GRBackendRenderTarget, origin, colorType, colorspace, props)` wraps a host framebuffer
- `SKSurface.Create(context, budgeted, info, sampleCount, props)` allocates a GPU offscreen, and its `origin` overload takes `shouldCreateWithMips`
- `GRContext.GetMaxSurfaceSampleCount(colorType)` bounds `sampleCount`, and a count above it answers `null`
- Use `Snapshot()` to retain an image. Skia can share its pixels until a later draw, while wrapped storage can require an immediate copy
- `SKSurface.Draw(canvas, point, sampling, paint)` blits a retained panel surface onto another canvas without a snapshot
- Consume `PeekPixels()` before another surface operation. Copy `RequestReadPixels` data inside its callback if it must outlive the callback
- `SKImage.FromPixels(pixmap, releaseProc)` wraps memory the delegate keeps alive, and `FromPixelCopy` copies
- `SKImage.FromEncodedData` defers decoding to the first draw on the drawing thread, and `ToRasterImage(ensurePixelData: true)` decodes ahead
- `SKPixmap.Encode(stream, SKPngEncoderOptions)` and its JPEG and WebP forms take codec settings
- `SKCodec` decodes with scanline and incremental modes and animation frames
- `SKBitmap.NotifyPixelsChanged()` resets caches after a write, and `SetImmutable()` promises no writes
- `SKImage.ToTextureImage(context, mipmapped, budgeted)` uploads with mipmaps for downscaling under `SKMipmapMode.Linear`
- `SKCubicResampler.Mitchell` is the smooth upscale, `CatmullRom` is sharper, and `SKFilterMode.Nearest` keeps pixel art
- `GRContext` instances pair one-to-one with a GL context or device, calls assume it current on the calling thread, and texture images die with it
- `PurgeUnusedResources(milliseconds)` evicts after idle, and `ResetContext(state)` runs after the host changed GL state behind Skia
- `AbandonContext(releaseResources)` handles device loss, and `SKImage.IsValid(context)` goes false after it
- Check `IsBackendAvailable` before creating a Graphite context. Context creation can still fail for the supplied device and queue
- Keep each concurrent recording on its own recorder and serialize context operations. Dispose recorders before their context
- Batch related draws, call `Snap()`, require `InsertRecording` success, then require `Submit()` success before queueing presentation
- Supply a release callback when wrapping an external texture. Release its backing when Skia and the presentation consumer finish
- Use `SKGraphiteImageCache` as the recorder's image provider. Reuse by source identity and mip state within the recorder's lifetime
- `Submit()` queues work. Use `CheckAsyncWorkCompletion` for callbacks and a GPU completion signal for work on another queue
- Read Graphite surfaces through `SKGraphiteContext.RequestReadPixels`. Submit the read and keep its source live through completion

```csharp
internal sealed class Gpu(nint device, nint queue) : IDisposable {
    private readonly GRContext context = GRContext.CreateMetal(new GRMtlBackendContext { DeviceHandle = device, QueueHandle = queue });

    public Fin<SKSurface> Offscreen(SKSurfaceProperties properties, int sampleCount, SKImageInfo info) =>
        Optional(SKSurface.Create(context, budgeted: true, info, int.Min(sampleCount, context.GetMaxSurfaceSampleCount(info.ColorType)), properties)).ToFin(new Refused(info));

    public SKImage Uploaded(SKImage raster) => raster.ToTextureImage(context, mipmapped: true, budgeted: true);

    public void Trim() => context.PurgeUnlockedResources(scratchResourcesOnly: false);

    public void Purge() => context.PurgeResources();

    public void Dispose() => context.Dispose();
}
```

## [07]-[TEXT_PRIMITIVES]

Skia rasterizes glyphs and draws blobs, and a shaping engine supplies glyph ids and positions:
- Retain `SKTextBlob` for stable runs so draw preparation can reuse the blob identity. Atlas entries identify rasterized glyphs
- `SKTextBlobBuilder` takes one `SKFont` per run (one typeface, size, and paint style)
- `AddPositionedRun(glyphs, font, positions)` copies spans in, and `AllocatePositionedRun` exposes `Glyphs` and `Positions` spans to fill
- Optional `bounds` on an allocated run lets a draw skip when the blob misses the surface, and `SKTextBlob.Bounds` is conservative
- `SubpixelAntialias` under `Unknown` pixel geometry renders grayscale
- `BaselineSnap` applies under an axis-aligned matrix alone
- `LinearMetrics = true` ignores hinting and rounding, and layout at scale 1 and 2 agree
- `SKFont.Spacing` is the line height, descent minus ascent plus leading
- `SKFontMetrics` underline and strikeout members are nullable
- `GetGlyphWidths` and `GetGlyphPositions` measure without shaping
- `GetGlyphPath(glyph)` and `GetTextPath(text, positions)` return outlines for clipping, hit testing, and effects
- `SKTextBlob.GetIntercepts(upper, lower, paint)` gives the x ranges an underline skips
- Use `SKFontManager.MatchFamily(null, style)` when a named family is unavailable. The closest default-family match retains the style request
- `SKFontManager.MatchCharacter(familyName, style, bcp47, character)` finds a fallback face holding one code point in one language
- `SKTypeface.OpenStream(out ttcIndex)` hands font bytes to a shaper
- `SKTypeface.Clone(arguments)` can return its input wrapper, which stays borrowed
- `SKTypeface.VariationDesignPosition` lists the axis values its face paints with

```csharp
internal static class Glyphs {
    public static IO<Option<SKTextBlob>> Blob(SKFont font, ReadOnlyMemory<ushort> ids, ReadOnlyMemory<SKPoint> positions) =>
        (from builder in use(() => new SKTextBlobBuilder())
         from added in IO.lift(() => builder.AddPositionedRun(ids.Span, font, positions.Span))
         select Optional(builder.Build())).Bracket();

    public static Option<SKTypeface> Covering(string language, SKFont font, int codepoint) =>
        font.ContainsGlyph(codepoint)
            ? Some(font.Typeface)
            : Optional(SKFontManager.Default.MatchCharacter(font.Typeface.FamilyName, font.Typeface.FontStyle, [language], codepoint));
}
```

## [08]-[DOCUMENTS]

`SKDocument` writes vector output through the same canvas API:
- `SKDocumentPdfMetadata.RasterDpi` sets the resolution of rasterized filters and shaders, and gradients, paths, text, and images stay vector
- `BeginPage(width, height)` takes points (`DefaultRasterDpi` is 72), `Close()` writes, and `Abort()` discards
- `SKCanvas.DrawUrlAnnotation(rect, url)` adds a link
- `SKDocument.CreateXps(stream, dpi)` writes XPS on Windows

```csharp
internal static class Pages {
    public static IO<Unit> Pdf(float rasterDpi, Stream output, SKSize points, Action<SKCanvas> draw) =>
        (from document in use(() => SKDocument.CreatePdf(output, new SKDocumentPdfMetadata { RasterDpi = rasterDpi }))
         from drawn in IO.lift(() => draw(document.BeginPage(points.Width, points.Height)))
         from ended in IO.lift(document.EndPage)
         from closed in IO.lift(document.Close)
         select closed).Bracket();
}
```
