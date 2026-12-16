using System.Drawing;
using System.Drawing.Imaging;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Darkroom.Queue;
using Metal;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rhino.Display;
using SkiaSharp;

namespace Darkroom.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class RenderPicture {

    // --- [VIEWPORT]

    public static Func<Size, IO<TextureLease>> Shown(DarkroomState room, GradedFrame frame, PictureKind kind)
        => size => IO.lift(PixelExtent.Validated(size.Width, size.Height)).Bind(extent => kind switch {
            PictureKind.Graded => Pictured(frame, room.Stack, extent),
            PictureKind.Plain => Pictured(frame, EffectChain.Empty, extent),
            PictureKind.Stops => IO.lift(FalseColored(room.Stack)).Bind(stack => Pictured(frame, stack, extent)),
            PictureKind.Keyed { Key: var key, Against: var against } => frame.Run(room.Stack, extent, key, against switch {
                CompareSide.Plain => Some<FramePicture>(EffectChain.Empty),
                CompareSide.Channel { Source: var source } => Some<FramePicture>(source),
                CompareSide.Model => None,
            }),
        });

    // --- [TILES]

    public static IO<SKImage> Of(DarkroomState room, Fin<EffectChain> stack, SKSizeI size)
        => (from frame in IO.lift(room.Picture.Frame.ToFin(Fault.Of(RhinoReason.Missing, nameof(PictureReading.Frame))))
            from chain in IO.lift(stack)
            from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
            from texture in use(Pictured(frame, chain, extent))
            from image in Read(texture.Texture, size)
            select image).Bracket();

    public static IO<SKImage> Of(DarkroomState room, QueuedRender entry, SKSizeI size)
        => KeptFrames.Find(room.Document, entry.Id, room.View.Entry.Filter(id => id == entry.Id).Map(_ => room.View.Moment).IfNone(0), KeptSize.Picture).Bind(found => found.Match(
                Some: kept => from frame in use(() => kept)
                              from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
                              from texture in use(Pictured(frame, room.Stack, extent))
                              from read in Read(texture.Texture, size)
                              select read,
                None: () => Viewports.With(room.Document, entry.View.Target, row =>
                    use(IO.lift(() => Optional(new ViewCapture {
                        Width = size.Width,
                        Height = size.Height,
                        ScaleScreenItems = false,
                        DrawAxes = false,
                        DrawGrid = false,
                        DrawGridAxes = false,
                    }.CaptureToBitmap(row.View)).ToFin(Fault.Of(RhinoReason.Missing, entry.View)))).Bind(static bitmap => IO.lift(Imaged(bitmap))))))
            .Bracket();

    public static IO<SKImage> Film(DarkroomState room, Effect effect, SKSizeI size)
        => (from before in use(Of(room, room.Stack.Applied(new EffectEdit.Remove(effect.Id)), size))
            from after in use(Of(room, room.Stack.Applied(new EffectEdit.Replace(effect)), size))
            from film in IO.lift(() => Amplified(before, after, size))
            select film).Bracket();

    internal static IO<SKImage> Read(IMTLTexture texture, SKSizeI size) => IO.lift(() => Copied(texture, size));

    private static IO<TextureLease> Pictured(GradedFrame frame, EffectChain stack, PixelExtent extent) => frame.Run(stack, extent, []).Map(static ran => ran.Picture);

    // --- [PIXELS]

    private static Fin<EffectChain> FalseColored(EffectChain stack)
        => stack.Effects.Choose(static effect => effect is Effect<ImageFormation> formation ? Some(formation) : None).Head.Match(
            Some: formation => stack.Applied(new EffectEdit.Replace(formation with { State = formation.State with { View = formation.State.View.FalseColored() } })),
            None: () => EffectCatalog.Standard.Kinds.Choose(static kind => kind is EffectKind<ImageFormation> formation ? Some(formation) : None).Head
                .ToFin(Fault.Of(RhinoReason.Missing, typeof(ImageFormation)))
                .Bind(kind => stack.Applied(new EffectEdit.Insert(new Effect<ImageFormation>(kind.Id, kind, kind.State with { View = kind.State.View.FalseColored() })))));

    private static Fin<SKImage> Copied(IMTLTexture texture, SKSizeI size) {
        SKImageInfo info = new(size.Width, size.Height, SKColorType.RgbaF32, SKAlphaType.Premul, SKColorSpace.CreateSrgb());
        float[] pixels = GC.AllocateUninitializedArray<float>(checked(size.Width * size.Height * 4));
        fixed (float* first = pixels) {
            texture.GetBytes((nint)first, (nuint)info.RowBytes, new MTLRegion(new MTLOrigin(0, 0, 0), new MTLSize(size.Width, size.Height, 1)), 0);
            return Optional(SKImage.FromPixelCopy(info, (nint)first, info.RowBytes)).ToFin(Fault.Of(RhinoReason.Missing, size));
        }
    }

    private static Fin<SKImage> Imaged(Bitmap bitmap) {
        BitmapData rows = bitmap.LockBits(new Rectangle(0, 0, bitmap.Width, bitmap.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
        Option<SKImage> image = Optional(SKImage.FromPixelCopy(new SKImageInfo(bitmap.Width, bitmap.Height, SKColorType.Bgra8888, SKAlphaType.Premul), rows.Scan0, rows.Stride));
        bitmap.UnlockBits(rows);
        return image.ToFin(Fault.Of(RhinoReason.Missing, bitmap.Size));
    }

    private static Fin<SKImage> Amplified(SKImage before, SKImage after, SKSizeI size) {
        SKImageInfo info = new(size.Width, size.Height, SKColorType.Rgba8888, SKAlphaType.Premul);
        using SKSurface difference = SKSurface.Create(info);
        using SKPaint subtracted = new() { BlendMode = SKBlendMode.Difference };
        difference.Canvas.DrawImage(before, 0f, 0f, SKSamplingOptions.Default);
        difference.Canvas.DrawImage(after, 0f, 0f, SKSamplingOptions.Default, subtracted);
        using SKImage differed = difference.Snapshot();
        using SKPixmap held = differed.PeekPixels();
        uint[] lit = GC.AllocateUninitializedArray<uint>(held.Width * held.Height);
        TensorPrimitives.BitwiseAnd(MemoryMarshal.Cast<byte, uint>(held.GetPixelSpan()), 0x00FFFFFFu, lit);
        float gain = TensorPrimitives.Max(MemoryMarshal.AsBytes(lit.AsSpan())) switch {
            0 => 1f,
            var peak => byte.MaxValue / (float)peak,
        };
        using SKSurface scaled = SKSurface.Create(info);
        using SKPaint lifted = new() {
            ColorFilter = SKColorFilter.CreateColorMatrix([gain, 0f, 0f, 0f, 0f, 0f, gain, 0f, 0f, 0f, 0f, 0f, gain, 0f, 0f, 0f, 0f, 0f, 1f, 0f]),
        };
        scaled.Canvas.DrawImage(differed, 0f, 0f, SKSamplingOptions.Default, lifted);
        return Optional(scaled.Snapshot()).ToFin(Fault.Of(RhinoReason.Missing, size));
    }
}
