using System.ComponentModel;
using System.Numerics;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Layouts;
using Rasm.Materials.Maps;
using Rasm.Metal;
using Rasm.Metal.Pipelines;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MATERIALS]

[Description("What forms a material: its design, which whoever draws the scene compiles, or a program of the caller")]
public readonly union MaterialFormation(MaterialDesign, MaterialProgram);

public closed record SceneMaterial {
    [Description("Formed over the extent, and formed again only when what forms it changes")]
    public sealed record Formed(MaterialFormation Formation) : SceneMaterial {
        [Description("Where on the material's endless surface the extent starts")] public Vector2 CornerMeters { get; init; }
        [Description("Texels along the longer side of the extent. Omit for 1,024")] public Option<uint> Texels { get; init; }
        [Description("What belongs to this surface alone, as its strokes and where its walls start")] public MaterialInstance Instance { get; init; } = new();
        [Description("What stands around the surface before it forms, as in a bake, so both show the same weather")] public MaterialSurroundings Surroundings { get; init; } = new();
    }

    [Description("Rows a bake has written, one slice of the array for each bit of the mask, over the values they leave out")]
    public sealed record Baked(IMTLTexture Rows, ulong Mask, MaterialValues Shared) : SceneMaterial {
        [Description("Raise it each time the rows are written again")] public uint Revision { get; init; }
    }

    public sealed record Even(MaterialValues Values) : SceneMaterial;

    [Description("Size the maps cover before they repeat. Omit for the size of the shape, then the width the material shows itself at")]
    public Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Extent { get; init; }

    [Description("Number the identity plane shows for this material")] public uint Identity { get; init; }

    internal unsafe material_surface Parameters(PinnedMemory pins, Func<MaterialFormation, MaterialProgram> program) {
        material_surface shared = new() { texel = material_texel.Unformed, extent = SceneShape.Meters(Extent), identity = Identity };
        return this switch {
            Formed formed => On(formed, program(formed.Formation)),
            Baked baked => shared with { texel = baked.Shared.Texel, rows = (void*)(nint)baked.Rows.Handle, row_mask = baked.Mask },
            Even even => shared with { texel = even.Values.Texel },
        };

        material_surface On(Formed formed, MaterialProgram held) => shared with {
            program = (material_program*)held.Native.DangerousGetHandle(),
            instance = (material_instance*)held.Design.Bound.ToOption().Map(design => (nint)formed.Instance.Parameters(design, pins)).IfNone(0),
            environment = pins.Of<material_environment>(new[] { formed.Surroundings.Parameters(held.Library, pins) }),
            corner = formed.CornerMeters,
            texels = formed.Texels.IfNone(0u),
        };
    }
}

// --- [SHAPES]

[Description("How light crosses a hair, thread or blade of grass")]
public sealed record Fiber(
    [property: Description("Spread of light along the fiber, low for silk and high for wool")] float Roughness,
    [property: Description("Spread of light around it, low for a clean cylinder and high for a crushed or pithy one")] float Spread,
    [property: Description("Refractive index")] float Ior) {
    [Description("Lean of the scales, open toward the tip above 0")] public UnitsNet.Angle Tilt { get; init; }

    public static Fiber Hair { get; } = Of(ShadingTypes.metal_fiber_hair);

    internal static Fiber Of(metal_fiber fiber) => new(fiber.roughness, fiber.spread, fiber.ior) { Tilt = UnitsNet.Angle.FromRadians(fiber.tilt) };

    internal metal_fiber Parameters => new() { roughness = Roughness, spread = Spread, ior = Ior, tilt = (float)Tilt.Radians };
}

