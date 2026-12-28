using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Text.Json;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using Rasm.Traversals;
using static Rasm.Materials.Interchange.MaterialExpression;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialX : MaterialFormat {
    public TextureProfile Profile { get; init; } = TextureProfile.OpenPbr;

    public override string Name => "MaterialX";

    public override Seq<string> Extensions => [".mtlx"];

    public override Seq<material_property> Properties => FidelityTable.OpenPbr.Stated;

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps)
        => from composition in Composed(maps, "")
           from rows in FidelityTable.OpenPbr.Of(maps)
           select rows.Map(row => (row.Rule.Fidelity, composition.Carries(row.Property)) switch {
               (_, true) when Profile.Joins && TextureProfile.Haze.Contains(row.Property) => row with { Rule = TextureProfile.OneHighlight(row.Property, row.Rule.As) },
               (Interchange.Fidelity.Dropped, _) => row,
               (_, false) => row with { Rule = new FidelityRule(Interchange.Fidelity.Dropped) { Reason = $"The {Profile.Name} packing has no channel for this" } },
               _ => row,
           }).Strict();

    // --- [WRITING]

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => IO.lift(() => Document(maps, Path.GetFileNameWithoutExtension(file)).Map(document => document.Images.Add((file, new BlobSource.Writer(stream =>
            IO.liftAsync(env => document.Graph.SaveAsync(stream, SaveOptions.None, env.Token).ToUnit()))))));

    public Fin<(XDocument Graph, Seq<(string Name, BlobSource Source)> Images)> Document(MaterialMaps maps, string stem)
        => Composed(maps, stem).Map(static composition => (composition.Document, composition.Images));

    private Fin<Composition> Composed(MaterialMaps maps, string stem)
        => from profile in Profile.Validated
           from stored in maps.Stored
           select Composition.Of(stored, profile, stem);

    // --- [READING]

    public override IO<Seq<MaterialImport>> Read(string path)
        => from source in IO.liftAsync(env => File.ReadAllTextAsync(path, env.Token))
           from graph in IO.lift(() => XDocument.Parse(source)).MapFail(error => Fault.Wrap(error, ImagingReason.Unreadable, path))
           from read in Read(graph, file => ImageFile.Read(Path.GetFullPath(file, Path.GetDirectoryName(Path.GetFullPath(path)) ?? ""), values: true))
           select read;

    public static IO<Seq<MaterialImport>> Read(XDocument graph, Func<string, IO<PixelFrame>> open) => MaterialGraph.Opened(graph, open).Bind(static held => IO.lift(() => held.Materials));

    // --- [LOWERING]

    private readonly record struct Folding(bool Split, bool Merged, bool Joined, Option<float> White) {
        internal material_texel Folded(material_texel texel) {
            metal_surface_properties surface = texel.surface;
            float metal = surface.conductor[3];
            Vector4 reflecting = new(surface.conductor.AsVector3() * (Merged ? surface.conductor_weight : 1f), 1f);
            Vector4 matte = new(surface.@base.AsVector3() * surface.Returned, surface.@base[3]);
            Vector4 body = metal switch {
                <= 0f => matte,
                >= 1f => reflecting,
                _ => new Vector4(Vector3.Lerp(matte.AsVector3() * matte.W, reflecting.AsVector3(), metal), 1f),
            };
            Vector4 gloss = Vector4.Lerp(surface.specular.AsVector4(), new Vector4(surface.edge, Merged ? 1f : surface.conductor_weight), metal);
            material_highlight core = material_highlight_resolved(Joined ? surface.Highlight : surface.Core, texel.slope_variance, texel.slope_covariance);
            material_highlight wide = material_highlight_resolved(surface.Haze, texel.slope_variance, texel.slope_covariance);
            material_highlight outer = material_highlight_resolved(surface.Coat, texel.coat_slope_variance, texel.coat_slope_covariance);
            (Vector3 color, float depth, Vector3 scattered) = Medium(surface);
            float pooled = float.Max(texel.coat_height - texel.height, 0f);
            float layers = surface.coat_thickness > 0f && pooled > 0f ? pooled / surface.coat_thickness : 1f;
            Vector4 light = White.Map(white => Dimmed(surface.emission.AsVector4(), white)).IfNone(surface.emission.AsVector4());
            return texel with {
                surface = surface with {
                    @base = (Split ? matte : body).AsVector128(),
                    conductor = Split ? surface.conductor : (body with { W = metal }).AsVector128(),
                    conductor_weight = Split ? surface.conductor_weight : 1f,
                    specular = Split ? surface.specular : gloss.AsVector128(),
                    roughness = core.roughness,
                    anisotropy = Vector64.Create(core.moment.X, core.moment.Y),
                    haze = Joined ? material_texel.Unformed.surface.haze : surface.haze.WithElement(3, surface.haze[3] * (1f - surface.haze_within)),
                    haze_within = 0f,
                    subsurface = new Vector4(surface.subsurface.AsVector3() * surface.Returned, surface.subsurface[3]).AsVector128(),
                    haze_roughness = wide.roughness,
                    haze_anisotropy = Vector64.Create(wide.moment.X, wide.moment.Y),
                    transmission = new Vector4(color, surface.transmission[3]).AsVector128(),
                    transmission_depth = depth,
                    scattering = new Vector4(scattered, surface.scattering[3]).AsVector128(),
                    coat = new Vector4(Each(surface.coat.AsVector3(), tint => float.Pow(tint, layers)), surface.coat[3]).AsVector128(),
                    coat_roughness = outer.roughness,
                    coat_anisotropy = Vector64.Create(outer.moment.X, outer.moment.Y),
                    emission = light.AsVector128(),
                },
                slope_variance = 0f,
                slope_covariance = Vector2.Zero,
                coat_slope_variance = 0f,
                coat_slope_covariance = Vector2.Zero,
            };
        }

        private static (Vector3 Color, float Depth, Vector3 Scattered) Medium(metal_surface_properties surface) {
            return surface.transmission_depth > 0f ? Bounded() : (surface.transmission.AsVector3(), 0f, Vector3.Zero);

            (Vector3 Color, float Depth, Vector3 Scattered) Bounded() {
                Vector3 clear = Vector3.Max(surface.transmission.AsVector3(), new Vector3(float.ScaleB(1f, -126)));
                Vector3 scattered = Vector3.Clamp(surface.scattering.AsVector3(), Vector3.Zero, Vector3.One) * Each(clear, static lane => -float.Log(lane));
                float strongest = float.Max(1f, MetallicRoughness.Largest(scattered));
                return (Each(clear, lane => float.Pow(lane, 1f / strongest)), surface.transmission_depth / strongest, scattered / strongest);
            }
        }
    }

    internal static Vector3 Each(Vector3 value, Func<float, float> change) => new(change(value.X), change(value.Y), change(value.Z));

    internal static Vector4 Dimmed(Vector4 light, float white) => new(light.AsVector3() * (white > 0f ? light.W / white : 0f), white);

    // --- [COMPOSITION]

    private sealed class Composition {
        private sealed record Fold(material_property Property, Seq<material_property> Reads) {
            internal Option<material_property> Under { get; init; }
            internal Seq<material_property> Adds { get; init; }
        }

        private sealed record Picture(PackedTexture Texture, string Name, string Type, MaterialExpression Source);

        private sealed record Signal(Picture Picture, int Component) {
            internal TextureLane Lane => Picture.Texture.File.Channels[Component];
            internal LevelRange Range => Picture.Texture.Ranges[Component];
        }

        private static readonly FrozenDictionary<material_property, Fold> s_folds = new Fold[] {
            new(material_property.@base, [material_property.conductor, material_property.conductor_weight, material_property.haze, material_property.haze_within]) {
                Adds = [material_property.conductor, material_property.haze_within],
            },
            new(material_property.subsurface, [material_property.haze, material_property.haze_within]),
            new(material_property.haze, [material_property.haze_within]),
            new(material_property.specular, [material_property.edge_tint, material_property.conductor_weight, material_property.conductor]) {
                Adds = [material_property.edge_tint, material_property.conductor_weight],
            },
            new(material_property.specular_roughness, [material_property.slope_variance]) { Adds = [material_property.slope_variance] },
            new(material_property.anisotropy, [material_property.slope_covariance, material_property.slope_variance, material_property.specular_roughness]) { Adds = [material_property.slope_covariance] },
            new(material_property.haze_roughness, [material_property.slope_variance]),
            new(material_property.haze_anisotropy, [material_property.slope_covariance, material_property.slope_variance, material_property.haze_roughness]) {
                Adds = [material_property.slope_covariance], Under = material_property.haze,
            },
            new(material_property.transmission, [material_property.scattering, material_property.transmission_depth]),
            new(material_property.transmission_depth, [material_property.scattering, material_property.transmission]),
            new(material_property.scattering, [material_property.transmission, material_property.transmission_depth]),
            new(material_property.coat, [material_property.coat_thickness, material_property.coat_height, material_property.height]),
            new(material_property.coat_roughness, [material_property.coat_slope_variance]),
            new(material_property.coat_anisotropy, [material_property.coat_slope_covariance, material_property.coat_slope_variance, material_property.coat_roughness]) {
                Adds = [material_property.coat_slope_covariance], Under = material_property.coat,
            },
        }.ToFrozenDictionary(static fold => fold.Property);

        private static readonly FrozenDictionary<material_property, Fold> s_joined = s_folds.Values.Where(static fold => !TextureProfile.Haze.Contains(fold.Property)).Select(static fold => fold.Property switch {
            material_property.specular_roughness => Around(fold, material_property.joined_roughness),
            material_property.anisotropy => Around(fold, material_property.joined_direction),
            _ => fold,
        }).ToFrozenDictionary(static fold => fold.Property);

        private readonly MaterialMaps _maps;
        private readonly string _stem;
        private readonly Folding _folding;
        private readonly FrozenDictionary<material_property, Fold> _folds;
        private readonly material_texel _uniform;
        private readonly FrozenDictionary<material_property, LaneRange> _ranges;
        private readonly FrozenDictionary<int, Signal> _signals;
        private readonly Seq<Picture> _pictures;

        private Composition(MaterialMaps maps, TextureProfile profile, string stem, Folding folding, FrozenDictionary<material_property, LaneRange> ranges) {
            (_maps, _stem, _folding, _folds, _uniform, _ranges) = (maps, stem, folding, Folds(folding), folding.Folded(maps.Values.Texel), ranges);
            Option<MaterialExpression> chart = maps.Placement is MapPlacement.Unwrapped { UvMap: var map }
                ? map.Map(static name => Apply("ND_geompropvalue_vector2", "surface_uv", Value(name))) : None;
            _pictures = profile.Files.Filter(file => file.Channels.Exists(Varies)).Map((file, index) => {
                string name = string.Create(CultureInfo.InvariantCulture, $"image_{index}");
                string type = (file.Channels.Count, file.Color) switch {
                    (1, _) => "float",
                    (var size, var color) => string.Create(CultureInfo.InvariantCulture, $"{(color ? "color" : "vector")}{size}"),
                };
                PackedTexture texture = new(file, maps, file.Channels.Bind(lane => Sources(lane.Stored.Property)).Distinct().Strict(), folding.Folded, Ranges(file));
                return new Picture(texture, name, type, Opened(name, type, file, chart));
            }).Strict();
            _signals = _pictures.Bind(static picture => picture.Texture.File.Channels.Map((lane, index) => (lane.Address, Signal: new Signal(picture, index))))
                .DistinctBy(static row => row.Address).ToFrozenDictionary(static row => row.Address, static row => row.Signal);
        }

        internal static Composition Of(MaterialMaps maps, TextureProfile profile, string stem) {
            bool parts = !maps.Varies(material_property.conductor) || profile.Properties.Exists(static property => property is material_property.conductor);
            bool tinted = !profile.Joins && maps.Matters(material_property.haze) && maps.Meets(FidelityCondition.Tinted, material_property.haze);
            bool strength = profile.States(material_property.emission, 3);
            LaneRange light = maps.Range(material_property.emission);
            Folding folding = new(parts && (maps.Mixed || (tinted && maps.Reaches(material_property.conductor, 3))),
                profile.Properties.Exists(static property => property is material_property.color), profile.Joins, Some(light.Most.W).Filter(_ => !strength && light.Varies(3)));
            Seq<Fold> measured = toSeq(Folds(folding).Values).Filter(fold => fold.Reads.Exists(maps.Matters))
                + folding.White.Map(static _ => new Fold(material_property.emission, [])).ToSeq();
            return new Composition(maps, profile, stem, folding, measured.ToFrozenDictionary(static fold => fold.Property,
                fold => maps.Range(fold.Property, fold.Reads, (texel, _) => folding.Folded(texel).Values(fold.Property))));
        }

        // --- [CHANNELS]

        private static Fold Around(Fold fold, material_property joined)
            => fold with { Reads = joined.Sources.Filter(source => source != fold.Property).Strict(), Adds = fold.Adds.Add(material_property.haze) };

        private static FrozenDictionary<material_property, Fold> Folds(Folding folding) => folding.Joined ? s_joined : s_folds;

        private Seq<material_property> Sources(material_property property) => property.Sources + Optional(_folds.GetValueOrDefault(property)).Map(static fold => fold.Reads).ToSeq().Flatten();

        private material_property Displaced => _maps.States(material_property.coat_height) ? material_property.coat_height : material_property.height;

        private bool Held(material_property property) => property switch {
            material_property.conductor or material_property.edge_tint or material_property.conductor_weight => _folding.Split && _maps.Matters(property),
            _ when TextureProfile.Haze.Contains(property) && (_folding.Joined || property is material_property.haze_within) => false,
            material_property.height or material_property.coat_height => property == Displaced && (_maps.Varies(property) || _maps.Reaches(property)),
            material_property.geometry_normal or material_property.geometry_coat_normal => property.Sources.Exists(_maps.Matters),
            _ => Optional(_folds.GetValueOrDefault(property)).Match(
                Some: fold => fold.Under.ForAll(_maps.Matters) && (_maps.Matters(property) || fold.Adds.Exists(_maps.Matters)),
                None: () => _maps.Matters(property)) || (property is material_property.@base && _maps.States(property)),
        };

        private LaneRange Range(material_property property)
            => _ranges.TryGetValue(property, out LaneRange? range) ? range
                : property.Channel.Derived && !property.Sources.Exists(source => _maps.Varies(source)) ? new LaneRange(_uniform.Values(property), _uniform.Values(property)) : _maps.Range(property);

        private bool Varies(TextureLane lane) => Held(lane.Stored.Property) && Range(lane.Stored.Property).Varies(lane.Stored.Index);

        internal bool Carries(material_property property)
            => !_maps.Varies(property) || Targets(property).Exists(target => _signals.Keys.Any(address => address >= (int)target && address < (int)target + target.Channel.Lanes));

        private Seq<material_property> Targets(material_property property) => property switch {
            material_property.slope => [material_property.geometry_normal],
            material_property.coat_slope => [material_property.geometry_coat_normal],
            material_property.height => [Displaced],
            _ => property.Cons(toSeq(_folds.Values).Filter(fold => fold.Reads.Exists(read => read == property)
                && !(Colors(property) && fold.Property is material_property.@base or material_property.specular or material_property.subsurface)).Map(static fold => fold.Property)).Strict(),
        };

        private bool Colors(material_property property) => property switch {
            material_property.conductor or material_property.edge_tint or material_property.conductor_weight => _folding.Split,
            material_property.haze => true,
            _ => false,
        };

        private Seq<LevelRange> Ranges(TextureFile file) => file.Channels.Map((lane, index) => {
            LaneRange range = Range(lane.Stored.Property);
            Seq<int> peers = file.Channels.Filter(peer => peer.Channel.Property == lane.Channel.Property).Map(static peer => peer.Stored.Index).Strict();
            (float least, float most) = (peers.Map(peer => range.Least[peer]).Min(float.PositiveInfinity), peers.Map(peer => range.Most[peer]).Max(float.NegativeInfinity));
            return file.Color && index < 3 ? new LevelRange(0f, float.Max(1f, most)) : lane.Limits(color: false).IfNone(() => new LevelRange(peers.Count > 1 && least >= 0f ? 0f : least, most));
        }).Strict();

        private MaterialExpression Opened(string name, string type, TextureFile file, Option<MaterialExpression> chart) {
            MaterialExpression location = file.Color ? Value(file.FileName(_stem)).Encoded("srgb_texture") : Value(file.FileName(_stem));
            Option<MaterialExpression> repeat = _maps.Placement is MapPlacement.Tile { Edges: var edges, Width: var width } && edges == (WrapMode.Periodic, WrapMode.Periodic)
                ? width.Map(across => Value((float)across.Meters, (float)(across.Meters * _maps.Extent.Height / _maps.Extent.Width)).Distance()) : None;
            return repeat.Match(
                Some: size => Named($"ND_tiledimage_{type}", name, ("file", location), ("realworldimagesize", size), ("realworldtilesize", size)),
                None: () => Named($"ND_image_{type}", name, [
                    ("file", location), ("uaddressmode", Wrapped(_maps.Placement.Edges.Across)), ("vaddressmode", Wrapped(_maps.Placement.Edges.Down)), .. Given("texcoord", chart),
                ]));

            static MaterialExpression Wrapped(WrapMode wrap) => Value(wrap == WrapMode.Black ? "constant" : wrap.Key);
        }

        // --- [SIGNALS]

        private static bool IsNormal(material_property property) => property is material_property.geometry_normal or material_property.geometry_coat_normal;

        private static MaterialExpression Component(Signal signal) {
            string name = string.Create(CultureInfo.InvariantCulture, $"{signal.Picture.Name}_{signal.Component}");
            MaterialExpression held = signal.Picture.Texture.File.Channels.Count is 1 ? signal.Picture.Source
                : Apply($"ND_extract_{signal.Picture.Type}", name, signal.Picture.Source, Value(signal.Component));
            return signal.Lane.Inverted ? Apply("ND_invert_float", $"{name}_flip", held) : held;
        }

        private Option<Signal> Found(material_property property, int index = 0) => Held(property) ? Optional(_signals.GetValueOrDefault((int)property + index)) : None;

        private Option<float> Constant(material_property property, int index = 0) => Held(property) ? Range(property).Constant(index) : None;

        private Option<MaterialExpression> Scalar(material_property property, int index = 0)
            => Found(property, index).Map(signal => signal.Range switch {
                (0f, 1f) => Component(signal),
                (-1f, 1f) when IsNormal(property) => Component(signal),
                var (low, high) => Named("ND_remap_float", string.Create(CultureInfo.InvariantCulture, $"{signal.Picture.Name}_{signal.Component}_range"),
                    ("in", Component(signal)), ("outlow", Value(low)), ("outhigh", Value(high))),
            }) || Constant(property, index).Map(value => Value(IsNormal(property) ? (1f + value) / 2f : value));

        private Option<(MaterialExpression Source, float Peak)> Whole(material_property property)
            => from first in Found(property)
               let picture = first.Picture
               let type = IsNormal(property) ? "vector3" : "color3"
               where first.Component is 0 && picture.Texture.File.Channels.Count >= 3 && (first.Range.Low is 0f || IsNormal(property))
                   && Enumerable.Range(0, 3).Select(index => new Signal(picture, index)).Select((signal, index) => (Signal: signal, Index: index)).All(row =>
                       row.Signal.Lane.Address == (int)property + row.Index && !row.Signal.Lane.Inverted && row.Signal.Range == first.Range)
               select (string.Equals(picture.Type, type, StringComparison.Ordinal) ? picture.Source : Apply($"ND_convert_{picture.Type}_{type}", $"{picture.Name}_rgb", picture.Source), first.Range.High);

        private Option<MaterialExpression> Triple(material_property property) {
            string name = property.Channel.Exchange;
            Option<MaterialExpression> lanes = Whole(property).Map(whole => whole.Peak is 1f ? whole.Source : Apply("ND_multiply_color3FA", $"{name}_scaled", whole.Source, Value(whole.Peak)))
                || (Scalar(property), Scalar(property, 1), Scalar(property, 2)).Apply((x, y, z) => (x.Number, y.Number, z.Number).Apply(static (r, g, b) => Value(r, g, b)).As()
                    .IfNone(() => Apply(IsNormal(property) ? "ND_combine3_vector3" : "ND_combine3_color3", $"{name}_rgb", x, y, z))).As();
            return IsNormal(property) ? lanes.Map(value => Apply("ND_normalmap_float", $"{name}_frame", value)) : lanes;
        }

        // --- [INPUTS]

        private static Seq<(string Port, MaterialExpression Value)> Given(string port, Option<MaterialExpression> value) => value.Map(held => (port, held)).ToSeq();

        private Seq<(string Port, MaterialExpression Value)> Common => [
            .. toSeq(MaterialListing.Current.Channels).Filter(static channel => channel.Property is not (material_property.geometry_thin_walled or material_property.subsurface_radius))
                .Bind(channel => channel.Inputs.Map((name, index) => Given(name, index is 0 && channel.Lanes >= 3 ? Triple(channel.Property)
                    : Scalar(channel.Property, index * 3).Map(value => channel.Unit is parameter_unit.meter ? value.Distance() : value))).Flatten()),
            .. Given("transmission_scatter", Triple(material_property.scattering)), .. Dispersion, .. Radius, .. Direction(material_property.coat_anisotropy, "coat"),
        ];

        private Seq<(string Port, MaterialExpression Value)> Dispersion
            => (Found(material_property.dispersion).Map(static signal => (Scale: Component(signal), Most: signal.Range.High))
                || Constant(material_property.dispersion).Filter(static amount => amount > 0f).Map(static amount => (Scale: Value(1f), Most: amount)))
                .Map(static spread => Seq(("transmission_dispersion_scale", spread.Scale), ("transmission_dispersion_abbe_number", Value(1f / spread.Most)))).ToSeq().Flatten();

        private Seq<(string Port, MaterialExpression Value)> Radius {
            get {
                Vector3 reach = Range(material_property.subsurface_radius).Most.AsVector3();
                float longest = MetallicRoughness.Largest(reach);
                return (Whole(material_property.subsurface_radius)
                    || Triple(material_property.subsurface_radius).Map(radius => (Source: radius.Constant.Match(
                        Some: _ => Value(longest > 0f ? reach / longest : Vector3.One), None: () => Apply("ND_divide_color3FA", "relative_radius", radius, Value(longest))), Peak: longest)))
                    .Map(static radius => Seq((material_property.subsurface_radius.Channel.Exchange, radius.Source), ("subsurface_radius", Value(radius.Peak).Distance()))).ToSeq().Flatten();
            }
        }

        private Seq<(string Port, MaterialExpression Value)> Direction(material_property property, string name) {
            (string width, string axis, material_property normal) = property is material_property.coat_anisotropy
                ? ("coat_roughness_anisotropy", "geometry_coat_tangent", material_property.geometry_coat_normal) : ("specular_roughness_anisotropy", "geometry_tangent", material_property.geometry_normal);
            return (Scalar(property), Scalar(property, 1)).Apply((x, y) => Moment(x, y)).As().Filter(static pair => pair.Strength.Number != Some(0f)).Map(pair => Seq((width, pair.Strength), (axis,
                Apply("ND_rotate3d_vector3", $"{name}_axis", Apply("ND_tangent_vector3", "tangent_world", Value("world")), pair.Degrees,
                    Triple(normal).IfNone(static () => Apply("ND_normal_vector3", "normal_world", Value("world"))))))).ToSeq().Flatten();

            (MaterialExpression Strength, MaterialExpression Degrees) Moment(MaterialExpression x, MaterialExpression y)
                => (x.Number, y.Number).Apply(static (u, v) => {
                    Vector2 direction = material_moment_direction(new Vector2(u, v));
                    return (Value(direction.X), Value(float.RadiansToDegrees(direction.Y)));
                }).As().IfNone(() => {
                    MaterialExpression length = Apply("ND_clamp_float", $"{name}_strength", Apply("ND_magnitude_vector2", $"{name}_length", Apply("ND_combine2_vector2", $"{name}_moment", x, y)));
                    MaterialExpression ratio = Apply("ND_divide_float", $"{name}_ratio", Apply("ND_invert_float", $"{name}_minor", length), Apply("ND_add_float", $"{name}_major", length, Value(1f)));
                    return (Apply("ND_invert_float", $"{name}_anisotropy", Apply("ND_sqrt_float", $"{name}_aspect", ratio)),
                        Apply("ND_multiply_float", $"{name}_degrees", Apply("ND_atan2_float", $"{name}_angle", y, x), Value(float.RadiansToDegrees(-0.5f))));
                });
        }

        // --- [DOCUMENT]

        private static MaterialExpression Mix(string name, Option<MaterialExpression> amount, Func<bool, MaterialExpression> branch) {
            return amount.Match(
                Some: value => value.Number.Match(
                    Some: share => share switch {
                        <= 0f => branch(false),
                        >= 1f => branch(true),
                        _ => Blended(value),
                    },
                    None: () => Blended(value)),
                None: () => branch(false));

            MaterialExpression Blended(MaterialExpression value) => Apply("ND_mix_surfaceshader", name, branch(true), branch(false), value);
        }

        internal XDocument Document {
            get {
                Seq<(string Port, MaterialExpression Value)> common = Common;
                Option<MaterialExpression> tint = Triple(material_property.haze).Filter(static color => color.Constant.Map(static value => value.AsVector3()) != Some(Vector3.One));
                MaterialExpression surface = Mix("highlight", Scalar(material_property.haze, 3), broad => {
                    string lobe = broad ? "haze" : "core";
                    Seq<(string Port, MaterialExpression Value)> highlight = broad ? [
                        .. Given("specular_roughness", Scalar(material_property.haze_roughness)), .. Direction(material_property.haze_anisotropy, lobe),
                        .. Given("specular_color", tint.Map(color => Tinted("specular", Triple(material_property.specular), color))),
                    ] : Direction(material_property.anisotropy, lobe);
                    return Mix($"{lobe}_material", Scalar(material_property.conductor, 3), metal => {
                        string layer = $"{lobe}_{(metal ? "metal" : "body")}";
                        Seq<(string Port, MaterialExpression Value)> substrate = (_folding.Split, metal) switch {
                            (false, _) => [],
                            (true, false) => [("base_metalness", Value(0f))],
                            (true, true) => [
                                ("base_metalness", Value(1f)), ("base_weight", Value(1f)), .. Given("base_color", broad
                                    ? tint.Map(color => Tinted("conductor", Triple(material_property.conductor), color)) || Triple(material_property.conductor) : Triple(material_property.conductor)),
                                ("specular_weight", Scalar(material_property.conductor_weight).IfNone(static () => Value(1f))),
                                ("specular_color", Triple(material_property.edge_tint).IfNone(static () => Value(Vector3.One))),
                            ],
                        };
                        return Mix(layer, Scalar(material_property.geometry_thin_walled), thin => Named(Surface, $"{layer}_{(thin ? "sheet" : "solid")}",
                            (common + highlight + substrate).Add(("geometry_thin_walled", Value(thin))).Filter(static row => !row.Value.IsDefault(Surface, row.Port)).Strict()));
                    });
                });
                string identifier = string.Concat(_stem.Select(static value => char.IsAsciiLetterOrDigit(value) ? value : '_'));
                return Named("ND_surfacematerial", $"material_{identifier}", [
                    ("surfaceshader", surface),
                    .. Given("displacementshader", Scalar(Displaced).Map(static height => Apply("ND_displacement_float", "relief", height.Distance()))),
                ]).Document(_pictures.Map(static picture => picture.Source), Statement);
            }
        }

        private static MaterialExpression Tinted(string name, Option<MaterialExpression> own, MaterialExpression tint)
            => own.Match(Some: held => Apply("ND_multiply_color3", $"haze_{name}", held, tint), None: () => tint);

        private string Statement => JsonSerializer.Serialize(MaterialExr.Fields(_maps, _maps.Values.Omitted([]).Filter(static row => !FidelityTable.OpenPbr.States(row.Channel.Property)))
            .ToSeq().ToImmutableSortedDictionary(static row => row.Key, static row => row.Value, StringComparer.Ordinal), JsonSerializerOptions.Strict);

        internal Seq<(string Name, BlobSource Source)> Images
            => _pictures.Map(picture => (picture.Texture.File.FileName(_stem), (BlobSource)new BlobSource.Writer(stream => picture.Texture.Write(FileMetadata.Empty with { Density = _maps.Pitch.Map(static pitch => 1d / (double)pitch.Inches) }, stream)))).Strict();
    }
}
