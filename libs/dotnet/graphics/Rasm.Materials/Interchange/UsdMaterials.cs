using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Xml.Linq;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;
using static Rasm.Imaging.Shading.ShadingTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UsdMaterials : MaterialFormat {
    private const string Package = ".usdz";
    private const string Text = ".usda";
    private const string Binary = ".usdc";
    private const string Either = ".usd";

    public Option<MaterialShape> Shape { get; init; }
    public bool OpenPbr { get; init; } = true;

    public override string Name => "USD";

    public override Seq<string> Extensions => [Package, Text, Either, Binary];

    public override Seq<string> Written => [Package, Text, Either];

    public override Seq<material_property> Properties => (FidelityTable.PreviewSurface.Stated + (OpenPbr ? FidelityTable.OpenPbr.Stated : [])).Distinct().Strict();

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps)
        => maps.Stored.Map(stored => FidelityTable.PreviewSurface.Rows(stored) + (OpenPbr ? FidelityTable.OpenPbr.Rows(stored) : []));

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => from allowed in IO.lift(Fault.Unless(!file.EndsWith(Binary, StringComparison.OrdinalIgnoreCase), ImagingReason.Unsupported, file))
           let stem = Path.GetFileNameWithoutExtension(file)
           from asset in IO.lift(UsdAsset.Of(maps, stem, Shape, OpenPbr))
           select file.EndsWith(Package, StringComparison.OrdinalIgnoreCase)
               ? Seq((file, (BlobSource)new BlobSource.Writer(stream => UsdPackage.Write(stream, asset.Files($"{stem}{Text}")))))
               : asset.Files(file);

    public override IO<Seq<MaterialImport>> Read(string path)
        => from data in IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token))
           from source in data is [(byte)'P', (byte)'K', ..] ? UsdPackage.Read(data)
               : IO.pure<(ReadOnlyMemory<byte> Layer, Func<string, IO<byte[]>> Asset)>((data, asset =>
                   IO.liftAsync(env => File.ReadAllBytesAsync(Path.GetFullPath(asset, Path.GetDirectoryName(Path.GetFullPath(path)) ?? ""), env.Token))))
           from layer in IO.lift(UsdLayer.Read(source.Layer).MapFail(error => Fault.Wrap(error, ImagingReason.Unreadable, path)))
           let materials = layer.Prims.Filter(static prim => prim.Type is "Material")
           from followed in IO.lift(Fault.Unless(!materials.IsEmpty || layer.Arcs.IsEmpty, ImagingReason.Unsupported, UsdNetwork.Named(layer.Arcs)))
           from read in materials.MapM(material => new UsdNetwork(layer, material, source.Asset).Read)
           select read;
}

internal sealed class UsdAsset {
    internal const string PreviewId = "UsdPreviewSurface";
    internal const string TextureId = "UsdUVTexture";
    internal const string CoordinatesId = "UsdPrimvarReader_float2";
    internal const string PrimaryChart = "st";
    internal const string MaterialXVersion = "1.39";
    internal const string AttributesKey = "material";
    internal const string UnitKey = "unit";
    internal const string LuminanceKey = "candela_per_square_meter";
    internal const string LuminanceInput = "emission_luminance";
    internal const string LightInput = "emissiveColor";
    private const string CoatSuffix = "preview_clearcoat";
    private const string Placement = "xformOp:translate";
    private const float CentimetersPerMeter = 100f;

    private static readonly SurfacePicture s_body = new("preview_diffuse", SurfacePicture.Substrate, static point => new Vector4(point.Matte * (1f - point.Metalness), 1f)) { Color = true };
    private static readonly SurfacePicture s_facing = new("preview_specular", [material_property.specular, material_property.specular_ior, .. SurfacePicture.Substrate],
        static point => new Vector4(Vector3.Lerp(point.Reflectance, point.Metal, point.Metalness), 1f)) { Color = true };
    private static readonly SurfacePicture s_color = new("preview_color", SurfacePicture.Substrate, static point => new Vector4(Vector3.Lerp(point.Matte, point.Metal, point.Metalness), 1f)) { Color = true };
    private static readonly SurfacePicture s_surface = new("preview_orm", [material_property.visibility, material_property.conductor, .. SurfacePicture.Highlight],
        static point => new Vector4(point.Visibility, point.Roughness, point.Metalness, 1f));
    private static readonly SurfacePicture s_light = new("preview_emissive", [material_property.emission, material_property.coat], static point => new Vector4(point.Emission, 1f)) { Color = true, Colors = LaneFit.Peak };
    private static readonly Func<float, SurfacePicture> s_coat = static index => new SurfacePicture(CoatSuffix, [.. SurfacePicture.Coated, material_property.coat_roughness, material_property.coat_slope_variance],
        point => new Vector4(point.Coat.Cover(index), point.CoatRoughness, 0f, 1f));
    private static readonly SurfacePicture s_presence = new("preview_opacity", [material_property.geometry_opacity, material_property.transmission, material_property.conductor],
        static point => new Vector4(point.Opacity * (1f - (point.Transmission * (1f - point.Metalness))), 0f, 0f, 1f));
    private static readonly SurfacePicture s_normal = SurfacePicture.Normal with { Suffix = "preview_normal" };
    private static readonly SurfacePicture s_relief = new("preview_height", [material_property.coat_height], static point => new Vector4(0f, point.Height, 0f, 1f)) { Second = LaneFit.Span, Wide = true };

