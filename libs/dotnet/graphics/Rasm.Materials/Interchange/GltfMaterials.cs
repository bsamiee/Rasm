using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;
using SharpGLTF.Memory;
using SharpGLTF.Schema2;
using SharpGLTF.Validation;
using static Rasm.Imaging.Shading.ShadingTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GltfMaterials : MaterialFormat {
    private const string Binary = ".glb";
    private const string Separate = ".gltf";

    public Option<MaterialShape> Shape { get; init; }

    static GltfMaterials() => ExtensionsFactory.RegisterExtension<Material, Retroreflection>(Retroreflection.Schema, static _ => new Retroreflection());

    public override string Name => FidelityTable.Gltf.Reader;

    public override Seq<string> Extensions => [Binary, Separate];

    public override Seq<material_property> Properties => FidelityTable.Gltf.Stated;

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
    private sealed record Slot(string Channel, string Picture, Seq<int> Reads) {
        internal bool Colored { get; init; }
        internal Seq<(string Factor, int Lane)> Factors { get; init; }
    }

    internal const float NanometersPerMicrometer = 1000f;
    internal const float AbbeOfUnitDispersion = 20f;
    internal const string DiffuseChannel = "Diffuse";
    internal const string DividedChannel = "SpecularGlossiness";
    private const string SpecularSuffix = "specular";

    private static readonly SurfacePicture s_color = new("basecolor", [.. SurfacePicture.Substrate, material_property.geometry_opacity], static point => new Vector4(point.Color, point.Opacity)) { Color = true };
    private static readonly SurfacePicture s_surface = new("orm", [material_property.visibility, material_property.conductor, .. SurfacePicture.Highlight],
        static point => new Vector4(point.Visibility, surface_roughness_narrow(point.Roughness, point.Stretch.Length()), point.Metalness, 1f));
    private static readonly SurfacePicture s_light = new("emissive", [material_property.emission, material_property.coat], static point => new Vector4(point.Emission, 1f)) { Color = true, Colors = LaneFit.Peak };
    private static readonly SurfacePicture s_coat = new("clearcoat", [.. SurfacePicture.Coated, material_property.coat_roughness, material_property.coat_slope_variance],
        static point => new Vector4(point.Coat.Cover(CoatFinish.UsualIndex), point.CoatRoughness, 0f, 1f));
    private static readonly SurfacePicture s_coatNormal = new("clearcoat_normal", [material_property.coat_slope], static point => SurfacePicture.Facing(point.CoatSlope)) { Whole = true };
    private static readonly SurfacePicture s_clear = new("transmission", [material_property.transmission, material_property.thickness, material_property.transmission_depth],
        static point => new Vector4(point.Transmission, point.Thickness, 0f, 1f)) { Second = LaneFit.Peak };
    private static readonly SurfacePicture s_sheen = new("sheen", [material_property.fuzz, material_property.fuzz_roughness], static point => new Vector4(point.Sheen, point.SheenRoughness)) { Color = true };
    private static readonly SurfacePicture s_film = new("iridescence", [material_property.thin_film_weight, material_property.thin_film_thickness],
        static point => new Vector4(point.Film, point.FilmThickness * NanometersPerMicrometer, 0f, 1f)) { Second = LaneFit.Span };
    private static readonly SurfacePicture s_grain = new("anisotropy", SurfacePicture.Highlight, static point => {
        (float sin, float cos) = float.SinCos(Turn(point.Stretch));
        return new Vector4(0.5f + (0.5f * cos), 0.5f + (0.5f * sin), surface_roughness_elongate(point.Roughness, point.Stretch.Length()), 1f);
    }) { Whole = true };
    private static readonly SurfacePicture s_through = new("diffuse_transmission", [material_property.subsurface, material_property.subsurface_scatter_anisotropy, material_property.geometry_thin_walled, material_property.coat],
        static point => new Vector4(point.PassedColor, point.Passed)) { Color = true };
    private static readonly SurfacePicture s_returned = new("retroreflection", [material_property.retroreflection], static point => new Vector4(point.Retroreflection, 0f, 0f, 1f));
    private static readonly Func<float, SurfacePicture> s_specular = static facing => new SurfacePicture(SpecularSuffix, [material_property.specular, material_property.specular_ior, .. SurfacePicture.Substrate],
        point => new Vector4(facing > 0f ? point.Reflectance / facing : Vector3.One, 1f)) { Color = true, Colors = LaneFit.Peak };

    private static readonly Seq<Slot> s_slots = [
        new("BaseColor", s_color.Suffix, [0, 1, 2, 3]) { Colored = true },
        new("MetallicRoughness", s_surface.Suffix, [1, 2]) { Factors = [("RoughnessFactor", 1), ("MetallicFactor", 2)] },
        new("Occlusion", s_surface.Suffix, [0]),
        new("Normal", SurfacePicture.Normal.Suffix, [0, 1, 2]),
        new("SpecularColor", SpecularSuffix, [0, 1, 2]) { Colored = true },
        new("ClearCoat", s_coat.Suffix, [0]) { Factors = [("ClearCoatFactor", 0)] },
        new("ClearCoatRoughness", s_coat.Suffix, [1]) { Factors = [("RoughnessFactor", 1)] },
        new("ClearCoatNormal", s_coatNormal.Suffix, [0, 1, 2]),
        new("Transmission", s_clear.Suffix, [0]) { Factors = [("TransmissionFactor", 0)] },
        new("VolumeThickness", s_clear.Suffix, [1]) { Factors = [("ThicknessFactor", 1)] },
        new("SheenColor", s_sheen.Suffix, [0, 1, 2]) { Colored = true },
        new("SheenRoughness", s_sheen.Suffix, [3]) { Factors = [("RoughnessFactor", 3)] },
        new("Iridescence", s_film.Suffix, [0]) { Factors = [("IridescenceFactor", 0)] },
        new("IridescenceThickness", s_film.Suffix, [1]),
        new("DiffuseTransmissionColor", s_through.Suffix, [0, 1, 2]) { Colored = true },
        new("DiffuseTransmissionFactor", s_through.Suffix, [3]) { Factors = [("DiffuseTransmissionFactor", 3)] },
        new("Emissive", s_light.Suffix, [0, 1, 2]),
        new("Anisotropy", s_grain.Suffix, [0, 1, 2]),
    ];

    internal static FrozenSet<string> Colored { get; } = FrozenSet.ToFrozenSet(
        [DiffuseChannel, DividedChannel, "Emissive", .. s_slots.Filter(static slot => slot.Colored).Map(static slot => slot.Channel)], StringComparer.Ordinal);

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
            s_color, s_surface, SurfacePicture.Normal, s_specular(surface_index_reflect(maps.Range(material_property.specular_ior).Most.X)),
            .. Held(material_property.emission, 3, s_light), .. Held(material_property.coat, 3, s_coat, s_coatNormal), .. Held(material_property.transmission, 3, s_clear),
            .. Held(material_property.fuzz, 3, s_sheen), .. Held(material_property.thin_film_weight, 0, s_film), .. Held(material_property.retroreflection, 0, s_returned),
            .. maps.Reaches(material_property.geometry_thin_walled) ? Held(material_property.subsurface, 3, s_through) : [],
            .. maps.Matters(material_property.anisotropy) || maps.Matters(material_property.haze_anisotropy) || maps.Matters(material_property.slope_covariance) ? Seq(s_grain) : [],
        ];

        Seq<SurfacePicture> Held(material_property weight, int lane, params Seq<SurfacePicture> pictures) => maps.Reaches(weight, lane) ? pictures : [];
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
        bool solid = _maps.Range(material_property.geometry_thin_walled).Least.X < 1f;
        material.InitializePBRMetallicRoughness([.. Extensions(solid)]);
        material.Extras = new JsonObject(Attributes.ToSeq().Map(static field => KeyValuePair.Create(field.Key, (JsonNode?)JsonValue.Create(field.Value))));
        material.Alpha = _maps.Range(material_property.geometry_opacity).Least.X is 1f ? AlphaMode.OPAQUE
            : _maps.Any(material_property.geometry_opacity, [], static (_, opacity) => opacity.X is > 0f and < 1f) ? AlphaMode.BLEND : AlphaMode.MASK;
        material.DoubleSided = !solid;
        material.IndexOfRefraction = _maps.Range(material_property.specular_ior).Most.X;
        foreach ((Slot slot, SharpGLTF.Schema2.MaterialChannel channel, MeasuredPicture picture) in s_slots.Choose(slot =>
            from channel in Optional(material.FindChannel(slot.Channel))
            from picture in Optional(_pictures.GetValueOrDefault(slot.Picture))
            select (slot, channel, picture))) {
            if (slot.Reads.Exists(picture.Range.Varies))
                channel.SetTexture(0, textures[slot.Picture]);
            if (slot.Colored)
                channel.Color = Factors(picture);
            foreach ((string factor, int lane) in slot.Factors)
                channel.SetFactor(factor, Factor(picture, lane));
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
        => mode.Map(black: TextureWrapMode.CLAMP_TO_EDGE, clamp: TextureWrapMode.CLAMP_TO_EDGE, periodic: TextureWrapMode.REPEAT, mirror: TextureWrapMode.MIRRORED_REPEAT);

    private static float Turn(Vector2 stretch) => -0.5f * float.Atan2(stretch.Y, stretch.X);

    private void Light(Material material) {
        if (!_pictures.TryGetValue(s_light.Suffix, out MeasuredPicture? picture) || material.FindChannel("Emissive") is not { } channel)
            return;
        float strongest = MetallicRoughness.Largest(picture.Color);
        channel.Color = new Vector4(picture.ColorVaries ? Vector3.One : picture.Color / strongest, 1f);
        channel.SetFactor("EmissiveStrength", strongest);
    }

    private void Film(Material material) {
        if (!_pictures.TryGetValue(s_film.Suffix, out MeasuredPicture? picture) || material.FindChannel("IridescenceThickness") is not { } channel)
            return;
        channel.SetFactor("Maximum", picture.Range.Most.Y);
        channel.SetFactor("Minimum", picture.Range.Least.Y);
        material.FindChannel("Iridescence")?.SetFactor("IndexOfRefraction", Mean(material_property.thin_film_ior).X);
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
        float depth = Mean(material_property.transmission_depth).X;
        if (depth > 0f) {
            channel.Color = Mean(material_property.transmission);
            channel.SetFactor("AttenuationDistance", depth);
        }

        material.Dispersion = AbbeOfUnitDispersion * Mean(material_property.dispersion).X;
    }

    private void Returned(Material material, FrozenDictionary<string, Texture> textures) {
        if (!_pictures.TryGetValue(s_returned.Suffix, out MeasuredPicture? picture))
            return;
        Retroreflection extension = material.UseExtension<Retroreflection>();
        extension.Factor = Factor(picture, 0);
        extension.Texture = textures.TryGetValue(s_returned.Suffix, out Texture? texture) ? new Retroreflection.Map(texture) : null;
    }

    private Vector4 Mean(material_property property) => _maps.Plane(property).Map(static plane => plane.Mean).IfNone(() => _maps.Values.Texel.Values(property));

    private Map<string, string> Attributes {
        get {
            FrozenSet<material_property> lost = FidelityTable.Gltf.Rows(_maps).Filter(static row => row.Rule.Fidelity is Fidelity.Dropped
                || row.Property is material_property.coat or material_property.coat_ior or material_property.coat_darkening).Map(static row => row.Property).ToFrozenSet();
            return MaterialExr.Fields(_maps, MaterialExr.Constants(_maps).Filter(row => lost.Contains(row.Channel.Property)));
        }
    }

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
        node.LocalTransform = new SharpGLTF.Transforms.AffineTransform(null, null, new Vector3((float)mesh.Origin.X, (float)mesh.Origin.Y, (float)mesh.Origin.Z));

        static byte[] Bytes<T>(ReadOnlyMemory<T> values) where T : unmanaged => MemoryMarshal.AsBytes(values.Span).ToArray();
    }
}

