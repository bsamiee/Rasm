using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Reflection;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using static Grasshopper2.Prose;
using Grasshopper2.Types;
using Grasshopper2.UI;
using GrasshopperIO;
using PolyType.Abstractions;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing.Properties;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Slot(Option<Name> Key = default, Option<string> Title = default, Option<object> Fallback = default, Option<string> Help = default) {
    internal Option<(double Low, double High)> Range { get; init; }
    private Seq<(Type Owner, string Member)> Path { get; init; }
    private Seq<Type> Open { get; init; }

    internal static Slot Parameter(ParameterInfo parameter, ParameterInfo? source) {
        Option<string> name = Conversions.Present(source?.Name) || Conversions.Present(parameter.Name);
        return new(
            name.Map(static held => new Name(held)),
            name.Map(static held => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(StateShape.Worded(held))),
            (Optional(parameter.HasDefaultValue ? parameter.DefaultValue : null) || Optional(source is { HasDefaultValue: true } ? source.DefaultValue : null))
                .Filter(parameter.ParameterType.IsInstanceOfType),
            Optional(parameter.GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()
                ?? source?.GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()).Map(static held => held.Description)) {
            Range = RangeOf(parameter.GetCustomAttribute<RangeAttribute>() ?? source?.GetCustomAttribute<RangeAttribute>()),
        };
    }

    internal static Option<(double Low, double High)> RangeOf(RangeAttribute? range)
        => Optional(range).Bind(static held => Try.lift(() =>
            (Convert.ToDouble(held.Minimum, CultureInfo.InvariantCulture), Convert.ToDouble(held.Maximum, CultureInfo.InvariantCulture))).Run().ToOption());

    internal Name Named(Type type) => Key.IfNone(() => new Name(type.Name));

    internal string Category(Type type) => Title.IfNone(() => StateShape.Worded(type.Name));

    internal Slot Within(Type type) => this with { Open = Open.Add(type) };

    internal bool Holds(Type type) => Open.Exists(held => held == type);

    internal Fault<RhinoReason> Missing(Type type) => Fault.Of(RhinoReason.Missing, (Named(type), type));

    internal Fault<RhinoReason> Repeated(Type type) => Fault.Of(RhinoReason.Repeated, (Named(type), type));

    internal Slot Under(Type owner, string identifier)
        => new(Key.Map(parent => new Name($"{parent}_{identifier}")).IfNone(() => new Name(identifier)), StateShape.Worded(identifier)) {
            Open = Open, Path = Path.Add((owner, identifier)),
        };

    internal Slot Under(StateMember member, Option<(double Low, double High)> range = default)
        => Under(member.Owner, member.Key.Identifier) with {
            Title = Some(member.Name),
            Fallback = Fallback.Bind(value => ShapeArchive.Held(member, value)) || member.Fallback,
            Help = member.Help,
            Range = range || member.Range,
        };

    // --- [PARAMETERS]

    internal Port<T> Leaf<T>(Access access, Requirement requirement, Wire wire) where T : notnull {
        Option<T> fallback = Fallback.Bind(held => held switch {
            T value => Some(value),
            Option<T> option when !wire.CanInitialize => option,
            _ => None,
        });
        Name key = Named(typeof(T));
        return new() {
            Key = key,
            Origin = key,
            Nomen = new Nomen(
                Title.IfNone(() => Naming.Format<T>(access is Access.Item ? GrammarNumber.Singular : GrammarNumber.Plural, GrammarArticle.None, GrammarCasing.Upper)),
                Help.IfNone(() => Naming.Format<T>(GrammarNumber.Singular, GrammarArticle.None, GrammarCasing.Upper))),
            Code = key.ToString(),
            Access = access,
            Requirement = requirement,
            Wire = wire,
            Default = fallback,
            Initial = Fallback.Bind(held => (access, held) switch {
                (_, Tree<T> tree) => Some(tree),
                (Access.Item, Pear<T> pear) => Some(Garden.TreeFromPears([pear])),
                (Access.Item, Option<T> option) when wire.CanInitialize => option.Map(static value => Garden.TreeFromList([value])),
                (Access.Twig, Twig<T> twig) => Some(Garden.TreeFromTwigs<T>([twig])),
                (Access.Twig, IEnumerable<T> items) => Some(Garden.TreeFromList(items)),
                (Access.Twig, IEnumerable<Option<T>> items) => Some(Garden.TreeFromPears(items.Select(static item => item.Map(Pear<T>.Create).ValueUnsafe()))),
                (Access.Tree, IEnumerable<Seq<T>> branches) => Some(Garden.TreeFromTwigs(branches.Select(static branch => Garden.TwigFromList(branch)))),
                _ => None,
            }),
            Hint = Range.Bind(range => Port.Bounds(range.Low, range.High, fallback)),
            MemberPaths = Path.IsEmpty ? [] : [Path],
        };
    }

    internal Seq<Port> Grouped(Seq<Port> ports)
        => Title.Filter(_ => !Path.IsEmpty).Map(category => ports.Map(port => port.Placement is Placement.Wired
            ? port with { Placement = new Placement.Optional(category) { Hidden = false } }
            : port).Strict()).IfNone(ports);

    internal static Seq<Port> Placed(Seq<Port> ports, Placement.Optional placement)
        => ports.Map(port => port with { Placement = placement, Requirement = Requirement.MayBeMissing }).Strict();

    internal static Option<Type> Argument(Type type, Type definition)
        => type.IsConstructedGenericType && type.GetGenericTypeDefinition() == definition ? Some(type.GenericTypeArguments[0]) : None;

    internal static Option<StateShape> Element(Type type)
        => type.IsConstructedGenericType && type.GetGenericTypeDefinition() is var kind
            && (kind == typeof(Pear<>) || kind == typeof(Twig<>) || kind == typeof(Tree<>) || kind == typeof(Option<>) || kind == typeof(Tagged<,>))
            ? Some(StateShape.Of(type.GenericTypeArguments[0])) : None;

    internal static Access AccessOf<T>(Type container) where T : notnull
        => container == typeof(Tree<T>) ? Access.Tree : container == typeof(Twig<T>) ? Access.Twig : Access.Item;

    internal static Option<Wire> Wired<T>(Side side) where T : notnull
        => TypeDefinition.Declared<T>().IsSome || Wire.IsStandard(typeof(T)) ? Some<Wire>(new Wire<T>()) : HostValues.For(side, typeof(T));

    internal Wire<T> Selected<T>() where T : notnull {
        Seq<Preset<T>> presets = DerivedDefaults<T>.Presets;
        Seq<T> choices = presets.Map(static preset => preset.Value).Strict();
        return new Wire<int> { Presets = presets.Map(static (preset, index) => new Preset<int>(preset.Name, preset.Info, index)).Strict() }.Map(
            index => Conversions.Within(index, choices.Count).Map(_ => choices[index]),
            value => Conversions.Present(choices.IndexOf(value)).ToFin(Fault.Of(RhinoReason.Missing, (Named(typeof(T)), value)))) with { Presets = presets };
    }
}

internal sealed class Alternatives(StateShape.Cases cases) {
    private readonly Seq<string> _names = cases.Source is IUnionTypeShape union
        ? toSeq(union.UnionCases).Map(static held => held.Name).Strict()
        : cases.Variants.Map(static variant => variant.Shape.Type.Name).Strict() is var names && names.ToImmutableHashSet(StringComparer.Ordinal).Count == names.Count
            ? names : cases.Variants.Map(static variant => variant.Shape.Type.FullName ?? variant.Shape.Type.Name).Strict();
    private readonly HashMap<int, object> _instances = toHashMap(cases.Instances.Choose(instance => cases.Unmarshal(instance).Map(row => (row.Index, instance))));

    internal Wire<int> Chooser => new() { Presets = cases.Variants.Map((variant, index) => new Preset<int>(_names[index], variant.Name, index)).Strict() };

    internal Slot Under(Slot slot, int index) => slot.Under(cases.Type, _names[index]);

    internal Option<object> Instance(int index)
        => cases.Variants[index].Shape is StateShape.Record { Members.IsEmpty: true } or StateShape.Value ? _instances.Find(index) : None;
}
