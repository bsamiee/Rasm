using System.Numerics;
using System.Text.Json.Serialization;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonDerivedType(typeof(Specks), nameof(Specks))]
internal abstract partial record LensDirt {
    public abstract PixelPass Soil(PixelExtent extent);

    public sealed record Specks(float Coverage, ShortSideLength Scale, int Seed) : LensDirt {
        public static Specks Default { get; } = new(0.2f, ShortSideLength.Create(0.05f * ReferenceFrame.GreaterSide), 0);

        public override PixelPass Soil(PixelExtent extent)
            => new PixelPass.Generated(extent, new ProceduralField.Spectral(2d, Scale.Pixels(extent), Coverage, NoiseSequence.StarGlare.Seed(Seed)));
    }
}

internal sealed record Bloom(float Size, float Strength, float DirtGain) : IPixelStage<Bloom> {
    public static Bloom Default { get; } = new(0.5f, 0.7f * float.Pow(0.15f, 1.5f), 1f);

    public Option<LensDirt> Dirt { get; init; }

    public static Fin<Option<PixelPass>> Pass(Bloom state, PixelPass input, PassContext context)
        => state.Strength is 0f ? Option<PixelPass>.None
            : Glare.Spread(input, 0f, 0f,
                light => state.Dirt.Fold<PixelPass>(
                    new PixelPass.Filtered(light, new ImageFilter.Bloom((int)float.Log2(float.Max(1f, context.Extent.ShortSide * state.Size)) - 1)),
                    (bloomed, dirt) => Glare.Dirt(bloomed, dirt.Soil(context.Extent), state.DirtGain)),
                BlendingMode.Normal, state.Strength, []);
}

internal sealed record StarGlare(Iris Aperture, ShortSideLength Radius) : IPixelStage<StarGlare> {
    public static StarGlare Default { get; } = new(Iris.Create(6, double.Pi / 3d, 0d, 0d, 1d), ShortSideLength.Create(2f / ReferenceFrame.Height));

    public static Fin<Option<PixelPass>> Pass(StarGlare state, PixelPass input, PassContext context)
        => state.Aperture.Obstruction is 1d ? Option<PixelPass>.None
            : Glare.Spread(input, 0f, 0f,
                light => new PointSpread.Diffraction(state.Aperture, state.Radius.Pixels(context.Extent), context.Working).Convolved(light, context.Extent, WrapMode.Black),
                BlendingMode.Normal, 1f, []);
}

internal sealed record Ghosts(float Threshold, float Knee, int Iterations, float Modulation) : IPixelStage<Ghosts> {
    public static Ghosts Default { get; } = new(1f, 0.1f, 3, 0.25f);

    public static Fin<Option<PixelPass>> Pass(Ghosts state, PixelPass input, PassContext context)
        => Glare.Spread(input, state.Threshold, state.Knee,
            light => new PixelPass.Filtered(light, new ImageFilter.Ghosts(16f / ReferenceFrame.Height * context.Extent.ShortSide / 3f, state.Iterations, state.Modulation)),
            BlendingMode.Add, 1f, []);
}

internal sealed record Halation(float Threshold, float Knee, ShortSideLength Radius, Unicolour Color) : IPixelStage<Halation> {
    public static Halation Default { get; } = new(2f, 1f, ShortSideLength.Create(64f * 0.2f / ReferenceFrame.Height), new Unicolour(ColourSpace.Rgb, 1d, 0x59 / 255d, 0d));

    public static Fin<Option<PixelPass>> Pass(Halation state, PixelPass input, PassContext context)
        => Glare.Spread(input, state.Threshold, state.Knee,
            light => new PixelPass.Filtered(
                new PixelPass.Point(light, new ColorTransform.Affine(Matrix4x4.CreateScale(context.Working.Linear(state.Color).AsVector3()))),
                new ImageFilter.Gaussian(state.Radius.Pixels(context.Extent) / 3d, WrapMode.Clamp)),
            BlendingMode.Add, 1f, []);
}

[SmartEnum<string>]
internal sealed partial class FocusField {
    public static readonly FocusField Uniform = new("uniform", [], static (state, input, context, cap) =>
        new PointSpread.Bokeh(state.Aperture, state.Fringe, new Vector4(cap)).Convolved(input, context.Extent, WrapMode.Clamp).Map(static pass => Some(pass)));
    public static readonly FocusField Depth = new("depth", [GuideRole.Depth], static (state, input, context, cap) =>
        (from depth in context.Guide(GuideRole.Depth)
         from camera in context.Camera
         select (Depth: depth, Camera: camera))
        .Traverse(scene => Bokeh.Depth(input, scene.Depth, state.Aperture, state.Fringe, scene.Camera, cap)).As().Map(static gathered => gathered.Flatten()));
    public static readonly FocusField Curvature = new("curvature", [], static (state, input, context, cap) => state.Focal(input, context.Extent, state.Aspect, 2, cap));
    public static readonly FocusField Tilt = new("tilt", [], static (state, input, context, cap) => state.Focal(input, context.Extent, 0f, 1, cap));

    public Seq<GuideRole> Guides { get; }

    [UseDelegateFromConstructor]
    public partial Fin<Option<PixelPass>> Pass(Defocus state, PixelPass input, PassContext context, float cap);
}