    private readonly string _stem;
    private readonly string _name;
    private readonly string _chart;
    private readonly MaterialMaps _maps;
    private readonly Option<MeshBody> _mesh;
    private readonly FrozenDictionary<string, MeasuredPicture> _pictures;
    private readonly Option<(XDocument Graph, Seq<(string Name, BlobSource Source)> Images)> _graph;

    private UsdAsset(string stem, string chart, MaterialMaps maps, Option<MeshBody> mesh, Option<(XDocument Graph, Seq<(string Name, BlobSource Source)> Images)> graph)
        => (_stem, _name, _chart, _maps, _mesh, _graph, _pictures) = (stem, Identifier(stem), chart, maps, mesh, graph,
            Pictures(maps).ToFrozenDictionary(static picture => picture.Suffix, picture => picture.Measured(maps), StringComparer.Ordinal));

    // --- [CREATION]

    internal static Fin<UsdAsset> Of(MaterialMaps maps, string stem, Option<MaterialShape> shape, bool openPbr)
        => from stored in maps.Stored
           from mesh in MaterialShape.Geometry(shape, stored)
           let chart = stored.Placement is MapPlacement.Unwrapped held ? held.UvMap.Map(Identifier).IfNone(PrimaryChart) : PrimaryChart
           from graph in openPbr
               ? new MaterialX().Document(stored with { Placement = new MapPlacement.Unwrapped(chart, stored.Pitch) { Edges = stored.Placement.Edges } }, stem).Map(Some)
               : Option<(XDocument Graph, Seq<(string Name, BlobSource Source)> Images)>.None
           select new UsdAsset(stem, chart, stored, mesh, graph);

    private static Seq<SurfacePicture> Pictures(MaterialMaps maps) {
        bool coated = maps.Reaches(material_property.coat, 3);
        return [
            .. coated || maps.Mixed || maps.Matters(material_property.specular) || maps.Varies(material_property.specular_ior) ? Seq(s_body, s_facing) : [s_color], s_surface, s_normal, s_presence,
            .. maps.Reaches(material_property.emission, 3) ? Seq(s_light) : [],
            .. coated ? Seq(s_coat(maps.Range(material_property.specular_ior).Most.X)) : [],
            .. maps.Varies(material_property.coat_height) ? Seq(s_relief) : [],
        ];
    }

    private static string Identifier(string name)
        => string.Concat(name.Select(static (letter, index) => char.IsAsciiLetter(letter) || (index > 0 && char.IsAsciiDigit(letter)) ? letter : '_')) is { Length: > 0 } held ? held : "Material";

    // --- [WRITING]

    internal Seq<(string Name, BlobSource Source)> Files(string file) => [
        (file, new BlobSource.Bytes(Encoding.UTF8.GetBytes(UsdText.Write(Layer)))),
        .. toSeq(_pictures.Values).Filter(static picture => picture.IsMap).Map(picture => (picture.FileName(_stem), (BlobSource)new BlobSource.Writer(picture.Write))),
        .. _graph.Map(static graph => graph.Images).ToSeq().Flatten(),
    ];

    private UsdLayer Layer {
        get {
            string material = _mesh.IsSome ? $"/{_name}/Materials/{_name}" : $"/{_name}";
            return new UsdLayer(
                [("defaultPrim", new UsdValue.Text(_name)), ("metersPerUnit", new UsdValue.Number(1d)), ("upAxis", new UsdValue.Text("Y"))],
                [
                    .. _mesh.IsSome ? Seq(new UsdPrim($"/{_name}", "Xform") { Metadata = [("kind", new UsdValue.Text("component"))] }, new UsdPrim($"/{_name}/Materials", "Scope")) : [],
                    .. Material(material),
                    .. _mesh.Map(held => Mesh($"/{_name}/Surface", material, held)).ToSeq(),
                ]);
        }
    }

    private Seq<UsdPrim> Material(string path) {
        Option<(Seq<UsdPrim> Nodes, Seq<UsdAttribute> Outputs)> graph = _graph.Map(held => Nodes(held.Graph, $"{path}/OpenPBR"));
        UsdPrim root = new(path, "Material") {
            Metadata = [
                .. graph.IsSome ? Seq<(string, UsdValue)>((UsdPrim.SchemaKey, new UsdValue.List([new UsdValue.Text("MaterialXConfigAPI")]))) : [],
                ("customData", new UsdValue.Dictionary([("string", AttributesKey, new UsdValue.Text(Attributes))])),
            ],
            Attributes = [
                .. graph.IsSome ? Seq(UsdAttribute.Of("string", "config:mtlx:version", new UsdValue.Text(MaterialXVersion)) with { Uniform = true }) : [],
                .. graph.Map(static held => held.Outputs).ToSeq().Flatten(),
                UsdAttribute.From("token", "outputs:surface", $"{path}/Preview.outputs:surface"),
                .. _pictures.ContainsKey(s_relief.Suffix) ? Seq(UsdAttribute.From("token", "outputs:displacement", $"{path}/Preview.outputs:displacement")) : [],
            ],
        };
        return [root, .. PreviewNodes(path), .. graph.IsSome ? Seq(new UsdPrim($"{path}/OpenPBR", "NodeGraph")) : [], .. graph.Map(static held => held.Nodes).ToSeq().Flatten()];
    }

    private string Attributes
        => JsonSerializer.Serialize(MaterialExr.Fields(_maps, MaterialExr.Constants(_maps)).ToSeq().ToImmutableSortedDictionary(static row => row.Key, static row => row.Value, StringComparer.Ordinal));

    // --- [PREVIEW_SURFACE]

