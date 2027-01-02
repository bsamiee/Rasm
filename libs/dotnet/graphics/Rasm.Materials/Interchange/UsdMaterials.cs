using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml;
using System.Xml.Linq;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UsdMaterials : MaterialFormat {
    private const string Package = ".usdz";
    private const string Text = ".usda";
    private const string Binary = ".usdc";
    private const string Either = ".usd";

    public Option<MaterialShape> Shape { get; init; }
    public bool OpenPbr { get; init; } = true;
    public bool ZUp { get; init; } = true;

    public override string Name => "USD";
    public override Seq<string> Extensions => [Package, Text, Either, Binary];
    public override Seq<string> Written => [Package, Text, Either];
    public override Seq<MaterialProperty> Properties => (FidelityTable.PreviewSurface.Stated + (OpenPbr ? FidelityTable.OpenPbr.Stated : [])).Distinct().Strict();

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps)
        => maps.Stored.Map(stored => FidelityTable.PreviewSurface.Rows(stored) + (OpenPbr ? FidelityTable.OpenPbr.Rows(stored) : []));

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => from allowed in IO.lift(Fault.Unless(!file.EndsWith(Binary, StringComparison.OrdinalIgnoreCase), ImagingReason.Unsupported, file))
           let stem = Path.GetFileNameWithoutExtension(file)
           from asset in IO.lift(UsdAsset.Of(maps, stem, this))
           select file.EndsWith(Package, StringComparison.OrdinalIgnoreCase)
               ? Seq((file, (BlobSource)new BlobSource.Writer(stream => UsdPackage.Write(stream, asset.Files(stem + Text)))))
               : asset.Files(file);

    public override IO<Seq<MaterialImport>> Read(string path)
        => from data in IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token))
           from source in data is [(byte)'P', (byte)'K', ..] ? UsdPackage.Read(data)
               : IO.pure<(ReadOnlyMemory<byte> Layer, Func<string, IO<byte[]>> Asset)>((data, asset =>
                   IO.liftAsync(env => File.ReadAllBytesAsync(Path.GetFullPath(Path.Combine(path, "..", asset)), env.Token))))
           from layer in IO.lift(UsdLayer.Read(source.Layer).MapFail(error => Fault.Wrap(error, ImagingReason.Unreadable, path)))
           let materials = layer.Prims.Filter(static prim => prim.Type is "Material")
           from any in IO.lift(Fault.Unless(!materials.IsEmpty, ImagingReason.NoSamples, $"{path}: {string.Join(", ", layer.Arcs.Map(static arc => $"{arc.Path} {arc.Kind}"))}"))
           from read in materials.MapM(new UsdNetwork(layer, source.Asset).Read)
           select read;
}

internal sealed class UsdAsset(string stem, string chart, bool zUp, MaterialMaps stored, Option<MeshBody> geometry, Option<(XDocument Graph, Seq<(string Name, BlobSource Source)> Images)> document) {
    internal const string TextureId = "UsdUVTexture";
    internal const string CoordinatesId = "UsdPrimvarReader_float2";
    internal const string PrimaryChart = "st";
    internal const string AttributesKey = "material";
    internal const string UnitKey = "unit";
    internal const string LuminanceKey = "candela_per_square_meter";
    private const string CoatSuffix = "preview_clearcoat";
    private const string Placement = "xformOp:translate";
    private static readonly float s_centimetersPerMeter = (float)UnitsNet.Length.FromMeters(1d).Centimeters;

    private static readonly SurfacePicture s_body = new("preview_diffuse", SurfacePicture.Substrate, static point => new Vector4(point.matte * (1f - point.metalness), 1f)) { Color = true };

    private static readonly SurfacePicture s_facing = new("preview_specular", [MaterialProperty.Specular, MaterialProperty.SpecularIor, .. SurfacePicture.Substrate],
        static point => new Vector4(Vector3.Lerp(point.reflectance, point.metal, point.metalness), 1f)) { Color = true };

