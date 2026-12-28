using System.ComponentModel;
using NetTopologySuite.Geometries;
using NetTopologySuite.Geometries.Prepared;
using NetTopologySuite.Geometries.Utilities;
using NetTopologySuite.Operation.Linemerge;
using NetTopologySuite.Triangulate;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Planting(Plane Ground, LengthUnit Units, params Seq<(Point3d At, Plant Plant)> Specimens) {
    public Seq<(Plant Plant, int Count)> Schedule
        => toSeq(Specimens.GroupBy(static row => row.Plant).Select(static group => (group.Key, group.Count()))).Strict();

    [Description("Touching crowns share an outline. Each visible part keeps its pen. Each stem, fill and symbol remains")]
    public Fin<DrawingMarks> Plan(StyleMetrics style, bool merge = true)
        => Marks(style, Ground, static (plant, pen) => plant.Plan(pen)).Map(rows => {
            DrawingMarks all = rows.Fold(new DrawingMarks(), static (held, next) => held + next);
            return merge ? all with {
                Key = toSeq(all.Key.DistinctBy(static entry => entry.Name, StringComparer.Ordinal)).Strict(),
                Strokes = Joined(rows.Choose(static row => row.Strokes.Head)) + rows.Bind(static row => row.Strokes.Tail),
            } : all;
        });

    public Fin<DrawingMarks> Elevation(StyleMetrics style, Plane frame)
        => Marks(style, frame, static (plant, pen) => plant.Elevation(pen)).Map(static rows => rows.Fold(new DrawingMarks(), static (held, next) => held + next));

    private Fin<Seq<DrawingMarks>> Marks(StyleMetrics style, Plane frame, Func<Plant, StyleMetrics, Fin<DrawingMarks>> draw)
        => Calls.Each(Specimens, Fin<DrawingMarks> (row, index) => frame.ClosestParameter(row.At, out double x, out double y)
            ? draw(row.Plant, style).Map(marks => marks.Moved(style.Scale.ToPaper(Quantities.From(x, Units)), style.Scale.ToPaper(Quantities.From(y, Units))))
            : Fault.Of(RhinoReason.Invalid, frame, index));

    private static Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> Joined(
        Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> rims) {
        Seq<(StrokeStyle Pen, NetTopologySuite.Geometries.Geometry Region)> layers = toSeq(rims.Filter(static rim => rim.Points.Count > 2).GroupBy(static rim => rim.Style))
            .Map(static group => (group.Key, GeometryFactory.Default.BuildGeometry(group.Select(static rim => Crown(rim.Points))).Union())).Strict();
        Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> open = rims.Filter(static rim => rim.Points.Count <= 2);
        return layers.IsEmpty ? open : Outlines();

        Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> Outlines() {
            NetTopologySuite.Geometries.Geometry outline = GeometryFactory.Default.BuildGeometry(layers.Map(static layer => layer.Region)).Union().Boundary;
            return layers.Fold((Remaining: outline, Strokes: open), (held, layer) => {
                LineMerger parts = new();
                bool last = layer.Pen == layers[^1].Pen;
                parts.Add(last ? held.Remaining : held.Remaining.Intersection(layer.Region));
                Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> strokes = toSeq(parts.GetMergedLineStrings())
                    .Map(line => (layer.Pen, toSeq(line.Coordinates).Map(static point =>
                        (UnitsNet.Length.FromMillimeters(point.X), UnitsNet.Length.FromMillimeters(point.Y))).Strict())).Strict();
                return (Remaining: last ? held.Remaining : held.Remaining.Difference(layer.Region), Strokes: held.Strokes + strokes);
            }).Strokes;
        }

        static NetTopologySuite.Geometries.Geometry Crown(Seq<(UnitsNet.Length X, UnitsNet.Length Y)> line) {
            Seq<Coordinate> points = line.Map(static at => new Coordinate(at.X.Millimeters.ToDouble(), at.Y.Millimeters.ToDouble())).Strict();
            Coordinate[] ring = points[0].Equals2D(points[^1]) ? [.. points] : [.. points, points[0]];
            return GeometryFixer.Fix(GeometryFactory.Default.CreatePolygon(ring));
        }
    }

    [Description("Elevation silhouettes facing the eye, their feet at the planting sites. Sources name the specimen for each face")]
    public IO<Shapes<Brep>> Cards(Tolerances tolerances, StyleMetrics style, Point3d eye)
        => from drawings in IO.lift(Calls.Each(Specimens, (row, index) => row.Plant.Elevation(style).Map(marks => {
            Vector3d across = Vector3d.CrossProduct(Ground.ZAxis, eye - row.At);
            Plane frame = new(row.At, across.IsTiny() ? Ground.XAxis : across, Ground.ZAxis);
            return marks.Strokes.Map(stroke => (Index: index, Points: stroke.Points.Map(at =>
                frame.PointAt(Quantities.As(style.Scale.ToModel(at.X), Units), Quantities.As(style.Scale.ToModel(at.Y), Units))).Strict())).Strict();
        })))
           let lines = drawings.Flatten().Strict()
           from cards in Scopes.Transfer(lines.Map(line =>
               Scopes.Acquired(Calls.Of(() => new PolylineCurve(line.Points[0].DistanceTo(line.Points[^1]) <= tolerances.Absolute
                        ? line.Points.Init.Add(line.Points[0]) : line.Points.Add(line.Points[0]))))
                   .Bind(rim => Calls.Many(() => Brep.CreatePlanarBreps(rim, tolerances.Absolute))).Bracket()))
           select new Shapes<Brep>(cards.Flatten().Strict()) { Sources = cards.Zip(lines, static (faces, line) => faces.Map(_ => Seq(line.Index))).Flatten().Strict() };

    [Description("One mesh of tapered branches per specimen. Growth takes height, crown and stem diameters, clear stem and specimen number. Stations are in meters, Z up, parents counted from one")]
    public IO<Shapes<Mesh>> Trees(int sides, Func<UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, UnitsNet.Length, int, Fin<Seq<(System.Numerics.Vector3 Position, float Radius, uint Parent)>>> grow)
        => from divided in IO.lift(Fault.Unless(sides >= 3, RhinoReason.OutOfRange, sides))
           let scale = Quantities.As(UnitsNet.Length.FromMeters(1), Units)
           let ring = toSeq(Enumerable.Range(0, sides)).Map(side => double.SinCosPi(2d * side / sides)).Strict()
           from trees in Scopes.Transfer(Specimens.Map((row, index) =>
               from stations in IO.lift(() => grow(row.Plant.Height, row.Plant.Crown, row.Plant.Stem, row.Plant.ClearStem, index))
               let places = stations.Map(station => (At: row.At + scale * (station.Position.X * Ground.XAxis + station.Position.Y * Ground.YAxis + station.Position.Z * Ground.ZAxis),
                   Radius: scale * station.Radius, station.Parent)).Strict()
               from tree in Scopes.Transfer(static () => new Mesh(), mesh => Calls.Of(() => {
                   mesh.Vertices.UseDoublePrecisionVertices = true;
                   _ = places.Filter(static end => end.Parent > 0u).Iter(end => {
                       (Point3d at, double radius, _) = places[(int)end.Parent - 1];
                       Plane plane = new(at, end.At - at);
                       int first = mesh.Vertices.Count;
                       _ = ring.Iter(turn => {
                           (double sine, double cosine) = turn;
                           Vector3d radial = cosine * plane.XAxis + sine * plane.YAxis;
                           _ = mesh.Vertices.Add(at + radius * radial);
                           _ = mesh.Vertices.Add(end.At + end.Radius * radial);
                       });
                       _ = mesh.Faces.AddFaces(Enumerable.Range(0, sides).Select(side => {
                           int here = first + 2 * side;
                           int next = first + 2 * ((side + 1) % sides);
                           return new MeshFace(here, next, next + 1, here + 1);
                       }));
                   });
                   _ = mesh.Normals.ComputeNormals();
                   return mesh;
               }))
               select tree))
           select Shapes<Mesh>.Corresponding(trees);

    // --- [SCATTER]

    [Description("Density gives the share to keep at a model point. Each site fits a crown of twice its radius. Neighbours in the Delaunay triangulation take different kinds")]
    public static IO<Planting> Scatter(Tolerances tolerances, PlanarFigure region, LengthUnit units, Rasm.Geometry.PointDistribution distribution,
        Seq<Plant> stock, Func<Point3d, double> density, UnitsNet.Length clearance, float contact = 1f)
        => from shape in region.Polygonal(tolerances)
           let bounds = shape.EnvelopeInternal
           let center = new System.Numerics.Vector2((float)bounds.Centre.X, (float)bounds.Centre.Y)
           from sites in distribution((float)double.Max(bounds.Width, bounds.Height), center, (float)Quantities.As(clearance, units), contact)
           let inside = PreparedGeometryFactory.Prepare(shape)
           let candidates = toSeq(sites.Map(static site => (At: new Coordinate(site.Site.X, site.Site.Y), site.Radius, site.Draws))
               .Filter(site => inside.Covers(shape.Factory.CreatePoint(site.At)))
               .Filter(site => {
                   double share = density(region.World(site.At));
                   return share >= 1d || share > site.Draws.Z;
               })
               .Filter(site => stock.Exists(plant => Quantities.As(plant.Crown, units) <= 2d * site.Radius))
               .DistinctBy(static site => site.At)).Strict()
           let adjacent = Neighbours(candidates.Map(static site => site.At))
           let placed = candidates.Fold(HashMap<Coordinate, Plant>(), (held, site) => {
               Seq<Plant> choices = stock.Filter(plant => Quantities.As(plant.Crown, units) <= 2d * site.Radius
                   && !adjacent[site.At].Any(other => held.Find(other).Exists(next => string.Equals(next.Kind, plant.Kind, StringComparison.Ordinal)))).Strict();
               return choices.IsEmpty ? held : held.Add(site.At, choices[int.Min(choices.Count - 1, (int)(site.Draws.W * choices.Count))]);
           })
           select new Planting(region.Plane, units, candidates.Choose(site => placed.Find(site.At).Map(plant => (region.World(site.At), plant))).Strict());

    private static ILookup<Coordinate, Coordinate> Neighbours(Seq<Coordinate> sites) {
        Seq<(Coordinate From, Coordinate To)> pairs = sites switch {
            [] or [_] => [],
            [var first, var second] => [(first, second)],
            _ => Edges(),
        };
        return pairs.Bind(static pair => Seq(pair, (From: pair.To, To: pair.From))).ToLookup(static pair => pair.Item1, static pair => pair.Item2);

        Seq<(Coordinate From, Coordinate To)> Edges() {
            DelaunayTriangulationBuilder builder = new();
            builder.SetSites(sites.ToArray());
            NetTopologySuite.Geometries.Geometry edges = builder.GetEdges(GeometryFactory.Default);
            return toSeq(Enumerable.Range(0, edges.NumGeometries).Select(edges.GetGeometryN).OfType<LineString>()
                .Select(static edge => (edge.StartPoint.Coordinate, edge.EndPoint.Coordinate)));
        }
    }
}
