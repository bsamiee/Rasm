using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SunPaths(Map<LocalTime, Seq<Seq<Point3d>>> Analemmas, Seq<Point3d> Vertices, Seq<MeshFace> Faces) {

    // --- [COVERAGE]

    public IO<Mesh> ToMesh()
        => Products.Transfer(static () => new Mesh(), mesh =>
            from vertices in IO.lift(() => mesh.Vertices.AddVertices(Vertices))
            from faces in IO.lift(() => mesh.Faces.AddFaces(Faces))
            from normals in IO.lift(() => mesh.Normals.ComputeNormals())
            select mesh);

    // --- [PATHS]

    public static IO<SunPaths> Of(SunSite site, int year, Sphere dome, int lineMinutes = 60, int dayStep = 1)
        => from valid in IO.lift(() => (
                   Fault.Unless(dome.IsValid, RhinoReason.Invalid, dome),
                   Fault.Unless(lineMinutes > 0 && NodaConstants.MinutesPerDay % lineMinutes is 0, RhinoReason.OutOfRange, lineMinutes),
                   Fault.Unless(dayStep > 0, RhinoReason.OutOfRange, dayStep))
               .Apply(static (_, _, _) => unit)
               .As())
           let slots = NodaConstants.MinutesPerDay / lineMinutes
           let rows = ((CalendarSystem.Iso.GetDaysInYear(year) - 1) / dayStep) + 1
           let first = new LocalDate(year, 1, 1).AtMidnight().WithOffset(site.Standard).ToInstant()
           from start in IO.lift(SunSite.Universal(first))
           from last in IO.lift(SunSite.Universal(first + NodaTime.Duration.FromDays((rows - 1) * dayStep) + NodaTime.Duration.FromMinutes((slots - 1) * lineMinutes)))
           let turn = Transform.Rotation(site.North.Radians.ToDouble() - (Math.PI / 2d), Vector3d.ZAxis, Point3d.Origin)
           from sky in IO.lift(() => Enumerable.Range(0, rows * slots)
               .Select(index => turn * Sun.SunDirection(
                   site.Place.Latitude.Degrees.ToDouble(), site.Place.Longitude.Degrees.ToDouble(), start.AddDays(index / slots * dayStep).AddMinutes(index % slots * lineMinutes)))
               .ToImmutableArray())
           let north = Math.SinCos(site.North.Radians.ToDouble())
           let latitude = Math.SinCos(site.Place.Latitude.Radians.ToDouble())
           let axis = new Vector3d(latitude.Cos * north.Cos, latitude.Cos * north.Sin, latitude.Sin)
           let noons = Enumerable.Range(0, rows).Select(row => (Row: row, Declination: sky[(row * slots) + (slots / 2)] * axis)).ToImmutableArray()
           let covered = Band(sky, slots, noons.MaxBy(static noon => noon.Declination).Row, noons.MinBy(static noon => noon.Declination).Row)
           let corners = toSeq(covered.Flatten().Distinct()).Strict()
           let positions = corners.AsEnumerable().Index().ToDictionary(static row => row.Item, static row => row.Index)
           select new SunPaths(
               toMap(toSeq(Enumerable.Range(0, slots)).Map(slot => (
                   LocalTime.Midnight.PlusMinutes(slot * lineMinutes),
                   Arcs(toSeq(Enumerable.Range(0, rows)).Map(row => sky[(row * slots) + slot]).Strict()).Map(arc => arc.Map(point => Projected(dome, point)).Strict()).Strict()))),
               corners.Map(corner => Projected(dome, corner switch {
                   { Low: var low, High: var high } when low == high => sky[low],
                   { Low: var low, High: var high } => Horizon(sky[low], sky[high]),
               })).Strict(),
               covered.Map(polygon => new MeshFace(positions[polygon[0]], positions[polygon[1]], positions[polygon[2]], positions[polygon[^1]])).Strict());

    // --- [SKY]

    private static Seq<Seq<Vector3d>> Arcs(Seq<Vector3d> loop)
        => toSeq(Enumerable.Range(0, loop.Count)).Find(index => loop[index].Z <= 0d).Match(
            Some: below => toSeq(Enumerable.Range(below, loop.Count))
                .Map(step => (First: loop[step % loop.Count], Second: loop[(step + 1) % loop.Count]))
                .Fold((Arcs: Seq<Seq<Vector3d>>(), Open: Seq<Vector3d>()), static (cut, edge) => (edge.First.Z > 0d, edge.Second.Z > 0d) switch {
                    (true, true) => (cut.Arcs, cut.Open.Add(edge.Second)),
                    (true, false) => (cut.Arcs.Add(cut.Open.Add(Horizon(edge.First, edge.Second))), Seq<Vector3d>()),
                    (false, true) => (cut.Arcs, Seq(Horizon(edge.First, edge.Second), edge.Second)),
                    (false, false) => cut,
                }).Arcs,
            None: () => Seq(loop.Add(loop[0])));

    private static Vector3d Horizon(Vector3d from, Vector3d to) => from + ((to - from) * (from.Z / (from.Z - to.Z)));

    private static Seq<Seq<(int Low, int High)>> Band(ImmutableArray<Vector3d> sky, int slots, int june, int december)
        => (from row in toSeq(Enumerable.Range(Math.Min(june, december), Math.Abs(december - june)))
            from slot in toSeq(Enumerable.Range(0, slots))
            let next = (slot + 1) % slots
            select Seq((row * slots) + slot, (row * slots) + next, ((row + 1) * slots) + next, ((row + 1) * slots) + slot))
            .Bind(quad => quad.ForAll(corner => sky[corner].Z > 0d) switch {
                true => Seq(quad.Map(static corner => (corner, corner))),
                false => Seq(Seq(quad[0], quad[1], quad[2]), Seq(quad[0], quad[2], quad[3]))
                    .Filter(triangle => triangle.Exists(corner => sky[corner].Z > 0d))
                    .Map(triangle => Clipped(sky, triangle)),
            })
            .Strict();

    private static Seq<(int Low, int High)> Clipped(ImmutableArray<Vector3d> sky, Seq<int> corners)
        => corners.Zip(corners.Tail.Add(corners[0])).Bind(edge => (Math.Sign(sky[edge.First].Z), Math.Sign(sky[edge.Second].Z)) switch {
            (1, -1) => Seq((edge.First, edge.First), Crossing(edge.First, edge.Second)),
            (-1, 1) => Seq(Crossing(edge.First, edge.Second)),
            (0 or 1, _) => Seq((edge.First, edge.First)),
            _ => Seq<(int, int)>(),
        }).Strict();

    private static (int Low, int High) Crossing(int from, int to) => (Math.Min(from, to), Math.Max(from, to));

    private static Point3d Projected(Sphere dome, Vector3d sky) => dome.Center + (dome.Radius * sky);
}
