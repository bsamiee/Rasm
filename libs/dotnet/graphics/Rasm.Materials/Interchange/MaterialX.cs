using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Storage.Files;
using static Rasm.Materials.Interchange.MaterialExpression;
using static Rasm.Materials.MaterialTypes;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("OpenPBR in a MaterialX document, for renderers and film tools, with its pictures beside it")]
public sealed record MaterialX : MaterialFormat {
    [Description("The pictures it takes for what varies")]
    public TextureSet Textures { get; init; } = TextureSet.OpenPbr;

    public override string Name => "MaterialX";

    public override Seq<string> Extensions => [".mtlx"];

    public override Seq<MaterialProperty> Properties => FidelityTable.OpenPbr.Stated;

    public override Fin<Seq<PropertyFidelity>> Fidelity(MaterialMaps maps)
        => from stored in maps.Stored
           from composition in Composed(stored, "")
           select FidelityTable.OpenPbr.Rows(stored).Map(row => (row.Fidelity, composition.Carries(row.Property), Textures.Shares(row.Property)) switch {
               (Interchange.Fidelity.Dropped, _, _) or (_, true, false) => row,
               (_, false, _) => FidelityTable.Textures.Otherwise with { Reader = row.Reader, Property = row.Property },
               _ => FidelityTable.Textures.Row(stored, row.Property) with { Reader = row.Reader, Property = row.Property, As = row.As },
           }).Strict();

    // --- [WRITING]

    public override IO<Seq<(string Name, BlobSource Source)>> Files(MaterialMaps maps, string file)
        => IO.lift(() => Document(maps, Path.GetFileNameWithoutExtension(file)).Map(document => document.Images.Add((file, new BlobSource.Writer(stream =>
            IO.liftAsync(env => document.Graph.SaveAsync(stream, SaveOptions.None, env.Token).ToUnit()))))));

    [Description("The document itself, with pictures named after the stem")]
    public Fin<(XDocument Graph, Seq<(string Name, BlobSource Source)> Images)> Document(MaterialMaps maps, string stem)
        => Composed(maps, stem).Map(static composition => (composition.Document, composition.Images));

    private Fin<Composition> Composed(MaterialMaps maps, string stem)
        => from valid in Textures.Validated
           from stored in maps.Stored
           select Composition.Of(stored, Textures, stem);

    // --- [READING]

    public override IO<Seq<MaterialImport>> Read(string path)
        => from source in IO.liftAsync(env => File.ReadAllTextAsync(path, env.Token))
           from graph in IO.lift(() => XDocument.Parse(source)).MapFail(error => Fault.Wrap(error, ImagingReason.Unreadable, path))
           from read in Read(graph, file => PictureFile.Read(Path.GetFullPath(file, Path.GetDirectoryName(Path.GetFullPath(path)) ?? ""), values: true))
           select read;

    [Description("Materials of a document held in memory, whose pictures the caller opens by the names it gives them")]
    public static IO<Seq<MaterialImport>> Read(XDocument graph, Func<string, IO<PixelFrame>> open) => MaterialGraph.Opened(graph, open).Bind(static held => IO.lift(() => held.Materials));

    // --- [LOWERING]

    private readonly record struct Folding(bool Split, bool Merged, bool Joined, Option<float> White) {
        internal material_texel Folded(material_texel texel) {
            metal_surface_properties own = texel.surface;
            material_texel folded = material_open_pbr(Merged ? texel with {
                surface = own with { conductor = (own.conductor * own.conductor_weight).WithElement(3, own.conductor[3]), conductor_weight = 1f },
            } : texel, Split);
            metal_surface_properties surface = folded.surface;
            material_highlight one = surface.Highlight;
            return folded with {
                surface = surface with {
                    roughness = Joined ? one.roughness : surface.roughness,
                    anisotropy = Joined ? Vector64.Create(one.moment.X, one.moment.Y) : surface.anisotropy,
                    haze = Joined ? material_texel.Unformed.surface.haze : surface.haze,
                    emission = White.Map(white => Dimmed(surface.emission.AsVector4(), white).AsVector128()).IfNone(surface.emission),
                },
            };
        }
    }

