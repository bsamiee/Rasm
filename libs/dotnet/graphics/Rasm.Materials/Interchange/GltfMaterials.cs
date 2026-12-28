using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Xml.Linq;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;
using SharpGLTF.Memory;
using SharpGLTF.Schema2;
using SharpGLTF.Validation;
using static Rasm.Imaging.Shading.ShadingTypes;
using static Rasm.Materials.Interchange.MaterialExpression;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GltfMaterials : MaterialFormat {
    private const string Binary = ".glb";
    private const string Separate = ".gltf";

    public Option<MaterialShape> Shape { get; init; }

    static GltfMaterials() => ExtensionsFactory.RegisterExtension<Material, Retroreflection>(Retroreflection.Schema, static _ => new Retroreflection());

    public override string Name => FidelityTable.Gltf.Reader;

    public override Seq<string> Extensions => [Binary, Separate];

    public override Seq<MaterialProperty> Properties => FidelityTable.Gltf.Stated;

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps) => FidelityTable.Gltf.Of(maps);

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => from asset in IO.lift(GltfAsset.Of(maps, Path.GetFileNameWithoutExtension(file), Shape))
           from files in file.EndsWith(Separate, StringComparison.OrdinalIgnoreCase) ? asset.Files(file) : IO.pure(Seq((file, (BlobSource)new BlobSource.Writer(asset.Write))))
           select files;

    public override IO<Seq<MaterialImport>> Read(string path)
        => from model in IO.lift(() => ModelRoot.Load(Path.GetFullPath(path), new ReadSettings { Validation = ValidationMode.TryFix }))
               .Catch(static error => error.IsExceptional, error => IO.fail<ModelRoot>(Fault.Of(ImagingReason.Unreadable, path, inner: error))).As()
           from materials in model.LogicalMaterials.MapM(static material => new GltfSource(material).Read)
           select materials;
}

internal sealed class GltfAsset {
    internal sealed record Slot(string Port, string Channel, string Picture, params Seq<int> Lanes) {
        internal bool Color { get; init; }
        internal Option<string> Factor { get; init; }
    }

    internal const float NanometersPerMicrometer = 1000f;
    internal const float AbbeOfUnitDispersion = 20f;
    internal const string SpecularGlossinessChannel = "SpecularGlossiness";
    private const string SpecularSuffix = "specular";