    private static readonly SurfacePicture s_color = new("preview_color", SurfacePicture.Substrate, static point => new Vector4(Vector3.Lerp(point.matte, point.metal, point.metalness), 1f)) { Color = true };

    private static readonly SurfacePicture s_surface = new("preview_orm", [MaterialProperty.Visibility, MaterialProperty.Conductor, .. SurfacePicture.Highlight],
        static point => new Vector4(point.visibility, point.roughness, point.metalness, 1f));

    private static readonly SurfacePicture s_light = SurfacePicture.Light with { Suffix = "preview_emissive" };

    private static readonly SurfacePicture s_presence = new("preview_opacity", [MaterialProperty.GeometryOpacity, MaterialProperty.Conductor, .. SurfacePicture.Clear],
        static point => new Vector4(point.opacity * (1f - point.transmission * (1f - point.metalness)), 0f, 0f, 1f));

    private static readonly SurfacePicture s_normal = SurfacePicture.Normal with { Suffix = "preview_normal" };
    private static readonly SurfacePicture s_relief = SurfacePicture.Relief("preview_height");

    private static readonly Seq<(string MaterialX, string Usd)> s_types = [
        ("color3", "color3f"), ("color4", "color4f"), ("vector2", "float2"), ("vector3", "float3"), ("vector4", "float4"), ("integer", "int"), ("boolean", "bool"), ("filename", "asset"), ("string", "string"), ("float", "float"),
    ];

    private readonly string _name = Identifier(stem);
    private readonly FrozenDictionary<string, MeasuredPicture> _pictures = Pictures(stored).Map(picture => picture.Measured(stored))
        .Filter(static picture => picture.Picture != s_relief || picture.Range.Varies(1) || picture.Value.Y is not 0f)
        .ToFrozenDictionary(static picture => picture.Picture.Suffix, StringComparer.Ordinal);

    // --- [CREATION]

    internal static Fin<UsdAsset> Of(MaterialMaps maps, string stem, UsdMaterials format)
        => from stored in maps.Stored
           from geometry in MaterialShape.Geometry(format.Shape, stored)
           let chart = stored.Placement is MapPlacement.Unwrapped held ? held.UvMap.Map(Identifier).IfNone(PrimaryChart) : PrimaryChart
           from graph in format.OpenPbr
               ? new MaterialX { IncludeOcclusion = false }.Document(stored with { Placement = new MapPlacement.Unwrapped(chart, stored.Pitch) { Edges = stored.Placement.Edges } }, stem).Map(Some)
               : Option<(XDocument Graph, Seq<(string Name, BlobSource Source)> Images)>.None
           select new UsdAsset(stem, chart, format.ZUp, stored, geometry.Map(static item => item.Mesh), graph);

    private static Seq<SurfacePicture> Pictures(MaterialMaps maps) {
        bool coated = maps.Reaches(MaterialProperty.Coat, 3);
        return [
            .. coated || maps.Mixed || maps.Matters(MaterialProperty.Specular) || maps.Varies(MaterialProperty.SpecularIor) ? Seq(s_body, s_facing) : [s_color],
            s_surface, s_normal, s_presence, s_relief,
            .. maps.Reaches(MaterialProperty.Emission, 3) ? Seq(s_light) : [],
            .. coated ? Seq(SurfacePicture.Coat(maps.Range(MaterialProperty.SpecularIor).Most.X) with { Suffix = CoatSuffix }) : [],
        ];
    }

    private static string Identifier(string name)
        => string.Concat(name.Select(static (letter, index) => char.IsAsciiLetter(letter) || (index > 0 && char.IsAsciiDigit(letter)) ? letter : '_')) is { Length: > 0 } held ? held : "Material";

    // --- [WRITING]

