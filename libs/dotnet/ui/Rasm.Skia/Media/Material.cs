using System.Numerics;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Material {

    // --- [SHADERS]

    internal virtual PaintInputs Inputs => default;

    internal abstract Option<SKShader> Shader(PaintTarget target);

    private static SKShader Pictured(SKRect frame, Action<SKCanvas> draw)
        => PaintCache.Recorded(frame, draw).Using(picture => picture.ToShader(SKShaderTileMode.Decal, SKShaderTileMode.Decal, SKFilterMode.Linear, SKMatrix.Identity, frame));

    private static SKMatrix Placed(SKRect frame, SKRect natural, Option<Matrix3x2> transform)
        => transform.Match(
            Some: held => ((SKMatrix44)new Matrix4x4(held)).Matrix.PostConcat(SKMatrix.CreateTranslation(frame.Left, frame.Top)),
            None: () => ImageFit.Mapping(natural, frame));

    // --- [CASES]

    public sealed record Solid(ColorValue Color) : Material {
        internal override Option<SKShader> Shader(PaintTarget target) => target.Resolve(Color).Map(SkiaColors.SolidShader);
    }

    public sealed record Gradient(ColorRamp Ramp, GradientShape Shape) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Matrix3x2 UnitTransform { get; init; } = Matrix3x2.Identity;

        internal override Option<SKShader> Shader(PaintTarget target)
            => Ramp.Dense(target.Resolve, target.Boundary).Filter(static dense => !dense.IsEmpty).Map(dense => {
                SKRect frame = target.Frame;
                SKMatrix unit = SKMatrix.CreateScaleTranslation(frame.Width, frame.Height, frame.Left, frame.Top);
                SKMatrix local = UnitTransform.IsIdentity
                    ? SKMatrix.Identity
                    : unit.Invert().PostConcat(((SKMatrix44)new Matrix4x4(UnitTransform)).Matrix).PostConcat(unit);
                return Shape.Shader(frame, [.. dense.Map(static stop => stop.Color)], target.Boundary.Destination, [.. dense.Map(static stop => (float)stop.At)], Tile, local);
            });
    }

    public sealed record Drawn : Material {
        private readonly RuntimeEffect<SKShader> _effect;

        private Drawn(RuntimeEffect<SKShader> effect) => _effect = effect;

        internal override PaintInputs Inputs => _effect.Inputs;

        [MethodShape]
        public static Fin<Drawn> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, StyleLength> lengths = default,
            HashMap<string, Material> children = default, HashMap<string, Func<SKRuntimeEffectUniform>> uniforms = default,
            HashMap<string, SKRuntimeEffectChild> nativeChildren = default)
            => RuntimeEffect<SKShader>.Validated(SKRuntimeEffect.CreateShader, static (program, values, effects, local) => program.ToShader(values, effects, local),
                sksl, colors, lengths, children, uniforms, nativeChildren).Map(static effect => new Drawn(effect));

        internal override Option<SKShader> Shader(PaintTarget target)
            => _effect.Bound(target, SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top));
    }

    public sealed record Hatch(ColorValue Color, float Angle, float Spacing, float Width) : Material {
        internal SKPaint Lined(SKColorF color, Option<SKBlender> blend) {
            using SKPathEffect lines = SKPathEffect.Create2DLine(Width, SKMatrix.CreateScale(Spacing, Spacing).PostConcat(SKMatrix.CreateRotationDegrees(Angle)));
            return SkiaColors.Tagged(new SKPaint { IsAntialias = true, PathEffect = lines, Blender = blend.ValueUnsafe() }, color);
        }

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Resolve(Color).Map(color => Lined(color, None).Using(paint => Pictured(target.Frame, canvas => canvas.DrawRect(target.Frame, paint))));
    }

    public sealed record Skin(SKImage Source, SKRectI Center) : Material {
        internal override Option<SKShader> Shader(PaintTarget target) => Pictured(target.Frame, canvas => canvas.DrawImageNinePatch(Source, Center, target.Frame, SKFilterMode.Linear));
    }

    public sealed record Noise(float Frequency, int Octaves) : Material {
        public float Seed { get; init; }
        public bool Turbulent { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) {
            using SKShader noise = Turbulent
                ? SKShader.CreatePerlinNoiseTurbulence(Frequency, Frequency, Octaves, Seed)
                : SKShader.CreatePerlinNoiseFractalNoise(Frequency, Frequency, Octaves, Seed);
            return noise.WithLocalMatrix(SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top));
        }
    }

    public sealed record Image(SKImage Source) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<SKShaderTileMode> Vertical { get; init; }
        public SKSamplingOptions Sampling { get; init; } = new(SKFilterMode.Linear);
        public Option<SKRect> Region { get; init; }
        public Option<Matrix3x2> Transform { get; init; }
        public bool RawSamples { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) {
            SKRect frame = target.Frame;
            SKRect origin = SKRect.Create(frame.Size);
            SKMatrix matrix = Region.Match(
                Some: region => ImageFit.Mapping(region, origin).PostConcat(Placed(frame, origin, Transform)),
                None: () => Placed(frame, Source.Info.Rect, Transform));
            SKShaderTileMode vertical = Vertical.IfNone(Tile);
            SKSamplingOptions effective = !Source.IsTextureBacked && Sampling.Mipmap is not SKMipmapMode.None
                ? new SKSamplingOptions(Sampling.Filter, SKMipmapMode.None)
                : Sampling;
            return Optional(RawSamples ? Source.ToRawShader(Tile, vertical, effective, matrix) : Source.ToShader(Tile, vertical, effective, matrix));
        }
    }

    public sealed record Art(Icon Icon) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override PaintInputs Inputs => new() { Arts = [Icon] };

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Art(Icon).Map(picture => picture.ToShader(Tile, Tile, SKFilterMode.Linear, Placed(target.Frame, picture.CullRect, Transform), picture.CullRect));
    }
}

