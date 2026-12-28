using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Paint {
    public sealed record Solid(ColorValue Color) : Paint {
        internal override Option<SKShader> Shader(PaintTarget target) => target.Resolve(Color).Map(static color => SKShader.CreateColor(color, SkiaColors.Srgb));
    }

    public sealed record Gradient(ColorRamp Ramp, GradientShape Shape) : Paint {
        public Seq<(ColorValue Color, Fraction At)> Stops { get; init; }
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Matrix3x2 UnitTransform { get; init; } = Matrix3x2.Identity;

        internal override PaintInputs Inputs => new() { RequestsHeadroom = true };

        internal override Option<SKShader> Shader(PaintTarget target) {
            SKMatrix unit = SKMatrix.CreateScaleTranslation(target.Frame.Width, target.Frame.Height, target.Frame.Left, target.Frame.Top);
            SKMatrix local = UnitTransform.IsIdentity || !unit.TryInvert(out SKMatrix inverse)
                ? SKMatrix.Identity
                : inverse.PostConcat(ToMatrix(UnitTransform)).PostConcat(unit);
            return ImageRules.FinitePositive(target.Frame.Size)
                ? Solved(target).Bind(ramp => ramp.Dense(target.Boundary)).Bind(dense => Optional(Shape.Shader(
                    target.Frame, [.. dense.Map(static stop => stop.Color)], target.Boundary.Destination, [.. dense.Map(static stop => (float)stop.At)], Tile, local)))
                : None;
        }

        private Option<ColorRamp> Solved(PaintTarget target)
            => Stops.IsEmpty ? Some(Ramp)
                : Stops.Traverse(stop => target.ResolvePigment(stop.Color).Map(color => new RampStop(color, stop.At))).As().Map(Ramp.WithStops);
    }

    public sealed record Effect : Paint {
        private readonly RuntimeEffect<SKShader> _effect;

        private Effect(RuntimeEffect<SKShader> effect) => _effect = effect;

        [MethodShape]
        public static Fin<Effect> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, LengthProperty> lengths = default,
            HashMap<string, Paint> children = default, HashMap<string, Func<SKRuntimeEffectUniform>> uniforms = default,
            HashMap<string, SKRuntimeEffectChild> nativeChildren = default)
            => RuntimeEffect<SKShader>.Validated(SKRuntimeEffect.CreateShader, static (program, values, effects, local) => program.ToShader(values, effects, local),
                sksl, colors, lengths, children, uniforms, nativeChildren).Map(static effect => new Effect(effect));

        internal override PaintInputs Inputs => _effect.Inputs;

        internal override Option<SKShader> Shader(PaintTarget target)
            => _effect.Bound(target, SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top));
    }

    public sealed record Hatch(ColorValue Color, float Angle, float Spacing, float Width) : Paint {
        private bool Valid => Spacing is > 0f and < float.PositiveInfinity && Width is > 0f and < float.PositiveInfinity && float.IsFinite(Angle);

        internal SKPaint Lined(SKColorF color) {
            using SKPathEffect? lines = Valid ? SKPathEffect.Create2DLine(Width, SKMatrix.CreateScale(Spacing, Spacing).PostConcat(SKMatrix.CreateRotationDegrees(Angle))) : null;
            return SkiaColors.Tagged(new SKPaint { IsAntialias = true, PathEffect = lines }, lines is not null ? color : SKColorF.Empty);
        }

        internal override Option<SKShader> Shader(PaintTarget target)
            => Valid ? target.Resolve(Color).Bind(color => Lined(color).Using(paint => Pictured(target.Frame, canvas => canvas.DrawRect(target.Frame, paint)))) : None;
    }

    public sealed record NinePatch(SKImage Source, SKRectI Center) : Paint {
        public SKFilterMode Sampling { get; init; } = SKFilterMode.Linear;

        internal override Option<SKShader> Shader(PaintTarget target) => Pictured(target.Frame, canvas => Draw(canvas, target.Frame));

        internal void Draw(SKCanvas canvas, SKRect frame, SKPaint? paint = null) {
            SKRectI center = SKRectI.Intersect(Center, Source.Info.Rect);
            if (center.IsEmpty)
                canvas.DrawImage(Source, frame, new SKSamplingOptions(Sampling), paint);
            else
                canvas.DrawImageNinePatch(Source, center, frame, Sampling, paint);
        }
    }

    public sealed record Noise(float Frequency, int Octaves) : Paint {
        public float Seed { get; init; }
        public bool Turbulent { get; init; }
        public Option<SKSizeI> Tile { get; init; }
        public Option<float> VerticalFrequency { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) {
            Func<float, float, int, float, SKSizeI, SKShader> create = Turbulent ? SKShader.CreatePerlinNoiseTurbulence : SKShader.CreatePerlinNoiseFractalNoise;
            return Placed(() => create(Frequency, VerticalFrequency.IfNone(Frequency), Octaves, Seed, Tile.IfNone(SKSizeI.Empty)),
                SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top));
        }
    }

    public sealed record Image(SKImage Source) : Paint {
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
                Some: region => Transform.IsSome ? ImageFit.Mapping(region, origin).PostConcat(Placed(frame, origin, Transform)) : ImageFit.Mapping(region, frame),
                None: () => Placed(frame, Source.Info.Rect, Transform));
            SKShaderTileMode vertical = Vertical.IfNone(Tile);
            SKSamplingOptions effective = RawSamples && Sampling.UseCubic ? new(SKFilterMode.Linear) : Sampling;
            return Optional(RawSamples ? Source.ToRawShader(Tile, vertical, effective, matrix) : Source.ToShader(Tile, vertical, effective, matrix));
        }
    }

    public sealed record Art(Icon Icon) : Paint {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override PaintInputs Inputs => new() { Arts = [Icon] };

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Art(Icon)
                .Filter(static picture => ImageRules.FinitePositive(picture.CullRect.Size))
                .Bind(picture => Optional(picture.ToShader(Tile, Tile, SKFilterMode.Linear, Placed(target.Frame, picture.CullRect, Transform), picture.CullRect)));
    }

    internal virtual PaintInputs Inputs => default;

    internal abstract Option<SKShader> Shader(PaintTarget target);

    private static Option<SKShader> Pictured(SKRect frame, Action<SKCanvas> draw)
        => ImageRules.FinitePositive(frame.Size)
            ? PaintCache.Recorded(frame, draw).Using(picture => Optional(picture.ToShader(SKShaderTileMode.Decal, SKShaderTileMode.Decal, SKFilterMode.Linear, SKMatrix.Identity, frame)))
            : None;

    private static SKMatrix ToMatrix(Matrix3x2 matrix) => new(matrix.M11, matrix.M21, matrix.M31, matrix.M12, matrix.M22, matrix.M32, 0f, 0f, 1f);

    private static SKMatrix Placed(SKRect frame, SKRect natural, Option<Matrix3x2> transform)
        => transform.Match(
            Some: held => ToMatrix(held).PostConcat(SKMatrix.CreateTranslation(frame.Left, frame.Top)),
            None: () => ImageFit.Mapping(natural, frame));

    internal static Option<SKShader> Placed(Func<SKShader?> create, SKMatrix matrix) {
        SKShader? shader = null;
        try {
            shader = create();
            SKShader? placed = shader is null || matrix.IsIdentity ? shader : shader.WithLocalMatrix(matrix);
            if (ReferenceEquals(placed, shader))
                shader = null;
            return Optional(placed);
        } finally {
            shader?.Dispose();
        }
    }
}