    internal static Vector3 Each(Vector3 value, Func<float, float> change) => new(change(value.X), change(value.Y), change(value.Z));

    internal static Vector4 Dimmed(Vector4 light, float white) => new(light.AsVector3() * (white > 0f ? light.W / white : 0f), white);

    // --- [COMPOSITION]

    private sealed class Composition {
        private sealed record Picture(TextureFile File, Seq<LevelRange> Ranges, PackedPicture Packed, string Name, string Type, MaterialExpression Source);

        private sealed record Signal(Picture Picture, int Component) {
            internal TextureLane Lane => Picture.File.Channels[Component];
            internal LevelRange Range => Picture.Ranges[Component];
        }

        [Description("What each property of the folded surface is worked out from beside itself, so a wall larger than memory is read no more than that")]
        private static readonly FrozenDictionary<MaterialProperty, Seq<MaterialProperty>> s_apart = new Dictionary<MaterialProperty, Seq<MaterialProperty>> {
            [MaterialProperty.Base] = [MaterialProperty.Conductor, MaterialProperty.ConductorWeight, MaterialProperty.Haze, MaterialProperty.HazeWithin],
            [MaterialProperty.Subsurface] = [MaterialProperty.Haze, MaterialProperty.HazeWithin],
            [MaterialProperty.Haze] = [MaterialProperty.HazeWithin],
            [MaterialProperty.Specular] = [MaterialProperty.EdgeTint, MaterialProperty.ConductorWeight, MaterialProperty.Conductor],
            [MaterialProperty.SpecularRoughness] = [MaterialProperty.SlopeVariance],
            [MaterialProperty.Anisotropy] = [MaterialProperty.SlopeCovariance, MaterialProperty.SlopeVariance, MaterialProperty.SpecularRoughness],
            [MaterialProperty.HazeRoughness] = [MaterialProperty.SlopeVariance],
            [MaterialProperty.HazeAnisotropy] = [MaterialProperty.SlopeCovariance, MaterialProperty.SlopeVariance, MaterialProperty.HazeRoughness],
            [MaterialProperty.Transmission] = [MaterialProperty.Scattering, MaterialProperty.TransmissionDepth],
            [MaterialProperty.TransmissionDepth] = [MaterialProperty.Scattering, MaterialProperty.Transmission],
            [MaterialProperty.Scattering] = [MaterialProperty.Transmission, MaterialProperty.TransmissionDepth],
            [MaterialProperty.Coat] = [MaterialProperty.CoatThickness, MaterialProperty.CoatHeight, MaterialProperty.Height],
            [MaterialProperty.CoatRoughness] = [MaterialProperty.CoatSlopeVariance],
            [MaterialProperty.CoatAnisotropy] = [MaterialProperty.CoatSlopeCovariance, MaterialProperty.CoatSlopeVariance, MaterialProperty.CoatRoughness],
        }.ToFrozenDictionary();

        private static readonly FrozenDictionary<MaterialProperty, Seq<MaterialProperty>> s_joined = s_apart.Where(static fold => fold.Key.Owner is not MaterialProperty.Haze).ToFrozenDictionary(static fold => fold.Key, static fold => fold.Key switch {
            MaterialProperty.SpecularRoughness => MaterialProperty.JoinedRoughness.Sources,
            MaterialProperty.Anisotropy => MaterialProperty.JoinedDirection.Sources,
            _ => fold.Value,
        });

        private readonly MaterialMaps _maps;
        private readonly string _stem;
        private readonly Folding _folding;
        private readonly FrozenDictionary<MaterialProperty, Seq<MaterialProperty>> _reads;
        private readonly material_texel _uniform;
        private readonly FrozenDictionary<MaterialProperty, LaneRange> _ranges;
        private readonly FrozenDictionary<int, Signal> _signals;
        private readonly Seq<Picture> _pictures;