    private static readonly SurfacePicture s_color = new("basecolor", [.. SurfacePicture.Substrate, MaterialProperty.GeometryOpacity], static point => new Vector4(point.Color, point.opacity)) { Color = true };
    private static readonly SurfacePicture s_surface = new("orm", [MaterialProperty.Visibility, MaterialProperty.Conductor, .. SurfacePicture.Highlight],
        static point => new Vector4(point.visibility, surface_roughness_narrow(point.roughness, point.stretch.Length()), point.metalness, 1f));
    private static readonly SurfacePicture s_light = new("emissive", [MaterialProperty.Emission, MaterialProperty.Coat], static point => new Vector4(point.emission, 1f)) { Color = true, Colors = LaneFit.Peak };
    private static readonly SurfacePicture s_coat = new("clearcoat", [.. SurfacePicture.Coated, MaterialProperty.CoatRoughness, MaterialProperty.CoatSlopeVariance],
        static point => new Vector4(surface_coat_cover(point.coat, point.coat_index, SurfaceModel.GltfCoatIndex), point.coat_roughness, 0f, 1f));
    private static readonly SurfacePicture s_coatNormal = new("clearcoat_normal", [MaterialProperty.CoatSlope], static point => SurfacePicture.Facing(point.coat_slope)) { Whole = true };
    private static readonly SurfacePicture s_clear = new("transmission", [MaterialProperty.Transmission, MaterialProperty.Thickness, MaterialProperty.TransmissionDepth],
        static point => new Vector4(point.transmission, point.thickness, 0f, 1f)) { Second = LaneFit.Peak };
    private static readonly SurfacePicture s_sheen = new("sheen", [MaterialProperty.Fuzz, MaterialProperty.FuzzRoughness], static point => new Vector4(point.sheen, point.sheen_roughness)) { Color = true };
    private static readonly SurfacePicture s_film = new("iridescence", [MaterialProperty.ThinFilmWeight, MaterialProperty.ThinFilmThickness],
        static point => new Vector4(point.film, point.film_thickness * NanometersPerMicrometer, 0f, 1f)) { Second = LaneFit.Span };
    private static readonly SurfacePicture s_grain = new("anisotropy", SurfacePicture.Highlight, static point => {
        (float sin, float cos) = float.SinCos(-0.5f * float.Atan2(point.stretch.Y, point.stretch.X));
        return new Vector4(0.5f + (0.5f * cos), 0.5f + (0.5f * sin), surface_roughness_elongate(point.roughness, point.stretch.Length()), 1f);
    }) { Whole = true };
    private static readonly SurfacePicture s_through = new("diffuse_transmission", [MaterialProperty.Subsurface, MaterialProperty.SubsurfaceScatterAnisotropy, MaterialProperty.GeometryThinWalled, MaterialProperty.Coat],
        static point => new Vector4(point.passing, point.passed)) { Color = true };
    private static readonly SurfacePicture s_returned = new("retroreflection", [MaterialProperty.Retroreflection], static point => new Vector4(point.retroreflection, 0f, 0f, 1f));
    private static readonly Func<float, SurfacePicture> s_specular = static facing => new SurfacePicture(SpecularSuffix, [MaterialProperty.Specular, MaterialProperty.SpecularIor, .. SurfacePicture.Substrate],
        point => new Vector4(facing > 0f ? point.reflectance / facing : Vector3.One, 1f)) { Color = true, Colors = LaneFit.Peak };

    internal static Seq<Slot> Slots { get; } = [
        new("base_color", "BaseColor", s_color.Suffix, 0, 1, 2, 3) { Color = true }, new("diffuse", "Diffuse", "", 0, 1, 2, 3) { Color = true },
        new(SurfaceModel.SpecularGlossinessName, SpecularGlossinessChannel, "", 0, 1, 2, 3) { Color = true },
        new("metallic", "MetallicRoughness", s_surface.Suffix, 2) { Factor = "MetallicFactor" }, new("roughness", "MetallicRoughness", s_surface.Suffix, 1) { Factor = "RoughnessFactor" },
        new("occlusion", "Occlusion", s_surface.Suffix, 0), new("normal", "Normal", SurfacePicture.Normal.Suffix, 0, 1, 2),
        new("specular_color", "SpecularColor", SpecularSuffix, 0, 1, 2) { Color = true }, new("specular", "SpecularFactor", "", 3) { Factor = "SpecularFactor" },
        new("clearcoat", "ClearCoat", s_coat.Suffix, 0) { Factor = "ClearCoatFactor" }, new("clearcoat_roughness", "ClearCoatRoughness", s_coat.Suffix, 1) { Factor = "RoughnessFactor" },
        new("clearcoat_normal", "ClearCoatNormal", s_coatNormal.Suffix, 0, 1, 2),
        new("transmission", "Transmission", s_clear.Suffix, 0) { Factor = "TransmissionFactor" }, new("thickness", "VolumeThickness", s_clear.Suffix, 1) { Factor = "ThicknessFactor" },
        new("sheen_color", "SheenColor", s_sheen.Suffix, 0, 1, 2) { Color = true }, new("sheen_roughness", "SheenRoughness", s_sheen.Suffix, 3) { Factor = "RoughnessFactor" },
        new("iridescence", "Iridescence", s_film.Suffix, 0) { Factor = "IridescenceFactor" }, new("iridescence_thickness", "IridescenceThickness", s_film.Suffix, 1),
        new("diffuse_transmission_color", "DiffuseTransmissionColor", s_through.Suffix, 0, 1, 2) { Color = true },
        new("diffuse_transmission", "DiffuseTransmissionFactor", s_through.Suffix, 3) { Factor = "DiffuseTransmissionFactor" },
        new("emissive", "Emissive", s_light.Suffix, 0, 1, 2) { Color = true }, new("anisotropy", "Anisotropy", s_grain.Suffix, 0, 1, 2),
    ];

