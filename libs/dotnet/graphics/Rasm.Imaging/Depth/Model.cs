using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using Rasm.Editing.Properties;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BODIES]

[Description("What a cut through a body shows")]
public enum CutFill {
    [Description("Nothing, for a sheet whose cut is a line alone")] None,
    [Description("All its faces enclose, for a body without holes in them")] Solid,
    [Description("Every place the cut closes around, for a mesh left open elsewhere, as a wall without its ends")] Enclosed,
    [Description("All that lies under the cut, against the up of its plane, as earth under a terrain")] Below,
}

[Description("A mesh in a model, which stands where its frame and its origin place it. Bodies that stand several times share their memory, and it reaches the GPU once")]
public sealed record ModelBody(MeshBody Mesh) {
    private static readonly ConditionalWeakTable<MeshBody, StrongBox<(Vector3 Least, Vector3 Most)>> s_boxes = [];

    [Description("Number of the object, or of its first part. Without one it is the next after the bodies before it, from 1")]
    public Option<uint> Object { get; init; }

    [Description("Number of the material in each slot of the mesh, the last for any slot past them. Without any a slot is its own number")]
    public Seq<uint> Materials { get; init; }

    [Description("Color at each triangle corner in linear light, its opacity apart, which multiplies that of the material, as a scan has")]
    public CornerValues<Vector4> Colors { get; init; }

    [Description("Number each vertex carries for lines of equal value, as heat or strain")]
    public ReadOnlyMemory<float> Values { get; init; }

    [Description("Two vertices for each line an author drew. One along an edge of the surface marks it, and any other is a line of its own")]
    public ReadOnlyMemory<uint> Lines { get; init; }

    // --- [CUTS]

    public CutFill Fill { get; init; } = CutFill.Solid;

    [Description("Material a cut shows, that of the first slot without one")]
    public Option<uint> CutMaterial { get; init; }

    [Description("Decides which of two bodies that overlap a cut shows. The greater wins, then the later")]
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

[Description("Up to eight planes that cut a model open, each facing the side it takes away")]
public sealed record ModelSection(params Seq<ScenePlane> Planes) {
    [Description("Takes away only what lies beyond every plane, as a cutaway does. Without it all that lies beyond any of them goes, as with a section box")]
    public bool Notched { get; init; }

    [Description("Distance from a plane within which a face counts as lying in it")]
    [Range(0d, double.PositiveInfinity), Usual(0d, 0.001d)] public UnitsNet.Length Tolerance { get; init; } = UnitsNet.Length.FromMillimeters(0.1d);
}

// --- [MODELS]

[Description("Meshes seen together. A value to keep, compare and change, which owns nothing")]
public sealed record Model(params Seq<ModelBody> Bodies) {
    [Description("Color of each material by its number. Any past them is white")]
    public Seq<Unicolour> Colors { get; init; }

    public Option<ModelSection> Section { get; init; }

    [Description("Place in the world cameras and views of the model are measured from. Omit for the origin of the first mesh")]
    public Option<(double X, double Y, double Z)> Origin { get; init; }

    public (double X, double Y, double Z) Place => (Origin || Bodies.Head.Map(static body => body.Mesh.Origin)).IfNone(default((double X, double Y, double Z)));

    [Description("Whether a body carries colors at its corners")]
    public bool Tinted => Bodies.Exists(static body => !body.Colors.Values.IsEmpty);

    [Description("Each body with the number of its first part")]
    public Seq<(ModelBody Body, uint Object)> Numbered
        => Bodies.Fold((Rows: Seq<(ModelBody Body, uint Object)>(), Next: 1u), static (held, body) => {
            uint first = body.Object.IfNone(held.Next);
            return (held.Rows.Add((body, first)), uint.Max(held.Next, first + body.Parts));
        }).Rows.Strict();

    [Description("Units of a body to meters from the place of the model")]
    public Matrix4x4 Placed(ModelBody body) {
        ((double x, double y, double z), (double left, double back, double down)) = (body.Mesh.Origin, Place);
        return body.Mesh.Frame with { Translation = body.Mesh.Frame.Translation + new Vector3((float)(x - left), (float)(y - back), (float)(z - down)) };
    }