    private UsdLayer Layer {
        get {
            string material = geometry.IsSome ? $"/{_name}/Materials/{_name}" : $"/{_name}";
            return new UsdLayer(
                [("defaultPrim", new UsdValue.Text(_name)), ("metersPerUnit", new UsdValue.Number(1d)), ("upAxis", new UsdValue.Text(zUp ? nameof(Vector3.Z) : nameof(Vector3.Y)))],
                [
                    .. geometry.IsSome ? Seq(new UsdPrim($"/{_name}", "Xform") { Metadata = [("kind", new UsdValue.Text("component"))] }, new UsdPrim($"/{_name}/Materials", "Scope")) : [],
                    .. Material(material),
                    .. geometry.Map(held => Mesh($"/{_name}/Surface", material, held)).ToSeq(),
                ]);
        }
    }

    private static Seq<(string Key, UsdValue Value)> Luminance => [("customData", new UsdValue.Dictionary([("double", LuminanceKey, new UsdValue.Number(1d))]))];

    internal Seq<(string Name, BlobSource Source)> Files(string file) => [
        (file, new BlobSource.Bytes(Encoding.UTF8.GetBytes(UsdText.Write(Layer)))),
        .. toSeq(_pictures.Values).Filter(static picture => picture.IsMap).Map(picture => (PackedPicture.FileName(stem, picture.Picture.Suffix), (BlobSource)new BlobSource.Writer(picture.Packed.Write))),
        .. document.Map(static graph => graph.Images).ToSeq().Flatten(),
    ];

    private Seq<UsdPrim> Material(string path) {
        Option<(Seq<UsdPrim> Nodes, Seq<UsdAttribute> Outputs)> graph = document.Map(held => Nodes(held.Graph, $"{path}/OpenPBR"));
        UsdPrim root = new(path, "Material") {
            Metadata = [
                .. graph.IsSome ? Seq<(string, UsdValue)>((UsdPrim.SchemaKey, new UsdValue.List([new UsdValue.Text("MaterialXConfigAPI")]))) : [],
                ("customData", new UsdValue.Dictionary([("string", AttributesKey, new UsdValue.Text((document.IsSome ? FidelityTable.OpenPbr : FidelityTable.PreviewSurface).Statement(stored, finish: document.IsNone).ToJsonString()))])),
            ],
            Attributes = [
                .. graph.IsSome ? Seq(UsdAttribute.Of("string", "config:mtlx:version", new UsdValue.Text(MaterialExpression.Version)) with { Uniform = true }) : [],
                .. graph.Map(static held => held.Outputs).ToSeq().Flatten(),
                UsdAttribute.From("token", "outputs:surface", $"{path}/Preview.outputs:surface"),
                .. _pictures.ContainsKey(s_relief.Suffix) ? Seq(UsdAttribute.From("token", "outputs:displacement", $"{path}/Preview.outputs:displacement")) : [],
            ],
        };
        return [root, .. PreviewNodes(path), .. graph.IsSome ? Seq(new UsdPrim($"{path}/OpenPBR", "NodeGraph")) : [], .. graph.Map(static held => held.Nodes).ToSeq().Flatten()];
    }

