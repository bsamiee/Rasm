using System.Collections.Generic;
using System.Numerics;
using NetTopologySuite.Algorithm;
using NetTopologySuite.Geometries;
using NetTopologySuite.Geometries.Prepared;
using NetTopologySuite.Geometries.Utilities;
using NetTopologySuite.Simplify;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using SuperLinq;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LaidUnit(uint Element, Polygon Face);

internal sealed record LaidUnits(UnitsNet.Length Width, Seq<LaidUnit> Units, Seq<LineString> Middles) {
    private const int Coarsest = 512;
    private const int Finest = 4096;
    private const double Sliver = 0.02;

    private static readonly (int X, int Y)[] s_ways = [(1, 0), (0, 1), (-1, 0), (0, -1)];

    private readonly record struct Crossing(int X, int Y, int Way) {
        internal Crossing Turned(int turns) => this with { Way = (Way + turns) % s_ways.Length };

        internal Crossing Moved(int way) => this with { X = X + s_ways[way % s_ways.Length].X, Y = Y + s_ways[way % s_ways.Length].Y };
    }

    private sealed class Boundaries(uint[] units, float[] edges, int side, bool middles) {
        private static int Wrapped(int at, int side) => (at % side + side) % side;

        private int Texel(Crossing at) => Wrapped(at.Y, side) * side + Wrapped(at.X, side);

        private int Index(Crossing at) => Texel(at) * s_ways.Length + at.Way;

        private Crossing Of(int index) => new(index / s_ways.Length % side, index / s_ways.Length / side, index % s_ways.Length);

        private bool Holds(uint unit, int texel) => units[texel] == unit && (middles || edges[texel] < 0f);

        private bool Crosses(int index) {
            Crossing at = Of(index);
            uint unit = units[Texel(at)];
            return unit is not 0u && Holds(unit, Texel(at)) && !Holds(unit, Texel(at.Moved(at.Way)));
        }

        private Crossing Next(Crossing at) {
            Crossing beside = at.Moved(at.Way + 1);
            Crossing ahead = beside.Moved(at.Way);
            uint unit = units[Texel(at)];
            return (Holds(unit, Texel(beside)), Holds(unit, Texel(ahead))) switch {
                (false, _) => at.Turned(1),
                (true, false) => beside,
                (true, true) => ahead.Turned(3),
            };
        }

        private Vector2 Placed(Crossing at) {
            float inside = edges[Texel(at)];
            float outside = edges[Texel(at.Moved(at.Way))];
            float share = middles || outside < 0f ? float.Clamp((1f + outside - inside) / 2f, 0f, 1f) : inside / (inside - outside);
            (int x, int y) = s_ways[at.Way];
            return new Vector2(at.X + 0.5f + share * x, side - at.Y - 0.5f - share * y) / side;
        }

        internal IEnumerable<(uint Unit, Seq<(Vector2 Place, uint Beyond)> Points)> Traced() {
            bool[] seen = new bool[s_ways.Length * units.Length];
            foreach (int start in Enumerable.Range(0, seen.Length).Where(index => !seen[index] && Crosses(index)))
                yield return (units[start / s_ways.Length], Walked(Of(start), seen));
        }

        private Seq<(Vector2 Place, uint Beyond)> Walked(Crossing start, bool[] seen) {
            ImmutableArray<(Vector2 Place, uint Beyond)>.Builder points = ImmutableArray.CreateBuilder<(Vector2 Place, uint Beyond)>();
            Crossing at = start;
            for (; !seen[Index(at)]; at = Next(at)) {
                seen[Index(at)] = true;
                points.Add((Placed(at), units[Texel(at.Moved(at.Way))]));
            }

            points.Add((Placed(at), points[0].Beyond));
            return toSeq(points.DrainToImmutable());
        }
    }

    // --- [READING]

    internal static IO<(LaidUnits Laid, MaterialMaps Maps)> Read(RhinoDoc doc, MaterialFinish finish, UnitsNet.Length detail)
        => from source in finish.Maps(Some(doc))
           let texels = int.Clamp((int)BitOperations.RoundUpToPowerOf2((uint)double.Ceiling((finish.Width / detail).ToDouble())), Coarsest, Finest)
           from extent in IO.lift(PixelExtent.Validated(texels, texels))
           from maps in MaterialBake.InBackground(source.Read(extent, [material_property.element, material_property.edge_distance, material_property.coat_height]))
           from laid in MaterialBake.InBackground(IO.lift(() => Traced(maps, finish.Width, finish.Formed, detail)))
           select (laid, maps);

    internal static Fin<LaidUnits> Traced(MaterialMaps maps, UnitsNet.Length width, UnitsNet.Length formed, UnitsNet.Length detail)
        => (maps.Plane(material_property.element), maps.Plane(material_property.edge_distance)).Apply((elements, distances) => {
            int side = elements.Extent.Width;
            float texel = (float)formed.Meters / side;
            double tolerance = (detail / width).ToDouble();
            uint[] units = [.. Enumerable.Range(0, side * side).Select(index => (uint)elements[index].X | ((uint)elements[index].Y << 16))];
            float[] edges = [.. Enumerable.Range(0, side * side).Select(index => distances[index].X / texel)];
            return new LaidUnits(width,
                toSeq(new Boundaries(units, edges, side, middles: false).Traced()).Choose(ring => Faced(ring.Points, tolerance).Map(face => new LaidUnit(ring.Unit, face))).Strict(),
                toSeq(new Boundaries(Filled(units, edges, side), edges, side, middles: true).Traced()).Bind(ring => Shared(ring.Unit, ring.Points, tolerance)).Strict());
        }).As().Filter(static laid => !laid.Units.IsEmpty).ToFin(Fault.Of(RhinoReason.Missing, nameof(LaidUnit)));

