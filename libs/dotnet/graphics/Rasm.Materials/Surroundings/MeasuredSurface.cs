using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;

namespace Rasm.Materials.Surroundings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeasuredPlane(material_property Property, PixelFrame Values) {
    public float Radius { get; init; }
}

public sealed record MeasuredSurface(PixelFrame Coverage, UnitsNet.Length Texel, Seq<MeasuredPlane> Planes) {
    public Option<PixelFrame> Plane(material_property property, float radius = 0f)
        => Planes.Find(plane => plane.Property == property && plane.Radius == radius).Map(static plane => plane.Values);

    public Option<ReadOnlyMemory2D<float>> Lane(material_property property, int lane = 0, float radius = 0f, int margin = 4)
        => Plane(property, radius).Filter(_ => lane is >= 0 and < 4).Map(plane => {
            (int width, int height) = (plane.Size.Width, plane.Size.Height);
            bool[] filled = [.. Enumerable.Range(0, width * height).Select(index => Coverage[index].X > 0f)];
            float[] values = [.. filled.Select((covered, index) => covered && float.Abs(plane[index][lane]) < float.MaxValue ? plane[index][lane] : float.NaN)];
            for (int ring = 0; ring < margin; ring++)
                foreach ((int index, float value) in Ring(filled, values, width))
                    (filled[index], values[index]) = (true, value);
            return new ReadOnlyMemory2D<float>(values, height, width);
        });

    private static (int Index, float Value)[] Ring(bool[] filled, float[] values, int width)
        => [.. ParallelEnumerable.Range(0, filled.Length).Where(index => !filled[index]).SelectMany(index => {
            (int row, int column) = int.DivRem(index, width);
            (int found, int reached, float sum) = (0, 0, 0f);
            for (int y = int.Max(0, row - 1); y <= int.Min(filled.Length / width - 1, row + 1); y++)
                for (int at = y * width + int.Max(0, column - 1); at <= y * width + int.Min(width - 1, column + 1); at++)
                    if (filled[at])
                        (found, reached, sum) = float.IsNaN(values[at]) ? (found + 1, reached, sum) : (found + 1, reached + 1, sum + values[at]);
            return found is 0 ? System.Array.Empty<(int, float)>() : [(index, reached is 0 ? float.NaN : sum / reached)];
        })];
}

public sealed record SurfaceMeasures(params Seq<material_property> Properties) {
    public Vector3 Up { get; init; } = Vector3.UnitZ;
    public float Reach { get; init; } = 10f;
    public float Gap { get; init; } = 0.002f;
    public float Crease { get; init; } = float.Pi / 6f;
    public Option<Seq<float>> Radii { get; init; }
    public mesh_openness Sky { get; init; } = new() { spread = float.Pi / 2f, samples = 64 };
    public mesh_thickness Depth { get; init; } = new() { spread = float.Pi / 6f, reach = 1f, samples = 16 };
    public mesh_rain Rain { get; init; } = new() { gusts = 0.1f, spacing = 0.01f, cling = 0.35f, splash = 0.2f, rebound = 0.3f };

    public UInt128 Digest => ContentKeys.Of(nameof(SurfaceMeasures), hash => hash
        .Bytes(MemoryMarshal.AsBytes<float>([Up.X, Up.Y, Up.Z, Reach, Gap, Crease]))
        .Bytes(MemoryMarshal.AsBytes<float>([.. Radii.IfNone([])]))
        .Bytes(MemoryMarshal.AsBytes<mesh_openness>([Sky]))
        .Bytes(MemoryMarshal.AsBytes<mesh_thickness>([Depth]))
        .Bytes(MemoryMarshal.AsBytes<mesh_rain>([Rain])));

    public static bool ReadsNeighbors(material_property property) => SurfaceMeasure.Items.Any(measure => measure.Among && measure.Properties.Exists(held => held == property));

    public IO<MeasuredSurface> Over(MeshScene scene, int body, MeshAtlas atlas)
        => from known in IO.lift(Fault.Unless(Properties.ForAll(static property => SurfaceMeasure.Items.Any(measure => measure.Properties.Exists(held => held == property))),
               ImagingReason.Missing, Properties))
           from extent in IO.lift(PixelExtent.Validated((int)atlas.Raster.width, (int)atlas.Raster.height))
           from laid in atlas.Sites(body)
           let place = new MeasuredPlace(this, scene, body, atlas, extent, laid.Sites)
           from planes in toSeq(SurfaceMeasure.Items).Filter(measure => measure.Properties.Exists(Asks)).TraverseM(measure => measure.Planes(place)).As()
           select new MeasuredSurface(place.Frame(laid.Sites, static site => new Vector4(site.coverage)), UnitsNet.Length.FromMeters(atlas.Pitch),
               planes.Flatten().Filter(plane => Asks(plane.Property)).Strict());

    private bool Asks(material_property property) => Properties.Exists(asked => asked == property);
}

