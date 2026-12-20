using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Rendering;
using SkiaSharp;

namespace Rasm.Presentation.Benchmarks.Plotting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SampleContinuity {
    Continuous = 0,
    Dropouts = 1,
}

public enum PlotWindow {
    Overview = 0,
    Detail = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Plotting))]
public class CurveBenchmarks {
    private const int DetailSamples = 4_096;
    private const int DropoutPeriod = 2_048;
    private const int DropoutStart = 1_984;
    private const float FrameWidth = 1_440f;
    private const float FrameHeight = 480f;

    private Action<SKPathBuilder>? _trace;
    private ulong _expected;

    [Params(32_768, 262_144, 1_048_576)]
    public int Values { get; init; }

    [ParamsAllValues]
    public SampleContinuity Continuity { get; init; }

    [ParamsAllValues]
    public PlotWindow Window { get; init; }

    [GlobalSetup]
    public void Prepare() {
        float[] values = ImmutableCollectionsMarshal.AsArray(
            new DeterministicLcg(DeterministicLcg.DefaultSeed).Generate(Values, (rng, index) => {
                (float noise, DeterministicLcg next) = rng.NextSingle();
                float reading = 18f + 2f * float.Sin(index / 211f) + 0.3f * noise;
                return (Continuity is SampleContinuity.Dropouts && index % DropoutPeriod >= DropoutStart ? float.NaN : reading, next);
            }).Items) ?? throw new InvalidDataException("The sampled curve has no storage.");
        Samples samples = new(values);
        Figure.Curve curve = new(samples);
        AxisRange vertical = samples.Extent.IfNone(static () => throw new InvalidDataException("The sampled curve has no finite extent."));
        AxisRange horizontal = Window switch {
            PlotWindow.Overview => curve.Domain,
            PlotWindow.Detail => AxisRange.Validated(Values / 2f, Values / 2f + DetailSamples).ThrowIfFail(),
        };
        PlotFrame frame = new PlotPlane.Cartesian(new Axis.Linear(horizontal), new Axis.Linear(vertical)).In(SKRect.Create(FrameWidth, FrameHeight));
        Pen pen = new(1f, 12f);
        _trace = path => curve.Edges(path, frame, pen);
        using Outline.Traced traced = Outline.Of(_trace);
        SKRect bounds = traced.Path.Bounds;
        int contours = Contours(traced.Path);
        bool framed = !bounds.IsEmpty && bounds.Left >= -2f && bounds.Right <= FrameWidth + 2f && bounds.Top >= -0.5f && bounds.Bottom <= FrameHeight + 0.5f;
        bool spanned = Window switch {
            PlotWindow.Overview => bounds.Left <= 1f && bounds.Right >= FrameWidth - 4f && bounds.Top <= 1f && bounds.Bottom >= FrameHeight - 1f,
            PlotWindow.Detail => traced.Path.PointCount >= FrameWidth * values.Skip(Values / 2).Take(DetailSamples).Count(float.IsFinite) / DetailSamples
                && bounds.Left <= 1f && bounds.Right >= FrameWidth - 1f,
        };
        bool split = Continuity switch {
            SampleContinuity.Continuous => contours is 1,
            SampleContinuity.Dropouts => Window switch {
                PlotWindow.Overview => contours == Values / DropoutPeriod,
                PlotWindow.Detail => contours >= 2,
            },
        };
        DigestValidator.Require(nameof(Trace), framed && spanned && split);
        _expected = DigestValidator.HashSpan(traced.Path.Points);
    }

    [Benchmark]
    public int Trace() {
        using Outline.Traced traced = Outline.Of(DigestValidator.Required(_trace));
        return traced.Path.PointCount;
    }

    [GlobalCleanup]
    public void Verify() {
        using Outline.Traced traced = Outline.Of(DigestValidator.Required(_trace));
        DigestValidator.RequireEqual(nameof(Trace), _expected, DigestValidator.HashSpan(traced.Path.Points));
    }

    private static int Contours(SKPath path) {
        using SKPath.RawIterator iterator = path.CreateRawIterator();
        SKPoint[] points = new SKPoint[4];
        return Enumerable.Range(0, path.VerbCount)
            .Select(_ => iterator.Next(points))
            .TakeWhile(static verb => verb is not SKPathVerb.Done)
            .Count(static verb => verb is SKPathVerb.Move);
    }
}