    private Seq<UsdPrim> PreviewNodes(string path) {
        float index = _maps.Range(material_property.specular_ior).Most.X;
        bool split = _pictures.ContainsKey(s_body.Suffix);
        bool clear = _maps.Reaches(material_property.transmission, 3);
        Seq<UsdAttribute> inputs = [
            .. Colored(split ? s_body.Suffix : s_color.Suffix, "diffuseColor"),
            .. split ? Colored(s_facing.Suffix, "specularColor") : Lane(s_surface.Suffix, "metallic", 2),
            .. split ? Seq(UsdAttribute.Of("int", "inputs:useSpecularWorkflow", new UsdValue.Number(1d))) : [],
            .. Colored(s_light.Suffix, LightInput).Map(static light => light with { Metadata = Luminance }),
            .. Lane(s_surface.Suffix, "roughness", 1),
            .. Lane(s_surface.Suffix, "occlusion", 0),
            .. Lane(CoatSuffix, "clearcoat", 0), .. Lane(CoatSuffix, "clearcoatRoughness", 1),
            .. Lane(s_presence.Suffix, "opacity", 0),
            UsdAttribute.Of("token", "inputs:opacityMode", new UsdValue.Text(clear ? "transparent" : "presence")),
            UsdAttribute.Of("float", "inputs:ior", UsdValue.Of(index)),
            .. _pictures[s_normal.Suffix].IsMap ? Seq(UsdAttribute.From("normal3f", "inputs:normal", $"{path}/{s_normal.Suffix}.outputs:rgb")) : [],
            .. Lane(s_relief.Suffix, "displacement", 1),
        ];
        Seq<MeasuredPicture> maps = toSeq(_pictures.Values).Filter(static picture => picture.IsMap).Strict();
        return [
            new UsdPrim($"{path}/Preview", "Shader") {
                Attributes = [Id(PreviewId), .. inputs, new UsdAttribute("token", "outputs:surface"), .. _pictures.ContainsKey(s_relief.Suffix) ? Seq(new UsdAttribute("token", "outputs:displacement")) : []],
            },
            .. maps.IsEmpty ? [] : Seq(new UsdPrim($"{path}/Coordinates", "Shader") {
                Attributes = [Id(CoordinatesId), UsdAttribute.Of("string", "inputs:varname", new UsdValue.Text(_chart)), new UsdAttribute("float2", "outputs:result")],
            }),
            .. maps.Map(picture => Texture(path, picture)),
        ];

        Seq<UsdAttribute> Colored(string suffix, string input) => Optional(_pictures.GetValueOrDefault(suffix)).ToSeq().Map(picture => picture.ColorVaries
            ? UsdAttribute.From("color3f", $"inputs:{input}", $"{path}/{suffix}.outputs:rgb")
            : UsdAttribute.Of("color3f", $"inputs:{input}", UsdValue.Of(picture.Color.X, picture.Color.Y, picture.Color.Z)));

        Seq<UsdAttribute> Lane(string suffix, string input, int lane) => Optional(_pictures.GetValueOrDefault(suffix)).ToSeq().Map(picture => picture.Range.Varies(lane)
            ? UsdAttribute.From("float", $"inputs:{input}", $"{path}/{suffix}.outputs:{"rgba"[lane]}")
            : UsdAttribute.Of("float", $"inputs:{input}", UsdValue.Of(picture.Value[lane])));
    }

    private UsdPrim Texture(string path, MeasuredPicture picture) {
        bool normal = picture.Picture == s_normal;
        Vector4 scale = normal ? new Vector4(2f, 2f, 2f, 1f) : picture.Scale;
        Vector4 bias = normal ? new Vector4(-1f, -1f, -1f, 0f) : picture.Offset;
        return new UsdPrim($"{path}/{picture.Picture.Suffix}", "Shader") {
            Attributes = [
                Id(TextureId),
                UsdAttribute.Of("asset", "inputs:file", new UsdValue.Asset(picture.FileName(_stem))),
                UsdAttribute.Of("token", "inputs:sourceColorSpace", new UsdValue.Text(picture.Picture.Color ? "sRGB" : "raw")),
                UsdAttribute.From("float2", "inputs:st", $"{path}/Coordinates.outputs:result"),
                UsdAttribute.Of("token", "inputs:wrapS", new UsdValue.Text(Wrap(_maps.Placement.Edges.Across))),
                UsdAttribute.Of("token", "inputs:wrapT", new UsdValue.Text(Wrap(_maps.Placement.Edges.Down))),
                UsdAttribute.Of("float4", "inputs:scale", UsdValue.Of(scale.X, scale.Y, scale.Z, scale.W)),
                UsdAttribute.Of("float4", "inputs:bias", UsdValue.Of(bias.X, bias.Y, bias.Z, bias.W)),
                .. picture.Picture.Color || normal ? Seq(new UsdAttribute("float3", "outputs:rgb")) : toSeq("rgba").Map(static lane => new UsdAttribute("float", $"outputs:{lane}")),
            ],
        };
    }

    private static Seq<(string Key, UsdValue Value)> Luminance => [("customData", new UsdValue.Dictionary([("double", LuminanceKey, new UsdValue.Number(1d))]))];

    private static UsdAttribute Id(string identifier) => UsdAttribute.Of("token", "info:id", new UsdValue.Text(identifier)) with { Uniform = true };

    private static string Wrap(WrapMode mode) => mode.Map(black: "black", clamp: "clamp", periodic: "repeat", mirror: "mirror");

    // --- [OPEN_PBR]