internal sealed record MeasuredPlace(SurfaceMeasures Asked, MeshScene Scene, int Body, MeshAtlas Atlas, PixelExtent Extent, ReadOnlyMemory<mesh_site> Sites) {
    internal Seq<float> Radii { get; } = Asked.Radii.IfNone(() => Range(0, 4).Map(octave => Atlas.Pitch * MathF.Pow(4f, octave)).ToSeq()).Strict();

    internal PixelFrame Frame<T>(ReadOnlyMemory<T> rows, Func<T, Vector4> lanes)
        => new(default, Extent, Extent, new PixelContent.Values(), block => {
            Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
            ReadOnlySpan<T> values = rows.Span;
            for (int index = 0; index < texels.Length; index++)
                texels[index] = lanes(values[index]);
        });

    internal IO<Seq<MeasuredPlane>> Lines(mesh_edge_kind kind, material_property property, Func<mesh_line_reading, float> value)
        => (from lines in use(Scene.Edges(new() { body = (uint)Body, kind = kind, crease = Asked.Crease, gap = Asked.Gap }))
            from readings in Scene.Nearest(lines, Sites, Asked.Reach, Asked.Up)
            select Seq(new MeasuredPlane(property, Frame(readings, reading => new Vector4(value(reading)))))).Bracket();
}

[SmartEnum]
internal sealed partial class SurfaceMeasure {
    public static readonly SurfaceMeasure Curvature = new(among: false, [material_property.convexity], static at => at.Scene.Curvature(at.Sites, at.Radii)
        .Map(planes => at.Radii.Zip(planes, (radius, rows) => new MeasuredPlane(material_property.convexity, at.Frame(rows.Bends, static bend => new Vector4(bend, 0f, 0f))) { Radius = radius }).Strict()));
    public static readonly SurfaceMeasure Arris = new(among: false, [material_property.edge_distance], static at =>
        at.Lines(mesh_edge_kind.convex, material_property.edge_distance, static reading => -reading.distance));
    public static readonly SurfaceMeasure Corner = new(among: false, [material_property.corner_distance], static at =>
        at.Lines(mesh_edge_kind.concave, material_property.corner_distance, static reading => reading.distance));
    public static readonly SurfaceMeasure Boundary = new(among: false, [material_property.boundary_distance], static at =>
        at.Lines(mesh_edge_kind.boundary, material_property.boundary_distance, static reading => reading.distance));
    public static readonly SurfaceMeasure Thickness = new(among: false, [material_property.thickness], static at => at.Scene.Thickness(at.Sites, at.Asked.Depth)
        .Map(rows => Seq(new MeasuredPlane(material_property.thickness, at.Frame(rows.Depths, static depth => new Vector4(depth))))));
    public static readonly SurfaceMeasure Facing = new(among: false, [material_property.facing], static at => at.Scene.Facing(at.Sites, at.Asked.Up)
        .Map(rows => Seq(new MeasuredPlane(material_property.facing, at.Frame(rows, static facing => new Vector4(facing, 0f))))));
    public static readonly SurfaceMeasure Contact = new(among: true, [material_property.contact], static at =>
        from places in at.Scene.Positions(at.Sites)
        from nearest in at.Scene.Nearest(MemoryMarshal.ToEnumerable(places).Select(static place => new Vector3(place.X, place.Y, place.Z)).ToArray(), at.Asked.Reach, except: at.Body)
        select Seq(new MeasuredPlane(material_property.contact, at.Frame(nearest.Distances, static distance => new Vector4(distance)))));
    public static readonly SurfaceMeasure Foot = new(among: true, [material_property.contact_height], static at =>
        at.Lines(mesh_edge_kind.contact, material_property.contact_height, static reading => reading.height));
    public static readonly SurfaceMeasure Sky = new(among: true, [material_property.sky, material_property.visibility], static at =>
        at.Scene.Openness(at.Sites, at.Asked.Sky with { toward = at.Asked.Up, reach = at.Asked.Reach, space = mesh_space.texture }).Map(found => Seq(
            new MeasuredPlane(material_property.sky, at.Frame(found.Open, static open => open with { W = 0f })),
            new MeasuredPlane(material_property.visibility, at.Frame(found.Open, static open => new Vector4(open.W))))));
    public static readonly SurfaceMeasure Water = new(among: true, [material_property.rain, material_property.splash, material_property.flow], static at =>
        at.Scene.Drainage(at.Body, at.Atlas, at.Asked.Rain with { up = at.Asked.Up }).Map(water => Seq(
            new MeasuredPlane(material_property.rain, at.Frame(water.Arriving, static depth => new Vector4(depth))),
            new MeasuredPlane(material_property.splash, at.Frame(water.Splash, static depth => new Vector4(depth))),
            new MeasuredPlane(material_property.flow, at.Frame(water.Runoff, static flow => new Vector4(flow, 0f, 0f))))));

    public bool Among { get; }

    public Seq<material_property> Properties { get; }

    [UseDelegateFromConstructor]
    internal partial IO<Seq<MeasuredPlane>> Planes(MeasuredPlace at);
}
