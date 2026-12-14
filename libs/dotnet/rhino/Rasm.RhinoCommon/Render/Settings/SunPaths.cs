using NodaTime;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SunPaths(Map<LocalTime, Seq<Seq<Point3d>>> Analemmas, Seq<Point3d> Vertices, Seq<MeshFace> Faces) {

    // --- [COVERAGE]

    public IO<Mesh> ToMesh()
        => Products.Transfer(static () => new Mesh(), mesh => IO.lift(() => {
            mesh.Vertices.AddVertices(Vertices);
            mesh.Faces.AddFaces(Faces);
            mesh.Normals.ComputeNormals();
            return mesh;
        }));

    // --- [PATHS]

    private const int Hours = NodaConstants.HoursPerDay;

    public static IO<SunPaths> Of(SunSite site, int year, Sphere dome)
        => from valid in IO.lift(() => Fault.Unless(dome.IsValid, RhinoReason.Invalid, dome))
           let days = CalendarSystem.Iso.GetDaysInYear(year)
           let first = new LocalDate(year, 1, 1).AtMidnight().WithOffset(site.Standard).ToInstant()
           from last in IO.lift(() => SunSite.Universal(first + NodaTime.Duration.FromHours(days * Hours - 1)))
           from start in IO.lift(() => SunSite.Universal(first))
           from sky in site.Observed(Fin<ImmutableArray<Vector3d>> (sun) => Enumerable.Range(0, days * Hours).Select(hour => {
               sun.SetDateTime(start.AddHours(hour), DateTimeKind.Utc);
               return -sun.Vector;
           }).ToImmutableArray())
           let axis = Polar(site)
           let noons = Enumerable.Range(0, days).Select(row => (Row: row, Declination: sky[row * Hours + Hours / 2] * axis)).ToImmutableArray()
           let covered = Band(sky, noons.MaxBy(static noon => noon.Declination).Row, noons.MinBy(static noon => noon.Declination).Row)
           let corners = toSeq(covered.Flatten().Distinct()).Strict()
           let slots = corners.AsEnumerable().Index().ToDictionary(static row => row.Item, static row => row.Index)
           select new SunPaths(
               toMap(toSeq(Enumerable.Range(0, Hours)).Map(hour => (
                   LocalTime.Midnight.PlusHours(hour),
                   Arcs(toSeq(Enumerable.Range(0, days)).Map(row => sky[row * Hours + hour]).Strict()).Map(arc => arc.Map(point => Projected(dome, point)).Strict()).Strict()))),
               corners.Map(corner => Projected(dome, corner.Low == corner.High ? sky[corner.Low] : Horizon(sky[corner.Low], sky[corner.High]))).Strict(),
               covered.Map(polygon => new MeshFace(slots[polygon[0]], slots[polygon[1]], slots[polygon[2]], slots[polygon[^1]])).Strict());

    // --- [SKY]

    private static Vector3d Polar(SunSite site) {
        ((double northSin, double northCos), (double latitudeSin, double latitudeCos)) = (Math.SinCos(site.North.Radians.ToDouble()), Math.SinCos(site.Place.Latitude.Radians.ToDouble()));
        return new Vector3d(latitudeCos * northCos, latitudeCos * northSin, latitudeSin);
    }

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

    private static Vector3d Horizon(Vector3d from, Vector3d to) => from + (to - from) * (from.Z / (from.Z - to.Z));

    private static Seq<Seq<(int Low, int High)>> Band(ImmutableArray<Vector3d> sky, int june, int december)
        => (from row in toSeq(Enumerable.Range(Math.Min(june, december), Math.Abs(december - june)))
            from hour in toSeq(Enumerable.Range(0, Hours))
            let next = (hour + 1) % Hours
            select Seq(row * Hours + hour, row * Hours + next, (row + 1) * Hours + next, (row + 1) * Hours + hour))
            .Bind(quad => quad.ForAll(slot => sky[slot].Z > 0d)
                ? Seq(quad.Map(static slot => (slot, slot)))
                : Seq(Seq(quad[0], quad[1], quad[2]), Seq(quad[0], quad[2], quad[3]))
                    .Filter(triangle => triangle.Exists(slot => sky[slot].Z > 0d))
                    .Map(triangle => Clipped(sky, triangle)))
            .Strict();

    private static Seq<(int Low, int High)> Clipped(ImmutableArray<Vector3d> sky, Seq<int> corners)
        => corners.Zip(corners.Tail.Add(corners[0])).Bind(edge => (Math.Sign(sky[edge.First].Z), Math.Sign(sky[edge.Second].Z)) switch {
            (1, -1) => Seq((edge.First, edge.First), Crossing(edge.First, edge.Second)),
            (-1, 1) => Seq(Crossing(edge.First, edge.Second)),
            (0 or 1, _) => Seq((edge.First, edge.First)),
            _ => Seq<(int, int)>(),
        }).Strict();

    private static (int Low, int High) Crossing(int from, int to) => (Math.Min(from, to), Math.Max(from, to));

    private static Point3d Projected(Sphere dome, Vector3d sky) => dome.Center + dome.Radius * sky;
}