internal sealed class GltfSource {
    private static readonly Seq<(Option<string> Channel, Seq<material_property> Properties)> s_read = [
        (None, [
            material_property.@base, material_property.conductor, material_property.specular, material_property.specular_roughness, material_property.specular_ior, material_property.geometry_opacity,
            material_property.slope, material_property.visibility,
        ]),
        ("Anisotropy", [material_property.anisotropy]), ("Emissive", [material_property.emission]), (Retroreflection.Schema, [material_property.retroreflection]),
        ("ClearCoat", [material_property.coat, material_property.coat_roughness, material_property.coat_ior, material_property.coat_darkening, material_property.coat_slope]),
        ("Transmission", [material_property.transmission, material_property.transmission_depth, material_property.dispersion, material_property.thickness, material_property.geometry_thin_walled]),
        ("DiffuseTransmissionFactor", [material_property.subsurface, material_property.subsurface_scatter_anisotropy, material_property.geometry_thin_walled]),
        ("SheenColor", [material_property.fuzz, material_property.fuzz_roughness]),
        ("Iridescence", [material_property.thin_film_weight, material_property.thin_film_thickness, material_property.thin_film_ior]),
    ];

    private readonly Material _material;
    private readonly string _name;
    private readonly FrozenDictionary<string, SharpGLTF.Schema2.MaterialChannel> _channels;
    private readonly Seq<(string Key, Texture Texture)> _textures;