public closed record SceneForm {
    public sealed record Plane : SceneForm {
        [Description("Depth of the body behind the surface, 0 for a sheet")] public UnitsNet.Length Thickness { get; init; }
    }

    public sealed record Sphere : SceneForm;

    public sealed record Cube : SceneForm {
        [Description("Radius of the edges as a share of half the side")] public float Rounding { get; init; } = 0.1f;
    }

    [Description("Sheet through a texture of points in meters, with coverage in alpha")]
    public sealed record Positions(IMTLTexture Meters) : SceneForm {
        [Description("Raise it each time the points are written again")] public uint Revision { get; init; }
    }

    [Description("Triangles with a material for each slot. One unit of their coordinates spans the maps, and a body without them takes the maps from the axis each triangle faces most")]
    public sealed record Mesh(MeshBody Body) : SceneForm;

    [Description("Hair, pile or grass as smooth curves through control points")]
    public sealed record Strands : SceneForm {
        private const int Controls = 4;

        [Description("Control points in meters, with half the width of the strand in w")] public ReadOnlyMemory<Vector4> Points { get; }
        [Description("Control points of each strand, in the order of the points")] public Seq<int> Counts { get; }
        [Description("Where on the maps each point takes its color, in meters. Empty for its own x and y")] public ReadOnlyMemory<Vector2> Places { get; }
        public Fiber Fiber { get; init; }

        internal ReadOnlyMemory<material_strand_point> Rows { get; }
        internal ReadOnlyMemory<uint> Segments { get; }

        private Strands(ReadOnlyMemory<Vector4> points, Seq<int> counts, ReadOnlyMemory<Vector2> places, Fiber fiber) {
            (Points, Counts, Places, Fiber) = (points, counts, places, fiber);
            Segments = counts.Scan(0, static (first, count) => first + count).Zip(counts, static (first, count) => Enumerable.Range(first, count - Controls + 1))
                .Bind(static starts => toSeq(starts)).Map(static start => (uint)start).ToArray();
            Rows = Enumerable.Range(0, points.Length).Select(at => points.Span[at] switch {
                var point => new material_strand_point { position = point.AsVector3(), radius = point.W, place = places.IsEmpty ? point.AsVector2() : places.Span[at] },
            }).ToArray();
        }

        [Description("Strands of four or more control points each, one after another")]
        public static Fin<Strands> Of(ReadOnlyMemory<Vector4> points, Seq<int> counts, Fiber fiber, ReadOnlyMemory<Vector2> places = default)
            => Fault.Unless(!counts.IsEmpty && counts.ForAll(static count => count >= Controls) && counts.Sum(static count => (long)count) == points.Length
                    && (places.IsEmpty || places.Length == points.Length),
                MetalReason.Invalid, (nameof(Strands), points.Length, counts.Count, places.Length)).Map(_ => new Strands(points, counts.Strict(), places, fiber));
    }
}

[Description("A form in the scene and what covers it. A mesh takes one material for each slot, the last for any slot past them, and every other form the first")]
public sealed record SceneShape(SceneForm Form, params Seq<SceneMaterial> Materials) {
    internal sealed record Contents(
        Option<MeshBody> Mesh, Option<(NativeHandle Texture, uint Revision)> Positions, Option<ReadOnlyMemory<material_strand_point>> Strands,
        Seq<(Option<MaterialSurroundings> Surroundings, Option<(NativeHandle Texture, uint Revision)> Rows)> Materials);

    [Description("Part of the surface the form shows, right and down as seen from outside. Omit for the extent of the maps")]
    public Option<(UnitsNet.Length Width, UnitsNet.Length Height)> Size { get; init; }

    [Description("Where on the maps that part starts")] public Vector2 OriginMeters { get; init; }
    [Description("Where the middle of the form, or the origin of a mesh, stands")] public Vector3 CenterMeters { get; init; }
    public Quaternion Turn { get; init; } = Quaternion.Identity;
    [Description("Cells along the longer side of the relief. Omit for one on each texel up to 1,024")] public Option<uint> Cells { get; init; }
    [Description("Number the identity plane shows. A shape keeps its history by this number, and shapes that share one by their order")] public uint Object { get; init; }
    [Description("Cutting plane that opened this surface, counted from 1, 0 for a surface of the model")] public uint Cut { get; init; }

    internal static Vector2 Meters(Option<(UnitsNet.Length Width, UnitsNet.Length Height)> size)
        => size.Map(static stated => new Vector2((float)stated.Width.Meters, (float)stated.Height.Meters)).IfNone(Vector2.Zero);

    internal static MeshBody Placeless(MeshBody body) => body with { Origin = default };

    internal Contents Held => new(
        Form is SceneForm.Mesh mesh ? Some(Placeless(mesh.Body)) : None,
        Form is SceneForm.Positions positions ? Some((positions.Meters.Handle, positions.Revision)) : None,
        Form is SceneForm.Strands strands ? Some(strands.Rows) : None,
        Materials.Map(static material => material switch {
            SceneMaterial.Formed formed => (Some(formed.Surroundings), Option<(NativeHandle, uint)>.None),
            SceneMaterial.Baked baked => (Option<MaterialSurroundings>.None, Some((baked.Rows.Handle, baked.Revision))),
            SceneMaterial.Even => (Option<MaterialSurroundings>.None, Option<(NativeHandle, uint)>.None),
        }).Strict());