public closed record GradientShape {

    // --- [SHADER]

    internal abstract SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local);

    private static SKPoint Point(SKRect frame, UnitPoint at) => new(frame.Left + frame.Width * (float)at.X, frame.Top + frame.Height * (float)at.Y);

    private static float Reach(SKRect frame, UnitPoint at) => (Vector2.Max(at.Vector, Vector2.One - at.Vector) * new Vector2(frame.Width, frame.Height)).Length();

    // --- [CASES]

    public sealed record Linear(float Angle) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local) {
            SKMatrix turn = SKMatrix.CreateRotationDegrees(Angle);
            return SKShader.CreateLinearGradient(new SKPoint(-0.5f, 0f), new SKPoint(0.5f, 0f), colors, space, positions, tile,
                SKMatrix.CreateScale(turn.MapRect(frame).Width, 1f).PostConcat(turn).PostConcat(SKMatrix.CreateTranslation(frame.MidX, frame.MidY)).PostConcat(local));
        }
    }

    public sealed record Axial(UnitLine Axis) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateLinearGradient(Point(frame, Axis.From), Point(frame, Axis.To), colors, space, positions, tile, local);
    }

    public sealed record Radial(UnitPoint Center) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateRadialGradient(Point(frame, Center), Reach(frame, Center), colors, space, positions, tile, local);
    }

    public sealed record Sweep(UnitPoint Center, float Start) : GradientShape {
        public float Span { get; init; } = 360f;

        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateSweepGradient(Point(frame, Center), colors, space, positions, tile, Start, Start + Span, local);
    }

    public sealed record Conical(UnitPoint From, Fraction FromRadius, UnitPoint To, Fraction ToRadius) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local)
            => SKShader.CreateTwoPointConicalGradient(Point(frame, From), (float)FromRadius * Reach(frame, From), Point(frame, To), (float)ToRadius * Reach(frame, To),
                colors, space, positions, tile, local);
    }
}

internal sealed record PaintTarget(SKRect Frame, Func<ColorValue, Option<SKColorF>> Resolve, Func<StyleLength, float> Length, Func<Icon, Option<SKPicture>> Art) {
    internal Corners Corners { get; init; } = Corners.Square;
    internal float Clock { get; init; }
    internal Option<SKPoint> Pointer { get; init; }
    internal ColorBoundary Boundary { get; init; } = ColorBoundary.Srgb;
}

internal readonly record struct PaintInputs(bool Timed, bool Pointing, Seq<Icon> Arts) {
    internal bool RequestsHeadroom { get; init; }

    internal static PaintInputs Of(Seq<PaintInputs> parts)
        => parts.Fold(default(PaintInputs), static (left, right) => new(left.Timed || right.Timed, left.Pointing || right.Pointing, left.Arts + right.Arts) {
            RequestsHeadroom = left.RequestsHeadroom || right.RequestsHeadroom,
        });
}