    private readonly string _name;
    private readonly MaterialMaps _maps;
    private readonly Option<MeshBody> _mesh;
    private readonly FrozenDictionary<string, MeasuredPicture> _pictures;

    private GltfAsset(string name, MaterialMaps maps, Option<MeshBody> mesh)
        => (_name, _maps, _mesh, _pictures) = (name, maps, mesh,
            Pictures(maps).ToFrozenDictionary(static picture => picture.Suffix, picture => picture.Measured(maps), StringComparer.Ordinal));

    // --- [CREATION]

    internal static Fin<GltfAsset> Of(MaterialMaps maps, string name, Option<MaterialShape> shape)
        => from stored in maps.Stored
           from mesh in MaterialShape.Geometry(shape, stored)
           select new GltfAsset(name, stored, mesh);

    private static Seq<SurfacePicture> Pictures(MaterialMaps maps) {
        return [
            s_color, s_surface, SurfacePicture.Normal, s_specular(surface_index_reflect(maps.Range(MaterialProperty.SpecularIor).Most.X)),
            .. Held(MaterialProperty.Emission, 3, s_light), .. Held(MaterialProperty.Coat, 3, s_coat, s_coatNormal), .. Held(MaterialProperty.Transmission, 3, s_clear),
            .. Held(MaterialProperty.Fuzz, 3, s_sheen), .. Held(MaterialProperty.ThinFilmWeight, 0, s_film), .. Held(MaterialProperty.Retroreflection, 0, s_returned),
            .. maps.Reaches(MaterialProperty.GeometryThinWalled) ? Held(MaterialProperty.Subsurface, 3, s_through) : [],
            .. maps.Matters(MaterialProperty.Anisotropy) || maps.Matters(MaterialProperty.HazeAnisotropy) || maps.Matters(MaterialProperty.SlopeCovariance) ? Seq(s_grain) : [],
        ];

        Seq<SurfacePicture> Held(MaterialProperty weight, int lane, params Seq<SurfacePicture> pictures) => maps.Reaches(weight, lane) ? pictures : [];
    }

    // --- [WRITING]

    internal IO<Unit> Write(Stream stream)
        => from images in Encoded
           from written in IO.lift(() => Model(images, static picture => picture.Picture.Suffix).WriteGLB(stream))
           select unit;

    internal IO<Seq<(string Name, BlobSource Source)>> Files(string file)
        => from images in Encoded
           from files in IO.lift(() => {
               Dictionary<string, ArraySegment<byte>> held = new(StringComparer.Ordinal);
               WriteContext.CreateFromDictionary(held).WithTextSettings().WriteTextSchema2(Uri.EscapeDataString(file), Model(images, picture => Uri.EscapeDataString(picture.FileName(_name))));
               return toSeq(held).Map(static row => (Uri.UnescapeDataString(row.Key), (BlobSource)new BlobSource.Bytes(row.Value))).Strict();
           })
           select files;

    private IO<Seq<(string Suffix, MemoryImage Content)>> Encoded
        => toSeq(_pictures.Values).Filter(static picture => picture.IsMap)
            .MapM(static picture => picture.Bytes.Map(bytes => (picture.Picture.Suffix, new MemoryImage(bytes))));