    internal unsafe material_shape Parameters(PinnedMemory pins, Func<MaterialFormation, MaterialProgram> program, Func<MeshBody, PinnedMesh> mesh, Vector3 offset, ulong contents) {
        material_surface[] surfaces = [.. Materials.Map(material => material.Parameters(pins, program))];
        material_shape shared = new() {
            surfaces = pins.Of<material_surface>(surfaces),
            surface_count = (nuint)surfaces.Length,
            cells = Cells.IfNone(0u),
            origin = OriginMeters,
            size = Meters(Size),
            center = CenterMeters + offset,
            turn = Turn,
            contents = contents,
            @object = Object,
            cut = Cut,
        };
        return Form switch {
            SceneForm.Plane plane => shared with { form = material_form.plane, thickness = (float)plane.Thickness.Meters },
            SceneForm.Sphere => shared with { form = material_form.sphere },
            SceneForm.Cube cube => shared with { form = material_form.cube, rounding = cube.Rounding },
            SceneForm.Positions positions => shared with { form = material_form.positions, positions = (void*)(nint)positions.Meters.Handle },
            SceneForm.Mesh { Body: var body } => shared with { form = material_form.mesh, mesh = pins.Of<mesh_body>(new[] { mesh(Placeless(body)).Body }) },
            SceneForm.Strands strands => shared with {
                form = material_form.strands,
                points = pins.Of(strands.Rows),
                point_count = (nuint)strands.Rows.Length,
                segments = pins.Of(strands.Segments),
                segment_count = (nuint)strands.Segments.Length,
                fiber = strands.Fiber.Parameters,
            },
        };
    }
}

// --- [CAMERAS]

[Description("Distances along the view a depth plane stores as 0 and as 1. The farther one also marks where nothing stands")]
public sealed record DepthRange(UnitsNet.Length Zero, UnitsNet.Length One) {
    [Description("Stores meters under a perspective camera too, in place of one over them")] public bool Linear { get; init; }

    internal static DepthRange Of(shading_camera_depth coding)
        => coding.reciprocal switch {
            0u => new(Meters(coding.offset), Meters(coding.offset + coding.scale)) { Linear = true },
            _ => new(Meters(1d / coding.offset), Meters(1d / (coding.offset + coding.scale))),
        };

    internal shading_camera_depth Parameters(bool parallel) {
        (double zero, double one) = ((double)Zero.Meters, (double)One.Meters);
        (double first, double last) = parallel || Linear ? (zero, one) : (1d / zero, 1d / one);
        return new() { scale = (float)(last - first), offset = (float)first, empty = zero > one ? 0f : 1f, reciprocal = parallel || Linear ? 0u : 1u };
    }

    private static UnitsNet.Length Meters(double distance) => UnitsNet.Length.FromMeters(distance);
}