    internal GltfSource(Material material) {
        _material = material;
        _name = material.Name ?? $"material_{material.LogicalIndex}";
        _channels = material.Channels.ToFrozenDictionary(static channel => channel.Key, StringComparer.Ordinal);
        _textures = [
            .. toSeq(_channels.Values).Choose(static channel => Optional(channel.Texture).Map(texture => (channel.Key, texture))),
            .. Optional(material.GetExtension<Retroreflection>()).Bind(static held => Optional(held.Texture))
                .Map(held => (Retroreflection.Schema, material.LogicalParent.LogicalTextures[held.LogicalTextureIndex])).ToSeq(),
        ];
    }

    internal IO<MaterialImport> Read
        => from description in IO.lift(MaterialExr.Read(Stated(_material.Extras)))
           from pictures in _textures.Map(static row => (Key: (row.Texture.LogicalIndex, GltfAsset.Colored.Contains(row.Key)), row.Texture)).DistinctBy(static row => row.Key)
               .MapM(row => Opened(row.Texture, row.Key.Item2).Map(pixels => (row.Key, Pixels: pixels)))
           let decoded = pictures.ToFrozenDictionary(static row => row.Key, static row => row.Pixels)
           let edges = _textures.Head.Bind(static row => Optional(row.Texture.Sampler)).Map(static sampler => (Across: Edge(sampler.WrapS), Down: Edge(sampler.WrapT)))
               .IfNone((WrapMode.Periodic, WrapMode.Periodic))
           let read = s_read.Filter(row => row.Channel.ForAll(key => _channels.ContainsKey(key) || (key is Retroreflection.Schema && _material.GetExtension<Retroreflection>() is not null)))
               .Bind(static row => row.Properties)
           let stated = description.Values.Properties.Filter(static property => property is not (material_property.coat or material_property.coat_ior or material_property.coat_darkening)).Strict()
           from maps in IO.lift(SurfaceSamples.Maps(
               _textures.ToFrozenDictionary(static row => row.Key, row => decoded[(row.Texture.LogicalIndex, GltfAsset.Colored.Contains(row.Key))], StringComparer.Ordinal), edges, read, (stated, description.Values.Texel),
               sampled => Texel(sampled, CoatFinish.Stated(description.Values))))
           let applied = description.Applied(maps)
           select new MaterialImport(_name, applied with { Placement = SurfaceSamples.Placed(applied.Placement, _textures.Head.Map(_ => (edges, Chart))) }, Unread);