public closed record GradientShape {
    public sealed record Linear(float Angle) : GradientShape;

    public sealed record Axial(UnitLine Axis) : GradientShape;

    public sealed record Radial(UnitPoint Center) : GradientShape {
        public Factor Radius { get; init; } = Factor.Unit;
        public Option<UnitPoint> Focus { get; init; }
        public Fraction FocalRadius { get; init; }
    }

    public sealed record Sweep(UnitPoint Center, float Start) : GradientShape {
        public float Span { get; init; } = 360f;
    }

    internal SKShader? Shader(SKRect frame, SKColorF[] colors, SKColorSpace space, float[] positions, SKShaderTileMode tile, SKMatrix local) {
        Vector2 size = new(frame.Width, frame.Height);
        return this switch {
            Linear { Angle: var angle } => Directed(angle),
            Axial { Axis: var axis } => SKShader.CreateLinearGradient(Point(axis.From), Point(axis.To), colors, space, positions, tile, local),
            Radial { Center: var center, Radius: var radius, Focus: var focus, FocalRadius: var inner } => Focused(focus.IfNone(center), inner, center, radius),
            Sweep { Center: var center, Start: var start, Span: var span } => Swept(Point(center), start, span),
        };

        SKPoint Point(UnitPoint at) => new(frame.Left + size.X * (float)at.X, frame.Top + size.Y * (float)at.Y);

        float Reach(UnitPoint at) => (Vector2.Max(at.Vector, Vector2.One - at.Vector) * size).Length();

        SKShader? Directed(float angle) {
            (float sin, float cos) = float.SinCosPi(angle % 360f / 180f);
            Vector2 half = new Vector2(cos, sin) * (Vector2.Dot(Vector2.Abs(new(cos, sin)), size) / 2f);
            return SKShader.CreateLinearGradient((SKPoint)(-half), (SKPoint)half, colors, space, positions, tile, SKMatrix.CreateTranslation(frame.MidX, frame.MidY).PostConcat(local));
        }

        SKShader? Focused(UnitPoint focus, Fraction inner, UnitPoint center, Factor outer)
            => SKShader.CreateTwoPointConicalGradient(
                Point(focus), (float)inner * Reach(focus), Point(center), (float)outer * Reach(center), colors, space, positions, tile, local);

        SKShader? Swept(SKPoint center, float start, float span)
            => SKShader.CreateSweepGradient(center, colors, space, positions, tile, 0f, float.Abs(span),
                SKMatrix.CreateScale(1f, float.CopySign(1f, span), center.X, center.Y).PostConcat(SKMatrix.CreateRotationDegrees(start % 360f, center.X, center.Y)).PostConcat(local));
    }
}