    private ModelRoot Model(Seq<(string Suffix, MemoryImage Content)> images, Func<MeasuredPicture, string> name) {
        ModelRoot root = ModelRoot.CreateModel();
        Material material = root.CreateMaterial(_name);
        FrozenDictionary<string, Texture> textures = images.ToFrozenDictionary(static row => row.Suffix, row => {
            SharpGLTF.Schema2.Image image = root.UseImage(row.Content);
            image.Name = row.Suffix;
            image.AlternateWriteFileName = name(_pictures[row.Suffix]);
            return root.UseTexture(image, root.UseTextureSampler(Wrap(_maps.Placement.Edges.Across), Wrap(_maps.Placement.Edges.Down), TextureMipMapFilter.DEFAULT, TextureInterpolationFilter.DEFAULT));
        }, StringComparer.Ordinal);
        bool solid = _maps.Range(MaterialProperty.GeometryThinWalled).Least.X < 1f;
        material.InitializePBRMetallicRoughness([.. Extensions(solid)]);
        material.Extras = JsonNode.Parse(FidelityTable.Gltf.Statement(_maps, finish: true));
        material.Alpha = _maps.Range(MaterialProperty.GeometryOpacity).Least.X is 1f ? AlphaMode.OPAQUE
            : _maps.Any(MaterialProperty.GeometryOpacity, [], static (_, opacity) => opacity.X is > 0f and < 1f) ? AlphaMode.BLEND : AlphaMode.MASK;
        material.DoubleSided = !solid;
        material.IndexOfRefraction = _maps.Range(MaterialProperty.SpecularIor).Most.X;
        foreach ((Slot slot, SharpGLTF.Schema2.MaterialChannel channel, MeasuredPicture picture) in Slots.Choose(slot =>
            from channel in Optional(material.FindChannel(slot.Channel))
            from picture in Optional(_pictures.GetValueOrDefault(slot.Picture))
            select (slot, channel, picture))) {
            if (slot.Lanes.Exists(picture.Range.Varies))
                channel.SetTexture(0, textures[slot.Picture]);
            if (slot is { Color: true, Port: not "emissive" })
                channel.Color = Factors(picture);
            _ = slot.Factor.Iter(factor => channel.SetFactor(factor, Factor(picture, slot.Lanes[0])));
        }

        Light(material);
        Film(material);
        Grain(material);
        Volume(material, solid);
        Returned(material, textures);
        _ = _mesh.Iter(mesh => Placed(root, material, mesh));
        return root;
    }

    private Seq<string> Extensions(bool solid)
        => Seq<(string Name, string Picture, bool Used)>(
            ("ClearCoat", s_coat.Suffix, true), ("Transmission", s_clear.Suffix, true), ("Volume", s_clear.Suffix, solid), ("Sheen", s_sheen.Suffix, true), ("Iridescence", s_film.Suffix, true),
            ("Anisotropy", s_grain.Suffix, true), ("DiffuseTransmission", s_through.Suffix, true),
            ("Specular", SpecularSuffix, _pictures[SpecularSuffix].ColorVaries || _pictures[SpecularSuffix].Color != Vector3.One))
            .Filter(row => row.Used && _pictures.ContainsKey(row.Picture)).Map(static row => row.Name);

    private static float Factor(MeasuredPicture picture, int lane) => picture.Range.Varies(lane) ? picture.Scale[lane] : picture.Value[lane];

    private static Vector4 Factors(MeasuredPicture picture)
        => Vector4.Clamp(new Vector4(picture.ColorVaries ? picture.Scale.AsVector3() : picture.Color, Factor(picture, 3)), Vector4.Zero,
            picture.Picture.Colors is LaneFit.Peak ? new Vector4(float.MaxValue) : Vector4.One);

    private static TextureWrapMode Wrap(WrapMode mode)
        => mode switch {
            WrapMode.Black or WrapMode.Clamp => TextureWrapMode.CLAMP_TO_EDGE,
            WrapMode.Periodic => TextureWrapMode.REPEAT,
            WrapMode.Mirror => TextureWrapMode.MIRRORED_REPEAT,
        };

    private void Light(Material material) {
        if (!_pictures.TryGetValue(s_light.Suffix, out MeasuredPicture? picture) || material.FindChannel("Emissive") is not { } channel)
            return;
        float strongest = SurfaceModel.Largest(picture.Color);
        channel.Color = new Vector4(picture.ColorVaries ? Vector3.One : picture.Color / strongest, 1f);
        channel.SetFactor("EmissiveStrength", strongest);
    }

