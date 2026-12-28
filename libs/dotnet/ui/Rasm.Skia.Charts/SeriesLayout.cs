using System.Numerics;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly union Marks(Figure, Seq<Observation>);

internal closed record SeriesLayout {
    internal sealed record Given(Marks Marks) : SeriesLayout;

    internal sealed record Treemap(Hierarchy Root, float Inner, float Outer) : SeriesLayout;

    internal sealed record Tree(Hierarchy Root, PhysicalAxis Along) : SeriesLayout;

    internal sealed record Sankey(Seq<Flow> Flows, Fraction Width, Fraction Gap) : SeriesLayout;

    internal sealed record Chord(Seq<Flow> Flows, Option<Seq<Key>> Groups, Fraction Gap, Fraction Inner) : SeriesLayout;

    internal sealed record Hexbins(Seq<Vector2> Points, Factor Radius) : SeriesLayout;

    internal sealed record Contours(Figure.Field Field, Seq<float> Thresholds) : SeriesLayout;

    internal sealed record Triangulation(Seq<Vector2> Sites, TriangulationPart Part) : SeriesLayout;

    internal sealed record Voronoi(Seq<Vector2> Sites) : SeriesLayout;

    internal sealed record Dodged(PhysicalAxis Along, Seq<float> Values, Factor Radius) : SeriesLayout;

    internal sealed record Jittered(PhysicalAxis Along, Seq<float> Values, Factor Width, int Seed) : SeriesLayout;

    private static readonly FastConcurrentLru<(SeriesLayout Layout, PlotFrame Frame), Fin<Marks>> s_placed = new(capacity: 128);

    internal bool Measured
        => this switch {
            Treemap or Tree or Sankey or Chord => false,
            Given or Hexbins or Contours or Triangulation or Voronoi or Dodged or Jittered => true,
        };

    internal Fin<Marks> In(PlotFrame frame)
        => this is Given { Marks: var given } ? given : s_placed.GetOrAdd((this, frame), static key => key.Layout switch {
            Given { Marks: var marks } => marks,
            Treemap map => map.Root.Treemap(key.Frame, map.Inner, map.Outer).Map(static cells => (Marks)cells),
            Tree tree => (Marks)tree.Root.Tree(key.Frame, tree.Along),
            Sankey sankey => Flows.Sankey(key.Frame, sankey.Flows, sankey.Width, sankey.Gap).Map(static placed => (Marks)placed),
            Chord chord => Flows.Chord(key.Frame.Plane, chord.Flows, chord.Groups, chord.Gap, chord.Inner).Map(static placed => (Marks)placed),
            Hexbins bins => (Marks)Densities.Hexbins(key.Frame, bins.Points, bins.Radius),
            Contours contours => (Marks)Densities.Contours(key.Frame.Plane, contours.Field, contours.Thresholds),
            Triangulation mesh => (Marks)mesh.Part.Placed(key.Frame, mesh.Sites),
            Voronoi cells => (Marks)Meshes.Voronoi(key.Frame, cells.Sites),
            Dodged dodged => (Marks)Distributions.Dodged(key.Frame, dodged.Along, dodged.Values, dodged.Radius),
            Jittered jittered => (Marks)Distributions.Jittered(key.Frame, jittered.Along, jittered.Values, jittered.Width, jittered.Seed),
        });

    internal Reach Reached(PhysicalAxis along) {
        return this switch {
            Given { Marks: var marks } => marks switch {
                null => Reach.Empty,
                Figure figure => figure.Reached(along),
                Seq<Observation> observations => observations.Fold(Reach.Empty, (reach, held) => reach.Joined(held.Reached(along))),
            },
            Hexbins { Points: var points } => Spanned(points),
            Triangulation { Sites: var sites } => Spanned(sites),
            Voronoi { Sites: var sites } => Spanned(sites),
            Dodged { Values: var values } dodged when dodged.Along == along => Reach.Of([.. values]),
            Jittered { Values: var values } jittered when jittered.Along == along => Reach.Of([.. values]),
            Dodged or Jittered or Contours or Treemap or Tree or Sankey or Chord => Reach.Empty,
        };

        Reach Spanned(Seq<Vector2> points) => Reach.Of([.. points.Map(along.Of)]);
    }
}