    private UsdPrim Mesh(string path, string material, MeshBody mesh) {
        Seq<Vector3> positions = toSeq(MemoryMarshal.ToEnumerable(mesh.Positions)).Strict();
        Seq<(string, UsdValue)> vertex = [("interpolation", new UsdValue.Text("vertex"))];
        return new UsdPrim(path, "Mesh") {
            Metadata = [(UsdPrim.SchemaKey, new UsdValue.List([new UsdValue.Text("MaterialBindingAPI")]))],
            Attributes = [
                UsdAttribute.Of("bool", "doubleSided", new UsdValue.Number(stored.IsSolid ? 0d : 1d)) with { Uniform = true },
                UsdAttribute.Of("float3[]", "extent", Points([positions.Reduce(Vector3.Min), positions.Reduce(Vector3.Max)])),
                UsdAttribute.Of("int[]", "faceVertexCounts", new UsdValue.List(toSeq(Enumerable.Repeat<UsdValue>(new UsdValue.Number(3d), mesh.Triangles.Length / 3)))),
                UsdAttribute.Of("int[]", "faceVertexIndices", new UsdValue.List(toSeq(MemoryMarshal.ToEnumerable(mesh.Triangles)).Map<UsdValue>(static index => new UsdValue.Number(index)))),
                new UsdAttribute("rel", "material:binding") { Sources = [material] },
                UsdAttribute.Of("normal3f[]", "normals", Points(toSeq(MemoryMarshal.ToEnumerable(mesh.Normals.Values)))) with { Metadata = vertex },
                UsdAttribute.Of("point3f[]", "points", Points(positions)),
                UsdAttribute.Of("texCoord2f[]", $"primvars:{chart}", new UsdValue.List(toSeq(MemoryMarshal.ToEnumerable(mesh.Coordinates.Values)).Map(static at => UsdValue.Of(at.X, at.Y)))) with { Metadata = vertex },
                UsdAttribute.Of("token", "subdivisionScheme", new UsdValue.Text("none")) with { Uniform = true },
                .. mesh.Origin is (0d, 0d, 0d) ? [] : Seq(
                    UsdAttribute.Of("double3", Placement, new UsdValue.Tuple([mesh.Origin.X, mesh.Origin.Y, mesh.Origin.Z])),
                    UsdAttribute.Of("token[]", "xformOpOrder", new UsdValue.List([new UsdValue.Text(Placement)])) with { Uniform = true }),
            ],
        };

        static UsdValue Points(Seq<Vector3> values) => new UsdValue.List(values.Map(static at => UsdValue.Of(at.X, at.Y, at.Z)));
    }

    private static UsdAttribute Id(string identifier) => UsdAttribute.Of("token", "info:id", new UsdValue.Text(identifier)) with { Uniform = true };

    // --- [PREVIEW_SURFACE]