    [Description("Least and most corner in meters from the place of the model. None for one without a vertex")]
    public Option<(Vector3 Least, Vector3 Most)> Bounds
        => Bodies.Filter(static body => !body.Mesh.Positions.IsEmpty).Bind(body => {
            ((Vector3 least, Vector3 most), Matrix4x4 placed) = (body.Box, Placed(body));
            return toSeq(Range(0, 8)).Map(corner => Vector3.Transform(
                new((corner & 1) is 0 ? least.X : most.X, (corner & 2) is 0 ? least.Y : most.Y, (corner & 4) is 0 ? least.Z : most.Z), placed));
        }).Strict() switch {
            [] => None,
            var corners => Some((corners.Fold(corners[0], Vector3.Min), corners.Fold(corners[0], Vector3.Max))),
        };

    [Description("What a camera sees of the model, cut open by its section. The colors of its materials are the albedo of the view, in the primaries given")]
    public ViewSurface Seen(Camera camera, Gamut? working = null) {
        ViewSurface view = SurfacePlane.View(this, camera) with { Origin = Place, Working = working ?? Gamut.StandardRgb };
        return Colors.IsEmpty && !Tinted ? view : view with { Albedo = view.Drawn(new SurfaceTones(1f) { Colors = Ramps.White, Materials = Colors }) };
    }
}

[Description("A model laid over the picture of a view as see-through sheets, behind and before its surfaces, as glass, a frame inside its cladding or what an analysis singles out. Its cameras are measured from where those of the view are")]
public sealed record ModelLayers(Model Model) {
    [Description("Multiplies the color and the opacity of every surface")]
    public Unicolour Tint { get; init; } = Css.White;

    [Description("Share of its opacity a surface keeps where it faces the eye. 1 for the same at every angle")]
    [Range(0f, 1f)] public float Facing { get; init; } = 1f;

    [Description("Power that draws the opacity toward the edge of a shape")]
    [Range(0f, float.MaxValue), Usual(1d, 8d)] public float Rim { get; init; } = 2f;

    [Description("First part, and how many from there on, that keep all of their opacity. Without it every part does")]
    public Option<(uint First, uint Count)> Focus { get; init; }

    [Description("Share of its opacity every other part keeps")]
    [Range(0f, 1f)] public float Others { get; init; } = 0.2f;

    [Description("Share of its opacity a surface keeps just behind the view")]
    [Range(0f, 1f)] public float Hidden { get; init; }

    [Description("Distance behind the view at which a surface is gone. Without one it never is")]
    public Option<UnitsNet.Length> Fade { get; init; }

    [Description("Share of its distance a surface may lie behind the view and still count as in front")]
    [Range(0f, 1f), Usual(0d, 0.05d)] public float Bias { get; init; } = 0.001f;

    [Description("Thickness of a solid that colors what is seen through it as its surface is colored. Without one sheets color nothing behind them")]
    public Option<UnitsNet.Length> Stain { get; init; }

    [Description("Nearest surfaces laid over one another in order. All others mix by their density")]
    [Range(0, 4)] public int Ordered { get; init; } = 4;

    [Description("Loss of weight in that mix with each meter from the eye")]
    [Range(0f, float.MaxValue), Usual(0d, 4d)] public float Falloff { get; init; } = 0.5f;

    [Description("Share of its opacity that mix keeps")]
    [Range(0f, 1f)] public float Rest { get; init; } = 1f;

    [Description("Meters along the view to what hides the model at each pixel. Without it the surfaces of the view do")]
    public Option<Picture> Nearest { get; init; }
}

// --- [PLANES]

[Description("Shapes that give the surfaces of a view in one drawing")]
public readonly union SurfaceSource(Model, Terrain);

public enum SurfaceRole {
    [Description("Meters from the place the view is measured from, with coverage in alpha")] Positions,
    [Description("Unit directions in the world")] Normals,
    [Description("Object, then material with the cut in the top 4 bits, as whole numbers of 32 bits")] Identities,
    [Description("Linear color the corners of a mesh carry, its opacity apart")] Colors,
}

public sealed record SurfacePlane(SurfaceSource Source, Camera Camera, SurfaceRole Role) : ProceduralField {
    internal static ViewSurface View(SurfaceSource source, Camera camera) {
        return new(camera, Plane(SurfaceRole.Positions)) {
            Located = true, Normals = Plane(SurfaceRole.Normals), Identities = Plane(SurfaceRole.Identities),
            Tint = source is Model { Tinted: true } ? Some(Plane(SurfaceRole.Colors)) : None,
        };

        Picture Plane(SurfaceRole role) => new Picture.Generated(camera.Lens.Extent, new SurfacePlane(source, camera, role));
    }
}