    private static (Seq<UsdPrim> Nodes, Seq<UsdAttribute> Outputs) Nodes(XDocument document, string path) {
        FrozenDictionary<string, XElement> elements = document.Root!.Elements().Where(static node => node.Attribute("nodedef") is not null)
            .ToFrozenDictionary(MaterialExpression.Name, StringComparer.Ordinal);
        XElement material = elements.Values.Single(static node => (string?)node.Attribute("type") is "material");
        Seq<string> roots = toSeq(material.Elements("input")).Choose(static input => Optional((string?)input.Attribute("nodename"))).Strict();
        Seq<XElement> reached = Reached(elements, roots);
        return (reached.Bind(node => Shader(node, elements, path)).Strict(), toSeq(material.Elements("input")).Choose(input => Optional((string?)input.Attribute("nodename")).Map(source =>
            UsdAttribute.From("token", $"outputs:mtlx:{(MaterialExpression.Name(input) is "surfaceshader" ? "surface" : "displacement")}", $"{path}/{source}.outputs:out"))).Strict());
    }

    private static Seq<XElement> Reached(FrozenDictionary<string, XElement> elements, Seq<string> roots) {
        LanguageExt.HashSet<string> seen = Next(toHashSet(roots), toHashSet(roots));
        return toSeq(elements.Values).Filter(node => seen.Contains(MaterialExpression.Name(node))).Strict();

        LanguageExt.HashSet<string> Next(LanguageExt.HashSet<string> held, LanguageExt.HashSet<string> edge) {
            LanguageExt.HashSet<string> found = toHashSet(edge.AsEnumerable().SelectMany(name => elements[name].Elements("input")).Select(static input => (string?)input.Attribute("nodename")).OfType<string>()) - held;
            return found.IsEmpty ? held : Next(held + found, found);
        }
    }

    private static Seq<UsdPrim> Shader(XElement node, FrozenDictionary<string, XElement> elements, string path) {
        string name = MaterialExpression.Name(node);
        bool surface = string.Equals((string?)MaterialExpression.Surface.Attribute("node"), node.Name.LocalName, StringComparison.Ordinal);
        Seq<(UsdAttribute Attribute, Option<UsdPrim> Scaled)> inputs = toSeq(node.Elements("input")).Map(input => {
            string port = MaterialExpression.Name(input);
            string type = Kind((string?)input.Attribute("type"));
            bool length = surface && (string?)input.Attribute("unit") is "meter";
            Seq<(string, UsdValue)> metadata = [
                .. Optional((string?)input.Attribute("colorspace")).Map(static space => ("colorSpace", (UsdValue)new UsdValue.Text(space))).ToSeq(),
                .. length ? Seq<(string, UsdValue)>(("customData", new UsdValue.Dictionary([("string", UnitKey, new UsdValue.Text("centimeter"))]))) : [],
                .. surface && port is LuminanceInput ? Luminance : [],
            ];
            string scaled = $"{name}_{port}_centimeters";
            return Optional((string?)input.Attribute("nodename")).Match(
                Some: source => (UsdAttribute.From(type, $"inputs:{port}", $"{path}/{(length ? scaled : source)}.outputs:out") with { Metadata = metadata },
                    length ? Some(new UsdPrim($"{path}/{scaled}", "Shader") {
                        Attributes = [Id("ND_multiply_float"), UsdAttribute.From("float", "inputs:in1", $"{path}/{source}.outputs:out"),
                            UsdAttribute.Of("float", "inputs:in2", UsdValue.Of(CentimetersPerMeter)), new UsdAttribute("float", "outputs:out")],
                    }) : None),
                None: () => (UsdAttribute.Of(type, $"inputs:{port}", Literal(type, (string)input.Attribute("value")!, length ? CentimetersPerMeter : 1f)) with { Metadata = metadata }, Option<UsdPrim>.None));
        }).Strict();
        return new UsdPrim($"{path}/{name}", "Shader") {
            Attributes = [Id((string)node.Attribute("nodedef")!), .. inputs.Map(static row => row.Attribute), new UsdAttribute(Kind((string?)node.Attribute("type")), "outputs:out")],
        }.Cons(inputs.Choose(static row => row.Scaled));
    }

    private static string Kind(string? type) => type switch {
        "color3" => "color3f",
        "color4" => "color4f",
        "vector2" => "float2",
        "vector3" => "float3",
        "vector4" => "float4",
        "integer" => "int",
        "boolean" => "bool",
        "filename" => "asset",
        "string" => "string",
        "float" => "float",
        _ => "token",
    };

    private static UsdValue Literal(string type, string value, float scale) => type switch {
        "asset" => new UsdValue.Asset(value),
        "string" or "token" => new UsdValue.Text(value),
        "bool" => new UsdValue.Number(value is "true" ? 1d : 0d),
        _ => UsdValue.Of([.. value.Split(',').Select(part => float.Parse(part, CultureInfo.InvariantCulture) * scale)]),
    };

    // --- [GEOMETRY]