    private void Film(Material material) {
        if (!_pictures.TryGetValue(s_film.Suffix, out MeasuredPicture? picture) || material.FindChannel("IridescenceThickness") is not { } channel)
            return;
        channel.SetFactor("Maximum", picture.Range.Most.Y);
        channel.SetFactor("Minimum", picture.Range.Least.Y);
        material.FindChannel("Iridescence")?.SetFactor("IndexOfRefraction", Mean(MaterialProperty.ThinFilmIor).X);
    }

    private void Grain(Material material) {
        if (!_pictures.TryGetValue(s_grain.Suffix, out MeasuredPicture? picture) || material.FindChannel("Anisotropy") is not { } channel)
            return;
        Vector2 direction = (new Vector2(picture.Value.X, picture.Value.Y) * 2f) - Vector2.One;
        channel.SetFactor("AnisotropyStrength", picture.IsMap ? 1f : picture.Value.Z);
        channel.SetFactor("AnisotropyRotation", picture.IsMap ? 0f : float.Atan2(direction.Y, direction.X));
    }

    private void Volume(Material material, bool solid) {
        if (!solid || material.FindChannel("VolumeAttenuation") is not { } channel)
            return;
        float depth = Mean(MaterialProperty.TransmissionDepth).X;
        if (depth > 0f) {
            channel.Color = Mean(MaterialProperty.Transmission);
            channel.SetFactor("AttenuationDistance", depth);
        }

        material.Dispersion = AbbeOfUnitDispersion * Mean(MaterialProperty.Dispersion).X;
    }

    private void Returned(Material material, FrozenDictionary<string, Texture> textures) {
        if (!_pictures.TryGetValue(s_returned.Suffix, out MeasuredPicture? picture))
            return;
        Retroreflection extension = material.UseExtension<Retroreflection>();
        extension.Factor = Factor(picture, 0);
        extension.Texture = textures.TryGetValue(s_returned.Suffix, out Texture? texture) ? new Retroreflection.Map(texture) : null;
    }

    private Vector4 Mean(MaterialProperty property) => _maps.Plane(property).Map(static plane => plane.Mean).IfNone(() => _maps.Values.Texel.Values(property));

    private void Placed(ModelRoot root, Material material, MeshBody mesh) {
        MeshPrimitive primitive = root.CreateMesh(_name).CreatePrimitive();
        primitive.Material = material;
        primitive.DrawPrimitiveType = PrimitiveType.TRIANGLES;
        Seq<(string Semantic, byte[] Data, AttributeFormat Format)> attributes = [
            ("POSITION", Bytes(mesh.Positions), AttributeFormat.Float3), ("NORMAL", Bytes(mesh.Normals.Values), AttributeFormat.Float3),
            ("TEXCOORD_0", Bytes<Vector2>(MemoryMarshal.ToEnumerable(mesh.Coordinates.Values).Select(static at => at with { Y = 1f - at.Y }).ToArray()), AttributeFormat.Float2),
            .. Seq(SurfacePicture.Normal, s_coatNormal, s_grain).Exists(picture => _pictures.TryGetValue(picture.Suffix, out MeasuredPicture? held) && (held.IsMap || picture == s_grain))
                ? Seq(("TANGENT", Bytes<Vector4>(mesh.Tangents), AttributeFormat.Float4)) : [],
        ];
        byte[] triangles = Bytes(mesh.Triangles);
        SharpGLTF.Schema2.Buffer buffer = root.UseBuffer([.. attributes.Bind(static row => toSeq(row.Data)), .. triangles]);
        int end = attributes.Fold(0, (start, row) => {
            Accessor accessor = root.CreateAccessor();
            accessor.SetVertexData(root.UseBufferView(buffer, start, row.Data.Length, target: BufferMode.ARRAY_BUFFER), 0, mesh.Positions.Length, row.Format);
            primitive.SetVertexAccessor(row.Semantic, accessor);
            return start + row.Data.Length;
        });
        Accessor indices = root.CreateAccessor();
        indices.SetIndexData(root.UseBufferView(buffer, end, triangles.Length, target: BufferMode.ELEMENT_ARRAY_BUFFER), 0, mesh.Triangles.Length, IndexEncodingType.UNSIGNED_INT);
        primitive.SetIndexAccessor(indices);
        Node node = root.UseScene(0).CreateNode(_name);
        node.Mesh = primitive.LogicalParent;
        node.LocalTransform = new SharpGLTF.Transforms.AffineTransform(scale: null, rotation: null, new Vector3((float)mesh.Origin.X, (float)mesh.Origin.Y, (float)mesh.Origin.Z));

        static byte[] Bytes<T>(ReadOnlyMemory<T> values) where T : unmanaged => MemoryMarshal.AsBytes(values.Span).ToArray();
    }
}

