using System.Numerics;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Geometry;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct Load(Complex At, Complex Force) {
    internal bool IsFinite => Complex.IsFinite(At) && Complex.IsFinite(Force);

    public static Fin<Load> Weight(double measure, Complex centroid, double density)
        => Fault.Unless(measure is >= 0d and < double.PositiveInfinity && density is >= 0d and < double.PositiveInfinity && Complex.IsFinite(centroid), GeometryReason.Range, (measure, centroid, density))
            .Map(_ => new Load(centroid, new Complex(0d, -measure * density)));

    public static Fin<Load> Region(Seq<Complex> outline, double density) {
        (double doubled, Complex moment) = outline.Zip(outline.Tail.Add(outline[0])).Fold((Doubled: 0d, Moment: Complex.Zero), static (held, side) => side.First.Cross(side.Second) switch {
            var swept => (held.Doubled + swept, held.Moment + (side.First + side.Second) * swept),
        });
        return Weight(double.Abs(doubled) / 2d, moment / (3d * doubled), density);
    }
}

public sealed record Funicular {
    private Funicular(Seq<Complex> vertices, Seq<Complex> forces) => (Vertices, Forces) = (vertices, forces);

    public Seq<Complex> Vertices { get; }

    public Seq<Complex> Forces { get; }

    public double Horizontal => Forces[0].Real;

    public (Complex At, Complex Force) Start => (Vertices[0], Forces[0]);

    public (Complex At, Complex Force) End => (Vertices[^1], -Forces[^1]);

    public static Fin<Funicular> Through(Seq<Load> loads, Complex start, Complex end, double horizontal)
        => Fault.Unless(loads.ForAll(static load => load.IsFinite), GeometryReason.Range, loads).Bind(_ => Carried(loads, start, end, horizontal));

    internal static Fin<Funicular> Carried(Seq<Load> loads, Complex start, Complex end, double horizontal)
        => (Complex.IsFinite(start) && Complex.IsFinite(end) && double.IsFinite(horizontal), start - end) switch {
            (false, _) => Fault.Of(GeometryReason.Range, (start, end, horizontal)),
            (_, { Real: 0d }) => Fault.Of(GeometryReason.Degenerate, (start, end)),
            (_, var chord) => Kinked(loads.AsSpan(), start, end,
                new Complex(horizontal, (chord.Imaginary * horizontal - loads.Sum(load => (load.At - end).Cross(load.Force))) / chord.Real)),
        };

    private static Fin<Funicular> Kinked(ReadOnlySpan<Load> loads, Complex start, Complex end, Complex reaction) {
        (Complex[] vertices, Complex[] forces) = (new Complex[loads.Length + 2], new Complex[loads.Length + 1]);
        using SpanOwner<double> moments = SpanOwner<double>.Allocate(loads.Length + 1, AllocationMode.Clear);
        (vertices[0], vertices[^1], forces[0]) = (start, end, reaction);
        for (int at = 0; at < loads.Length; at++) {
            (Load load, Complex carried, double moment) = (loads[at], forces[at], moments.Span[at]);
            Complex along = load.Force == Complex.Zero ? Complex.ImaginaryOne * carried : load.Force;
            (vertices[at + 1], forces[at + 1], moments.Span[at + 1]) =
                (load.At + along * ((moment - (load.At - start).Cross(carried)) / along.Cross(carried)), carried + load.Force, moment + (load.At - start).Cross(load.Force));
        }

        return System.Array.FindIndex(vertices, static vertex => !Complex.IsFinite(vertex)) switch {
            < 0 => new Funicular(LanguageExt.Seq.create(vertices), LanguageExt.Seq.create(forces)),
            var broken => Fault.Of(GeometryReason.Degenerate, vertices[broken], broken - 1),
        };
    }
}
