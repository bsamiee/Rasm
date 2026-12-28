using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using Rasm.Editing.Properties;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BODIES]

public enum CutFill {
    None,
    Solid,
    Enclosed,
    Below,
}

public sealed record ModelBody(MeshBody Mesh) {
    private static readonly ConditionalWeakTable<MeshBody, StrongBox<(Vector3 Least, Vector3 Most)>> s_boxes = [];

    public Option<uint> Object { get; init; }

    public Seq<uint> Materials { get; init; }

    public CornerValues<Vector4> Colors { get; init; }

    public ReadOnlyMemory<float> Values { get; init; }

    public ReadOnlyMemory<uint> Lines { get; init; }

    // --- [CUTS]

    public CutFill Fill { get; init; } = CutFill.Solid;

    public Option<uint> CutMaterial { get; init; }

    public uint Precedence { get; init; }

    // --- [READINGS]

    internal (Vector3 Least, Vector3 Most) Box => s_boxes.GetOrAdd(Mesh, static mesh => new(Boxed(mesh.Positions.Span))).Value;

    internal uint Parts => Mesh.Parts.IsEmpty ? 1u : TensorPrimitives.Max(Mesh.Parts.Span) + 1u;

    public Fin<ModelBody> Validated() {
        (int corners, int colored, int vertices) = (Mesh.Triangles.Length, Colors.Indices.IsEmpty ? Colors.Values.Length : Colors.Indices.Length, Mesh.Positions.Length);
        return (Mesh.Validated(),
                Fault.Unless(Colors.Values.IsEmpty || (colored == corners && Within(Colors.Indices, Colors.Values.Length)), ImagingReason.Miscounted, (nameof(Colors), colored, corners)),
                Fault.Unless(Values.IsEmpty || Values.Length == vertices, ImagingReason.Miscounted, (nameof(Values), Values.Length, vertices)),
                Fault.Unless(int.IsEvenInteger(Lines.Length) && Within(Lines, vertices), ImagingReason.Miscounted, (nameof(Lines), Lines.Length, vertices)))
            .Apply((_, _, _, _) => this).As();

        static bool Within(ReadOnlyMemory<uint> indices, int count) => indices.IsEmpty || TensorPrimitives.Max(indices.Span) < count;
    }

    private static (Vector3 Least, Vector3 Most) Boxed(ReadOnlySpan<Vector3> places) {
        (Vector3 least, Vector3 most) = (new Vector3(float.PositiveInfinity), new Vector3(float.NegativeInfinity));
        foreach (ref readonly Vector3 place in places)
            (least, most) = (Vector3.Min(least, place), Vector3.Max(most, place));
        return (least, most);
    }
}

public sealed record ModelSection(params Seq<ScenePlane> Planes) {
    public bool Notched { get; init; }

    [Range(0d, double.PositiveInfinity)][Usual(0d, 0.001d)] public UnitsNet.Length Tolerance { get; init; } = UnitsNet.Length.FromMillimeters(0.1d);
}

// --- [MODELS]

public sealed record Model(params Seq<ModelBody> Bodies) {
    public Seq<Unicolour> Colors { get; init; }

    public Option<ModelSection> Section { get; init; }

    public Option<(double X, double Y, double Z)> Origin { get; init; }

    public (double X, double Y, double Z) Place => (Origin || Bodies.Head.Map(static body => body.Mesh.Origin)).IfNone(default((double X, double Y, double Z)));

    public bool Tinted => Bodies.Exists(static body => !body.Colors.Values.IsEmpty);

    public Seq<(ModelBody Body, uint Object)> Numbered
        => Bodies.Fold((Rows: Seq<(ModelBody Body, uint Object)>(), Next: 1u), static (held, body) => {
            uint first = body.Object.IfNone(held.Next);
            return (held.Rows.Add((body, first)), uint.Max(held.Next, first + body.Parts));
        }).Rows.Strict();

    public Matrix4x4 Placed(ModelBody body) {
        ((double x, double y, double z), (double left, double back, double down)) = (body.Mesh.Origin, Place);
        return body.Mesh.Frame with { Translation = body.Mesh.Frame.Translation + new Vector3((float)(x - left), (float)(y - back), (float)(z - down)) };
    }

    public Option<(Vector3 Least, Vector3 Most)> Bounds
        => Bodies.Filter(static body => !body.Mesh.Positions.IsEmpty).Bind(body => {
            ((Vector3 least, Vector3 most), Matrix4x4 placed) = (body.Box, Placed(body));
            return toSeq(Range(0, 8)).Map(corner => Vector3.Transform(
                new((corner & 1) is 0 ? least.X : most.X, (corner & 2) is 0 ? least.Y : most.Y, (corner & 4) is 0 ? least.Z : most.Z), placed));
        }).Strict() switch {
            [] => None,
            var corners => Some((corners.Fold(corners[0], Vector3.Min), corners.Fold(corners[0], Vector3.Max))),
        };

    public ViewSurface Seen(Camera camera, Gamut? working = null) {
        ViewSurface view = SurfacePlane.View(this, camera) with { Origin = Place, Working = working ?? Gamut.StandardRgb };
        return Colors.IsEmpty && !Tinted ? view : view with { Albedo = view.Drawn(new SurfaceTones(1f) { Colors = Ramps.White, Materials = Colors }) };
    }
}

public sealed record ModelLayers(Model Model) {
    public Unicolour Tint { get; init; } = Css.White;

    [Range(0f, 1f)] public float Facing { get; init; } = 1f;

    [Range(0f, float.MaxValue)][Usual(1d, 8d)] public float Rim { get; init; } = 2f;

    public Option<(uint First, uint Count)> Focus { get; init; }

    [Range(0f, 1f)] public float Others { get; init; } = 0.2f;

    [Range(0f, 1f)] public float Hidden { get; init; }

    public Option<UnitsNet.Length> Fade { get; init; }

    [Range(0f, 1f)][Usual(0d, 0.05d)] public float Bias { get; init; } = 0.001f;

    public Option<UnitsNet.Length> Stain { get; init; }

    [Range(0, 4)] public int Ordered { get; init; } = 4;

    [Range(0f, float.MaxValue)][Usual(0d, 4d)] public float Falloff { get; init; } = 0.5f;

    [Range(0f, 1f)] public float Rest { get; init; } = 1f;

    public Option<Picture> Nearest { get; init; }
}

// --- [PLANES]

public readonly union SurfaceSource(Model, Terrain);

public enum SurfaceRole {
    Positions,
    Normals,
    Identities,
    Colors,
}

public sealed record SurfacePlane(SurfaceSource Source, Camera Camera, SurfaceRole Role) : PictureGenerator {
    internal static ViewSurface View(SurfaceSource source, Camera camera) {
        return new(camera, Plane(SurfaceRole.Positions)) {
            Located = true, Normals = Plane(SurfaceRole.Normals), Identities = Plane(SurfaceRole.Identities),
            Tint = source is Model { Tinted: true } ? Some(Plane(SurfaceRole.Colors)) : None,
        };

        Picture Plane(SurfaceRole role) => new Picture.Generated(camera.Lens.Extent, new SurfacePlane(source, camera, role));
    }
}