internal sealed class GltfSource {
    private readonly Material _material;
    private readonly string _name;
    private readonly FrozenDictionary<string, SharpGLTF.Schema2.MaterialChannel> _channels;

    internal GltfSource(Material material) {
        _material = material;
        _name = material.Name ?? $"material_{material.LogicalIndex}";
        _channels = material.Channels.ToFrozenDictionary(static channel => channel.Key, StringComparer.Ordinal);
    }

    internal IO<MaterialImport> Read
        => from read in MaterialX.Read(Document, Opened)
           from import in IO.lift(read.Head.ToFin(Fault.Of(ImagingReason.Missing, _name)))
           select import with { Unread = import.Unread + Unread };

    private Seq<string> Unread => [
        .. toSeq(_channels.Values).Exists(static channel => channel.TextureTransform is not null) ? Seq("KHR_texture_transform") : [],
        .. toSeq(_material.LogicalParent.ExtensionsUsed).Filter(static extension => extension.Contains("_materials_", StringComparison.Ordinal)
            && !ExtensionsFactory.SupportedExtensions.Contains(extension, StringComparer.Ordinal)),
    ];

    // --- [PICTURES]

    private static string FileOf(Texture texture) => string.Create(CultureInfo.InvariantCulture, $"{texture.PrimaryImage?.Name ?? "image"}_{texture.LogicalIndex}");

    private IO<PixelFrame> Opened(string file)
        => IO.lift(toSeq(_material.LogicalParent.LogicalTextures).Find(texture => string.Equals(FileOf(texture), file, StringComparison.Ordinal))
                .Bind(static texture => Seq(Optional(texture.PrimaryImage), Optional(texture.FallbackImage)).Somes().Find(static image => image.Content is { IsPng: true } or { IsJpg: true } or { IsWebp: true }))
                .ToFin(Fault.Of(ImagingReason.Unsupported, file)))
            .Bind(image => PictureFile.Read(new(file, image.Content.Content), values: true));

    private static MaterialExpression Picture(Texture texture, int chart, bool color) {
        string type = color ? "color4" : "vector4";
        MaterialExpression file = Value(FileOf(texture));
        return Named($"ND_image_{type}", string.Create(CultureInfo.InvariantCulture, $"{FileOf(texture)}_{type}_{chart}"), [
            ("file", color ? file.Encoded("srgb_texture") : file), ("uaddressmode", Value(MaterialExr.AddressMode(Edge(texture.Sampler?.WrapS)))), ("vaddressmode", Value(MaterialExr.AddressMode(Edge(texture.Sampler?.WrapT)))),
            .. chart > 0 ? Seq(("texcoord", Apply("ND_geompropvalue_vector2", $"chart_{chart}", Value($"TEXCOORD_{chart}")))) : [],
        ]);

        static WrapMode Edge(TextureWrapMode? mode) => mode switch {
            TextureWrapMode.CLAMP_TO_EDGE => WrapMode.Clamp,
            TextureWrapMode.MIRRORED_REPEAT => WrapMode.Mirror,
            _ => WrapMode.Periodic,
        };
    }

    // --- [DOCUMENT]