public closed record SceneCamera {
    [Description("Frames the scene from a direction, which runs from its middle to the camera and can have any length")]
    public sealed record Framed(Vector3 Toward) : SceneCamera {
        [Description("Straight on from +z, without perspective")] public static Framed Face { get; } = Of(NativeMethods.material_view_face);
        [Description("Low from the front, where relief and shine show")] public static Framed Grazing { get; } = Of(NativeMethods.material_view_grazing);
        [Description("The middle of the face at about a fifth of its width")] public static Framed Close { get; } = Of(NativeMethods.material_view_close);
        [Description("From above a front corner")] public static Framed Corner { get; } = Of(NativeMethods.material_view_corner);

        [Description("Points up in the picture. Omit for +z, or for +y where the camera looks along z")] public Option<Vector3> Up { get; init; }
        [Description("Radii of the scene from its middle to the camera, which stays outside them. 0 for a picture without perspective")] public float Distance { get; init; }
        [Description("Part of what frames the whole scene that the picture shows, around its middle")] public float Share { get; init; } = 1f;

        private static Framed Of(material_view view) => new(view.toward) { Distance = view.distance, Share = view.share };

        internal material_view Parameters => new() { toward = Toward, up = Up.IfNone(Vector3.Zero), distance = Distance, share = Share };
    }

    [Description("Stands where the caller puts it, in meters from the origin of the scene. The lens keeps its window at any size of the picture")]
    public sealed record Placed(Camera Camera) : SceneCamera {
        [Description("What a depth plane stores. Omit for one that holds the whole scene")] public Option<DepthRange> Depth { get; init; }

        [Description("Where a camera stood, a placed one with the lens it was given")]
        internal static Fin<Placed> Of(SceneCamera camera, shading_camera_view view, PixelExtent extent)
            => (camera switch {
                Placed placed => Fin.Succ(placed),
                Framed => ViewWindow.Validated(view.camera.lens.center, view.camera.lens.size).Map(window => new Placed(new Camera(view.camera.view_to_world,
                    view.camera.lens.kind is shading_camera_projection.orthographic ? new Projection.Orthographic(extent, window) : new Projection.Rectilinear(extent, window), None))),
            }).Map(stood => stood with { Depth = Some(DepthRange.Of(view.depth)) });

        internal shading_camera_view Parameters((Vector3 Least, Vector3 Most) bounds) {
            bool parallel = Camera.Lens is Projection.Orthographic;
            return Camera.Metric() with { depth = Depth.IfNone(() => Around(parallel, bounds)).Parameters(parallel) };
        }

        private DepthRange Around(bool parallel, (Vector3 Least, Vector3 Most) bounds) {
            double reach = Vector3.Distance(Camera.ViewToWorld.Translation, Vector3.Lerp(bounds.Least, bounds.Most, 0.5f)) + 0.5d * Vector3.Distance(bounds.Least, bounds.Most);
            return parallel ? new(UnitsNet.Length.FromMeters(reach), UnitsNet.Length.Zero)
                : new(UnitsNet.Length.FromMeters(double.PositiveInfinity), UnitsNet.Length.FromMeters(reach / 1000d));
        }
    }
}

// --- [SAMPLING]

public closed record SceneMethod {
    [Description("First surface alone under filtered light, which casts no shadows. One plane needs no ray tracing")]
    public sealed record Shaded : SceneMethod;

    [Description("As shaded, with every design formed at the pixels of the picture, so it stays sharp however near the camera comes. Rain, wash and regions stay as coarse as one look over the whole surface finds them, and strands, baked rows and drawn units show their maps")]
    public sealed record Formed : SceneMethod;

    [Description("Paths gathered over passes, which end at the true light")]
    public sealed record Traced : SceneMethod;

    [Description("A few paths a frame, cleaned and enlarged to the size of the picture, for a scene that moves. While nothing changes its frames gather and lead over to the true light")]
    public sealed record Denoised : SceneMethod {
        [Description("Side of the traced picture over the side shown")] public float Scale { get; init; } = 1f;
        [Description("Samples of every pixel with which a picture at rest is finished")] public uint Settled { get; init; } = 256u;
    }

    [Description("What a denoiser reads beside a traced picture, seen through clear panes: the color of the surfaces as the light of a picture, and their normals from -1 to 1 as its reflected part. Both gather over the samples, 32 for a still")]
    public sealed record Surfaces : SceneMethod;

    internal material_method Code
        => this switch {
            Shaded => material_method.shaded,
            Formed => material_method.formed,
            Traced => material_method.traced,
            Denoised => material_method.denoised,
            Surfaces => material_method.surfaces,
        };
}

[Description("How light is followed to the camera, as for a quick picture until stated otherwise")]
public sealed record SceneSampling {
    private static readonly material_sampling s_quick = NativeMethods.material_sampling_quick;

    public SceneMethod Method { get; init; } = new SceneMethod.Traced();
    [Description("Samples of every pixel a finished picture holds. A denoised picture draws as many in each frame")] public uint Samples { get; init; } = s_quick.samples;
    [Description("Most samples drawn between two pictures shown on the way")] public uint Step { get; init; } = 8u;
    [Description("Surfaces a path meets after the first")] public uint Bounces { get; init; } = s_quick.bounces;
    [Description("Scattering events along a path before diffusion takes over")] public uint Scatterings { get; init; } = s_quick.scatterings;
    [Description("Most light one bounced path may add, in W/(m² sr)")] public float Brightest { get; init; } = s_quick.brightest;
    [Description("Luminance of a radiance of 1")] public UnitsNet.Luminance WhiteLuminance { get; init; } = UnitsNet.Luminance.FromCandelasPerSquareMeter(s_quick.white_luminance);
    [Description("Refractive index around the shapes")] public float ExteriorIor { get; init; } = s_quick.exterior_ior;
    [Description("Another number draws other grain")] public uint Seed { get; init; }
    [Description("Pixels the whole picture is moved right and down, every ray through the middle of its pixel, as a temporal scaler of the caller asks")] public Option<Vector2> Jitter { get; init; }