internal sealed record PaintTarget(SKRect Frame, Func<ColorValue, Option<SKColorF>> Resolve, Func<LengthProperty, float> Length, Func<Icon, Option<SKPicture>> Art) {
    internal Func<ColorValue, Option<Unicolour>> ResolvePigment { get; init; } = value => Resolve(value).Map(static color => color.ToUnicolour());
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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Gradient {
    extension(ColorRamp ramp) {
        internal Option<Seq<(Fraction At, SKColorF Color)>> Dense(ColorBoundary boundary) {
            return ramp.Dense(new RampEncoding<SKColorF>(Encoded, Fits) {
                Between = Some<Func<SKColorF, SKColorF, Func<Unicolour, SKColorF>>>((low, high) =>
                    Contained(low) && Contained(high) ? mixed => Encoded(mixed.GamutMapped(boundary.Configuration)) : Encoded),
                Linear = (source, space) => boundary.Encoding.Exists(encoding => encoding == space) && source.Configuration == boundary.Configuration,
            });

            SKColorF Encoded(Unicolour color) {
                SKColorF encoded = boundary.ToWorking(color);
                return encoded.WithAlpha(Fraction.Clamped(encoded.Alpha));
            }

            static bool Contained(SKColorF color) => float.Min(color.Red, float.Min(color.Green, color.Blue)) >= -1f / byte.MaxValue;

            bool Fits(SKColorF low, SKColorF high, SKColorF actual, double amount) {
                Vector4 expected = Vector4.Lerp(Channels(low), Channels(high), (float)amount);
                Vector4 observed = Channels(actual);
                return Near(Vector4.Zero) && Near(Vector4.One);

                bool Near(Vector4 ground) {
                    Vector4 wanted = Composited(expected, ground);
                    Vector4 drawn = Composited(observed, ground);
                    return Vector4.LessThanOrEqualAll(Vector4.Abs(wanted - drawn), Vector4.Max(Vector4.One, Vector4.Max(Vector4.Abs(wanted), Vector4.Abs(drawn))) / byte.MaxValue);
                }

                Vector4 Composited(Vector4 color, Vector4 ground) {
                    Vector4 light = Vector4.Lerp(ground, color with { W = 1f }, color.W);
                    return boundary.IsLinear ? Vector4.CopySign(Vector4.SquareRoot(Vector4.Abs(light)), light) : light;
                }

                static Vector4 Channels(SKColorF color) => new(color.Red, color.Green, color.Blue, color.Alpha);
            }
        }
    }
}