    private XDocument Document {
        get {
            bool divided = _channels.ContainsKey(GltfAsset.SpecularGlossinessChannel);
            Seq<(string Port, MaterialExpression Value)> constants = [
                ("ior", Value(_material.IndexOfRefraction)), ("dispersion", Value(_material.Dispersion)), ("alpha_mode", Value((float)_material.Alpha)), ("alpha_cutoff", Value(_material.AlphaCutoff)),
                .. _material.Unlit ? Seq(("metallic", Value(0f))) : [],
                .. Held("Emissive", "EmissiveStrength").Map(static strength => ("emissive_strength", Value(strength))).ToSeq(),
                .. Held("Iridescence", "IndexOfRefraction").Map(static index => ("iridescence_ior", Value(index))).ToSeq(),
                .. Held("VolumeAttenuation", "AttenuationDistance").Filter(static distance => distance is > 0f and < float.MaxValue)
                    .Map(distance => Seq(("attenuation_distance", Value(distance)), ("attenuation_color", Value(_channels["VolumeAttenuation"].Color.AsVector3())))).ToSeq().Flatten(),
                .. Optional(_material.GetExtension<Retroreflection>()).Map(held => ("retroreflection", Scaled("retroreflection",
                    Optional(held.Texture).Map(texture => Picture(_material.LogicalParent.LogicalTextures[texture.LogicalTextureIndex], 0, color: false)), 0, held.Factor))).ToSeq(),
            ];
            Seq<(string Port, MaterialExpression Value)> ports = toSeq((constants + GltfAsset.Slots.Filter(slot => !(divided && slot.Port is "base_color")).Bind(slot =>
                _channels.TryGetValue(slot.Channel, out SharpGLTF.Schema2.MaterialChannel channel) ? Ports(slot, channel) : [])).DistinctBy(static row => row.Port, StringComparer.Ordinal)).Strict();
            JsonObject statement = new((_material.Extras is JsonObject extras ? toSeq(extras) : []).Filter(static field => field.Value?.GetValueKind() is JsonValueKind.String)
                .Map(static field => KeyValuePair.Create(field.Key, field.Value?.DeepClone())));
            return new(new XElement("materialx", new XAttribute("version", MaterialExpression.Version), ports.Bind(static row => row.Value.Nodes).DistinctBy(MaterialExpression.Name, StringComparer.Ordinal),
                new XElement(divided ? SurfaceModel.SpecularGlossinessName : SurfaceModel.GltfName, new XAttribute("name", "surface"), new XAttribute("type", "surfaceshader"),
                    new XAttribute("nodedef", "ND_gltf_pbr_surfaceshader"), ports.Map(static row => new XElement("input", new XAttribute("name", row.Port), row.Value.Attributes))),
                new XElement("surfacematerial", new XAttribute("name", _name), new XAttribute("type", "material"), new XAttribute(StatementAttribute, statement.ToJsonString()),
                    new XElement("input", new XAttribute("name", "surfaceshader"), new XAttribute("type", "surfaceshader"), new XAttribute("nodename", "surface")))));
        }
    }

    private Option<float> Held(string channel, string factor) => _channels.TryGetValue(channel, out SharpGLTF.Schema2.MaterialChannel held) ? Some(held.GetFactor(factor)) : None;