        private Composition(MaterialMaps maps, TextureSet textures, string stem, Folding folding, FrozenDictionary<MaterialProperty, LaneRange> ranges) {
            (_maps, _stem, _folding, _reads, _uniform, _ranges) = (maps, stem, folding, folding.Joined ? s_joined : s_apart, folding.Folded(maps.Values.Texel), ranges);
            Option<MaterialExpression> chart = maps.Placement is MapPlacement.Unwrapped { UvMap: var map }
                ? map.Map(static name => Apply("ND_geompropvalue_vector2", "surface_uv", Value(name))) : None;
            _pictures = textures.Textures.Filter(file => file.Channels.Exists(Varies)).Map((file, index) => {
                string name = string.Create(CultureInfo.InvariantCulture, $"image_{index}");
                string type = (file.Channels.Count, file.Color) switch {
                    (1, _) => "float",
                    (var size, var color) => string.Create(CultureInfo.InvariantCulture, $"{(color ? "color" : "vector")}{size}"),
                };
                Seq<LevelRange> ranges = Ranges(file);
                return new Picture(file, ranges, file.Packed(maps, file.Channels.Bind(lane => Sources(lane.Stored.Property)).Distinct().Strict(), folding.Folded, ranges), name, type, Opened(name, type, file, chart));
            }).Strict();
            _signals = _pictures.Bind(static picture => picture.File.Channels.Map((lane, index) => (lane.Address, Signal: new Signal(picture, index))))
                .DistinctBy(static row => row.Address).ToFrozenDictionary(static row => row.Address, static row => row.Signal);
        }

        internal static Composition Of(MaterialMaps maps, TextureSet textures, string stem) {
            bool merged = textures.Has(MaterialProperty.Color);
            bool parts = !merged && (!maps.Varies(MaterialProperty.Conductor) || textures.Has(MaterialProperty.Conductor));
            bool tinted = !textures.Joins && maps.Matters(MaterialProperty.Haze) && maps.Meets(FidelityCondition.Tinted, MaterialProperty.Haze);
            bool strength = textures.States(MaterialProperty.Emission, 3);
            LaneRange light = maps.Range(MaterialProperty.Emission);
            Folding folding = new(parts && (maps.Mixed || (tinted && maps.Reaches(MaterialProperty.Conductor, 3))),
                merged, textures.Joins, Some(light.Most.W).Filter(_ => !strength && light.Varies(3)));
            Seq<(MaterialProperty Property, Seq<MaterialProperty> Reads)> measured = toSeq(folding.Joined ? s_joined : s_apart).Filter(fold => fold.Value.Exists(maps.Matters)).Map(static fold => (fold.Key, fold.Value))
                + folding.White.Map(static _ => (MaterialProperty.Emission, Seq<MaterialProperty>())).ToSeq();
            return new Composition(maps, textures, stem, folding, measured.ToFrozenDictionary(static fold => fold.Property,
                fold => maps.Range(fold.Property, fold.Reads, (texel, _) => folding.Folded(texel).Values(fold.Property))));
        }

        // --- [CHANNELS]

        private Seq<MaterialProperty> Sources(MaterialProperty property) => property.Sources + _reads.GetValueOrDefault(property);

        private MaterialProperty Displaced => _maps.States(MaterialProperty.CoatHeight) ? MaterialProperty.CoatHeight : MaterialProperty.Height;

        private bool Held(MaterialProperty property) => property switch {
            MaterialProperty.Conductor or MaterialProperty.EdgeTint or MaterialProperty.ConductorWeight when !_folding.Split => false,
            _ when property.Owner is MaterialProperty.Haze && (_folding.Joined || property is MaterialProperty.HazeWithin) => false,
            MaterialProperty.Height or MaterialProperty.CoatHeight => property == Displaced && (_maps.Varies(property) || _maps.Reaches(property)),
            MaterialProperty.GeometryNormal or MaterialProperty.GeometryCoatNormal => property.Sources.Exists(_maps.Matters),
            _ => _maps.Matters(property, Range(property)) || (property is MaterialProperty.Base && (_maps.States(property) || _ranges.ContainsKey(property))),
        };

        private LaneRange Range(MaterialProperty property)
            => _ranges.TryGetValue(property, out LaneRange? range) ? range
                : property.Channel.Derived && !property.Sources.Exists(source => _maps.Varies(source)) ? new LaneRange(_uniform.Values(property), _uniform.Values(property)) : _maps.Range(property);

