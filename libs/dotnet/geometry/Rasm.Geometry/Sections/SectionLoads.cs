using System.Collections.Generic;
using System.Numerics;
using MathNet.Numerics.Integration;

namespace Rasm.Geometry.Sections;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct SectionSegment(Complex Start, Complex End) {
    public double HeightAt(double at) => double.Lerp(Start.Imaginary, End.Imaginary, (at - Start.Real) / (End.Real - Start.Real));

    public Option<double> At(double at) => (at - Start.Real) / (End.Real - Start.Real) is >= 0d and <= 1d and var share
        ? Some(double.Lerp(Start.Imaginary, End.Imaginary, share))
        : None;
}

public readonly record struct SectionCover((double At, double Height, double Depth) Start, (double At, double Height, double Depth) End) {
    public (double Height, double Depth) At(double position) {
        double share = (position - Start.At) / (End.At - Start.At);
        return (double.Lerp(Start.Height, End.Height, share), double.Lerp(Start.Depth, End.Depth, share));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SectionLoads {
    private static readonly GaussLegendreRule s_quadrature = new(0d, 1d, 2);

    public static Seq<(TOwner Owner, SectionSegment Edge)> UpperEnvelope<TOwner>(Seq<(TOwner Owner, SectionSegment Edge)> boundaries)
        where TOwner : notnull {
        IOrderedEnumerable<IGrouping<double, (double At, int Index, TOwner Owner, SectionSegment Edge, bool Entering)>> events = boundaries
            .Map(static row => row.Edge.Start.Real > row.Edge.End.Real ? (row.Owner, Edge: new SectionSegment(row.Edge.End, row.Edge.Start)) : row)
            .SelectMany(static (row, index) => Seq(
                (At: row.Edge.Start.Real, Index: index, row.Owner, row.Edge, Entering: true),
                (At: row.Edge.End.Real, Index: index, row.Owner, row.Edge, Entering: false)))
            .Where(static edge => edge.Edge.Start.Real < edge.Edge.End.Real && Complex.IsFinite(edge.Edge.Start) && Complex.IsFinite(edge.Edge.End))
            .GroupBy(static eventAt => eventAt.At).OrderBy(static group => group.Key);
        Seq<(double At, Map<int, (TOwner Owner, SectionSegment Edge)> Active)> sweep = toSeq(events)
            .Scan((At: 0d, Active: Map<int, (TOwner Owner, SectionSegment Edge)>()),
            static (prior, station) => (station.Key, toSeq(station).Fold(prior.Active,
                static (active, change) => change.Entering ? active.Add(change.Index, (change.Owner, change.Edge)) : active.Remove(change.Index)))).Tail.Strict();
        return sweep.Zip(sweep.Tail).Bind(static span => Exposed(span.First.Active.Values, span.First.At, span.Second.At)).Strict();
    }

    private static Seq<(TOwner Owner, SectionSegment Edge)> Exposed<TOwner>(IEnumerable<(TOwner Owner, SectionSegment Edge)> active, double from, double to)
        where TOwner : notnull {
        Seq<(TOwner Owner, SectionSegment Edge)> edges = toSeq(active).Strict();
        return edges switch {
            [] => [],
            [var only] => [Clipped(only, from, to)],
            _ => Cut(),
        };

        Seq<(TOwner Owner, SectionSegment Edge)> Cut() {
            Seq<double> breaks = toSeq(edges.SelectMany((first, index) => edges.Skip(index + 1).Choose(second => {
                double low = first.Edge.HeightAt(from) - second.Edge.HeightAt(from);
                double high = first.Edge.HeightAt(to) - second.Edge.HeightAt(to);
                return (low, high) is ( < 0d, > 0d) or ( > 0d, < 0d) ? Some(double.Lerp(from, to, low / (low - high))) : None;
            })).Append(from).Append(to).Distinct().Order()).Strict();
            return breaks.Zip(breaks.Tail, (start, end) => Clipped(edges.MaxBy(row => row.Edge.HeightAt(double.Lerp(start, end, 0.5d))), start, end)).Strict();
        }

        static (TOwner Owner, SectionSegment Edge) Clipped((TOwner Owner, SectionSegment Edge) row, double start, double end)
            => (row.Owner, new SectionSegment(new(start, row.Edge.HeightAt(start)), new(end, row.Edge.HeightAt(end))));
    }

    public static Seq<(TOwner Owner, double Volume, Complex FirstMoment)> Covered<TOwner>(Seq<(TOwner Owner, SectionSegment Edge)> floor, Seq<SectionCover> cover)
        where TOwner : notnull {
        Seq<SectionCover> strips = toSeq(cover.Filter(static strip => strip.Start.At < strip.End.At).OrderBy(static strip => strip.Start.At)).Strict();
        return toSeq(floor.Bind(row => toSeq(strips.SkipWhile(strip => strip.End.At <= row.Edge.Start.Real)
                .TakeWhile(strip => strip.Start.At < row.Edge.End.Real)).Choose(strip => Between(row.Edge, strip))
            .Map(mass => (row.Owner, mass.Volume, mass.FirstMoment)))
            .AggregateBy(static row => row.Owner, (Volume: 0d, FirstMoment: Complex.Zero),
                static (total, row) => (total.Volume + row.Volume, total.FirstMoment + row.FirstMoment))
            .Select(static row => (row.Key, row.Value.Volume, row.Value.FirstMoment))).Strict();
    }

    private static Option<(double Volume, Complex FirstMoment)> Between(SectionSegment floor, SectionCover cover) {
        double from = double.Max(floor.Start.Real, cover.Start.At);
        double to = double.Min(floor.End.Real, cover.End.At);
        double first = Gap(from);
        double last = Gap(to);
        return (first, last) switch {
            ( <= 0d, <= 0d) => None,
            ( < 0d, > 0d) => Integrated(double.Lerp(from, to, first / (first - last)), to),
            ( > 0d, < 0d) => Integrated(from, double.Lerp(from, to, first / (first - last))),
            _ => Integrated(from, to),
        };

        double Gap(double at) => cover.At(at).Height - floor.HeightAt(at);

        Option<(double Volume, Complex FirstMoment)> Integrated(double start, double end) {
            (double amount, Complex moment) = Sample(0);
            (double additional, Complex other) = Sample(1);
            return amount + additional is > 0d and < double.PositiveInfinity and var volume ? Some((volume, moment + other)) : None;

            (double Volume, Complex FirstMoment) Sample(int index) {
                double at = double.Lerp(start, end, s_quadrature.GetAbscissa(index));
                (double top, double depth) = cover.At(at);
                double bottom = floor.HeightAt(at);
                double weight = (end - start) * (top - bottom) * depth * s_quadrature.GetWeight(index);
                return (weight, weight * new Complex(at, double.Lerp(bottom, top, 0.5d)));
            }
        }
    }
}
