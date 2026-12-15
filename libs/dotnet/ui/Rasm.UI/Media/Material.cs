using System.Numerics;
using Rasm.UI.Editing.Values;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Material {

    // --- [SHADERS]

    internal virtual PaintInputs Inputs => default;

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

        public static Fin<Drawn> Validated(string sksl, HashMap<string, ColorValue> colors = default, HashMap<string, StyleLength> lengths = default, HashMap<string, Material> children = default)
            => RuntimeEffect.Validated(SKRuntimeEffect.CreateShader, sksl, colors, lengths, children).Map(static effect => new Drawn(effect));

        internal override Option<SKShader> Shader(PaintTarget target)
            => _effect.Bound(target, SKMatrix.CreateTranslation(-target.Frame.Left, -target.Frame.Top),
                (program, uniforms, children) => program.ToShader(uniforms, children, SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top)));
    }

    public sealed record Hatch(ColorValue Color, float Angle, float Spacing, float Width) : Material {
        internal SKPaint Lined(SKColorF color, Option<SKBlender> blend)
            => SKPathEffect.Create2DLine(Width, SKMatrix.CreateScale(Spacing, Spacing).PostConcat(SKMatrix.CreateRotationDegrees(Angle)))
                .Using(lines => new SKPaint { IsAntialias = true, ColorF = color, PathEffect = lines, Blender = blend.ValueUnsafe() });

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Resolve(Color).Map(color => Lined(color, None).Using(paint => Pictured(target.Frame, canvas => canvas.DrawRect(target.Frame, paint))));
    }

    public sealed record Skin(SKImage Source, SKRectI Center) : Material {
        internal override Option<SKShader> Shader(PaintTarget target) => Pictured(target.Frame, canvas => canvas.DrawImageNinePatch(Source, Center, target.Frame, SKFilterMode.Linear));
    }

    public sealed record Noise(float Frequency, int Octaves) : Material {
        public float Seed { get; init; }
        public bool Turbulent { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target)
            => (Turbulent ? SKShader.CreatePerlinNoiseTurbulence(Frequency, Frequency, Octaves, Seed) : SKShader.CreatePerlinNoiseFractalNoise(Frequency, Frequency, Octaves, Seed))
                .Using(noise => noise.WithLocalMatrix(SKMatrix.CreateTranslation(target.Frame.Left, target.Frame.Top)));
    }

    public sealed record Image(SKImage Source) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override Option<SKShader> Shader(PaintTarget target) => Source.ToShader(Tile, Tile, new SKSamplingOptions(SKFilterMode.Linear), Placed(target.Frame, Source.Info.Rect, Transform));
    }

    public sealed record Art(Icon Icon) : Material {
        public SKShaderTileMode Tile { get; init; } = SKShaderTileMode.Clamp;
        public Option<Matrix3x2> Transform { get; init; }

        internal override PaintInputs Inputs => new(Timed: false, Pointing: false, [Icon]);

        internal override Option<SKShader> Shader(PaintTarget target)
            => target.Art(Icon).Map(picture => picture.ToShader(Tile, Tile, SKFilterMode.Linear, Placed(target.Frame, picture.CullRect, Transform), picture.CullRect));
    }
}

public closed record GradientShape {

    // --- [SHADER]

    internal abstract SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions);

    private static SKPoint Point(SKRect frame, UnitPoint at) => new(frame.Left + frame.Width * (float)at.X, frame.Top + frame.Height * (float)at.Y);

    private static float Reach(SKRect frame, UnitPoint at) => (Vector2.Max(at.Vector, Vector2.One - at.Vector) * new Vector2(frame.Width, frame.Height)).Length();

    // --- [CASES]

    public sealed record Linear(float Angle) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions) {
            SKMatrix turn = SKMatrix.CreateRotationDegrees(Angle);
            return SKShader.CreateLinearGradient(new SKPoint(-0.5f, 0f), new SKPoint(0.5f, 0f), colors, colorspace: null, positions, SKShaderTileMode.Clamp,
                SKMatrix.CreateScale(turn.MapRect(frame).Width, 1f).PostConcat(turn).PostConcat(SKMatrix.CreateTranslation(frame.MidX, frame.MidY)));
        }
    }

    public sealed record Radial(UnitPoint Center) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions)
            => SKShader.CreateRadialGradient(Point(frame, Center), Reach(frame, Center), colors, colorspace: null, positions, SKShaderTileMode.Clamp);
    }

    public sealed record Sweep(UnitPoint Center, float Start) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions)
            => SKShader.CreateSweepGradient(Point(frame, Center), colors, colorspace: null, positions, SKShaderTileMode.Clamp, Start, Start + 360f);
    }

    public sealed record Conical(UnitPoint From, Fraction FromRadius, UnitPoint To, Fraction ToRadius) : GradientShape {
        internal override SKShader Shader(SKRect frame, SKColorF[] colors, float[] positions)
            => SKShader.CreateTwoPointConicalGradient(Point(frame, From), (float)FromRadius * Reach(frame, From), Point(frame, To), (float)ToRadius * Reach(frame, To), colors, colorspace: null,
                positions, SKShaderTileMode.Clamp);
    }
}