        private bool Varies(TextureLane lane) => Held(lane.Stored.Property) && Range(lane.Stored.Property).Varies(lane.Stored.Index);

        internal bool Carries(MaterialProperty property)
            => !_maps.Varies(property) || property switch {
                MaterialProperty.Haze when !_folding.Joined => property.Floats.Any(_signals.ContainsKey),
                MaterialProperty.Conductor or MaterialProperty.EdgeTint or MaterialProperty.ConductorWeight when _folding.Split => property.Floats.Any(_signals.ContainsKey),
                _ => _pictures.Exists(picture => picture.Packed.Sources.Exists(source => source == (property is MaterialProperty.Height ? Displaced : property))),
            };

        private Seq<LevelRange> Ranges(TextureFile file) => file.Channels.Map((lane, index) => {
            LaneRange range = Range(lane.Stored.Property);
            Seq<int> peers = file.Channels.Filter(peer => peer.Property == lane.Property).Map(static peer => peer.Stored.Index).Strict();
            (float least, float most) = (peers.Map(peer => range.Least[peer]).Min(float.PositiveInfinity), peers.Map(peer => range.Most[peer]).Max(float.NegativeInfinity));
            return file.Color && index < 3 ? new LevelRange(0f, float.Max(1f, most)) : lane.Limits(color: false).IfNone(() => new LevelRange(peers.Count > 1 && least >= 0f ? 0f : least, most));
        }).Strict();

        private MaterialExpression Opened(string name, string type, TextureFile file, Option<MaterialExpression> chart) {
            MaterialExpression location = file.Color ? Value(PackedPicture.FileName(_stem, file.Suffix)).Encoded("srgb_texture") : Value(PackedPicture.FileName(_stem, file.Suffix));
            Option<MaterialExpression> repeat = _maps.Placement is MapPlacement.Tile { Edges: var edges, Width: var width } && edges == (WrapMode.Periodic, WrapMode.Periodic)
                ? width.Map(across => Value((float)across.Meters, (float)(across.Meters * _maps.Extent.Height / _maps.Extent.Width)).Distance()) : None;
            return repeat.Match(
                Some: size => Named($"ND_tiledimage_{type}", name, ("file", location), ("realworldimagesize", size), ("realworldtilesize", size)),
                None: () => Named($"ND_image_{type}", name, [
                    ("file", location), ("uaddressmode", Wrapped(_maps.Placement.Edges.Across)), ("vaddressmode", Wrapped(_maps.Placement.Edges.Down)), .. Given("texcoord", chart),
                ]));

            static MaterialExpression Wrapped(WrapMode wrap) => Value(wrap is WrapMode.Black ? "constant" : MaterialExr.AddressMode(wrap));
        }

        // --- [SIGNALS]

        private static bool IsNormal(MaterialProperty property) => property is MaterialProperty.GeometryNormal or MaterialProperty.GeometryCoatNormal;

        private static MaterialExpression Component(Signal signal) {
            string name = string.Create(CultureInfo.InvariantCulture, $"{signal.Picture.Name}_{signal.Component}");
            MaterialExpression held = signal.Picture.File.Channels.Count is 1 ? signal.Picture.Source
                : Apply($"ND_extract_{signal.Picture.Type}", name, signal.Picture.Source, Value(signal.Component));
            return signal.Lane.Inverted ? Apply("ND_invert_float", $"{name}_flip", held) : held;
        }

        private Option<Signal> Found(MaterialProperty property, int index = 0) => Held(property) ? Optional(_signals.GetValueOrDefault((int)property + index)) : None;

        private Option<float> Constant(MaterialProperty property, int index = 0) => Held(property) ? Range(property).Constant(index) : None;

        private Option<MaterialExpression> Scalar(MaterialProperty property, int index = 0)
            => Found(property, index).Map(signal => signal.Range switch {
                (0f, 1f) => Component(signal),
                (-1f, 1f) when IsNormal(property) => Component(signal),
                var (low, high) => Named("ND_remap_float", string.Create(CultureInfo.InvariantCulture, $"{signal.Picture.Name}_{signal.Component}_range"),
                    ("in", Component(signal)), ("outlow", Value(low)), ("outhigh", Value(high))),
            }) || Constant(property, index).Map(value => Value(IsNormal(property) ? (1f + value) / 2f : value));