    private Seq<UsdPrim> PreviewNodes(string path) {
        float index = stored.Range(MaterialProperty.SpecularIor).Most.X;
        bool split = _pictures.ContainsKey(s_body.Suffix);
        bool clear = stored.Reaches(MaterialProperty.Transmission, 3);
        MeasuredPicture normal = _pictures[s_normal.Suffix];
        Vector3 facing = normal.Value.AsVector3() * 2f - Vector3.One;
        Seq<UsdAttribute> inputs = [
            .. Colored(split ? s_body.Suffix : s_color.Suffix, "diffuseColor"),
            .. split ? Colored(s_facing.Suffix, "specularColor") : Lane(s_surface.Suffix, "metallic", 2),
            .. split ? Seq(UsdAttribute.Of("int", "inputs:useSpecularWorkflow", new UsdValue.Number(1d))) : [],
            .. Colored(s_light.Suffix, "emissiveColor").Map(static light => light with { Metadata = Luminance }),
            .. Lane(s_surface.Suffix, "roughness", 1),
            .. stored.Matters(MaterialProperty.Visibility) ? Lane(s_surface.Suffix, "occlusion", 0) : [],
            .. Lane(CoatSuffix, "clearcoat", 0), .. Lane(CoatSuffix, "clearcoatRoughness", 1),
            .. Lane(s_presence.Suffix, "opacity", 0),
            UsdAttribute.Of("token", "inputs:opacityMode", new UsdValue.Text(clear ? "transparent" : "presence")),
            UsdAttribute.Of("float", "inputs:ior", UsdValue.Of(index)),
            .. normal.IsMap ? Seq(UsdAttribute.From("normal3f", "inputs:normal", $"{path}/{s_normal.Suffix}.outputs:rgb"))
                : facing == Vector3.UnitZ ? [] : Seq(UsdAttribute.Of("normal3f", "inputs:normal", UsdValue.Of(facing.X, facing.Y, facing.Z))),
            .. Lane(s_relief.Suffix, "displacement", 1),
        ];
        Seq<MeasuredPicture> maps = toSeq(_pictures.Values).Filter(static picture => picture.IsMap).Strict();
        return [
            new UsdPrim($"{path}/Preview", "Shader") {
                Attributes = [Id(SurfaceModel.PreviewName), .. inputs, new UsdAttribute("token", "outputs:surface"), .. _pictures.ContainsKey(s_relief.Suffix) ? Seq(new UsdAttribute("token", "outputs:displacement")) : []],
            },
            .. maps.IsEmpty ? [] : Seq(new UsdPrim($"{path}/Coordinates", "Shader") {
                Attributes = [Id(CoordinatesId), UsdAttribute.Of("string", "inputs:varname", new UsdValue.Text(chart)), new UsdAttribute("float2", "outputs:result")],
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
        Vector4 bias = normal ? new Vector4(-1f, -1f, -1f, 0f) : picture.Bias;
        return new UsdPrim($"{path}/{picture.Picture.Suffix}", "Shader") {
            Attributes = [
                Id(TextureId),
                UsdAttribute.Of("asset", "inputs:file", new UsdValue.Asset(PackedPicture.FileName(stem, picture.Picture.Suffix))),
                UsdAttribute.Of("token", "inputs:sourceColorSpace", new UsdValue.Text(picture.Picture.Color ? "sRGB" : "raw")),
                UsdAttribute.From("float2", "inputs:st", $"{path}/Coordinates.outputs:result"),
                UsdAttribute.Of("token", "inputs:wrapS", new UsdValue.Text(Wrap(stored.Placement.Edges.Across))),
                UsdAttribute.Of("token", "inputs:wrapT", new UsdValue.Text(Wrap(stored.Placement.Edges.Down))),
                UsdAttribute.Of("float4", "inputs:scale", UsdValue.Of(scale.X, scale.Y, scale.Z, scale.W)),
                UsdAttribute.Of("float4", "inputs:bias", UsdValue.Of(bias.X, bias.Y, bias.Z, bias.W)),
                .. picture.Picture.Color || normal ? Seq(new UsdAttribute("float3", "outputs:rgb")) : toSeq("rgba").Map(static lane => new UsdAttribute("float", $"outputs:{lane}")),
            ],
        };
    }

    private static string Wrap(WrapMode mode) => mode is WrapMode.Periodic ? "repeat" : MaterialExr.AddressMode(mode);

    // --- [OPEN_PBR]

    private static (Seq<UsdPrim> Nodes, Seq<UsdAttribute> Outputs) Nodes(XDocument document, string path) {
        (Seq<XElement> materials, Seq<XElement> nodes) = toSeq(document.Root!.Elements()).Filter(static node => node.Attribute("nodedef") is not null).Partition(static node => (string?)node.Attribute("type") is "material");
        return (nodes.Bind(node => Shader(node, path)).Strict(), toSeq(materials[0].Elements("input")).Choose(input => Optional((string?)input.Attribute("nodename")).Map(source =>
            UsdAttribute.From("token", $"outputs:mtlx:{(MaterialExpression.Name(input) is "surfaceshader" ? "surface" : "displacement")}", $"{path}/{source}.outputs:out"))).Strict());
    }

    private static Seq<UsdPrim> Shader(XElement node, string path) {
        string name = MaterialExpression.Name(node);
        bool surface = string.Equals((string?)MaterialExpression.Surface.Attribute("node"), node.Name.LocalName, StringComparison.Ordinal);
        Seq<(UsdAttribute Attribute, Option<UsdPrim> Scaled)> inputs = toSeq(node.Elements("input")).Map(input => {
            string port = MaterialExpression.Name(input);
            string type = UsdOf((string?)input.Attribute("type"));
            bool length = surface && (string?)input.Attribute("unit") is "meter";
            Seq<(string, UsdValue)> metadata = [
                .. Optional((string?)input.Attribute("colorspace")).Map(static space => ("colorSpace", (UsdValue)new UsdValue.Text(space))).ToSeq(),
                .. length ? Seq<(string, UsdValue)>(("customData", new UsdValue.Dictionary([("string", UnitKey, new UsdValue.Text("centimeter"))]))) : [],
                .. surface && port is "emission_luminance" ? Luminance : [],
            ];
            string scaled = $"{name}_{port}_centimeters";
            return Optional((string?)input.Attribute("nodename")).Match(
                Some: source => (UsdAttribute.From(type, $"inputs:{port}", $"{path}/{(length ? scaled : source)}.outputs:out") with { Metadata = metadata },
                    length ? Some(new UsdPrim($"{path}/{scaled}", "Shader") {
                        Attributes = [Id("ND_multiply_float"), UsdAttribute.From("float", "inputs:in1", $"{path}/{source}.outputs:out"),
                            UsdAttribute.Of("float", "inputs:in2", UsdValue.Of(s_centimetersPerMeter)), new UsdAttribute("float", "outputs:out")],
                    }) : None),
                None: () => (UsdAttribute.Of(type, $"inputs:{port}", Literal(type, (string)input.Attribute("value")!, length ? s_centimetersPerMeter : 1f)) with { Metadata = metadata }, Option<UsdPrim>.None));
        }).Strict();
        return new UsdPrim($"{path}/{name}", "Shader") {
            Attributes = [Id((string)node.Attribute("nodedef")!), .. inputs.Map(static row => row.Attribute), new UsdAttribute(UsdOf((string?)node.Attribute("type")), "outputs:out")],
        }.Cons(inputs.Choose(static row => row.Scaled));
    }

    private static string UsdOf(string? type) => s_types.Find(row => string.Equals(row.MaterialX, type, StringComparison.Ordinal)).Map(static row => row.Usd).IfNone("token");
    internal static string MaterialXOf(string type) => s_types.Find(row => string.Equals(row.Usd, type, StringComparison.Ordinal)).Map(static row => row.MaterialX).IfNone(type);

    private static UsdValue Literal(string type, string value, float scale) => type switch {
        "asset" => new UsdValue.Asset(value),
        "string" or "token" => new UsdValue.Text(value),
        "bool" => new UsdValue.Number(value is "true" ? 1d : 0d),
        _ => UsdValue.Of([.. value.Split(',').Select(part => float.Parse(part, CultureInfo.InvariantCulture) * scale)]),
    };
}

internal sealed class UsdNetwork(UsdLayer layer, Func<string, IO<byte[]>> asset) {
    private const string Inputs = "inputs:";
    private const string Outputs = "outputs:";
    private const double ReferenceWhite = 203d;

    private readonly FrozenDictionary<string, UsdPrim> _prims = layer.Prims.ToFrozenDictionary(static prim => prim.Path, StringComparer.Ordinal);
    private readonly Seq<(string Path, string Kind)> _arcs = layer.Arcs.Strict();
    private readonly double _meters = layer.Metadata.Stated("metersPerUnit").Bind(static value => value.Amounts.Head).IfNone(0.01d);

    internal IO<MaterialImport> Read(UsdPrim material) {
        Option<UsdPrim> preview = Terminal("outputs:surface");
        (Seq<UsdPrim> known, Seq<UsdPrim> strange) = (Terminal("outputs:mtlx:surface").ToSeq() + preview.ToSeq()).Partition(static node => MaterialExpression.Described(Identifier(node)).IsSome);
        Seq<string> unread = (strange.Map(Identifier) + _arcs.Filter(arc => arc.Path is "/" || Within(material.Path, arc.Path) || Within(arc.Path, material.Path)).Map(static arc => $"{arc.Path} {arc.Kind}")).Strict();
        IO<MaterialImport> read = known.Strict() switch {
            [var full, var plain] => Opened(full) | @catch(static error => !error.IsCancellation && error.IsExpected, _ => Opened(plain).Map(import => import with { Unread = import.Unread.Add(Identifier(full)) })),
            [var only] => Opened(only),
            _ => IO.fail<MaterialImport>(Fault.Of(ImagingReason.Unsupported, $"{material.Path}: {string.Join(", ", unread)}")),
        };
        return read.Map(import => import with { Unread = import.Unread + unread });

        Option<UsdPrim> Terminal(string output) => Linked(material, output).Map(static found => found.Prim);
        IO<MaterialImport> Opened(UsdPrim surface) {
            bool plain = Identifier(surface) is SurfaceModel.PreviewName;
            Option<(UsdPrim Prim, string Port)> displacement = plain ? None : Linked(material, "outputs:mtlx:displacement");
            Option<UsdAttribute> shade = preview.Filter(node => !plain && Identifier(node) is SurfaceModel.PreviewName).Bind(static node => node.Attribute($"{Inputs}occlusion"));
            Seq<string> roots = [surface.Path, .. displacement.Map(static link => link.Prim.Path).ToSeq(), .. shade.Bind(Producer).Map(static link => link.Prim.Path).ToSeq()];
            return from network in GraphSearch.Reach(roots, path => IO.pure(_prims[path]), (_, prim) => prim.Attributes.Choose(Producer).Map(static link => link.Prim.Path))
                   let graph = Document(material, surface, network.Vertices.Map(path => _prims[path]), displacement, shade)
                   from found in MaterialX.Read(graph, path => asset(path).Bind(data => PictureFile.Read(new(path, data), values: true)))
                   from import in IO.lift(found.Head.ToFin(Fault.Of(ImagingReason.Missing, material.Path)))
                   select import;
        }
    }

    private static bool Within(string path, string ancestor) => path.StartsWith(ancestor, StringComparison.Ordinal) && (path.Length == ancestor.Length || path[ancestor.Length] is '/');

    // --- [LINKS]

    private static string Identifier(UsdPrim prim) => MaterialLibrary.Text(prim.Attribute("info:id").Bind(static id => id.Value).Bind(static value => value.Word));

    private static Option<UsdValue> Stated(Option<UsdValue> data, string key)
        => data.Bind(held => held is UsdValue.Dictionary dictionary ? dictionary.Entries.Find(row => string.Equals(row.Key, key, StringComparison.Ordinal)).Map(static row => row.Value) : None);

    private Option<(UsdPrim Prim, string Port)> Linked(UsdPrim prim, string port) => prim.Attribute(port).Bind(Producer);

    private Option<(UsdPrim Prim, string Port)> Connected(UsdAttribute attribute)
        => attribute.Sources.Head.Bind(source => source.IndexOf('.', StringComparison.Ordinal) is >= 0 and var dot && _prims.TryGetValue(source[..dot], out UsdPrim? prim)
            ? Some((prim, source[(dot + 1)..])) : None);

    private Option<(UsdPrim Prim, string Port)> Producer(UsdAttribute attribute)
        => Connected(attribute).Bind(source => source.Prim.Type is "Shader" ? Some(source) : Linked(source.Prim, source.Port));

    private Option<UsdValue> Value(UsdAttribute attribute)
        => attribute.Value || Connected(attribute).Filter(static source => source.Prim.Type is not "Shader").Bind(static source => source.Prim.Attribute(source.Port)).Bind(Value);

    // --- [DOCUMENT]

    private XDocument Document(UsdPrim material, UsdPrim surface, Seq<UsdPrim> shaders, Option<(UsdPrim Prim, string Port)> displacement, Option<UsdAttribute> shade) {
        FrozenSet<string> colors = Seq("diffuseColor", "specularColor", "emissiveColor").Choose(input => Linked(surface, Inputs + input)).Map(static found => found.Prim.Path).ToFrozenSet(StringComparer.Ordinal);
        return new(new XElement("materialx", new XAttribute("version", MaterialExpression.Version), new XAttribute("colorspace", "lin_rec709"), shaders.Map(shader => Element(shader, colors)),
            new XElement("surfacematerial", new XAttribute("name", material.Name), new XAttribute("type", "material"),
                Stated(material.Metadata.Stated("customData"), UsdAsset.AttributesKey).Bind(static text => text.Word).Map(static text => new XAttribute(MaterialExpression.StatementAttribute, text)).ToSeq(),
                Link("surfaceshader", (surface, $"{Outputs}out")),
                displacement.Map(static found => Link("displacementshader", found)).ToSeq(),
                shade.Map(attribute => Input(attribute, SurfaceModel.PreviewName, [])).ToSeq())));
    }

    private static XElement Link(string port, (UsdPrim Prim, string Port) source) => new("input", new XAttribute("name", port), new XAttribute("type", port), Source(source));
    private static Seq<XAttribute> Source((UsdPrim Prim, string Port) source) => [new("nodename", Flat(source.Prim.Path)), new("output", source.Port[Outputs.Length..])];
    private static string Flat(string path) => XmlConvert.EncodeLocalName(path[1..]);

    private XElement Element(UsdPrim prim, FrozenSet<string> colors) {
        string identifier = Identifier(prim);
        Option<XElement> definition = MaterialExpression.Described(identifier);
        string category = definition.Bind(static node => Optional((string?)node.Attribute("node"))).IfNone(identifier.Length > 0 ? XmlConvert.EncodeLocalName(identifier) : prim.Type);
        Seq<string> kinds = definition.ToSeq().Bind(static node => toSeq(node.Elements("output"))).Choose(static output => Optional((string?)output.Attribute("type"))).Strict();
        Seq<UsdAttribute> inputs = prim.Attributes.Filter(static held => held.Name.StartsWith(Inputs, StringComparison.Ordinal)).Strict();
        return new(category, new XAttribute("name", Flat(prim.Path)), new XAttribute("type", kinds is [var only] ? only : "multioutput"),
            identifier.StartsWith("ND_", StringComparison.Ordinal) ? Seq(new XAttribute("nodedef", identifier)) : [],
            inputs.Map(held => Input(held, category, category is UsdAsset.TextureId && held.Name is $"{Inputs}file" && IsCoded() ? [new XAttribute("colorspace", "srgb_texture")] : [])));

        bool IsCoded() => Read("sourceColorSpace").Filter(static space => space is "sRGB" or "raw").Map(static space => space is "sRGB").IfNone(() =>
            colors.Contains(prim.Path) && Read("file").ForAll(static file => Path.GetExtension(file).ToUpperInvariant() is not (".EXR" or ".HDR")));

        Option<string> Read(string name) => prim.Attribute(Inputs + name).Bind(Value).Bind(static value => value.Word);
    }

    private XElement Input(UsdAttribute attribute, string category, Seq<XAttribute> coding) {
        string name = attribute.Name[Inputs.Length..];
        Option<UsdValue> data = attribute.Metadata.Stated("customData");
        Option<string> unit = Stated(data, UsdAsset.UnitKey).Bind(static held => held.Word)
            || Some("centimeter").Filter(_ => string.Equals(category, (string?)MaterialExpression.Surface.Attribute("node"), StringComparison.Ordinal) && name is "transmission_depth" or "subsurface_radius");
        Option<double> gain = name switch {
            "emissiveColor" => Stated(data, UsdAsset.LuminanceKey).Bind(static held => held.Amounts.Head) || Some(ReferenceWhite),
            "emission_luminance" => Stated(data, UsdAsset.LuminanceKey).Bind(static held => held.Amounts.Head),
            "displacement" => Some(_meters).Filter(_ => unit.IsNone),
            _ => None,
        };
        return new("input", new XAttribute("name", name), new XAttribute("type", UsdAsset.MaterialXOf(attribute.Type)),
            (coding + attribute.Metadata.Stated("colorSpace").Bind(static space => space.Word).Map(static space => new XAttribute("colorspace", space)).ToSeq()).Take(1),
            unit.Map(static held => new XAttribute("unit", held)).ToSeq(), gain.Map(static held => new XAttribute(MaterialExpression.GainAttribute, held)).ToSeq(),
            Producer(attribute).Match(
                Some: Source,
                None: () => Value(attribute).Map(value => (name, MaterialLibrary.Text(value.Word)) switch {
                    ("opacityMode", var mode) => mode is "presence" ? "1" : "0",
                    ("varname" or "geomprop", UsdAsset.PrimaryChart) => "",
                    (_, { Length: > 0 } word) => word,
                    _ => attribute.Type is "bool" ? value.Amounts is [> 0d] ? "true" : "false" : string.Join(", ", value.Amounts.Map(static amount => amount.ToString("R", CultureInfo.InvariantCulture))),
                }).Filter(static text => text.Length > 0).Map(static text => new XAttribute("value", text)).ToSeq()));
    }
}