    private UsdPrim Mesh(string path, string material, MeshBody mesh) {
        Seq<Vector3> positions = toSeq(MemoryMarshal.ToEnumerable(mesh.Positions)).Strict();
        Seq<(string, UsdValue)> vertex = [("interpolation", new UsdValue.Text("vertex"))];
        return new UsdPrim(path, "Mesh") {
            Metadata = [(UsdPrim.SchemaKey, new UsdValue.List([new UsdValue.Text("MaterialBindingAPI")]))],
            Attributes = [
                UsdAttribute.Of("bool", "doubleSided", new UsdValue.Number(1d)) with { Uniform = true },
                UsdAttribute.Of("float3[]", "extent", Points([positions.Reduce(Vector3.Min), positions.Reduce(Vector3.Max)])),
                UsdAttribute.Of("int[]", "faceVertexCounts", new UsdValue.List(toSeq(Enumerable.Repeat<UsdValue>(new UsdValue.Number(3d), mesh.Triangles.Length / 3)))),
                UsdAttribute.Of("int[]", "faceVertexIndices", new UsdValue.List(toSeq(MemoryMarshal.ToEnumerable(mesh.Triangles)).Map<UsdValue>(static index => new UsdValue.Number(index)))),
                new UsdAttribute("rel", "material:binding") { Sources = [material] },
                UsdAttribute.Of("normal3f[]", "normals", Points(toSeq(MemoryMarshal.ToEnumerable(mesh.Normals.Values)))) with { Metadata = vertex },
                UsdAttribute.Of("point3f[]", "points", Points(positions)),
                UsdAttribute.Of("texCoord2f[]", $"primvars:{_chart}", new UsdValue.List(toSeq(MemoryMarshal.ToEnumerable(mesh.Coordinates.Values)).Map(static at => UsdValue.Of(at.X, at.Y)))) with { Metadata = vertex },
                UsdAttribute.Of("token", "subdivisionScheme", new UsdValue.Text("none")) with { Uniform = true },
                .. mesh.Origin is (0d, 0d, 0d) ? [] : Seq(
                    UsdAttribute.Of("double3", Placement, new UsdValue.Tuple([mesh.Origin.X, mesh.Origin.Y, mesh.Origin.Z])),
                    UsdAttribute.Of("token[]", "xformOpOrder", new UsdValue.List([new UsdValue.Text(Placement)])) with { Uniform = true }),
            ],
        };

        static UsdValue Points(Seq<Vector3> values) => new UsdValue.List(values.Map(static at => UsdValue.Of(at.X, at.Y, at.Z)));
    }
}

internal sealed class UsdNetwork {
    private sealed record Texture(string Key, string File, Vector4 Scale, Vector4 Bias, int Lane, bool Color) {
        internal (WrapMode Across, WrapMode Down) Edges { get; init; }
        internal Option<string> Chart { get; init; }

        internal Vector4 Decoded(Vector4 sample) => Lane < 0 ? (sample * Scale) + Bias : new Vector4((sample[Lane] * Scale[Lane]) + Bias[Lane]);
    }

    private const string Inputs = "inputs:";
    private const string Outputs = "outputs:";
    private const string TransformId = "UsdTransform2d";

    private static readonly Seq<(Option<string> Input, Seq<material_property> Properties)> s_read = [
        (None, [
            material_property.@base, material_property.conductor, material_property.specular, material_property.specular_roughness, material_property.specular_ior, material_property.geometry_opacity,
            material_property.transmission, material_property.slope, material_property.visibility,
        ]),
        ("clearcoat", [material_property.coat, material_property.coat_roughness, material_property.coat_ior, material_property.coat_darkening, material_property.coat_slope]),
        ("displacement", [material_property.height, material_property.coat_height]), ("emissiveColor", [material_property.emission]),
    ];
    private static readonly Seq<(string Input, bool Color, Vector4 Absent)> s_inputs = [
        ("diffuseColor", true, new(0.18f, 0.18f, 0.18f, 1f)), ("specularColor", true, new(0f, 0f, 0f, 1f)), ("emissiveColor", true, new(0f, 0f, 0f, 1f)), ("useSpecularWorkflow", false, Vector4.Zero),
        ("metallic", false, Vector4.Zero), ("roughness", false, new(0.5f)), ("clearcoat", false, Vector4.Zero), ("clearcoatRoughness", false, new(0.01f)), ("opacity", false, Vector4.One),
        ("opacityThreshold", false, Vector4.Zero), ("ior", false, new(CoatFinish.UsualIndex)), ("normal", false, new(0f, 0f, 1f, 0f)), ("displacement", false, Vector4.Zero), ("occlusion", false, Vector4.One),
    ];

    private readonly UsdPrim _material;
    private readonly Func<string, IO<byte[]>> _asset;
    private readonly FrozenDictionary<string, UsdPrim> _prims;
    private readonly Seq<UsdPrim> _shaders;
    private readonly Seq<(string Path, string Kind)> _arcs;
    private readonly float _meters;

    internal UsdNetwork(UsdLayer layer, UsdPrim material, Func<string, IO<byte[]>> asset) {
        (_material, _asset) = (material, asset);
        _prims = layer.Prims.ToFrozenDictionary(static prim => prim.Path, StringComparer.Ordinal);
        _shaders = layer.Prims.Filter(prim => prim.Type is "Shader" && Within(prim.Path, material.Path)).Strict();
        _arcs = layer.Arcs.Filter(arc => arc.Path is "/" || Within(material.Path, arc.Path) || Within(arc.Path, material.Path)).Strict();
        _meters = (float)layer.Metadata.Find(static row => row.Key is "metersPerUnit").Bind(static row => row.Value.Amounts.Head).IfNone(0.01d);

        static bool Within(string path, string ancestor) => path.StartsWith($"{ancestor}/", StringComparison.Ordinal) || string.Equals(path, ancestor, StringComparison.Ordinal);
    }

    internal static string Named(Seq<(string Path, string Kind)> arcs) => string.Join(", ", arcs.Map(static arc => $"{arc.Path} {arc.Kind}"));