    internal material_shot Shot(shading_camera_view view) => new() {
        view = view with { jitter = Jitter.IfNone(Vector2.Zero) },
        centered = Jitter.IsSome ? 1u : 0u,
        sampling = new() {
            method = Method.Code,
            scale = Method is SceneMethod.Denoised rebuilt ? rebuilt.Scale : 0f,
            settled = Method is SceneMethod.Denoised rested ? rested.Settled : 0u,
            samples = Samples,
            bounces = Bounces,
            scatterings = Scatterings,
            seed = Seed,
            brightest = Brightest,
            white_luminance = (float)WhiteLuminance.CandelasPerSquareMeter,
            exterior_ior = ExteriorIor,
        },
    };
}

// --- [SCENES]

[Description("Shapes under a light, seen by one or more cameras side by side. A value to keep, compare and change, which owns nothing")]
public sealed record MaterialScene(params Seq<SceneShape> Shapes) {
    private const uint SwatchCells = 2048u;

    public SceneLighting Light { get; init; } = SceneLighting.Photographic;
    public Seq<SceneCamera> Cameras { get; init; } = [SceneCamera.Framed.Face];
    public SceneSampling Sampling { get; init; } = new();
    [Description("Place in the model the scene is measured from. Omit for the origin of the first mesh")] public Option<(double X, double Y, double Z)> Origin { get; init; }

    [Description("A flat sample seen straight on, which fills a picture of this width and is formed with a texel for each pixel. A margin is the share of the picture the surface goes on past each edge, so that light and shadow there are those of a larger wall")]
    public static MaterialScene Swatch(MaterialFormation material, UnitsNet.Length width, PixelExtent extent, float margin = 0f) {
        float whole = 1f + 2f * margin;
        UnitsNet.Length height = width * extent.Height / extent.Width;
        uint texels = (uint)float.Ceiling(whole * int.Max(extent.Width, extent.Height));
        return new(new SceneShape(new SceneForm.Plane(), new SceneMaterial.Formed(material) {
            Extent = Some((width * whole, height * whole)), CornerMeters = -margin * new Vector2((float)width.Meters, (float)height.Meters), Texels = Some(texels),
        }) { Cells = Some(uint.Min(texels, SwatchCells)) }) {
            Light = SceneLighting.Photographic with { Unit = Some(UnitsNet.UnitMath.Max(width, height)) },
            Cameras = [SceneCamera.Framed.Face with { Share = 1f / whole }],
        };
    }

    [Description("Every shape turned about a point, under a light and camera that stand still")]
    public MaterialScene Turned(Quaternion turn, Vector3 about = default)
        => this with {
            Shapes = Shapes.Map(shape => {
                Vector3 offset = Offset(shape) - about;
                return shape with { CenterMeters = Vector3.Transform(shape.CenterMeters + offset, turn) - offset, Turn = turn * shape.Turn };
            }).Strict(),
        };

    // --- [SHAPES]

    private Seq<MeshBody> Bodies => Shapes.Choose(static shape => shape.Form is SceneForm.Mesh mesh ? Some(mesh.Body) : None);

    internal (double X, double Y, double Z) Place => Origin.IfNone(() => Bodies.Head.Map(static body => body.Origin).IfNone(default((double X, double Y, double Z))));

    internal Seq<MeshBody> Meshes => Bodies.Map(SceneShape.Placeless).Distinct().Strict();

    internal Seq<MaterialFormation> Formations
        => Shapes.Bind(static shape => shape.Materials).Choose(static material => material is SceneMaterial.Formed formed ? Some(formed.Formation) : None);

    internal Seq<MaterialDesign> Designs => Formations.Choose(static formation => formation is MaterialDesign design ? Some(design) : None).Distinct().Strict();

    internal Vector3 Offset(SceneShape shape)
        => shape.Form is SceneForm.Mesh { Body.Origin: var origin } && Place is var place
            ? new((float)(origin.X - place.X), (float)(origin.Y - place.Y), (float)(origin.Z - place.Z))
            : Vector3.Zero;

    // --- [COMPARISON]

    internal bool StandsAs(MaterialScene other) => Shapes == other.Shapes && Place == other.Place;

    internal bool GathersWith(MaterialScene other) => Unlimited == other.Unlimited;

    private MaterialScene Unlimited => this with { Sampling = Sampling with { Samples = 0u, Step = 0u } };
}