internal sealed record Defocus(
    FocusField Field, ShortSideLength Radius, FieldPlacement Placement, ShortSideLength Extent, float Aspect, ShortSideLength Feather, Iris Aperture, float Fringe) : IPixelStage<Defocus> {
    public static Defocus Default { get; } = new(
        FocusField.Depth, ShortSideLength.Create(0.02f * ReferenceFrame.GreaterSide), FieldPlacement.Default, ShortSideLength.Create(0.15f), 1f, ShortSideLength.Create(0.25f),
        Iris.Create(6, double.Pi / 3d, 1d, 0d, 1d), 0f);

    public static StageNeeds Needs(Defocus state) => new() { Guides = state.Field.Guides };

    public static Fin<Option<PixelPass>> Pass(Defocus state, PixelPass input, PassContext context)
        => state.Field.Pass(state, input, context, (float)state.Radius.Pixels(context.Extent));

    public Fin<Option<PixelPass>> Focal(PixelPass input, PixelExtent extent, float aspect, int power, float cap)
        => from region in aspect > 0f
            ? DistanceField.Ellipse.Validated(new Vector2(Extent / aspect, Extent), 2f).Map(static DistanceField (ellipse) => ellipse)
            : new DistanceField.Box(new Vector2(float.PositiveInfinity, Extent), 0f)
           from focal in Bokeh.Focal(input, Aperture, Fringe, extent, region, DistanceField.Frame(extent, extent.Point(Placement.Center) + new Vector2(0.5f), Placement.Rotation), Feather, power, cap)
           select Some(focal);
}

[SmartEnum<string>]
internal sealed partial class LensDirection {
    public static readonly LensDirection Distort = new("distort", static (distorted, fitted) => (distorted, fitted));
    public static readonly LensDirection Undistort = new("undistort", static (distorted, fitted) => (fitted, distorted));

    [UseDelegateFromConstructor]
    public partial (Projection Output, Projection Input) Paired(Projection distorted, Projection fitted);
}

internal sealed record LensProfile(LensDistortion Lens, double Dispersion, LensDirection Direction, float Fit, Resampling Resampling) : IPixelStage<LensProfile> {
    public static LensProfile Default { get; } = new(LensDistortion.Create(-0.05d, 0d, 0d, 0d, 0d), 0.05d, LensDirection.Distort, 0f, Resampling.Default with { Wrap = WrapMode.Clamp });

    public static Fin<Option<PixelPass>> Pass(LensProfile state, PixelPass input, PassContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where state is not { Lens: { K1: 0d, K2: 0d, P1: 0d, P2: 0d, K3: 0d }, Dispersion: 0d }
            select rendering)
        .Traverse(rendering => (state.Dispersion is 0d
                ? Seq(new WarpSample(state.Map(rendering), Vector4.One))
                : CoordinateMap.Dispersed(context.Integration, state.Lens, state.Dispersion, lens => state.Varied(rendering, lens)))
            .Map(PixelPass (samples) => new PixelPass.Warped(input, samples)))
        .As();

    public CoordinateMap Map(Projection.Rectilinear rendering) => Varied(rendering, Lens);

    private CoordinateMap.Reprojection Varied(Projection.Rectilinear rendering, LensDistortion lens) {
        (Projection output, Projection input) = Direction.Paired(rendering with { Distortion = lens }, new Projection.Fitted(rendering with { Distortion = Lens }, Fit));
        return new CoordinateMap.Reprojection(output, input, System.Numerics.Quaternion.Identity, Resampling.Sampling, Resampling.Edges);
    }
}

internal sealed record AxialAberration(ShortSideLength Radius, Iris Aperture) : IPixelStage<AxialAberration> {
    public static AxialAberration Default { get; } = new(ShortSideLength.Create(20f / ReferenceFrame.Height), Defocus.Default.Aperture);

    public static Fin<Option<PixelPass>> Pass(AxialAberration state, PixelPass input, PassContext context)
        => new PointSpread.Bokeh(state.Aperture, 0d, new Vector4(0.5f, 0f, 1f, 0f) * (float)state.Radius.Pixels(context.Extent)).Convolved(input, context.Extent, WrapMode.Clamp)
            .Map(static pass => Some(pass));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
[JsonDerivedType(typeof(Natural), nameof(Natural))]
[JsonDerivedType(typeof(Outline), nameof(Outline))]
internal abstract partial record Vignette : IPixelStage<Vignette> {
    public static Vignette Default { get; } = new Natural();

    public static Fin<Option<PixelPass>> Pass(Vignette state, PixelPass input, PassContext context)
        => state.Switch((Input: input, Context: context),
            natural: static (run, _) => run.Context.Camera.Bind(static camera => camera.Rectilinear)
                .Map(PixelPass (lens) => new PixelPass.Positional(run.Input, new PositionalOperation.Pull(new SignalLight(Vector4.UnitW, run.Context.Signal.Encode), new PullField.Illumination(lens)))),
            outline: static (run, outline) => Some<PixelPass>(new PixelPass.Positional(run.Input, new PositionalOperation.Pull(
                RampTables.Light(outline.Pull, run.Context),
                new PullField.Coverage(
                    new DistanceField.Placed(
                        new DistanceField.Box(run.Context.Extent.Point(new Vector2(outline.Width, outline.Height) / 2f), outline.Roundness), run.Context.Extent.Point(new Vector2(0.5f)), Angle.Zero),
                    DistanceField.Band(outline.Feather, run.Context.Extent))))));

    public sealed record Natural : Vignette;

    public sealed record Outline(float Width, float Height, float Roundness, ShortSideLength Feather, Unicolour Pull) : Vignette {
        public static new Outline Default { get; } = new(0.8f, 0.8f, 1f, ShortSideLength.Create(0.2f * float.Sqrt(float.Tau) / 3f), new Unicolour(ColourSpace.RgbLinear, 0d, 0d, 0d));
    }
}