    internal IO<MaterialImport> Read
        => from whole in IO.lift(Fault.Unless(_arcs.IsEmpty, ImagingReason.Unsupported, Named(_arcs)))
           from description in IO.lift(MaterialExr.Read(Stated))
           let graph = Terminal("outputs:mtlx:surface").Filter(static node => MaterialExpression.Category(Identifier(node)).IsSome).Map(node => (Node: node, Read: Graph(node, description)))
           let preview = Terminal("outputs:surface").Filter(static node => Identifier(node) is UsdAsset.PreviewId).Map(node => Preview(node, description))
           from read in (graph, preview) switch {
               ( { IsSome: true } first, { IsSome: true } second) => (first, second).Apply(static (full, plain) => +full.Read.Catch(static error => error.IsExpected,
                   _ => plain.Map(import => import with { Unread = import.Unread.Add(Identifier(full.Node)) }))).As().IfNone(Unknown),
               _ => (graph.Map(static full => full.Read) || preview).IfNone(Unknown),
           }
           select read;

    private IO<MaterialImport> Unknown
        => IO.fail<MaterialImport>(Fault.Of(ImagingReason.Unsupported, $"{_material.Path}: {(Terminal("outputs:mtlx:surface") || Terminal("outputs:surface")).Map(Identifier).IfNone("no surface")}"));

    private Seq<string> Unread => _shaders.Map(Identifier).Filter(static id => id is TransformId).Distinct().Strict();

    private Map<string, string> Stated
        => _material.Stated("customData").Bind(static data => Entry(data, UsdAsset.AttributesKey)).Bind(static text => text.Word)
            .Map(static text => toMap((JsonSerializer.Deserialize<ImmutableDictionary<string, string>>(text) ?? []).Select(static row => (row.Key, row.Value)))).IfNone([]);

    private static Option<UsdValue> Entry(UsdValue data, string key)
        => data is UsdValue.Dictionary dictionary ? dictionary.Entries.Find(row => string.Equals(row.Key, key, StringComparison.Ordinal)).Map(static row => row.Value) : None;

    private static Option<float> Luminance(UsdPrim shader, string input)
        => shader.Attribute($"{Inputs}{input}").Bind(static light => light.Stated("customData")).Bind(static data => Entry(data, UsdAsset.LuminanceKey)).Bind(static value => value.Amounts.Head).Map(static amount => (float)amount);

    private static string Identifier(UsdPrim prim) => prim.Attribute("info:id").Bind(static id => id.Value).Bind(static value => value.Word).IfNone("");

    private Option<UsdPrim> Terminal(string output) => Linked(_material, output).Map(static found => found.Prim);

    private Option<(UsdPrim Prim, string Port)> Linked(UsdPrim prim, string port) => prim.Attribute(port).Bind(static held => held.Sources.Head).Bind(Producer);

    private Option<(UsdPrim Prim, string Port)> Producer(string source)
        => source.Split('.', 2) is [var path, var port] && _prims.TryGetValue(path, out UsdPrim? prim)
            ? prim.Type is "Shader" ? Some((prim, port)) : Linked(prim, port)
            : None;

    private Option<UsdValue> Value(UsdPrim prim, string name) => prim.Attribute(name).Bind(Value);

    private Option<UsdValue> Value(UsdAttribute attribute)
        => attribute.Value || attribute.Sources.Head.Bind(source => source.Split('.', 2) is [var path, var port] && _prims.TryGetValue(path, out UsdPrim? prim) && prim.Type is not "Shader"
            ? Value(prim, port) : None);

    // --- [OPEN_PBR]

    private IO<MaterialImport> Graph(UsdPrim surface, MaterialExr.Description description)
        => from imports in MaterialX.Read(Document(surface), path => _asset(path).Bind(data => ImageFile.Read(new(path, data), values: true)))
           from held in IO.lift(imports.Head.ToFin(Fault.Of(ImagingReason.Missing, _material.Path)))
           let missing = description.Values.Properties.Filter(property => !held.Maps.States(property)).Strict()
           from restored in IO.lift(missing.IsEmpty ? held.Maps
               : MaterialMaps.Of(held.Maps.Values.With(missing, description.Values.Texel), toSeq(held.Maps.Planes)))
           from lit in IO.lift(Lit(restored, _shaders.Choose(static shader => Luminance(shader, UsdAsset.LuminanceInput)).Head.IfNone(1f)))
           from shaded in Shaded(lit)
           select held with { Name = _material.Name, Maps = Stated.IsEmpty ? shaded with { Placement = held.Maps.Planes.IsEmpty ? shaded.Placement : held.Maps.Placement } : description.Applied(shaded), Unread = held.Unread + Unread };

    private static Fin<MaterialMaps> Lit(MaterialMaps maps, float luminance) {
        return luminance is 1f ? maps : MaterialMaps.Of(maps.Values.Mapped(material_property.emission, Scaled),
            toSeq(maps.Planes).Map(plane => plane.Channel.Property is material_property.emission ? plane.Mapped(Scaled) : plane).Strict());

        Vector4 Scaled(Vector4 light) => light with { W = light.W * luminance };
    }

