using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Xml.Linq;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using static Rasm.Materials.Interchange.MaterialExpression;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class OpenPbrSurface {
    private static readonly Seq<MaterialChannel> s_channels = toSeq(MaterialListing.Current.Channels).Filter(static channel => !channel.Inputs.IsEmpty).Strict();

    internal static Seq<material_property> Properties { get; } = [
        .. s_channels.Filter(static channel => channel.Property is not material_property.metalness).Map(static channel => channel.Property switch {
            material_property.roughness => material_property.resolved_roughness,
            material_property.coat_roughness => material_property.coat_resolved_roughness,
            _ => channel.Property,
        }),
        material_property.conductor, material_property.edge_tint, material_property.conductor_weight, material_property.scattering, material_property.dispersion,
        material_property.anisotropy, material_property.coat_anisotropy, material_property.haze, material_property.haze_spread, material_property.haze_crossing,
        material_property.height, material_property.coat_height, material_property.coat_thickness,
    ];

    private readonly TextureSet _set;
    private readonly Seq<MaterialExpression> _images;
    private readonly FrozenDictionary<(material_property Property, int Index), MaterialExpression> _lanes;
    private readonly FrozenDictionary<material_property, MaterialExpression> _triples;

    internal static (MaterialValues Values, Seq<(MaterialImage Image, Option<TextureFile> Layout)> Images) Sources(XDocument document) {
        XElement[] surfaces = [.. document.Descendants(Surface.Attribute("node")!.Value)];
        Option<XElement> surface = surfaces is [var single] ? Some(single) : None;
        Option<XElement> height = toSeq(document.Descendants("displacement")).Bind(static node => Port(node, "displacement").ToSeq()).Head;
        float reach = surface.Map(node => Scalar(Literal(node, "subsurface_radius"), parameter_unit.meter)).IfNone(1f);
        Seq<(TextureLane Lane, XElement Input)> ports = [
            .. surface.ToSeq().Bind(node => s_channels.Bind(channel => channel.Inputs.Map((name, index) => (Name: name, Offset: index * 3))
                .Choose(row => Port(node, row.Name).Map(input => (new TextureLane(channel, row.Offset), input))))),
            .. height.Map(static input => (new TextureLane(material_property.height.Channel), input)).ToSeq(),
        ];
        Seq<(MaterialImage Image, Option<TextureFile> Layout)> images = toSeq(document.Descendants("image")).Choose(image =>
            from file in Port(image, "file")
            from path in Optional((string?)file.Attribute("value"))
            let prefix = string.Concat(file.AncestorsAndSelf().Reverse().Select(static ancestor => (string?)ancestor.Attribute("fileprefix")))
            let color = (string?)image.Attribute("type") is "color3" or "color4" && Space(file) is not ("raw" or "lin_rec709")
            select (new MaterialImage(string.Concat(prefix, path), color), Layout(image, color))).Strict();
        return (surface.Map(Values).IfNone(MaterialValues.Empty), images);

        Option<TextureFile> Layout(XElement image, bool color) {
            string name = Name(image);
            return ports.Find(port => string.Equals((string?)port.Input.Attribute("nodename"), name, StringComparison.Ordinal)
                || (Normal(port.Lane.Channel.Property) && document.Descendants("normalmap").Any(node =>
                    string.Equals(Name(node), (string?)port.Input.Attribute("nodename"), StringComparison.Ordinal)
                    && Port(node, "in").Exists(input => string.Equals((string?)input.Attribute("nodename"), name, StringComparison.Ordinal)))))
                .Map(port => {
                    MaterialChannel channel = port.Lane.Channel;
                    int count = int.Min(3, channel.Lanes - port.Lane.Index);
                    float factor = channel.Property is material_property.subsurface_radius && count is 3 ? reach : Scale(port.Input, channel.Unit);
                    LevelRange range = Normal(channel.Property) ? new(-1f, 1f) : new(0f, factor);
                    return new TextureFile(name, [.. Enumerable.Range(port.Lane.Index, count).Select(index => new TextureLane(channel, index) { Range = range })]) { Color = color };
                });
        }

        MaterialValues Values(XElement node) {
            Seq<MaterialChannel> stored = s_channels.Filter(static channel => !channel.Derived);
            material_texel texel = stored.Fold(material_texel.Unformed, (state, channel) => {
                XElement first = Literal(node, channel.Inputs[0]);
                return channel.Lanes switch {
                    1 => state.With(channel.Property, [Scalar(first, channel.Unit)]),
                    _ => state.With(channel.Property, [.. Color(first, channel), Scalar(Literal(node, channel.Inputs[1]), parameter_unit.one)]),
                };
            });
            Vector4 body = texel.Values(material_property.@base);
            material_texel tinted = texel.With(material_property.conductor, [body.X, body.Y, body.Z]);
            return MaterialValues.Of(height.Filter(static input => input.Attribute("value") is not null)
                .Fold(tinted, static (state, input) => state.With(material_property.height, [Scalar(input, parameter_unit.meter)])));
        }

        float[] Color(XElement input, MaterialChannel channel) {
            float[] rgb = [.. input.Attribute("value")!.Value.Split(',').Select(static value => float.Parse(value, CultureInfo.InvariantCulture))];
            Vector4 value = new(rgb[0], rgb[1], rgb[2], 1f);
            Vector4 linear = channel.Property switch {
                material_property.subsurface_radius => value * reach,
                _ when Space(input) is "srgb_texture" => ColorEncoding.Srgb.Transform(ColorMetadata.LinearSrgb.Encoding)(value),
                _ => value,
            };
            return [linear.X, linear.Y, linear.Z];
        }

        static XElement Literal(XElement node, string name)
            => Port(node, name).Filter(static input => input.Attribute("value") is not null).IfNone(() => Port(Surface, name).IfNone(() => throw new InvalidDataException(name)));

        static float Scalar(XElement input, parameter_unit unit) => (string?)input.Attribute("value") switch {
            "true" => 1f,
            "false" => 0f,
            _ => (float)input.Attribute("value")! * Scale(input, unit),
        };

        static string? Space(XElement input) => input.AncestorsAndSelf().Select(static node => (string?)node.Attribute("colorspace")).FirstOrDefault(static space => space is not null);
    }

    internal static Fin<MaterialMaps> Placed(XDocument document, MaterialMaps maps) {
        Seq<XElement> images = toSeq(document.Descendants("image"));
        FrozenSet<string> names = images.Choose(static image => Port(image, "texcoord").Bind(static input => Optional((string?)input.Attribute("nodename")))).ToFrozenSet(StringComparer.Ordinal);
        Option<string> uv = toSeq(document.Descendants("geompropvalue")).Filter(node => names.Contains(Name(node)))
            .Choose(static node => Port(node, "geomprop").Bind(static input => Optional((string?)input.Attribute("value")))).Head;
        return from across in Edge("uaddressmode", maps.Edges.Across)
               from down in Edge("vaddressmode", maps.Edges.Down)
               select maps with { Edges = (across, down), UvMap = uv || maps.UvMap };

        Fin<WrapMode> Edge(string port, WrapMode fallback)
            => images.Choose(image => Port(image, port).Bind(static input => Optional((string?)input.Attribute("value")))).Distinct().Strict() switch {
                [] => fallback,
                [var value] => MaterialExr.Address(value),
                var modes => Fault.Of(ImagingReason.Mismatch, (port, modes)),
            };
    }

    private static Option<XElement> Port(XElement node, string name)
        => toSeq(node.Elements("input")).Find(port => string.Equals(Name(port), name, StringComparison.Ordinal));

    internal OpenPbrSurface(TextureSet set, Func<TextureFile, string> location, (WrapMode Across, WrapMode Down) edges, Option<string> uvMap) {
        _set = set;
        Option<MaterialExpression> coordinates = uvMap.Map(static map => Apply("ND_geompropvalue_vector2", "surface_uv", Value(map)));
        Seq<(Seq<TextureSet.Band> Bands, string Name, string Type, MaterialExpression Source)> pictures = set.Images.Map((image, index) => {
            string name = string.Create(CultureInfo.InvariantCulture, $"image_{index}");
            string type = (image.Bands.Count, image.File.Color) switch {
                (1, _) => "float",
                (var size, var color) => string.Create(CultureInfo.InvariantCulture, $"{(color ? "color" : "vector")}{size}"),
            };
            MaterialExpression file = Value(location(image.File));
            MaterialExpression source = Named($"ND_image_{type}", name, [
                ("file", file with { Attributes = file.Attributes.Add(new XAttribute("colorspace", image.File.Color ? "srgb_texture" : "raw")) }),
                ("uaddressmode", Address(edges.Across)), ("vaddressmode", Address(edges.Down)),
                .. coordinates.Map(static chart => ("texcoord", chart)).ToSeq(),
            ]);
            return (image.Bands, Name: name, Type: type, Source: source);
        }).Strict();
        _images = pictures.Map(static picture => picture.Source).Strict();
        _lanes = pictures.Bind(picture => picture.Bands.Map((band, component) =>
            (band.Lane.Address, Signal: Decoded(band, picture.Name, picture.Type, picture.Source, component, picture.Bands.Count))))
            .DistinctBy(static row => row.Address).ToFrozenDictionary(static row => row.Address, static row => row.Signal);
        _triples = pictures.Filter(static picture => picture.Bands.Count >= 3 && picture.Bands.Take(3).Map((band, index) =>
            band.Lane.Address == (picture.Bands[0].Lane.Channel.Property, index) && !band.Lane.Inverted &&
            band.Range == (Normal(band.Lane.Channel.Property) ? new LevelRange(-1f, 1f) : new LevelRange(0f, 1f))).ForAll(identity))
            .DistinctBy(static picture => picture.Bands[0].Lane.Channel.Property).ToFrozenDictionary(static picture => picture.Bands[0].Lane.Channel.Property, static picture => {
                string type = Normal(picture.Bands[0].Lane.Channel.Property) ? "vector3" : "color3";
                return string.Equals(picture.Type, type, StringComparison.Ordinal) ? picture.Source
                    : Apply($"ND_convert_{picture.Type}_{type}", $"{picture.Name}_rgb", picture.Source);
            });

        static MaterialExpression Address(WrapMode wrap) => Value(wrap == WrapMode.Black ? "constant" : wrap.Key);
    }

    private static bool Normal(material_property property) => property is material_property.normal or material_property.coat_normal;

    private static MaterialExpression Decoded(TextureSet.Band band, string name, string type, MaterialExpression source, int index, int count) {
        string component = string.Create(CultureInfo.InvariantCulture, $"{name}_{index}");
        MaterialExpression held = count is 1 ? source : Apply($"ND_extract_{type}", component, source, Value(index));
        (float low, float high) = Normal(band.Lane.Channel.Property)
            ? ((band.Range.Low + 1f) / 2f, (band.Range.High + 1f) / 2f) : (band.Range.Low, band.Range.High);
        return (band.Lane.Inverted, low, high) switch {
            (false, 0f, 1f) => held,
            (true, 0f, 1f) => Apply("ND_invert_float", $"{component}_flip", held),
            _ => Named("ND_remap_float", $"{component}_range", ("in", held),
                ("outlow", Value(band.Lane.Inverted ? high : low)), ("outhigh", Value(band.Lane.Inverted ? low : high))),
        };
    }

    // --- [PROPERTIES]

    private Option<MaterialExpression> Scalar(material_property property, int lane = 0)
        => Optional(_lanes.GetValueOrDefault((property, lane))) || _set.Constant(property.Channel, lane).Map(value => Value(Normal(property) ? (1f + value) / 2f : value));

    private Option<MaterialExpression> Triple(material_property property) {
        bool normal = Normal(property);
        string name = property.Channel.Exchange;
        Option<MaterialExpression> components = Optional(_triples.GetValueOrDefault(property)) ||
            (Scalar(property), Scalar(property, 1), Scalar(property, 2)).Apply((x, y, z) =>
                (x.Number, y.Number, z.Number).Apply(static (r, g, b) => Value(new Vector3(r, g, b))).As()
                    .IfNone(() => Apply(normal ? "ND_combine3_vector3" : "ND_combine3_color3", $"{name}_rgb", x, y, z))).As();
        return normal ? components.Map(value => Apply("ND_normalmap_float", $"{name}_frame", value)) : components;
    }

    private Option<MaterialExpression> Input(MaterialChannel channel, int index) => (channel.Property, index) switch {
        (material_property.@base, 0) => Triple(material_property.color) || Triple(material_property.@base),
        (material_property.@base, 1) when Triple(material_property.color).IsSome => None,
        (material_property.metalness, _) => Scalar(material_property.metalness) || Scalar(material_property.conductor, 3),
        (material_property.opacity, _) => Scalar(material_property.opacity) || Scalar(material_property.color, 3),
        (material_property.roughness, _) => Scalar(material_property.resolved_roughness) || Scalar(material_property.roughness),
        (material_property.coat_roughness, _) => Scalar(material_property.coat_resolved_roughness) || Scalar(material_property.coat_roughness),
        (material_property.emission, 1) => _set.Luminance.Map(static white => Value(white)) || Scalar(material_property.emission, 3),
        (material_property.transmission_depth or material_property.film_thickness, _) => Scalar(channel.Property).Map(distance => distance.Distance(channel.Unit)),
        (material_property.thin_wall, _) => None,
        (_, 0) when channel.Lanes >= 3 => Triple(channel.Property),
        _ => Scalar(channel.Property, index * 3),
    };

    // --- [VOLUME]

    private Seq<(string Port, MaterialExpression Value)> Medium() {
        Option<MaterialExpression> depth = Scalar(material_property.transmission_depth).Filter(static term => term.Number != Some(0f));
        Option<MaterialExpression> scatter = Triple(material_property.scattering).Filter(static term => term.Triple != Some(Vector3.Zero));
        Option<MaterialExpression> tint = Triple(material_property.transmission);
        return [
            .. (depth, tint, scatter).Apply(Scattering).As().ToSeq().Flatten(),
            .. Scalar(material_property.scattering, 3).Map(static phase => ("transmission_scatter_anisotropy", phase)).ToSeq(),
            .. Scalar(material_property.dispersion).Map(Dispersion).ToSeq().Flatten(),
            .. Triple(material_property.subsurface_radius).Map(radius => {
                float reach = _set.Maximum(material_property.subsurface_radius, 3);
                MaterialExpression scale = reach > 0f ? Apply("ND_divide_color3FA", "relative_radius", radius, Value(reach)) : radius;
                return Seq(("subsurface_radius", Value(reach).Distance()), (material_property.subsurface_radius.Channel.Inputs[0], scale));
            }).ToSeq().Flatten(),
        ];
    }

    private static Seq<(string Port, MaterialExpression Value)> Scattering(MaterialExpression depth, MaterialExpression tint, MaterialExpression scatter) {
        MaterialExpression bounded = Apply("ND_max_color3FA", "transmittance", tint, Value(float.ScaleB(1f, -126)));
        MaterialExpression optical = Apply("ND_multiply_vector3FA", "optical_depth",
            Apply("ND_ln_vector3", "log_tint", Apply("ND_convert_color3_vector3", "transmitted", bounded)), Value(-1f));
        MaterialExpression amount = Apply("ND_multiply_color3", "scattered", Apply("ND_clamp_color3FA", "albedo", scatter), Apply("ND_convert_vector3_color3", "extinction", optical));
        MaterialExpression maximum = Apply("ND_max_float", "scatter_extent", Apply("ND_maxcomponent_color3", "scatter_max", amount), Value(1f));
        MaterialExpression divisor = Apply("ND_ifgreater_float", "optical_scale", depth, Value(0f), maximum, Value(1f));
        MaterialExpression attenuation = Apply("ND_power_color3FA", "attenuation", bounded, Apply("ND_divide_float", "relative_depth", Value(1f), divisor));
        return [
            (material_property.transmission.Channel.Inputs[0], Apply("ND_ifgreater_color3", "medium_tint", depth, Value(0f), attenuation, tint)),
            (material_property.transmission_depth.Channel.Inputs[0], Apply("ND_divide_float", "medium_depth", depth, divisor).Distance()),
            ("transmission_scatter", Apply("ND_divide_color3FA", "medium_scatter", amount, divisor)),
        ];
    }

    private static Seq<(string Port, MaterialExpression Value)> Dispersion(MaterialExpression reciprocal) {
        (MaterialExpression scale, MaterialExpression abbe) = reciprocal.Number.Match(
            Some: static amount => (Value(amount > 0f ? 1f : 0f), Value(amount > 0f ? 1f / amount : 1f)),
            None: () => (Apply("ND_sign_float", "dispersive", reciprocal), Apply("ND_divide_float", "abbe", Value(1f),
                Apply("ND_ifgreater_float", "reciprocal_abbe", reciprocal, Value(0f), reciprocal, Value(1f)))));
        return [("transmission_dispersion_scale", scale), ("transmission_dispersion_abbe_number", abbe)];
    }

    // --- [HIGHLIGHTS]

    private Seq<(string Port, MaterialExpression Value)> Direction(material_property property, string name, Option<MaterialExpression> crossing = default) {
        bool coat = property is material_property.coat_anisotropy;
        string width = coat ? "coat_roughness_anisotropy" : "specular_roughness_anisotropy";
        string axis = coat ? "geometry_coat_tangent" : "geometry_tangent";
        Option<MaterialExpression> pressure = crossing.Map(cross => cross.Number.Match(
            Some: static fraction => Value(1f - 2f * fraction),
            None: () => Apply("ND_invert_float", "crossed", Apply("ND_multiply_float", "twice_crossing", cross, Value(2f)))));
        Option<(MaterialExpression Strength, MaterialExpression Degrees)> direction = (Scalar(material_property.direction), Scalar(material_property.direction, 1))
            .Apply(static (strength, radians) => (Strength: strength, Degrees: Apply("ND_multiply_float", "direction_degrees", radians, Value(float.RadiansToDegrees(1f))))).As()
            .Filter(_ => !coat && crossing.IsNone) || (Scalar(property), Scalar(property, 1))
            .Apply((x, y) => Moment(Adjusted(x, "x"), Adjusted(y, "y"))).As();
        return direction.Filter(static pair => pair.Strength.Number != Some(0f)).Map(pair => {
            MaterialExpression tangent = Apply("ND_tangent_vector3", "tangent_world", Value("world"));
            MaterialExpression normal = Triple(coat ? material_property.coat_normal : material_property.normal)
                .IfNone(static () => Apply("ND_normal_vector3", "normal_world", Value("world")));
            return Seq((width, pair.Strength), (axis, Apply("ND_rotate3d_vector3", $"{name}_axis", tangent, pair.Degrees, normal)));
        }).ToSeq().Flatten();

        MaterialExpression Adjusted(MaterialExpression component, string suffix)
            => pressure.Map(scale => (component.Number, scale.Number).Apply(static (v, a) => Value(v * a)).As()
                .IfNone(() => Apply("ND_multiply_float", $"{name}_{suffix}", component, scale))).IfNone(component);

        (MaterialExpression Strength, MaterialExpression Degrees) Moment(MaterialExpression x, MaterialExpression y)
            => (x.Number, y.Number).Apply(static (u, v) => {
                RoughnessLobe lobe = RoughnessLobe.Of(0f, Vector64.Create(u, v));
                return (Value(lobe.Anisotropy), Value(lobe.Tangent.Map(static angle => -(float)angle.Degrees).IfNone(0f)));
            }).As().IfNone(() => {
                MaterialExpression pair = Apply("ND_combine2_vector2", $"{name}_moment", x, y);
                MaterialExpression length = Apply("ND_clamp_float", $"{name}_strength", Apply("ND_magnitude_vector2", $"{name}_length", pair));
                MaterialExpression ratio = Apply("ND_divide_float", $"{name}_ratio", Apply("ND_invert_float", $"{name}_minor", length),
                    Apply("ND_add_float", $"{name}_major", length, Value(1f)));
                MaterialExpression safe = Apply("ND_ifgreater_float", $"{name}_horizontal", length, Value(0f), x, Value(1f));
                MaterialExpression angle = Apply("ND_atan2_float", $"{name}_angle", y, safe);
                return (Apply("ND_invert_float", $"{name}_anisotropy", Apply("ND_sqrt_float", $"{name}_aspect", ratio)),
                    Apply("ND_multiply_float", $"{name}_degrees", angle, Value(float.RadiansToDegrees(-0.5f))));
            });
    }

    private Seq<(string Port, MaterialExpression Value)> Coating() {
        Option<MaterialExpression> depth = (Scalar(material_property.coat_height), Scalar(material_property.height)).Apply(static (outer, inner) =>
            (outer.Number, inner.Number).Apply(static (a, b) => Value(a - b)).As()
                .IfNone(() => Apply("ND_subtract_float", "pooled_depth", outer, inner))).As();
        Option<MaterialExpression> thickness = Scalar(material_property.coat_thickness).Filter(static value => value.Number != Some(0f));
        Option<MaterialExpression> layer = (Triple(material_property.coat), depth.Filter(static value => value.Number != Some(0f)), thickness).Apply(static (tint, measured, reference) => {
            MaterialExpression distance = Apply("ND_ifgreater_float", "coat_distance", measured, Value(0f), measured, reference);
            MaterialExpression length = Apply("ND_ifgreater_float", "coat_reference", reference, Value(0f), reference, Value(1f));
            MaterialExpression ratio = Apply("ND_ifgreater_float", "coat_ratio", reference, Value(0f), Apply("ND_divide_float", "coat_relative", distance, length), Value(1f));
            return Apply("ND_power_color3FA", "coat_tint", tint, ratio);
        }).As();
        return layer.Map(static tint => (material_property.coat.Channel.Exchange, tint)).ToSeq();
    }

    // --- [COMPOSITION]

    private static MaterialExpression Mix(string name, Option<MaterialExpression> amount, Func<bool, MaterialExpression> branch) {
        return amount.Match(
            Some: value => value.Number.Match(
                Some: fraction => fraction switch {
                    <= 0f => branch(false),
                    >= 1f => branch(true),
                    _ => Blended(value),
                },
                None: () => Blended(value)),
            None: () => branch(false));

        MaterialExpression Blended(MaterialExpression value) => Apply("ND_mix_surfaceshader", name, branch(true), branch(false), value);
    }

    internal XDocument Document(string name) {
        Seq<(string Port, MaterialExpression Value)> common = [
            .. s_channels.Bind(channel => channel.Inputs.Map(static (port, index) => (Port: port, Index: index))
                .Choose(row => Input(channel, row.Index).Map(value => (row.Port, value)))),
            .. Medium(), .. Coating(), .. Direction(material_property.coat_anisotropy, "coat"),
        ];
        Option<MaterialExpression> metal = Triple(material_property.conductor).Filter(_ => Triple(material_property.color).IsNone);
        Option<MaterialExpression> share = metal.Bind(_ => Scalar(material_property.metalness) || Scalar(material_property.conductor, 3));
        Option<MaterialExpression> wall = Scalar(material_property.thin_wall);
        Option<MaterialExpression> roughness = Scalar(material_property.resolved_roughness) || Scalar(material_property.roughness);
        Option<MaterialExpression> haze = Scalar(material_property.haze);
        Option<MaterialExpression> spread = Scalar(material_property.haze_spread);
        Option<MaterialExpression> crossing = Scalar(material_property.haze_crossing);
        MaterialExpression surface = Mix("highlight", haze, broad => {
            string lobe = broad ? "haze" : "specular";
            Seq<(string Port, MaterialExpression Value)> highlight = [
                .. Direction(material_property.anisotropy, lobe, broad ? crossing : None),
                .. (roughness, spread).Apply(static (width, wide) => (material_property.roughness.Channel.Exchange,
                    Apply("ND_mix_float", "wide_lobe", Value(1f), width, wide))).As().Filter(_ => broad).ToSeq(),
            ];
            return Mix($"{lobe}_material", share, conductor => {
                string layer = $"{lobe}_{(conductor ? "metal" : "body")}";
                Seq<(string Port, MaterialExpression Value)> substrate = [
                    .. share.Map(_ => (material_property.metalness.Channel.Exchange, Value(conductor ? 1f : 0f))).ToSeq(),
                    .. metal.Filter(_ => conductor).Map(tint => Seq(
                        (material_property.@base.Channel.Exchange, tint),
                        (material_property.@base.Channel.Inputs[1], Value(1f)),
                        (material_property.specular.Channel.Exchange, Triple(material_property.edge_tint).IfNone(() => Value(Vector3.One))),
                        (material_property.specular.Channel.Inputs[1], Scalar(material_property.conductor_weight).IfNone(() => Value(1f))))).ToSeq().Flatten(),
                ];
                return Mix(layer, wall, thin => Named(Surface, $"{layer}_{(thin ? "sheet" : "solid")}", [
                    .. common, .. highlight, .. substrate, .. wall.Map(_ => (material_property.thin_wall.Channel.Exchange, Value(thin))).ToSeq(),
                ]));
            });
        });
        string identifier = string.Concat(name.Select(static value => char.IsAsciiLetterOrDigit(value) ? value : '_'));
        return Named("ND_surfacematerial", $"material_{identifier}", [
            ("surfaceshader", surface),
            .. (Scalar(material_property.coat_height) || Scalar(material_property.height)).Filter(static value => value.Number != Some(0f))
                .Map(static height => ("displacementshader", Apply("ND_displacement_float", "relief", height.Distance()))).ToSeq(),
        ]).Document(_images);
    }
}