        private Option<(MaterialExpression Source, float Peak)> Whole(MaterialProperty property)
            => from first in Found(property)
               let picture = first.Picture
               let type = IsNormal(property) ? "vector3" : "color3"
               where first.Component is 0 && picture.File.Channels.Count >= 3 && (first.Range.Low is 0f || IsNormal(property))
                   && Enumerable.Range(0, 3).Select(index => new Signal(picture, index)).Select((signal, index) => (Signal: signal, Index: index)).All(row =>
                       row.Signal.Lane.Address == (int)property + row.Index && !row.Signal.Lane.Inverted && row.Signal.Range == first.Range)
               select (string.Equals(picture.Type, type, StringComparison.Ordinal) ? picture.Source : Apply($"ND_convert_{picture.Type}_{type}", $"{picture.Name}_rgb", picture.Source), first.Range.High);

        private Option<MaterialExpression> Triple(MaterialProperty property) {
            string name = property.Exchange;
            Option<MaterialExpression> lanes = Whole(property).Map(whole => whole.Peak is 1f ? whole.Source : Apply("ND_multiply_color3FA", $"{name}_scaled", whole.Source, Value(whole.Peak)))
                || (Scalar(property), Scalar(property, 1), Scalar(property, 2)).Apply((x, y, z) => (x.Number, y.Number, z.Number).Apply(static (r, g, b) => Value(r, g, b)).As()
                    .IfNone(() => Apply(IsNormal(property) ? "ND_combine3_vector3" : "ND_combine3_color3", $"{name}_rgb", x, y, z))).As();
            return IsNormal(property) ? lanes.Map(value => Apply("ND_normalmap_float", $"{name}_frame", value)) : lanes;
        }

        // --- [INPUTS]

        private static Seq<(string Port, MaterialExpression Value)> Given(string port, Option<MaterialExpression> value) => value.Map(held => (port, held)).ToSeq();

        private Seq<(string Port, MaterialExpression Value)> Common => [
            .. toSeq(MaterialListing.Current.Channels).Filter(static channel => channel.Property is not (MaterialProperty.GeometryThinWalled or MaterialProperty.SubsurfaceRadius))
                .Bind(channel => channel.Inputs.Map((name, index) => Given(name, index is 0 && channel.Lanes >= 3 ? Triple(channel.Property)
                    : Scalar(channel.Property, index * 3).Map(value => channel.Unit is parameter_unit.meter ? value.Distance() : value))).Flatten()),
            .. Given("transmission_scatter", Triple(MaterialProperty.Scattering)), .. Dispersion, .. Radius, .. Direction(MaterialProperty.CoatAnisotropy, "coat"),
        ];

        private Seq<(string Port, MaterialExpression Value)> Dispersion
            => (Found(MaterialProperty.Dispersion).Map(static signal => (Scale: Component(signal), Most: signal.Range.High))
                || Constant(MaterialProperty.Dispersion).Filter(static amount => amount > 0f).Map(static amount => (Scale: Value(1f), Most: amount)))
                .Map(static spread => Seq(("transmission_dispersion_scale", spread.Scale), ("transmission_dispersion_abbe_number", Value(1f / spread.Most)))).ToSeq().Flatten();

        private Seq<(string Port, MaterialExpression Value)> Radius {
            get {
                Vector3 reach = Range(MaterialProperty.SubsurfaceRadius).Most.AsVector3();
                float longest = SurfaceModel.Largest(reach);
                return (Whole(MaterialProperty.SubsurfaceRadius)
                    || Triple(MaterialProperty.SubsurfaceRadius).Map(radius => (Source: radius.Constant.Match(
                        Some: _ => Value(longest > 0f ? reach / longest : Vector3.One), None: () => Apply("ND_divide_color3FA", "relative_radius", radius, Value(longest))), Peak: longest)))
                    .Map(static radius => Seq((MaterialProperty.SubsurfaceRadius.Exchange, radius.Source), ("subsurface_radius", Value(radius.Peak).Distance()))).ToSeq().Flatten();
            }
        }