    private IO<MaterialMaps> Shaded(MaterialMaps maps)
        => Terminal("outputs:surface").Filter(static node => Identifier(node) is UsdAsset.PreviewId).Bind(preview => Linked(preview, "inputs:occlusion"))
            .Filter(static found => Identifier(found.Prim) is UsdAsset.TextureId).Bind(found => Opened("occlusion", color: false, found.Prim, found.Port)).Match(
                Some: texture => from data in _asset(texture.File)
                                 from pixels in ImageFile.Read(new(texture.File, data), values: true)
                                 let shade = PropertyPlane.Of(material_property.visibility, pixels.Map(new PixelContent.Values(), texture.Decoded))
                                 from shaded in IO.lift(maps.Planes.IsEmpty || (shade.Extent, shade.Window) == (maps.Extent, maps.Window) ? MaterialMaps.Of(maps.Values, toSeq(maps.Planes).Add(shade)) : maps)
                                 select shaded,
                None: () => IO.pure(maps));

    private XDocument Document(UsdPrim surface)
        => new(new XElement("materialx", new XAttribute("version", UsdAsset.MaterialXVersion), new XAttribute("colorspace", "lin_rec709"),
            _shaders.Choose(static prim => MaterialExpression.Category(Identifier(prim)).Map(category => (prim, category))).Map(row => Element(row.prim, row.category)),
            new XElement("surfacematerial", new XAttribute("name", _material.Name), new XAttribute("type", "material"),
                Shader("surfaceshader", surface), Terminal("outputs:mtlx:displacement").Map(node => Shader("displacementshader", node)).ToSeq())));

    private static XElement Shader(string port, UsdPrim node)
        => new("input", new XAttribute("name", port), new XAttribute("type", port), new XAttribute("nodename", Flat(node.Path)));

    private XElement Element(UsdPrim prim, string category)
        => new(category, new XAttribute("name", Flat(prim.Path)), new XAttribute("nodedef", Identifier(prim)),
            new XAttribute("type", prim.Attributes.Find(static held => held.Name.StartsWith(Outputs, StringComparison.Ordinal)).Map(static held => Sort(held.Type)).IfNone("float")),
            prim.Attributes.Filter(static held => held.Name.StartsWith(Inputs, StringComparison.Ordinal)).Map(held => Input(held, category)));

    private XElement Input(UsdAttribute attribute, string category) {
        string name = attribute.Name[Inputs.Length..];
        bool length = string.Equals(category, (string?)MaterialExpression.Surface.Attribute("node"), StringComparison.Ordinal) && name is "transmission_depth" or "subsurface_radius";
        return new XElement("input", new XAttribute("name", name), new XAttribute("type", Sort(attribute.Type)),
            attribute.Stated("colorSpace").Bind(static space => space.Word).Map(static space => new XAttribute("colorspace", space)).ToSeq(),
            (attribute.Stated("customData").Bind(static data => Entry(data, UsdAsset.UnitKey)).Bind(static unit => unit.Word) || (length ? Some("centimeter") : None)).Map(static unit => new XAttribute("unit", unit)).ToSeq(),
            (attribute.Sources.Head.Bind(Producer).Map(static found => new XAttribute("nodename", Flat(found.Prim.Path)))
                || Value(attribute).Map(value => new XAttribute("value", Literal(attribute.Type, value)))).ToSeq());
    }

    private static string Literal(string type, UsdValue value)
        => value.Word.IfNone(() => type is "bool" ? value.Amounts is [> 0d] ? "true" : "false" : string.Join(", ", value.Amounts.Map(static amount => amount.ToString("R", CultureInfo.InvariantCulture))));

    private static string Flat(string path) => path[1..].Replace('/', '_');

    private static string Sort(string type) => type switch {
        "color3f" => "color3",
        "color4f" => "color4",
        "float2" => "vector2",
        "float3" => "vector3",
        "float4" => "vector4",
        "int" => "integer",
        "bool" => "boolean",
        "asset" => "filename",
        var other => other,
    };

    // --- [PREVIEW_SURFACE]

    private IO<MaterialImport> Preview(UsdPrim surface, MaterialExr.Description description) {
        Seq<Texture> textures = s_inputs.Choose(row => Linked(surface, $"{Inputs}{row.Input}").Filter(static found => Identifier(found.Prim) is UsdAsset.TextureId)
            .Bind(found => Opened(row.Input, row.Color, found.Prim, found.Port))).Strict();
        FrozenDictionary<string, Texture> bound = textures.ToFrozenDictionary(static texture => texture.Key, StringComparer.Ordinal);
        FrozenDictionary<string, Vector4> constants = s_inputs.ToFrozenDictionary(static row => row.Input, row => Value(surface, $"{Inputs}{row.Input}")
            .Map(static value => Vector(value.Amounts, 0f)).IfNone(row.Absent), StringComparer.Ordinal);
        Seq<material_property> stated = description.Values.Properties.Filter(static property => !FidelityTable.PreviewSurface.States(property)).Strict();
        Seq<material_property> read = s_read.Filter(row => row.Input.ForAll(name => surface.Attribute($"{Inputs}{name}").IsSome)).Bind(static row => row.Properties).Strict();
        bool clear = Value(surface, "inputs:opacityMode").Bind(static value => value.Word) != Some("presence");
        return from pictures in textures.DistinctBy(static texture => (texture.File, texture.Color)).MapM(texture => _asset(texture.File).Bind(data => ImageFile.Read(new(texture.File, data), values: !texture.Color))
                   .Map(pixels => (Key: (texture.File, texture.Color), Pixels: MaterialMaps.Measured(pixels, texture.Color, ColorEncoding.Srgb))))
               let decoded = pictures.ToFrozenDictionary(static row => row.Key, static row => row.Pixels)
               let edges = textures.Head.Map(static texture => texture.Edges).IfNone((WrapMode.Periodic, WrapMode.Periodic))
               from maps in IO.lift(SurfaceSamples.Maps(textures.ToFrozenDictionary(static texture => texture.Key, texture => decoded[(texture.File, texture.Color)], StringComparer.Ordinal), edges, read, (stated, description.Values.Texel),
                   sampled => Texel(input => bound.TryGetValue(input, out Texture? texture) ? Decoded(texture, sampled(input, Vector4.One)) : _ => constants[input], split: constants["useSpecularWorkflow"].X > 0f, clear, Luminance(surface, UsdAsset.LightInput).IfNone(1f), CoatFinish.Stated(description.Values))))
               let applied = description.Applied(maps)
               select new MaterialImport(_material.Name, applied with { Placement = SurfaceSamples.Placed(applied.Placement, textures.Head.Map(static texture => (texture.Edges, texture.Chart))) }, Unread);

        static Func<int, Vector4> Decoded(Texture texture, Func<int, Vector4> sample) => at => texture.Decoded(sample(at));
    }

