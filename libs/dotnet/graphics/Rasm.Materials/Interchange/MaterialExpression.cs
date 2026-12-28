using System.Globalization;
using System.Numerics;
using System.Resources;
using System.Xml.Linq;
using Rasm.Imaging.Shading;

namespace Rasm.Materials.Interchange;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record MaterialExpression(Seq<XAttribute> Attributes, Seq<XElement> Nodes) {
    private static readonly XElement s_surface = Library("open_pbr_surface.mtlx");
    private static readonly XElement s_standard = Library("stdlib_defs.mtlx");
    private static readonly FrozenDictionary<string, XElement> s_definitions = new[] { s_surface, s_standard, Library("pbrlib_defs.mtlx") }
        .SelectMany(static library => library.Elements("nodedef")).ToFrozenDictionary(Name, StringComparer.Ordinal);
    private static readonly FrozenDictionary<double, string> s_distances = s_standard.Elements("unitdef").Single(static node => (string?)node.Attribute("unittype") is "distance")
        .Elements("unit").ToFrozenDictionary(static node => (double?)node.Attribute("scale") ?? throw new InvalidDataException(Name(node)), Name);

    internal static XElement Surface { get; } = s_surface.Elements("nodedef").Single(static node => (bool?)node.Attribute("isdefaultversion") is true);

    internal Option<float> Number { get; private init; }
    internal Option<Vector3> Triple { get; private init; }

    private static XElement Library(string name) {
        using Stream source = typeof(MaterialExpression).Assembly.GetManifestResourceStream(name) ?? throw new MissingManifestResourceException(name);
        return XElement.Load(source);
    }

    internal static string Name(XElement element) => element.Attribute("name")?.Value ?? throw new InvalidDataException(element.Name.LocalName);

    internal static MaterialExpression Value<T>(T value) where T : notnull
        => new([new XAttribute("value", value)], []) { Number = value is float scalar ? Some(scalar) : None };

    internal static MaterialExpression Value(Vector3 value) => Value(string.Create(CultureInfo.InvariantCulture, $"{value.X}, {value.Y}, {value.Z}")) with { Triple = value };

    private static double Meters(parameter_unit unit) => unit is parameter_unit.micrometer ? (double)UnitsNet.Length.FromMicrometers(1d).Meters : 1d;

    internal static float Scale(XElement input, parameter_unit unit)
        => (string?)input.Attribute("unit") is { } name && unit is parameter_unit.meter or parameter_unit.micrometer
            ? (float)(s_distances.Single(row => string.Equals(row.Value, name, StringComparison.Ordinal)).Key / Meters(unit)) : 1f;

    internal MaterialExpression Distance(parameter_unit unit = parameter_unit.meter)
        => this with { Attributes = [.. Attributes, new XAttribute("unittype", "distance"), new XAttribute("unit", s_distances[Meters(unit)])] };

    internal static MaterialExpression Apply(string definition, string name, params Seq<MaterialExpression> arguments) {
        XElement node = s_definitions[definition];
        Seq<XElement> ports = toSeq(node.Elements("input"));
        return Bound(node, name, arguments.Map((value, index) => (ports[index], value)));
    }

    internal static MaterialExpression Named(string definition, string name, params Seq<(string Port, MaterialExpression Value)> arguments)
        => Named(s_definitions[definition], name, arguments);

    internal static MaterialExpression Named(XElement definition, string name, Seq<(string Port, MaterialExpression Value)> arguments) {
        HashMap<string, MaterialExpression> values = arguments.Fold(HashMap<string, MaterialExpression>(), static (held, row) => held.AddOrUpdate(row.Port, row.Value));
        return Bound(definition, name, toSeq(definition.Elements("input")).Choose(port => values.Find(Name(port)).Map(value => (port, value))));
    }

    private static MaterialExpression Bound(XElement definition, string name, Seq<(XElement Port, MaterialExpression Value)> inputs) {
        string category = definition.Attribute("node")?.Value ?? throw new InvalidDataException(Name(definition));
        XElement node = new(category, new XAttribute("name", name), new XAttribute("nodedef", Name(definition)), definition.Elements("output").Single().Attribute("type"),
            inputs.Map(static row => new XElement("input", row.Port.Attribute("name"), row.Port.Attribute("type"),
                row.Value.Attributes, row.Port.Attributes().Where(attribute => attribute.Name.LocalName is "unittype" or "unit"
                    && !row.Value.Attributes.Exists(stated => stated.Name == attribute.Name)))));
        return new([new XAttribute("nodename", name)], inputs.Bind(static row => row.Value.Nodes).Add(node));
    }

    internal XDocument Document(Seq<MaterialExpression> images)
        => new(new XElement(s_surface.Name, s_surface.Attribute("version"), new XAttribute("colorspace", "lin_rec709"),
            (images.Bind(static image => image.Nodes) + Nodes).DistinctBy(Name, StringComparer.Ordinal)));
}