    private static Seq<(string Port, MaterialExpression Value)> Ports(GltfAsset.Slot slot, SharpGLTF.Schema2.MaterialChannel channel) {
        Option<MaterialExpression> picture = Optional(channel.Texture).Map(texture => Picture(texture, channel.TextureCoordinate, slot.Color));
        return slot.Port switch {
            "normal" or "clearcoat_normal" => One(picture.Map(map => Named("ND_normalmap_float", slot.Port, ("in", map), ("scale", Value(channel.GetFactor("NormalScale")))))),
            "occlusion" => One(picture.Map(map => Named("ND_mix_float", slot.Port, ("bg", Value(1f)), ("fg", Lane(slot.Port, map, slot.Lanes[0])), ("mix", Value(channel.GetFactor("OcclusionStrength")))))),
            "iridescence_thickness" => One(picture.Map(map => Named("ND_mix_float", slot.Port,
                ("bg", Value(channel.GetFactor("Minimum"))), ("fg", Value(channel.GetFactor("Maximum"))), ("mix", Lane(slot.Port, map, slot.Lanes[0])))) || Some(Value(channel.GetFactor("Maximum")))),
            "anisotropy" => [("anisotropy_strength", Scaled("anisotropy_strength", picture, slot.Lanes[2], channel.GetFactor("AnisotropyStrength"))), ("anisotropy_rotation", Turned(channel.GetFactor("AnisotropyRotation")))],
            _ when slot.Color => Tinted(slot.Port is SurfaceModel.SpecularGlossinessName
                ? new Vector4(toSeq(channel.Parameters).Choose(static held => held.Value is Vector3 factor ? Some(factor) : None).Head.IfNone(Vector3.One), channel.GetFactor("GlossinessFactor")) : channel.Color),
            _ => One(slot.Factor.Map(factor => Scaled(slot.Port, picture, slot.Lanes[0], channel.GetFactor(factor)))),
        };

        Seq<(string Port, MaterialExpression Value)> One(Option<MaterialExpression> value) => value.Map(held => (slot.Port, held)).ToSeq();

        MaterialExpression Turned(float rotation) => picture.Map(map => Named("ND_normalmap_float", "anisotropy_direction", ("in", map))).Match(
            Some: direction => Apply("ND_add_float", "anisotropy_rotation", Apply("ND_atan2_float", "anisotropy_angle",
                Apply("ND_extract_vector3", "anisotropy_down", direction, Value(1)), Apply("ND_extract_vector3", "anisotropy_across", direction, Value(0))), Value(rotation)),
            None: () => Value(rotation));

        Seq<(string Port, MaterialExpression Value)> Tinted(Vector4 tint) {
            MaterialExpression factor = Value(tint.X, tint.Y, tint.Z, tint.W);
            MaterialExpression color = picture.Match(Some: map => Apply("ND_multiply_color4", slot.Port, map, factor), None: () => factor);
            return [(slot.Port, color), .. slot.Port is "base_color" or "diffuse" ? Seq(("alpha", Apply("ND_extract_color4", "alpha", color, Value(3)))) : []];
        }
    }

    private static MaterialExpression Lane(string port, MaterialExpression picture, int lane) => Apply("ND_extract_vector4", $"{port}_lane", picture, Value(lane));

    private static MaterialExpression Scaled(string port, Option<MaterialExpression> picture, int lane, float factor)
        => picture.Match(Some: map => Apply("ND_multiply_float", port, Lane(port, map, lane), Value(factor)), None: () => Value(factor));
}

internal sealed class Retroreflection : ExtensionBase {
    internal sealed class Map : TextureInfo {
        internal Map(Texture texture) => LogicalTextureIndex = texture.LogicalIndex;
    }

    internal const string Schema = "KHR_materials_retroreflection";
    private const string FactorField = "retroreflectionFactor";
    private const string TextureField = "retroreflectionTexture";

    internal float Factor { get; set; }
    internal TextureInfo? Texture { get; set; }

    protected override string GetSchemaName() => Schema;

    protected override void SerializeProperties(Utf8JsonWriter writer) {
        base.SerializeProperties(writer);
        SerializeProperty(writer, FactorField, (float?)Factor, 0f);
        SerializePropertyObject(writer, TextureField, Texture);
    }

    protected override void DeserializeProperty(string jsonPropertyName, ref Utf8JsonReader reader) {
        switch (jsonPropertyName) {
            case FactorField:
                Factor = DeserializePropertyValue<float>(ref reader);
                break;
            case TextureField:
                Texture = DeserializePropertyValue<TextureInfo>(ref reader);
                break;
            default:
                base.DeserializeProperty(jsonPropertyName, ref reader);
                break;
        }
    }
}