    private Option<string> Chart
        => toSeq(_channels.Values).Filter(static channel => channel.Texture is not null).Map(static channel => channel.TextureCoordinate).Find(static set => set > 0).Map(static set => $"TEXCOORD_{set}");

    private Seq<string> Unread => [
        .. toSeq(_channels.Values).Exists(static channel => channel.TextureTransform is not null) ? Seq("KHR_texture_transform") : [],
        .. toSeq(_material.LogicalParent.ExtensionsUsed).Filter(static extension => extension.Contains("_materials_", StringComparison.Ordinal)
            && !ExtensionsFactory.SupportedExtensions.Contains(extension, StringComparer.Ordinal)),
    ];

    private static Map<string, string> Stated(JsonNode? extras)
        => extras is JsonObject fields ? toMap(fields.Where(static field => field.Value?.GetValueKind() is JsonValueKind.String).Select(static field => (field.Key, field.Value!.GetValue<string>()))) : [];

    private IO<PixelFrame> Opened(Texture texture, bool color)
        => IO.lift(Seq(Optional(texture.PrimaryImage), Optional(texture.FallbackImage)).Somes().Find(static image => image.Content is { IsPng: true } or { IsJpg: true } or { IsWebp: true })
                .ToFin(Fault.Of(ImagingReason.Unsupported, $"{_name}: {texture.PrimaryImage?.Content.MimeType}")))
            .Bind(image => ImageFile.Read(new(_name, image.Content.Content), values: !color)).Map(pixels => MaterialMaps.Measured(pixels, color, ColorEncoding.Srgb));