        private Seq<(string Port, MaterialExpression Value)> Direction(MaterialProperty property, string name) {
            (string width, string axis, MaterialProperty normal) = property is MaterialProperty.CoatAnisotropy
                ? ("coat_roughness_anisotropy", "geometry_coat_tangent", MaterialProperty.GeometryCoatNormal) : ("specular_roughness_anisotropy", "geometry_tangent", MaterialProperty.GeometryNormal);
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

        private static MaterialExpression Mix(string name, Option<MaterialExpression> amount, Func<bool, MaterialExpression> branch)
            => amount.Map(static share => share.Number.IfNone(0.5f)).IfNone(0f) switch {
                <= 0f => branch(false),
                >= 1f => branch(true),
                _ => Apply("ND_mix_surfaceshader", name, branch(true), branch(false), amount.IfNone(static () => Value(0f))),
            };

        internal XDocument Document {
            get {
                Seq<(string Port, MaterialExpression Value)> common = Common;
                Option<MaterialExpression> tint = Triple(MaterialProperty.Haze).Filter(static color => color.Constant.Map(static value => value.AsVector3()) != Some(Vector3.One));
                MaterialExpression surface = Mix("highlight", Scalar(MaterialProperty.Haze, 3), broad => {
                    string lobe = broad ? "haze" : "core";
                    Seq<(string Port, MaterialExpression Value)> highlight = broad ? [
                        .. Given("specular_roughness", Scalar(MaterialProperty.HazeRoughness)), .. Direction(MaterialProperty.HazeAnisotropy, lobe),
                        .. Given("specular_color", tint.Map(color => Tinted("specular", Triple(MaterialProperty.Specular), color))),
                    ] : Direction(MaterialProperty.Anisotropy, lobe);
                    return Mix($"{lobe}_material", Scalar(MaterialProperty.Conductor, 3), metal => {
                        string layer = $"{lobe}_{(metal ? "metal" : "body")}";
                        Seq<(string Port, MaterialExpression Value)> substrate = (_folding.Split, metal) switch {
                            (false, _) => [],
                            (true, false) => [("base_metalness", Value(0f))],
                            (true, true) => [
                                ("base_metalness", Value(1f)), ("base_weight", Value(1f)), .. Given("base_color", broad
                                    ? tint.Map(color => Tinted("conductor", Triple(MaterialProperty.Conductor), color)) || Triple(MaterialProperty.Conductor) : Triple(MaterialProperty.Conductor)),
                                ("specular_weight", Scalar(MaterialProperty.ConductorWeight).IfNone(static () => Value(1f))),
                                ("specular_color", Triple(MaterialProperty.EdgeTint).IfNone(static () => Value(Vector3.One))),
                            ],
                        };
                        return Mix(layer, Scalar(MaterialProperty.GeometryThinWalled), thin => Named(Surface, $"{layer}_{(thin ? "sheet" : "solid")}",
                            (common + highlight + substrate).Add(("geometry_thin_walled", Value(thin))).Filter(static row => !row.Value.IsDefault(Surface, row.Port)).Strict()));
                    });
                });
                string identifier = string.Concat(_stem.Select(static value => char.IsAsciiLetterOrDigit(value) ? value : '_'));
                return Named("ND_surfacematerial", $"material_{identifier}", [
                    ("surfaceshader", surface),
                    .. Given("displacementshader", Scalar(Displaced).Map(static height => Apply("ND_displacement_float", "relief", height.Distance()))),
                ]).Document(_pictures.Map(static picture => picture.Source), FidelityTable.OpenPbr.Statement(_maps, finish: false));
            }
        }

        private static MaterialExpression Tinted(string name, Option<MaterialExpression> own, MaterialExpression tint)
            => own.Match(Some: held => Apply("ND_multiply_color3", $"haze_{name}", held, tint), None: () => tint);

        internal Seq<(string Name, BlobSource Source)> Images
            => _pictures.Map(picture => (PackedPicture.FileName(_stem, picture.File.Suffix), (BlobSource)new BlobSource.Writer(picture.Packed.Write))).Strict();
    }
}
