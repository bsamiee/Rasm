using System.Numerics;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record Material {

    // --- [FACTS]

    private static readonly SKSamplingOptions s_sampling = new(SKFilterMode.Linear);

    internal virtual Option<ColorValue> BaseColor => None;

    internal virtual PaintInputs Inputs => default;

    internal virtual Material Opaque => this;

    internal abstract Option<SKShader> Shader(PaintTarget target);

    private static SKShader Pictured(SKRect frame, Action<SKCanvas> draw) {
        using SKPictureRecorder recorder = new();
        draw(recorder.BeginRecording(frame));
        using SKPicture picture = recorder.EndRecording();
        return picture.ToShader(SKShaderTileMode.Decal, SKShaderTileMode.Decal, SKFilterMode.Linear, SKMatrix.Identity, frame);
    }

    private static SKMatrix Placed(SKRect frame, SKRect natural, Option<Matrix3x2> transform)
        => transform.Match(
            Some: held => ((SKMatrix44)new Matrix4x4(held)).Matrix.PostConcat(SKMatrix.CreateTranslation(frame.Left, frame.Top)),
            None: () => ImageFit.Mapping(natural, frame));

    // --- [CASES]

    public sealed record Solid(ColorValue Color) : Material {
        internal override Option<ColorValue> BaseColor => Some(Color);

        internal override Option<SKShader> Shader(PaintTarget target) => target.Resolve(Color).Map(static color => SKShader.CreateColor(color, SKColorSpace.CreateSrgb()));
    }

    public sealed record Gradient(ColorRamp Ramp, GradientShape Shape) : Material {
        internal override Option<SKShader> Shader(PaintTarget target)
            => Ramp.Dense(target.Resolve, ColourSpace.Rgb).Map(dense => Shape.Shader(target.Frame, [.. dense.Map(static stop => stop.Color)], [.. dense.Map(static stop => (float)stop.At)]));
    }

    public sealed record Drawn : Material {
        private readonly RuntimeEffect _effect;

        private Drawn(RuntimeEffect effect) => _effect = effect;

        internal override PaintInputs Inputs => _effect.Inputs;

        public static Fin<Drawn> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, Metric> floats = default, HashMap<string, Material> children = default)
            => RuntimeEffect.Validated(SKRuntimeEffect.CreateShader, sksl, colors, floats, children).Map(static effect => new Drawn(effect));

        internal override Option<SKShader> Shader(PaintTarget target)
            => _effect.Bound(target, SKMatrix.CreateTranslation(-target.Frame.Left, -target.Frame.Top),
                (program, uniforms, children) => program.ToShader(uniforms, children, SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top)));
    }

    public sealed record Glass(bool Clear, Seq<Filter> Backdrop) : Material {
        private static readonly Material s_window = new Solid(new ColorValue.Host(Token.Canvas));

        public Option<float> Refraction { get; init; }

        internal override PaintInputs Inputs => PaintInputs.Of(Backdrop.Map(static filter => filter.Inputs));

        internal override Material Opaque => s_window;

        internal override Option<SKShader> Shader(PaintTarget target) => Opaque.Shader(target);

        internal static float Band(float scale) => 1f / scale;
    }

    public sealed record Hatch(ColorValue Color, float Angle, float Spacing, float Width) : Material {
        internal SKPaint Lined(SKColorF color, Option<SKBlender> blend) {
            using SKPathEffect lines = SKPathEffect.Create2DLine(Width, SKMatrix.CreateScale(Spacing, Spacing).PostConcat(SKMatrix.CreateRotationDegrees(Angle)));
            return new SKPaint { IsAntialias = true, ColorF = color, PathEffect = lines, Blender = blend.ValueUnsafe() };
        }

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Resolve(Color).Map(color => Lined(color, None).Using(paint => Pictured(target.Frame, canvas => canvas.DrawRect(target.Frame, paint))));
    }

    public sealed record Skin(SKImage Source, SKRectI Center) : Material {
        internal override Option<SKShader> Shader(PaintTarget target)
            => Pictured(target.Frame, canvas => canvas.DrawImageNinePatch(Source, Center, target.Frame, SKFilterMode.Linear));
    }

    public sealed record Noise(float Frequency, int Octaves) : Material {
        public float Seed { get; init; }
        public bool Turbulent { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) {
            using SKShader noise = Turbulent ? SKShader.CreatePerlinNoiseTurbulence(Frequency, Frequency, Octaves, Seed) : SKShader.CreatePerlinNoiseFractalNoise(Frequency, Frequency, Octaves, Seed);
            return noise.WithLocalMatrix(SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top));
        }
    }

    public sealed record Image(SKImage Source) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) => Source.ToShader(Tile, Tile, s_sampling, Placed(target.Frame, Source.Info.Rect, Transform));
    }

    public sealed record Art(GlyphSource Glyph) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override PaintInputs Inputs => new(Timed: false, Pointing: false, [Glyph]);

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Art(Glyph).Map(picture => picture.ToShader(Tile, Tile, SKFilterMode.Linear, Placed(target.Frame, picture.CullRect, Transform), picture.CullRect));
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record GradientShape {

    // --- [SHADER]

    internal abstract SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions);

    private static SKPoint Point(SKRect frame, UnitPoint at) => new(frame.Left + frame.Width * (float)at.X, frame.Top + frame.Height * (float)at.Y);

    private static float Reach(SKRect frame, SKPoint from)
        => float.Hypot(float.MaxMagnitude(from.X - frame.Left, frame.Right - from.X), float.MaxMagnitude(from.Y - frame.Top, frame.Bottom - from.Y));

    // --- [CASES]

    public sealed record Linear(float Angle) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions) {
            (float sin, float cos) = MathF.SinCos(float.DegreesToRadians(Angle));
            float reach = (MathF.Abs(cos * frame.Width) + MathF.Abs(sin * frame.Height)) / 2f;
            SKPoint along = new(cos * reach, sin * reach);
            return SKShader.CreateLinearGradient(new SKPoint(frame.MidX, frame.MidY) - along, new SKPoint(frame.MidX, frame.MidY) + along, colors, colorspace: null, positions, SKShaderTileMode.Clamp);
        }
    }

    public sealed record Radial(UnitPoint Center) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions) {
            SKPoint center = Point(frame, Center);
            return SKShader.CreateRadialGradient(center, Reach(frame, center), colors, colorspace: null, positions, SKShaderTileMode.Clamp);
        }
    }

    public sealed record Sweep(UnitPoint Center, float Start) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions)
            => SKShader.CreateSweepGradient(Point(frame, Center), colors, colorspace: null, positions, SKShaderTileMode.Clamp, Start, Start + 360f);
    }

    public sealed record Conical(UnitPoint From, Fraction FromRadius, UnitPoint To, Fraction ToRadius) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions) {
            (SKPoint start, SKPoint end) = (Point(frame, From), Point(frame, To));
            return SKShader.CreateTwoPointConicalGradient(start, (float)FromRadius * Reach(frame, start), end, (float)ToRadius * Reach(frame, end), colors, colorspace: null, positions, SKShaderTileMode.Clamp);
        }
    }
}