    private static uint[] Filled(uint[] units, float[] edges, int side) {
        uint[] filled = [.. units.Zip(edges, static (unit, edge) => edge < 0f ? unit : 0u)];
        foreach (int at in Enumerable.Range(0, units.Length).Where(at => filled[at] is 0u).OrderBy(at => edges[at])) {
            filled[at] = Around(at).Where(next => filled[next] is not 0u)
                .Aggregate((Unit: 0u, Edge: float.PositiveInfinity), (nearest, next) => edges[next] < nearest.Edge ? (filled[next], edges[next]) : nearest).Unit;
        }

        return filled;

        IEnumerable<int> Around(int at)
            => from down in Enumerable.Range(side - 1, 3)
               from across in Enumerable.Range(side - 1, 3)
               select (at / side + down) % side * side + (at % side + across) % side;
    }

    private static Option<Polygon> Faced(Seq<(Vector2 Place, uint Beyond)> ring, double tolerance) {
        Seq<Vector2> places = ring.Map(static point => point.Place).Strict();
        Vector2 middle = places.Fold(Vector2.Zero, static (sum, place) => sum + place) / places.Count;
        int corner = Enumerable.Range(0, places.Count - 1).MaxBy(index => Vector2.DistanceSquared(places[index], middle));
        Coordinate[] corners = Thinned(places.Skip(corner) + places.Skip(1).Take(corner), tolerance);
        return Some(corners).Filter(held => places[0] == places[^1] && held.Length > 3 && !Orientation.IsCCW(held))
            .Map(static held => GeometryFactory.Default.CreatePolygon(held)).Filter(face => face.IsValid && face.Area > tolerance * tolerance);
    }

    private static Seq<LineString> Shared(uint unit, Seq<(Vector2 Place, uint Beyond)> ring, double tolerance) {
        Seq<Seq<(Vector2 Place, uint Beyond)>> runs = toSeq(ring.Segment(static (point, before, _) => point.Beyond != before.Beyond)).Map(static run => toSeq(run)).Strict();
        return runs.Zip(runs.Tail.Map(static next => next.Head).Add(None), static (run, next) => (Run: run, Next: next))
            .Filter(row => row.Run[0].Beyond is var beyond && (beyond is 0u || unit < beyond))
            .Map(row => Thinned((row.Run + row.Next.ToSeq()).Map(static point => point.Place), tolerance))
            .Filter(static places => places.Length > 1).Map(static places => GeometryFactory.Default.CreateLineString(places));
    }

    private static Coordinate[] Thinned(Seq<Vector2> places, double tolerance)
        => places.Count switch {
            < 2 => [],
            _ => DouglasPeuckerSimplifier.Simplify(GeometryFactory.Default.CreateLineString([.. places.Map(static place => new Coordinate(place.X, place.Y))]), tolerance).Coordinates,
        };

    // --- [MEASURES]

    internal UnitsNet.Length Joint
        => Width * Quantities.Exact(double.Max(0d, 2d * (1d - Units.Sum(static unit => unit.Face.Area)) / Units.Sum(static unit => unit.Face.Length)));

    internal Seq<(Geometry Unit, Geometry Piece)> Cut(Geometry region) {
        IPreparedGeometry wall = PreparedGeometryFactory.Prepare(region);
        return Units.Bind(unit => Repeated(unit.Face, wall)).Map(unit => (Unit: unit, Piece: wall.Covers(unit) ? unit : Kept(unit, unit.Intersection(region))))
            .Filter(static cut => cut.Piece.Area > Sliver * cut.Unit.Area).Strict();

        static Geometry Kept(Geometry unit, Geometry piece) => piece.Area >= (1d - Sliver) * unit.Area ? unit : piece;
    }

    internal (int Whole, int Cut) Counted(Geometry region)
        => Cut(region).Partition(static cut => ReferenceEquals(cut.Unit, cut.Piece)) switch { var (whole, cut) => (whole.Count, cut.Count) };

    internal Seq<Geometry> Lines(Geometry region, bool middles) {
        IPreparedGeometry wall = PreparedGeometryFactory.Prepare(region);
        return (middles ? Middles : Units.Map<LineString>(static unit => unit.Face.Shell)).Bind(line => Repeated(line, wall))
            .Map(line => wall.Covers(line) ? line : line.Intersection(region)).Filter(static line => line.Length > 0d).Strict();
    }

    private static Seq<Geometry> Repeated(Geometry shape, IPreparedGeometry wall) {
        (Envelope own, Envelope region) = (shape.EnvelopeInternal, wall.Geometry.EnvelopeInternal);
        return (from across in Shifts(region.MinX - own.MaxX, region.MaxX - own.MinX)
                from up in Shifts(region.MinY - own.MaxY, region.MaxY - own.MinY)
                select AffineTransformation.TranslationInstance(across, up).Transform(shape)).Filter(wall.Intersects).Strict();

        static Seq<int> Shifts(double least, double most) => toSeq(Enumerable.Range((int)double.Ceiling(least), int.Max(0, (int)double.Floor(most) - (int)double.Ceiling(least) + 1)));
    }
}