    private static WrapMode Edge(TextureWrapMode mode) => mode switch {
        TextureWrapMode.CLAMP_TO_EDGE => WrapMode.Clamp,
        TextureWrapMode.MIRRORED_REPEAT => WrapMode.Mirror,
        _ => WrapMode.Periodic,
    };

    private float Number(string key, string factor, float absent = 0f) => _channels.TryGetValue(key, out SharpGLTF.Schema2.MaterialChannel channel) ? channel.GetFactor(factor) : absent;

    private Vector4 Color(string key, Vector4 absent) => _channels.TryGetValue(key, out SharpGLTF.Schema2.MaterialChannel channel) ? channel.Color : absent;

    private Func<int, material_texel> Texel(Func<string, Vector4, Func<int, Vector4>> sampled, Option<CoatFinish> coat) {
        bool divided = _channels.ContainsKey(GltfAsset.DividedChannel);
        string body = divided ? GltfAsset.DiffuseChannel : "BaseColor";
        (Func<int, Vector4> color, Func<int, Vector4> surface, Func<int, Vector4> grain) = (At(body), At("MetallicRoughness"), sampled("Anisotropy", new Vector4(1f, 0.5f, 1f, 1f)));
        (Func<int, Vector4> slope, Func<int, Vector4> coatSlope, Func<int, Vector4> shade) = (Relief("Normal"), Relief("ClearCoatNormal"), At("Occlusion"));
        (Func<int, Vector4> tint, Func<int, Vector4> facing) = (At("SpecularColor"), At("SpecularFactor"));
        (Func<int, Vector4> cover, Func<int, Vector4> coatRoughness) = (At("ClearCoat"), At("ClearCoatRoughness"));
        (Func<int, Vector4> clear, Func<int, Vector4> thickness) = (At("Transmission"), At("VolumeThickness"));
        (Func<int, Vector4> through, Func<int, Vector4> passed) = (At("DiffuseTransmissionColor"), At("DiffuseTransmissionFactor"));
        (Func<int, Vector4> sheen, Func<int, Vector4> sheenRoughness) = (At("SheenColor"), At("SheenRoughness"));
        (Func<int, Vector4> film, Func<int, Vector4> filmThickness) = (At("Iridescence"), At("IridescenceThickness"));
        (Func<int, Vector4> returned, Func<int, Vector4> light) = (At(Retroreflection.Schema), At("Emissive"));
        (float index, float normal) = _material.IndexOfRefraction is > 0f and var stated ? (float.Max(stated, 1f), surface_index_reflect(float.Max(stated, 1f))) : (CoatFinish.UsualIndex, 1f);
        float distance = Number("VolumeAttenuation", "AttenuationDistance", float.MaxValue);
        (float roughness, float metallic) = (Number("MetallicRoughness", "RoughnessFactor", 1f), _material.Unlit ? 0f : Number("MetallicRoughness", "MetallicFactor", 1f));
        (float elongation, float rotation) = (Number("Anisotropy", "AnisotropyStrength"), Number("Anisotropy", "AnisotropyRotation"));
        (float occlusion, float clearing) = (Number("Occlusion", "OcclusionStrength", 1f), Number("Transmission", "TransmissionFactor"));
        (float thinnest, float thickest) = (Number("IridescenceThickness", "Minimum"), Number("IridescenceThickness", "Maximum"));
        (float covering, float coatWidth) = (Number("ClearCoat", "ClearCoatFactor"), Number("ClearCoatRoughness", "RoughnessFactor"));
        (float depth, float passing) = (Number("VolumeThickness", "ThicknessFactor"), Number("DiffuseTransmissionFactor", "DiffuseTransmissionFactor"));
        (float sheenWidth, float filming) = (Number("SheenRoughness", "RoughnessFactor"), Number("Iridescence", "IridescenceFactor"));
        (AlphaMode alpha, float cutoff) = (_material.Alpha, _material.AlphaCutoff);
        Vector4 pigment = Color(body, Vector4.One);
        Vector3 mirrored = divided ? toSeq(_channels[GltfAsset.DividedChannel].Parameters).Choose(static held => held.Value is Vector3 factor ? Some(factor) : None).Head.IfNone(Vector3.One) : Vector3.One;
        (Func<int, Vector4> gloss, float polish) = (At(GltfAsset.DividedChannel), Number(GltfAsset.DividedChannel, "GlossinessFactor", 1f));
        Vector3 reflecting = Color("SpecularColor", Vector4.One).AsVector3() * normal;
        Vector3 leaving = Color("DiffuseTransmissionColor", Vector4.One).AsVector3();
        Vector3 fibers = Color("SheenColor", Vector4.Zero).AsVector3();
        Vector3 emitted = Color("Emissive", Vector4.Zero).AsVector3() * Number("Emissive", "EmissiveStrength", 1f);
        float weight = Number("SpecularFactor", "SpecularFactor", 1f);
        MetallicRoughness common = new() {
            Index = index,
            Attenuation = Color("VolumeAttenuation", Vector4.One).AsVector3(),
            Depth = float.IsFinite(distance) && distance < float.MaxValue ? distance : 0f,
            Dispersion = _material.Dispersion / GltfAsset.AbbeOfUnitDispersion,
            FilmIndex = Number("Iridescence", "IndexOfRefraction", material_texel.Unformed.surface.film_ior),
            Retroreflection = _material.GetExtension<Retroreflection>()?.Factor ?? 0f,
        };
        (bool known, CoatFinish finish) = (coat.IsSome, coat.IfNone(CoatFinish.Plain(0f)));
        return at => {
            (Vector4 seen, Vector4 packed, Vector4 stretched) = (pigment * color(at), surface(at), grain(at));
            (float narrow, float longer) = (roughness * packed.Y, elongation * stretched.Z);
            (float sin, float cos) = float.SinCos(-2f * (float.Atan2((stretched.Y * 2f) - 1f, (stretched.X * 2f) - 1f) + rotation));
            (float transmission, float thick, float covered) = (clearing * clear(at).X, depth * thickness(at).Y, covering * cover(at).X);
            Vector4 polished = gloss(at);
            Vector3 mirror = mirrored * polished.AsVector3();
            (Vector3 pigmented, float metalness) = divided ? MetallicRoughness.Divided(seen.AsVector3() * (1f - MetallicRoughness.Largest(mirror)), mirror) : (seen.AsVector3(), metallic * packed.Z);
            return (common with {
                Body = pigmented,
                Metal = pigmented,
                Metalness = metalness,
                Reflectance = divided && metalness <= 0f ? mirror : Vector3.Min(reflecting * tint(at).AsVector3(), Vector3.One) * (weight * facing(at).W),
                Opacity = alpha switch { AlphaMode.OPAQUE => 1f, AlphaMode.MASK => seen.W >= cutoff ? 1f : 0f, _ => seen.W },
                Roughness = divided ? 1f - (polish * polished.W) : surface_elongation_roughness(narrow, longer),
                Stretch = surface_elongation_stretch(narrow, longer) * new Vector2(cos, sin),
                Slope = slope(at).AsVector2(),
                CoatSlope = coatSlope(at).AsVector2(),
                Visibility = 1f + (occlusion * (shade(at).X - 1f)),
                Coat = known ? finish.Covering(covered, CoatFinish.UsualIndex) : finish with { Weight = covered },
                CoatRoughness = coatWidth * coatRoughness(at).Y,
                Transmission = transmission,
                Thickness = thick,
                ThinWall = transmission > 0f && thick <= 0f ? 1f : 0f,
                Passed = passing * passed(at).W,
                PassedColor = leaving * through(at).AsVector3(),
                Sheen = fibers * sheen(at).AsVector3(),
                SheenRoughness = sheenWidth * sheenRoughness(at).W,
                Film = filming * film(at).X,
                FilmThickness = float.Lerp(thinnest, thickest, filmThickness(at).Y) / GltfAsset.NanometersPerMicrometer,
                Retroreflection = common.Retroreflection * returned(at).X,
                Emission = emitted * light(at).AsVector3(),
            }).Texel(known);
        };

        Func<int, Vector4> At(string key) => sampled(key, Vector4.One);

        Func<int, Vector4> Relief(string key) {
            Func<int, Vector4> normal = sampled(key, new Vector4(0.5f, 0.5f, 1f, 1f));
            float strength = Number(key, "NormalScale", 1f);
            return at => {
                Vector3 direction = (normal(at).AsVector3() * 2f) - Vector3.One;
                return new Vector4(MetallicRoughness.SlopeOf(direction * new Vector3(strength, strength, 1f)), 0f, 0f);
            };
        }
    }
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