    private Func<int, material_texel> Texel(Func<string, Func<int, Vector4>> input, bool split, bool clear, float luminance, Option<CoatFinish> coat) {
        (Func<int, Vector4> body, Func<int, Vector4> facing, Func<int, Vector4> metallic) = (input("diffuseColor"), input("specularColor"), input("metallic"));
        (Func<int, Vector4> index, Func<int, Vector4> presence, Func<int, Vector4> threshold) = (input("ior"), input("opacity"), input("opacityThreshold"));
        (Func<int, Vector4> normal, Func<int, Vector4> height, Func<int, Vector4> shade) = (input("normal"), input("displacement"), input("occlusion"));
        (Func<int, Vector4> roughness, Func<int, Vector4> cover, Func<int, Vector4> coatRoughness, Func<int, Vector4> light) = (input("roughness"), input("clearcoat"), input("clearcoatRoughness"), input("emissiveColor"));
        MetallicRoughness common = new() {
            SheenRoughness = surface_fuzz_sheen(material_texel.Unformed.surface.fuzz_roughness),
            FilmIndex = material_texel.Unformed.surface.film_ior,
        };
        (bool known, CoatFinish finish) = (coat.IsSome, coat.IfNone(CoatFinish.Plain(0f)));
        return at => {
            (float refraction, float least, float held) = (float.Max(index(at).X, 1f), threshold(at).X, presence(at).X);
            (Vector3 seen, Vector3 reflected) = (body(at).AsVector3(), facing(at).AsVector3());
            (Vector3 color, float metalness) = split ? MetallicRoughness.Divided(seen, reflected) : (seen, metallic(at).X);
            float opacity = least > 0f ? held >= least ? 1f : 0f : held;
            Vector2 slope = MetallicRoughness.SlopeOf(normal(at).AsVector3());
            return (common with {
                Body = color,
                Metal = color,
                Metalness = metalness,
                Reflectance = split && metalness <= 0f ? reflected : new Vector3(surface_index_reflect(refraction)),
                Index = refraction,
                Opacity = clear ? 1f : opacity,
                Roughness = roughness(at).X,
                Slope = slope,
                CoatSlope = slope,
                Visibility = shade(at).X,
                Coat = known ? finish.Covering(cover(at).X, refraction) : finish with { Weight = cover(at).X, Index = refraction },
                CoatRoughness = coatRoughness(at).X,
                Transmission = clear ? 1f - opacity : 0f,
                Emission = light(at).AsVector3() * luminance,
                Height = height(at).X * _meters,
            }).Texel(known).With(material_property.transmission, [1f, 1f, 1f, clear ? 1f - opacity : 0f]);
        };
    }

    private Option<Texture> Opened(string input, bool color, UsdPrim texture, string port)
        => Value(texture, "inputs:file").Bind(static file => file.Word).Map(file => new Texture(input, file,
            Value(texture, "inputs:scale").Map(static scale => Vector(scale.Amounts, 1f)).IfNone(Vector4.One),
            Value(texture, "inputs:bias").Map(static bias => Vector(bias.Amounts, 0f)).IfNone(Vector4.Zero),
            port[Outputs.Length..] is [var lane] ? "rgba".IndexOf(lane, StringComparison.Ordinal) : -1,
            color && Value(texture, "inputs:sourceColorSpace").Bind(static space => space.Word) != Some("raw")) {
            Edges = (Edge(texture, "inputs:wrapS"), Edge(texture, "inputs:wrapT")),
            Chart = Linked(texture, "inputs:st").Bind(found => Identifier(found.Prim) is TransformId ? Linked(found.Prim, "inputs:in") : Some(found))
                .Bind(found => Value(found.Prim, "inputs:varname")).Bind(static name => name.Word).Filter(static name => name is not UsdAsset.PrimaryChart),
        });

    private WrapMode Edge(UsdPrim texture, string port) => Value(texture, port).Bind(static mode => mode.Word).Bind(static mode => WrapMode.TryGet(mode, out WrapMode? held) ? Some(held) : None).IfNone(WrapMode.Periodic);

    private static Vector4 Vector(Seq<double> amounts, float absent) => amounts switch {
        [] => new Vector4(absent),
        [var single] => new Vector4((float)single),
        _ => new Vector4(Lane(amounts, 0), Lane(amounts, 1), Lane(amounts, 2), amounts.Count > 3 ? Lane(amounts, 3) : absent),
    };

    private static float Lane(Seq<double> amounts, int index) => (float)amounts.At(index).IfNone(0d);
}
