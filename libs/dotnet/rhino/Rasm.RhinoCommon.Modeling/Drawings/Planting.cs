using System.ComponentModel;
using NetTopologySuite.Geometries;
using NetTopologySuite.Geometries.Prepared;
using NetTopologySuite.Triangulate;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Drawings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Planting(Plane Ground, LengthUnit Units, params Seq<(Point3d At, Plant Plant)> Specimens) {
    public Seq<(Plant Plant, int Count)> Schedule
        => toSeq(Specimens.GroupBy(static row => row.Plant).Select(static group => (group.Key, group.Count()))).Strict();

    [Description("Crowns with the same pen join across their shared area. Each stem, fill and symbol remains")]
    public Fin<DrawingMarks> Plan(StyleMetrics style, bool merge = true)
        => Marks(style, Ground, static (plant, pen) => plant.Plan(pen)).Map(rows => {
            DrawingMarks all = rows.Fold(new DrawingMarks(), static (held, next) => held + next);
            return merge ? all with {
                Key = toSeq(all.Key.DistinctBy(static entry => entry.Name)).Strict(),
                Strokes = toSeq(rows.Choose(static row => row.Strokes.Head).GroupBy(static rim => rim.Style))
                    .Bind(group => Joined(toSeq(group.Select(static rim => rim.Points))).Map(points => (group.Key, points)))
                    + rows.Bind(static row => row.Strokes.Tail),
            } : all;
        });

    public Fin<DrawingMarks> Elevation(StyleMetrics style, Plane frame)
        => Marks(style, frame, static (plant, pen) => plant.Elevation(pen)).Map(static rows => rows.Fold(new DrawingMarks(), static (held, next) => held + next));

    private Fin<Seq<DrawingMarks>> Marks(StyleMetrics style, Plane frame, Func<Plant, StyleMetrics, Fin<DrawingMarks>> draw)
        => Calls.Each(Specimens, Fin<DrawingMarks> (row, index) => frame.ClosestParameter(row.At, out double x, out double y)
            ? draw(row.Plant, style).Map(marks => marks.Moved(style.Scale.ToPaper(Quantities.From(x, Units)), style.Scale.ToPaper(Quantities.From(y, Units))))
            : Fault.Of(RhinoReason.Invalid, frame, index));

    private static Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> Joined(Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> rims) {
        Seq<Polygon> regions = rims.Map(static line => {
            Seq<Coordinate> points = line.Map(static at => new Coordinate(at.X.Millimeters.ToDouble(), at.Y.Millimeters.ToDouble())).Strict();
            Coordinate[] ring = points[0].Equals2D(points[^1]) ? [.. points] : [.. points, points[0]];
            return GeometryFactory.Default.CreatePolygon(ring);
        }).Strict();
        NetTopologySuite.Geometries.Geometry boundary = GeometryFactory.Default.CreateMultiPolygon([.. regions]).Union().Boundary;
        return toSeq(Enumerable.Range(0, boundary.NumGeometries)).Map(boundary.GetGeometryN)
                .Map(static line => toSeq(line.Coordinates).Map(static point => (UnitsNet.Length.FromMillimeters(point.X), UnitsNet.Length.FromMillimeters(point.Y))).Strict()).Strict();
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
               (from rim in Scopes.Acquired(Calls.Of(() => new PolylineCurve(line.Points[0].DistanceTo(line.Points[^1]) <= tolerances.Absolute
                        ? line.Points.Init.Add(line.Points[0]) : line.Points.Add(line.Points[0]))))
                from faces in Calls.Many(() => Brep.CreatePlanarBreps(rim, tolerances.Absolute))
                select faces).Bracket()))
           select new Shapes<Brep>(cards.Flatten().Strict()) { Sources = cards.Zip(lines, static (faces, line) => faces.Map(_ => Seq(line.Index))).Flatten().Strict() };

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
                   && !adjacent[site.At].Any(other => held.Find(other).Exists(next => next.Kind == plant.Kind))).Strict();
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
