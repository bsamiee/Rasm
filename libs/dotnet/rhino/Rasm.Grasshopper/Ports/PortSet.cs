using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using static Grasshopper2.Prose;
using Grasshopper2.Types;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.UI;
using GrasshopperIO;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.UI.Editing.Properties;
using Rhino;
using SuperLinq;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Inlet(Seq<Port> Ports, Func<Solving, Fin<object?>> Read) {
    public Seq<Guid> Pins { get; init; }
    public Seq<Error> Errors { get; init; }

    internal static Inlet Failed(Error error) => new([], _ => error) { Errors = [error] };
}

internal sealed record Outlet(Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write) {
    public Seq<Error> Errors { get; init; }

    internal static Outlet Failed(Error error) => new([], (_, _) => error) { Errors = [error] };
}

internal sealed record Slot(Option<Name> Key, Option<string> Title, Option<object> Fallback, Option<string> Help) {
    internal static Slot Unnamed { get; } = new(None, None, None, None);

    internal static Slot Of(ParameterInfo parameter)
        => new(
            Optional(parameter.Name).Map(static name => new Name(name)),
            Optional(parameter.Name).Map(static name => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(StateShape.Worded(name))),
            parameter.HasDefaultValue ? Optional(parameter.DefaultValue) : None,
            Optional(parameter.GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()).Map(static held => held.Description));

    internal Seq<(Type Owner, string Member)> Path { get; private init; }

    private Seq<Type> Open { get; init; }

    internal Option<string> Group => Title.Filter(_ => !Path.IsEmpty);

    internal string Category(Type type) => Title.IfNone(() => StateShape.Worded(type.Name));

    internal Slot Within(Type type) => this with { Open = Open.Add(type) };

    internal bool Holds(Type type) => Open.Exists(held => held == type);

    internal Fault<RhinoReason> Repeated(Type type) => Fault.Of(RhinoReason.Repeated, (Named(type), type));

    internal Slot Under(StateMember member)
        => this with { Key = Some(Joined(member.Key.Identifier)), Title = Some(member.Name), Fallback = member.Fallback, Help = member.Help, Path = Path.Add((member.Owner, member.Key.Identifier)) };

    internal Slot Under(Type owner, string identifier)
        => this with { Key = Some(Joined(identifier)), Title = Some(StateShape.Worded(identifier)), Fallback = None, Help = None, Path = Path.Add((owner, identifier)) };

    internal Slot Element(Option<string> name) => this with { Key = name.Map(static held => new Name(held)), Title = name.Map(StateShape.Worded), Fallback = None, Help = None };

    internal Name Named(Type type) => Key.IfNone(() => new Name(type.Name));

    private Name Joined(string identifier) => Key.Map(owner => PortSet.Joined(owner, identifier)).IfNone(() => new Name(identifier));
}

public sealed record PortSet {
    private const char Joint = '_';
    private static readonly Seq<Guid> s_tolerances = [AbsoluteTolerancePin.Id, RelativeTolerancePin.Id, AngularTolerancePin.Id];
    private static readonly HashMap<Type, Inlet> s_contexts = toHashMap(Seq<(Type, Inlet)>(
        (typeof(Solving), new([], static at => at)),
        (typeof(Conditions), new([], static at => at.Conditions.Map(static object? (held) => held)) { Pins = s_tolerances }),
        (typeof(Tolerances), new([], static at => at.Tolerance.Map(static object? (held) => held)) { Pins = s_tolerances }),
        (typeof(LengthUnit), new([], static at => at.Length) { Pins = [UnitSystemPin.Id] }),
        (typeof(Language), new([], static at => at.Language) { Pins = [LinguisticCulturePin.Id] }),
        (typeof(CultureInfo), new([], static at => at.Language.Info()) { Pins = [LinguisticCulturePin.Id] }),
        (typeof(CancellationToken), new([], static at => at.Token)),
        (typeof(IProgress<double>), new([], static at => Fin.Succ<object?>(at.Progress))),
        (typeof(Option<IProgress<double>>), new([], static at => Some(at.Progress)))));

    public Seq<Port> Inputs { get; private init; }
    public Seq<Port> Outputs { get; private init; }
    public Seq<Error> Unresolved { get; private init; }

    internal Option<Type> Whole { get; private init; }

    internal Seq<Guid> Pins => (Contexts + Inputs.Bind(static port => port.Pins)).Distinct();

    private Seq<Guid> Contexts { get; init; }
    private Seq<Func<Solving, Fin<object?>>> Arguments { get; init; }
    private Func<Solving, object?, Fin<Unit>> Result { get; init; } = static (_, _) => unit;

    // --- [CHANGES]

    public PortSet With<TOwner, TMember>(Expression<Func<TOwner, TMember>> member, Func<Port<TMember>, Port<TMember>> change) where TMember : notnull {
        Seq<string> chain = Chain(member.Body);
        Func<Port, Option<Port<TMember>>> hit = port => Optional(port as Port<TMember>).Filter(typed => typed.Reaches(typeof(TOwner), chain));
        return (Inputs + Outputs).Exists(port => hit(port).IsSome) switch {
            true => this with {
                Inputs = Inputs.Map(port => hit(port).Map<Port>(change).IfNone(port)).Strict(),
                Outputs = Outputs.Map(port => hit(port).Map<Port>(change).IfNone(port)).Strict(),
            },
            false => this with { Unresolved = Unresolved.Add(Fault.Of(RhinoReason.Missing, (typeof(TOwner), member.ToString()))) },
        };
    }

    internal static Seq<string> Chain(Expression body)
        => body switch {
            MemberExpression { Expression: { } owner, Member.Name: var name } => Chain(owner).Add(name),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Chain(operand),
            _ => [],
        };

    internal static Name Joined(Name owner, string member) => new(string.Concat(owner.ToString(), Joint.ToString(), member));

    // --- [SOLVES]

    internal Fin<object?[]> Read(Solving at) => Arguments.Traverse(argument => argument(at)).As().Map(static values => values.ToArray());

    internal Fin<Unit> Write(Solving at, object? result) => Result(at, result);

    // --- [DERIVATION]

    internal static PortSet Of(Delegate function) {
        Seq<ParameterInfo> parameters = toSeq(function.Method.GetParameters());
        Seq<Inlet> inlets = parameters.Map(Supplied).Strict();
        Outlet outlet = Returned(function.Method.ReturnParameter);
        Seq<Port> inputs = Coded(inlets.Bind(static inlet => inlet.Ports));
        Seq<Port> outputs = Coded(outlet.Ports);
        return new PortSet {
            Inputs = inputs,
            Outputs = outputs,
            Unresolved = (inlets.Bind(static inlet => inlet.Errors) + outlet.Errors + (inputs + outputs).Bind(Labelled)).Strict(),
            Contexts = inlets.Bind(static inlet => inlet.Pins).Strict(),
            Whole = parameters.Choose(static parameter => Argument(parameter.ParameterType, typeof(Seq<>)).Bind(static element => Argument(element, typeof(Iteration<>)))).Head,
            Arguments = inlets.Map(static inlet => inlet.Read).Strict(),
            Result = outlet.Write,
        };
    }

    private static Seq<Port> Coded(Seq<Port> ports)
        => ports.Map(port => port with {
            Code = toSeq(Enumerable.Range(1, port.Nomen.Name.Length))
                .Map(length => port.Nomen.Name[..length])
                .Find(prefix => !ports.Exists(other => !ReferenceEquals(other, port) && other.Nomen.Name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)))
                .IfNone(port.Nomen.Name),
        }).Strict();

    private static Option<Type> Argument(Type type, Type definition)
        => Conversions.Present(type.IsConstructedGenericType && type.GetGenericTypeDefinition() == definition, type).Map(static held => held.GenericTypeArguments[0]);

    private static bool Carrier(Type type)
        => type.IsConstructedGenericType && type.GetGenericTypeDefinition() is var definition
            && (definition == typeof(Pear<>) || definition == typeof(Twig<>) || definition == typeof(Tree<>) || definition == typeof(Tagged<,>));

    private static Port<T> Leaf<T>(Slot slot, Access access, Requirement requirement, Wire wire) where T : notnull
        => new() {
            Key = slot.Named(typeof(T)),
            Nomen = new Nomen(
                slot.Title.IfNone(() => Naming.Format<T>(access is Access.Item ? GrammarNumber.Singular : GrammarNumber.Plural, GrammarArticle.None, GrammarCasing.Upper)),
                slot.Help.IfNone(() => Naming.Format<T>(GrammarNumber.Singular, GrammarArticle.None, GrammarCasing.Upper))),
            Code = slot.Named(typeof(T)).ToString(),
            Access = access,
            Requirement = slot.Fallback.IsSome ? Requirement.MayBeMissing : requirement,
            Wire = wire,
            Default = slot.Fallback.Bind(static held => held is T value ? Some(value) : None),
            Path = slot.Path,
        };

    private static Option<Wire> Wired<T>(bool input) where T : notnull
        => TypeDefinition.Declared(typeof(T)).Map(static _ => (Wire)new Wire<T>())
            || Conversions.Present(typeof(T) == typeof(object)
                    || TypeAssistantServer.FindByType(typeof(T)) is not null
                    || ObjectProxies.StandardParameterIoId(typeof(T)) != ObjectProxies.StandardParameterIoId(typeof(object)), unit)
                .Map(static _ => (Wire)new Wire<T>())
            || (input ? HostValues.Read(typeof(T)) : HostValues.Written(typeof(T)));

    private static Wire<int> Choices(Seq<string> names) => new() { Presets = names.Map(static (name, index) => new Preset<int>(name, index)).Strict() };

    private static Seq<Port> Placed(Seq<Port> ports, Placement.Optional placement)
        => ports.Map(port => port with { Placement = placement, Requirement = Requirement.MayBeMissing }).Strict();

    private static Seq<Port> Grouped(Slot slot, Seq<Port> ports)
        => slot.Group
            .Map(category => ports.Map(port => port.Placement switch {
                Placement.Wired => port with { Placement = new Placement.Optional(category) { Hidden = false } },
                Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport => port,
            }).Strict())
            .IfNone(ports);

    private static bool Clashing(Seq<Inlet> inlets)
        => inlets.Bind(static inlet => inlet.Ports).GroupBy(static port => port.Key).Any(static group => group.Select(static port => (port.Wire.Item, port.Access)).Distinct().Skip(1).Any());

    private static Seq<Error> Labelled(Port port) => Name.IsAllowedLabel(port.Key.ToString(), out string reason) ? [] : [Fault.Of(RhinoReason.Invalid, (port.Key, reason))];

    private static Fault<RhinoReason> Missing(Slot slot, Type type) => Fault.Of(RhinoReason.Missing, (slot.Named(type), type));

    // --- [INPUTS]

    private static Inlet Supplied(ParameterInfo parameter)
        => s_contexts.Find(parameter.ParameterType).IfNone(() => parameter.ParameterType switch {
            var type when type == typeof(Indexing) => Indexed(Slot.Of(parameter)),
            { IsConstructedGenericType: true } type when type.GetGenericTypeDefinition() == typeof(Pinned<,>)
                => Conversions.Required(typeof(PortSet).GetMethod(nameof(Pinning), BindingFlags.NonPublic | BindingFlags.Static), subject: type)
                    .Bind(method => Try.lift(() => method.MakeGenericMethod(type.GenericTypeArguments).Invoke(obj: null, BindingFlags.DoNotWrapExceptions, binder: null, parameters: null, culture: null)).Run())
                    .Bind(made => Conversions.Cast<Inlet>(made, type))
                    .IfFail(Inlet.Failed),
            var type => Argument(type, typeof(Seq<>)).Bind(static element => Argument(element, typeof(Iteration<>))).Match(
                Some: whole => StateShape.Of(whole).Read(new Opening.Whole(Slot.Of(parameter))),
                None: () => Argument(type, typeof(Once<>)).Match(
                    Some: once => StateShape.Of(once).Read(new Opening.Kept(Slot.Of(parameter))),
                    None: () => StateShape.Of(type).Read(new Opening.Plain(Slot.Of(parameter))))),
        });

    private static Inlet Pinning<TPin, T>() where TPin : Pin<T>, new() where T : notnull {
        Guid pin = new TPin().PinTypeId;
        return new([], at => new Pinned<TPin, T>(at.Pinned<T>(pin))) { Pins = [pin] };
    }

    private static Inlet Indexed(Slot slot) {
        Port<int> port = Leaf<int>(slot, Access.Twig, Requirement.MustExist, new Wire<int> { Source = Some<Func<Port, AbstractParameter>>(static held => new IntegerParameter(held.Nomen, held.Access) { IsIndex = true }) });
        return new([port], at => at.Located(port, Side.Input).Bind(index => port.Wire.Read(at, index, port)
            .Bind(held => Conversions.Cast<Twig<int>>(held, port.Key))
            .Map(object? (twig) => new Indexing(toSeq(twig.NonNullItems), at.Access.GetIndexing(index)))));
    }

    private static Inlet Kept<T>(Slot slot) where T : notnull {
        Inlet inlet = Shaped<T>(slot);
        string stored = string.Concat(nameof(Once<>), Joint.ToString(), slot.Named(typeof(T)).ToString());
        return inlet with {
            Read = at => at.Access.CustomData.Get(stored, out Once<T>? held) && held is not null
                ? held
                : inlet.Read(at).Bind(value => Conversions.Cast<T>(value, typeof(T))).Map(value => at.Kept(stored, new Once<T>(value))),
            Errors = inlet.Errors + inlet.Ports.Filter(static port => port.Access is not Access.Tree).Map(static port => (Error)Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access))),
        };
    }

    private static Inlet Iterations<T>(Slot slot) where T : notnull {
        Inlet inlet = Shaped<T>(slot);
        return inlet with {
            Read = at => at.Iterations
                .Traverse(peer => inlet.Read(peer).Bind(value => Conversions.Cast<T>(value, typeof(T))).Map(value => new Iteration<T>(value, peer)))
                .As()
                .Map(static object? (rows) => rows),
        };
    }

    private static Inlet Shaped<T>(Slot slot) where T : notnull
        => (Wired<T>(input: true), typeof(T), StateShape.Of<T>()) switch {
            ( { IsSome: true } wire, _, _) => Single<T>(slot, (Wire)wire, Access.Item, Requirement.MustExist,
                static held => Conversions.Cast<Pear<T>>(held, typeof(T)).Map(static object? (pear) => pear.Item)),
            _ when slot.Holds(typeof(T)) => Inlet.Failed(slot.Repeated(typeof(T))),
            (_, var type, _) when Carrier(type) => StateShape.Of(type.GenericTypeArguments[0]).Read(new Opening.Carried(slot, type)),
            (_, _, StateShape.Maybe { Inner: var inner }) => inner.Read(new Opening.Carried(slot, typeof(T))),
            (_, _, StateShape.Sequence { Element: var element }) => element.Read(new Opening.Listed(slot, typeof(T))),
            (_, _, StateShape.Dictionary { Element: var element }) => element.Read(new Opening.Listed(slot, typeof(T))),
            (_, _, StateShape.Record record) => Recorded<T>(slot.Within(typeof(T)), record.Stored),
            (_, _, StateShape.Choice { Items: var items }) => Chosen<T>(slot, items),
            (_, _, StateShape.Cases { HasPayloads: true } cases) => Unioned<T>(slot.Within(typeof(T)), cases),
            (_, _, StateShape.Cases cases) => Cased<T>(slot.Within(typeof(T)), cases),
            (_, var type, StateShape.Value) when Argument(type, typeof(Func<>)) is { IsSome: true } options => StateShape.Of((Type)options).Read(new Opening.Optioned(slot)),
            (_, _, StateShape.Value) => Inlet.Failed(Missing(slot, typeof(T))),
        };

    private static Inlet Carried<T>(Slot slot, Type carrier) where T : notnull
        => (Wired<T>(input: true), carrier.IsConstructedGenericType ? carrier.GetGenericTypeDefinition() : carrier) switch {
            ( { IsSome: false }, _) => Inlet.Failed(Missing(slot, typeof(T))),
            ( { IsSome: true } wire, var kind) when kind == typeof(Pear<>) => Single<T>(slot, (Wire)wire, Access.Item, Requirement.MustExist, static Fin<object?> (held) => held),
            ( { IsSome: true } wire, var kind) when kind == typeof(Option<>) => Single<T>(slot, (Wire)wire, Access.Item, Requirement.MayBeMissing,
                static Fin<object?> (held) => Optional(held as Pear<T>).Map(static pear => pear.Item)),
            ( { IsSome: true } wire, var kind) when kind == typeof(Tagged<,>) => Single<T>(slot, (Wire)wire, Access.Item, Requirement.MustExist,
                held => Conversions.Cast<Pear<T>>(held, typeof(T)).Bind(pear => StateShape.Of(carrier.GenericTypeArguments[1]).Read(new Tagging<T>(pear)))),
            ( { IsSome: true } wire, var kind) when kind == typeof(Tree<>) => Single<T>(slot, (Wire)wire, Access.Tree, Requirement.MayBeMissing, static Fin<object?> (held) => held),
            ( { IsSome: true } wire, var kind) when kind == typeof(Twig<>) => Single<T>(slot, (Wire)wire, Access.Twig, Requirement.MayBeMissing, static Fin<object?> (held) => held),
            ( { IsSome: true } wire, _) when carrier == typeof(Seq<T>) => Single<T>(slot, (Wire)wire, Access.Twig, Requirement.MayBeMissing,
                static held => Conversions.Cast<Twig<T>>(held, typeof(T)).Map(static object? (twig) => toSeq(twig.NonNullItems).Strict())),
            ( { IsSome: true }, _) => Inlet.Failed(Missing(slot, carrier)),
        };

    private static Inlet Listed<T>(Slot slot, Type carrier) where T : notnull
        => (Argument(carrier, typeof(Map<,>)), Wired<T>(input: true), StateShape.Of<T>()) switch {
            ( { IsSome: true } key, _, _) => StateShape.Of((Type)key).Read(new Keys<T>(slot)),
            (_, { IsSome: true }, _) => Carried<T>(slot, carrier),
            (_, _, StateShape.Sequence { Element: var inner }) => inner.Read(new Opening.Nested(slot, carrier)),
            (_, _, StateShape.Record record) when carrier == typeof(Seq<T>) => Rows<T>(slot, record.Stored),
            (_, _, StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Dictionary or StateShape.Maybe) => Carried<T>(slot, carrier),
        };

    private static Inlet Nested<T>(Slot slot, Type carrier) where T : notnull
        => (carrier == typeof(Seq<Seq<T>>), Wired<T>(input: true)) switch {
            (true, { IsSome: true } wire) => Single<T>(slot, (Wire)wire, Access.Tree, Requirement.MayBeMissing, static held => Conversions.Cast<Tree<T>>(held, typeof(T))
                .Map(static object? (tree) => toSeq(tree.AllTwigs).Map(static twig => toSeq(twig.NonNullItems).Strict()).Strict())),
            _ => Inlet.Failed(Missing(slot, carrier)),
        };

    private static Inlet Column<T>(Slot slot) where T : notnull
        => (Wired<T>(input: true), StateShape.Of<T>()) switch {
            ( { IsSome: true } wire, _) => Single<T>(slot, (Wire)wire, Access.Twig, Requirement.MayBeMissing, static held => Conversions.Cast<Twig<T>>(held, typeof(T))
                .Map(static object? (twig) => toSeq(twig.Pears).Map(static object? (pear) => pear is null ? null : pear.Item).Strict())),
            (_, StateShape.Sequence { Element: var inner }) => inner.Read(new Opening.Branched(slot, typeof(T))),
            (_, StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Dictionary or StateShape.Maybe) => Inlet.Failed(Missing(slot, typeof(T))),
        };

    private static Inlet Branched<T>(Slot slot, Type carrier) where T : notnull
        => (carrier == typeof(Seq<T>), Wired<T>(input: true)) switch {
            (true, { IsSome: true } wire) => Single<T>(slot, (Wire)wire, Access.Tree, Requirement.MayBeMissing, static held => Conversions.Cast<Tree<T>>(held, typeof(T))
                .Map(static object? (tree) => toSeq(tree.AllTwigs).Map(static object? (twig) => toSeq(twig.NonNullItems).Strict()).Strict())),
            _ => Inlet.Failed(Missing(slot, carrier)),
        };

    private static Inlet Rows<T>(Slot slot, Seq<StateMember> members) where T : notnull
        => Zipped<T>(
            slot,
            members.Map(member => member.Shape.Read(new Opening.Column(slot.Under(member)))).Strict(),
            cells => StateShape.Of<T>().Built<T>(member => members.Zip(cells).Find(row => row.First == member).Bind(static row => Optional(row.Second))),
            static rows => rows);

    private static Inlet Mapped<TKey, TValue>(Slot slot) where TKey : notnull where TValue : notnull
        => Zipped<(TKey Key, TValue Value)>(
            slot,
            [Column<TKey>(slot.Under(typeof(KeyValuePair<TKey, TValue>), nameof(KeyValuePair<,>.Key))), Column<TValue>(slot.Under(typeof(KeyValuePair<TKey, TValue>), nameof(KeyValuePair<,>.Value)))],
            static cells => (Conversions.Cast<TKey>(cells[0], typeof(TKey)), Conversions.Cast<TValue>(cells[1], typeof(TValue))).Apply(static (key, value) => (key, value)).As(),
            static rows => toMap(rows));

    private static Inlet Zipped<TRow>(Slot slot, Seq<Inlet> columns, Func<Seq<object?>, Fin<TRow>> row, Func<Seq<TRow>, object> whole)
        => new(columns.Bind(static column => column.Ports).Strict(), at => columns
                .Traverse(column => column.Read(at).Bind(held => Conversions.Cast<Seq<object?>>(held, slot.Named(typeof(TRow)))))
                .As()
                .Bind(read => Fault.Unless(read.Map(static cells => cells.Count).Distinct().Count <= 1, RhinoReason.Mismatched, (slot.Named(typeof(TRow)), read.Map(static cells => cells.Count)))
                    .Map(_ => toSeq(read.Map(static IEnumerable<object?> (cells) => cells).Transpose()).Map(static cells => toSeq(cells)).Strict()))
                .Bind(rows => rows.Traverse(row).As())
                .Map(object? (rows) => whole(rows))) {
            Errors = columns.Bind(static column => column.Errors).Strict(),
        };

    private static Inlet Recorded<T>(Slot slot, Seq<StateMember> members) where T : notnull {
        Seq<(StateMember Member, Inlet Inlet)> parts = members.Map(member => (member, member.Shape.Read(new Opening.Plain(slot.Under(member))))).Strict();
        string name = slot.Named(typeof(T)).ToString();
        return new(Grouped(slot, parts.Bind(static part => part.Inlet.Ports)), at => parts
                .Traverse(part => part.Inlet.Read(at).Map(value => (part.Member, Value: value)))
                .As()
                .Bind(values => StateShape.Of<T>().Built<T>(member => values.Find(row => row.Member == member).Bind(static row => Optional(row.Value))))
                .Map(object? (made) => Ranges<T>.Rules.Fold(made, (held, rule) => rule.Applied(at.Access, held, name)))) {
            Errors = parts.Bind(static part => part.Inlet.Errors).Strict(),
        };
    }

    private static Wire<T> Selected<T>(Name key, Seq<(string Name, string Identifier, object Item)> items) where T : notnull
        => Choices(items.Map(static row => row.Name)).Map(
            (_, index) => items.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, (key, index))).Bind(item => Conversions.Cast<T>(item.Item, key)),
            (_, value) => items.Map(static row => row.Item).IndexOf(value));

    private static Inlet Chosen<T>(Slot slot, Seq<(string Name, string Identifier, object Item)> items) where T : notnull
        => Single<T>(slot, Selected<T>(slot.Named(typeof(T)), items), Access.Item, Requirement.MustExist,
            static held => Conversions.Cast<Pear<T>>(held, typeof(T)).Map(static object? (pear) => pear.Item));

    private static Inlet Cased<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Func<int, Slot> own = index => slot.Under(typeof(T), cases.Variants[index].Shape.Type.Name);
        Seq<Inlet> shared = cases.Variants.Map((variant, index) => Variant(variant.Shape switch {
            StateShape.Record => slot,
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Dictionary or StateShape.Maybe => own(index),
        }, cases, index)).Strict();
        Seq<Inlet> variants = Clashing(shared) switch {
            true => cases.Variants.Map((_, index) => Variant(own(index), cases, index)).Strict(),
            false => shared,
        };
        Option<int> fallback = slot.Fallback.Bind(cases.Unmarshal).Map(static row => row.Index);
        Seq<Name> shown = variants.At(fallback.IfNone(0)).Map(static inlet => inlet.Ports.Map(static port => port.Key)).IfNone([]);
        Inlet chooser = Single<int>(
            slot with { Key = Some(key), Fallback = fallback.Map(static object (index) => index) },
            Choices(cases.Variants.Map(static variant => variant.Name)),
            Access.Item,
            Requirement.MustExist,
            static held => Conversions.Cast<Pear<int>>(held, typeof(int)).Map(static object? (pear) => pear.Item));
        Seq<Port> ports = toSeq(variants
                .Map((inlet, index) => inlet.Ports.Map(port => port with { Cases = port.Cases.Add((key, index)) }))
                .Bind(static held => held)
                .GroupBy(static port => port.Key)
                .Select(group => group.First() with {
                    Cases = toSeq(group.SelectMany(static port => port.Cases)).Distinct(),
                    Placement = new Placement.Optional(slot.Category(typeof(T))) {
                        Hidden = group.First().Placement is Placement.Optional { Hidden: true } || !shown.Exists(held => held == group.Key),
                    },
                    Requirement = Requirement.MayBeMissing,
                }))
            .Strict();
        return new(chooser.Ports + ports, at => chooser.Read(at)
                .Bind(held => Conversions.Cast<int>(held, key))
                .Bind(index => variants.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, (key, index)))
                    .Bind(variant => variant.Read(at))
                    .Bind(payload => Optional(payload).Bind(held => cases.Marshal(index, held)).ToFin(Fault.Of(RhinoReason.Mismatched, (key, index))))
                    .Map(static object? (made) => made))) {
            Errors = variants.Bind(static variant => variant.Errors).Strict(),
        };
    }

    private static Inlet Variant(Slot slot, StateShape.Cases cases, int index)
        => (cases.Variants[index].Shape, cases.Instances.Find(instance => cases.Unmarshal(instance).Exists(row => row.Index == index))) switch {
            (StateShape.Record { Members.IsEmpty: true } or StateShape.Value, { IsSome: true } instance)
                => new Inlet([], _ => instance.ToFin(Fault.Of(RhinoReason.Missing, cases.Variants[index].Shape.Type)).Map(static object? (held) => held)),
            (StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Dictionary or StateShape.Maybe, _)
                => cases.Variants[index].Shape.Read(new Opening.Plain(slot)),
        };

    private static Inlet Unioned<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Seq<Inlet> payloads = cases.Variants.Map(variant => variant.Shape.Read(new Opening.Payload(slot.Under(typeof(T), variant.Shape.Type.Name)))).Strict();
        return new(Placed(payloads.Bind(static payload => payload.Ports), new Placement.Optional(slot.Category(typeof(T))) { Hidden = false }), at => payloads
                .Traverse(payload => payload.Read(at))
                .As()
                .Bind(Fin<object?> (values) => values.Choose((index, value) => Optional(value).Map(held => (Index: index, Payload: held))) switch {
                    { Count: 1 } single => cases.Marshal(single[0].Index, single[0].Payload).ToFin(Fault.Of(RhinoReason.Mismatched, (key, single[0].Payload.GetType()))).Map(static object? (made) => made),
                    { IsEmpty: true } => slot.Fallback.ToFin(Fault.Of(RhinoReason.Missing, key)).Map(static object? (held) => held),
                    var many => Fault.Of(RhinoReason.Repeated, (key, many.Map(static row => row.Index))),
                })) {
            Errors = payloads.Bind(static payload => payload.Errors).Strict(),
        };
    }

    private static Inlet Payload<T>(Slot slot) where T : notnull
        => Wired<T>(input: true).Match(
            Some: wire => Single<T>(slot, wire, Access.Item, Requirement.MayBeMissing,
                static held => Fin.Succ(Optional(held as Pear<T>).Match(Some: static object? (pear) => pear.Item, None: static () => null))),
            None: () => Inlet.Failed(Missing(slot, typeof(T))));

    private static Inlet Optioned<T>(Slot slot) where T : notnull {
        Option<T> sample = Optional(typeof(T).GetConstructor(Type.EmptyTypes)).Filter(_ => !slot.Holds(typeof(T))).Map(static _ => Activator.CreateInstance<T>());
        Seq<(PropertyInfo Property, Inlet Inlet)> settable = sample.ToSeq().Bind(made => toSeq(typeof(T).GetProperties(BindingFlags.Public | BindingFlags.Instance))
                .Filter(static property => property is { CanRead: true, SetMethod.IsPublic: true } && property.GetIndexParameters().Length is 0)
                .Map(property => (property, StateShape.Of(property.PropertyType).Read(new Opening.Plain(slot.Within(typeof(T)).Under(typeof(T), property.Name) with { Fallback = Optional(property.GetValue(made)) }))))
                .Filter(static row => row.Item2.Errors.IsEmpty))
            .Strict();
        return sample.Match(
            Some: _ => new Inlet(Placed(settable.Bind(static row => row.Inlet.Ports), new Placement.Optional(slot.Category(typeof(T)))), at => settable
                    .Traverse(row => row.Inlet.Read(at).Map(value => (row.Property, Value: value)))
                    .As()
                    .Map(static object? (rows) => new Func<T>(() => Assigned(Activator.CreateInstance<T>(), rows)))),
            None: () => Inlet.Failed(Missing(slot, typeof(T))));
    }

    private static T Assigned<T>(T made, Seq<(PropertyInfo Property, object? Value)> rows) where T : notnull {
        _ = rows.Iter(row => row.Property.SetValue(made, row.Value));
        return made;
    }

    private static Inlet Single<T>(Slot slot, Wire wire, Access access, Requirement requirement, Func<object?, Fin<object?>> shaped) where T : notnull {
        Port<T> port = Leaf<T>(slot, access, requirement, wire);
        return new([port], at => Fetched(at, at.Ports.Inputs.Find(held => string.Equals(held.Key.ToString(), port.Key.ToString(), StringComparison.Ordinal)).IfNone(port), slot.Fallback, shaped));
    }

    private static Fin<object?> Fetched(Solving at, Port port, Option<object> fallback, Func<object?, Fin<object?>> shaped)
        => port.Placed(at).Match(
            Some: placed => placed.Map(held => port.Checked(at.Access, held)).Bind(shaped),
            None: () => at.Located(port, Side.Input).Bind(index => (port.Requirement, port.Access) switch {
                (Requirement.MayBeMissing, Access.Item) when !(at.Access.GetIPear(index, out IPear? held) && held is not null)
                    => fallback.Match(Some: static held => Fin.Succ<object?>(held), None: () => shaped(null)),
                _ => port.Wire.Read(at, index, port).Map(held => port.Checked(at.Access, held)).Bind(held => port.Viewed(at, held)).Bind(shaped),
            }));

    // --- [OUTPUTS]

    private static Outlet Returned(ParameterInfo result)
        => result.ParameterType == typeof(void)
            ? new([], static (_, _) => unit)
            : StateShape.Of(result.ParameterType).Read(new Emitting.Result(Slot.Unnamed, Optional(result.GetCustomAttribute<TupleElementNamesAttribute>())));

    private static Outlet Resulted<T>(Slot slot, Option<TupleElementNamesAttribute> names) where T : notnull
        => typeof(T) switch {
            var type when type == typeof(Unit) => new([], static (_, _) => unit),
            { IsConstructedGenericType: true } type when type.GetGenericTypeDefinition() is var definition
                && (definition == typeof(IO<>) || definition == typeof(Fin<>) || definition == typeof(Reported<>))
                => StateShape.Of(type.GenericTypeArguments[0]).Read(new Emitting.Noticed(slot, names)),
            { IsValueType: true, IsConstructedGenericType: true } type when type.IsAssignableTo(typeof(ITuple)) => Tupled(slot, type, names.Map(static held => toSeq(held.TransformNames)).IfNone([])),
            _ => Emitted<T>(slot),
        };

    private static Outlet Noticed<T>(Slot slot, Option<TupleElementNamesAttribute> names) where T : notnull {
        Outlet inner = Resulted<T>(slot, names);
        return inner with {
            Write = (at, value) => value switch {
                Reported<T> { Value: var held, Notices: var notices } => at.Notify(notices).RunSafe().Bind(_ => inner.Write(at, held)),
                _ => inner.Write(at, value),
            },
        };
    }

    private static Outlet Tupled(Slot slot, Type type, Seq<string?> names) {
        Seq<(int Index, Outlet Outlet)> parts = toSeq(type.GenericTypeArguments)
            .Map((element, index) => (index, StateShape.Of(element).Read(new Emitting.Result(slot.Element(names.At(index).Bind(Optional)), None))))
            .Strict();
        return new(parts.Bind(static part => part.Outlet.Ports).Strict(), (at, value) => Conversions.Cast<ITuple>(value, type)
                .Bind(tuple => parts.Traverse(part => part.Outlet.Write(at, tuple[part.Index])).As())
                .Map(static _ => unit)) {
            Errors = parts.Bind(static part => part.Outlet.Errors).Strict(),
        };
    }

    private static Outlet Emitted<T>(Slot slot) where T : notnull
        => (Wired<T>(input: false), typeof(T), StateShape.Of<T>()) switch {
            ( { IsSome: true } wire, _, _) => Out<T>(slot, (Wire)wire, Access.Item, static Fin<object?> (held) => held),
            _ when slot.Holds(typeof(T)) => Outlet.Failed(slot.Repeated(typeof(T))),
            (_, var type, var shape) when type.IsAssignableTo(typeof(Shapes)) => Shaping<T>(slot, shape switch {
                StateShape.Record { Members: var members } => members,
                StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Dictionary or StateShape.Maybe => [],
            }),
            (_, var type, _) when Carrier(type) => StateShape.Of(type.GenericTypeArguments[0]).Read(new Emitting.Carried(slot, type)),
            (_, _, StateShape.Maybe { Inner: var inner }) => inner.Read(new Emitting.Carried(slot, typeof(T))),
            (_, _, StateShape.Sequence { Element: var element }) => element.Read(new Emitting.Listed(slot, typeof(T))),
            (_, _, StateShape.Dictionary { Element: var element }) => element.Read(new Emitting.Listed(slot, typeof(T))),
            (_, _, StateShape.Record { Members: var members }) => Membered(slot.Within(typeof(T)), members),
            (_, _, StateShape.Choice { Items: var items }) => Out<T>(slot, Selected<T>(slot.Named(typeof(T)), items), Access.Item, static Fin<object?> (held) => held),
            (_, _, StateShape.Cases { HasPayloads: true } cases) => UnionedOut<T>(slot.Within(typeof(T)), cases),
            (_, _, StateShape.Cases cases) => CasedOut<T>(slot.Within(typeof(T)), cases),
            (_, _, StateShape.Value) => Outlet.Failed(Missing(slot, typeof(T))),
        };

    private static Outlet EmittedCarried<T>(Slot slot, Type carrier) where T : notnull
        => Wired<T>(input: false).Map(wire => (carrier.IsConstructedGenericType ? carrier.GetGenericTypeDefinition() : carrier) switch {
            var kind when kind == typeof(Pear<>) => Out<T>(slot, wire, Access.Item, static Fin<object?> (held) => held),
            var kind when kind == typeof(Option<>) => Out<T>(slot, wire, Access.Item,
                static held => Conversions.Cast<Option<T>>(held, typeof(T)).Map(static option => option.Match(Some: static object? (value) => value, None: static () => null))),
            var kind when kind == typeof(Tagged<,>) => Out<T>(slot, wire, Access.Item,
                held => StateShape.Of(carrier.GenericTypeArguments[1]).Read(new Untagging<T>(held)).Map(static object? (pear) => pear)),
            var kind when kind == typeof(Tree<>) => Out<T>(slot, wire, Access.Tree, static Fin<object?> (held) => held),
            var kind when kind == typeof(Twig<>) => Out<T>(slot, wire, Access.Twig, static Fin<object?> (held) => held),
            _ => Out<T>(slot, wire, Access.Twig, static held => Conversions.Cast<IEnumerable<T>>(held, typeof(T)).Map(static object? (items) => toSeq(items).Strict())),
        }).IfNone(() => Outlet.Failed(Missing(slot, typeof(T))));

    private static Outlet EmittedListed<T>(Slot slot, Type carrier) where T : notnull
        => (Argument(carrier, typeof(Map<,>)), Argument(typeof(T), typeof(Fin<>)), Wired<T>(input: false), StateShape.Of<T>()) switch {
            ( { IsSome: true } key, _, _, _) => StateShape.Of((Type)key).Read(new Pairs<T>(slot)),
            (_, { IsSome: true } failed, _, _) => StateShape.Of((Type)failed).Read(new Emitting.Failed(slot)),
            (_, _, { IsSome: true }, _) => EmittedCarried<T>(slot, carrier),
            (_, _, _, StateShape.Sequence { Element: var inner }) => inner.Read(new Emitting.Nested(slot)),
            (_, _, _, StateShape.Record { Members: var members }) => RowsOut(slot, members),
            (_, _, _, StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Dictionary or StateShape.Maybe) => EmittedCarried<T>(slot, carrier),
        };

    private static Outlet EmittedNested<T>(Slot slot) where T : notnull
        => Wired<T>(input: false).Map(wire => Out<T>(slot, wire, Access.Tree, static held => Conversions.Cast<IEnumerable>(held, typeof(T))
                .Map(static object? (rows) => Garden.TreeFromTwigs(rows.Cast<IEnumerable<T>>().Select(static row => Garden.TwigFromList(row))))))
            .IfNone(() => Outlet.Failed(Missing(slot, typeof(T))));

    private static Outlet EmittedColumn<T>(Slot slot) where T : notnull
        => Wired<T>(input: false).Map(wire => Out<T>(slot, wire, Access.Twig, static held => Conversions.Cast<Seq<Option<object>>>(held, typeof(T))
                .Map(static object? (cells) => cells.Map(static cell => cell.Bind(static value => value is T item ? Some(item) : None)).Strict())))
            .IfNone(() => Outlet.Failed(Missing(slot, typeof(T))));

    private static Outlet RowsOut(Slot slot, Seq<StateMember> members) {
        Seq<(StateMember Member, Outlet Outlet)> columns = members.Map(member => (member, member.Shape.Read(new Emitting.Column(slot.Under(member))))).Strict();
        return new(columns.Bind(static column => column.Outlet.Ports).Strict(), (at, value) => Conversions.Cast<IEnumerable>(value, slot.Key)
                .Map(static rows => toSeq(rows.Cast<object>()).Strict())
                .Bind(rows => columns.Traverse(column => column.Outlet.Write(at, rows.Map(row => column.Member.Held(row)).Strict())).As())
                .Map(static _ => unit)) {
            Errors = columns.Bind(static column => column.Outlet.Errors).Strict(),
        };
    }

    private static Outlet PairsOut<TKey, TValue>(Slot slot) where TKey : notnull where TValue : notnull {
        Seq<Outlet> columns = [
            EmittedColumn<TKey>(slot.Under(typeof(KeyValuePair<TKey, TValue>), nameof(KeyValuePair<,>.Key))),
            EmittedColumn<TValue>(slot.Under(typeof(KeyValuePair<TKey, TValue>), nameof(KeyValuePair<,>.Value))),
        ];
        return new(columns.Bind(static column => column.Ports).Strict(), (at, value) => Conversions.Cast<Map<TKey, TValue>>(value, slot.Key)
                .Bind(map => columns[0].Write(at, toSeq(map.Keys).Map(static key => Some<object>(key)).Strict())
                    .Bind(_ => columns[1].Write(at, toSeq(map.Values).Map(static held => Some<object>(held)).Strict())))) {
            Errors = columns.Bind(static column => column.Errors).Strict(),
        };
    }

    private static Outlet Membered(Slot slot, Seq<StateMember> members) {
        Seq<(StateMember Member, Outlet Outlet)> parts = members.Filter(member => !slot.Holds(member.Shape.Type)).Map(member => (member, member.Shape.Read(new Emitting.Result(slot.Under(member), None)))).Strict();
        return new(Grouped(slot, parts.Bind(static part => part.Outlet.Ports)), (at, value) => Optional(value).ToFin(Fault.Of(RhinoReason.Missing, slot.Key))
                .Bind(record => parts.Traverse(part => part.Outlet.Write(at, part.Member.Held(record).ValueUnsafe())).As())
                .Map(static _ => unit)) {
            Errors = parts.Bind(static part => part.Outlet.Errors).Strict(),
        };
    }

    private static Outlet CasedOut<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Seq<Outlet> variants = cases.Variants
            .Map((variant, index) => variant.Shape switch {
                StateShape.Record { Members.IsEmpty: true } or StateShape.Value when cases.Instances.Exists(instance => cases.Unmarshal(instance).Exists(row => row.Index == index))
                    => new Outlet([], static (_, _) => unit),
                StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Dictionary or StateShape.Maybe
                    => variant.Shape.Read(new Emitting.Result(slot.Under(typeof(T), variant.Shape.Type.Name), None)),
            })
            .Strict();
        Outlet chooser = Out<int>(slot with { Key = Some(key) }, Choices(cases.Variants.Map(static variant => variant.Name)), Access.Item, static Fin<object?> (held) => held);
        return new(chooser.Ports + variants.Map((variant, index) => Placed(variant.Ports, new Placement.Optional(cases.Variants[index].Name))).Bind(static ports => ports), (at, value) => Optional(value)
                .Bind(cases.Unmarshal)
                .Bind(row => variants.At(row.Index).Map(variant => (Variant: variant, row.Index, row.Payload)))
                .ToFin(Fault.Of(RhinoReason.Mismatched, (key, value?.GetType())))
                .Bind(row => chooser.Write(at, row.Index).Bind(_ => row.Variant.Write(at, row.Payload)))) {
            Errors = variants.Bind(static variant => variant.Errors).Strict(),
        };
    }

    private static Outlet UnionedOut<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Seq<Outlet> payloads = cases.Variants.Map(variant => variant.Shape.Read(new Emitting.Result(slot.Under(typeof(T), variant.Shape.Type.Name), None))).Strict();
        return new(Placed(payloads.Bind(static payload => payload.Ports), new Placement.Optional(slot.Category(typeof(T))) { Hidden = false }), (at, value) => Optional(value)
                .Bind(cases.Unmarshal)
                .Bind(row => payloads.At(row.Index).Map(payload => (Outlet: payload, row.Payload)))
                .ToFin(Fault.Of(RhinoReason.Mismatched, (key, value?.GetType())))
                .Bind(row => row.Outlet.Write(at, row.Payload))) {
            Errors = payloads.Bind(static payload => payload.Errors).Strict(),
        };
    }

    private static Outlet Failures<T>(Slot slot) where T : notnull
        => Wired<T>(input: false).Map(wire => Leaf<T>(slot, Access.Twig, Requirement.MayBeMissing, wire)).Match(
            Some: port => new Outlet([port], (at, value) => Conversions.Cast<Seq<Fin<T>>>(value, port.Key)
                .Bind(results => at.Notify(results.Choose(static (index, result) => result.Match(
                        Succ: static _ => Option<SolveNotice>.None,
                        Fail: error => Some(SolveNotice.Warning(error.Message, index.ToString(CultureInfo.InvariantCulture))))))
                    .RunSafe()
                    .Bind(_ => at.Located(port, Side.Output))
                    .Bind(index => port.Wire.Write(at, index, port, results.Map(static result => result.ToOption()).Strict())))),
            None: () => Outlet.Failed(Missing(slot, typeof(T))));

    private static Outlet Shaping<T>(Slot slot, Seq<StateMember> members) where T : notnull {
        Port<GeometryBase> port = Leaf<GeometryBase>(slot with { Key = Some(new Name(nameof(Shapes.Geometry))), Title = Some(nameof(Shapes.Geometry)) }, Access.Twig, Requirement.MayBeMissing, new Wire<GeometryBase>());
        Outlet named = Membered(slot, members.Filter(static member => Optional(typeof(T).GetProperty(member.Key.Identifier)).Exists(static property => property.DeclaringType == typeof(T))));
        return new([port, .. named.Ports], (at, value) => Conversions.Cast<Shapes>(value, slot.Named(typeof(T)))
            .Bind(shapes => at.Notify(
                    shapes.Findings.Map(static finding => SolveNotice.Remark(finding.ToString() ?? nameof(Finding)))
                    + Optional(shapes.GetType().GetProperty(nameof(Batch<>.Refused))).Bind(property => Optional(property.GetValue(shapes) as Seq<(int Source, Error Error)>?))
                        .Map(static refused => refused.Map(static row => SolveNotice.Warning(row.Error.Message, row.Source.ToString(CultureInfo.InvariantCulture))))
                        .IfNone([]))
                .RunSafe()
                .Bind(_ => at.Located(port, Side.Output))
                .Bind(index => port.Wire.Write(at, index, port, shapes.Geometry))
                .Bind(_ => named.Write(at, shapes)))) {
            Errors = named.Errors,
        };
    }

    private static Outlet Out<T>(Slot slot, Wire wire, Access access, Func<object?, Fin<object?>> shaped) where T : notnull {
        Port<T> port = Leaf<T>(slot, access, Requirement.MayBeMissing, wire);
        return new([port], (at, value) => at.Located(port, Side.Output).Bind(index => shaped(value).Bind(held => port.Wire.Write(at, index, port, held))));
    }

    // --- [READERS]

    private closed record Opening : IShapeReader<Inlet> {
        public sealed record Plain(Slot Slot) : Opening;

        public sealed record Whole(Slot Slot) : Opening;

        public sealed record Kept(Slot Slot) : Opening;

        public sealed record Carried(Slot Slot, Type Carrier) : Opening;

        public sealed record Listed(Slot Slot, Type Carrier) : Opening;

        public sealed record Nested(Slot Slot, Type Carrier) : Opening;

        public sealed record Column(Slot Slot) : Opening;

        public sealed record Branched(Slot Slot, Type Carrier) : Opening;

        public sealed record Optioned(Slot Slot) : Opening;

        public sealed record Payload(Slot Slot) : Opening;

        public Inlet Read<T>() where T : notnull
            => this switch {
                Plain { Slot: var slot } => Shaped<T>(slot),
                Whole { Slot: var slot } => Iterations<T>(slot),
                Kept { Slot: var slot } => PortSet.Kept<T>(slot),
                Carried { Slot: var slot, Carrier: var carrier } => PortSet.Carried<T>(slot, carrier),
                Listed { Slot: var slot, Carrier: var carrier } => PortSet.Listed<T>(slot, carrier),
                Nested { Slot: var slot, Carrier: var carrier } => PortSet.Nested<T>(slot, carrier),
                Column { Slot: var slot } => PortSet.Column<T>(slot),
                Branched { Slot: var slot, Carrier: var carrier } => PortSet.Branched<T>(slot, carrier),
                Optioned { Slot: var slot } => PortSet.Optioned<T>(slot),
                Payload { Slot: var slot } => PortSet.Payload<T>(slot),
            };
    }

    private closed record Emitting : IShapeReader<Outlet> {
        public sealed record Result(Slot Slot, Option<TupleElementNamesAttribute> Names) : Emitting;

        public sealed record Noticed(Slot Slot, Option<TupleElementNamesAttribute> Names) : Emitting;

        public sealed record Carried(Slot Slot, Type Carrier) : Emitting;

        public sealed record Listed(Slot Slot, Type Carrier) : Emitting;

        public sealed record Nested(Slot Slot) : Emitting;

        public sealed record Column(Slot Slot) : Emitting;

        public sealed record Failed(Slot Slot) : Emitting;

        public Outlet Read<T>() where T : notnull
            => this switch {
                Result { Slot: var slot, Names: var names } => Resulted<T>(slot, names),
                Noticed { Slot: var slot, Names: var names } => PortSet.Noticed<T>(slot, names),
                Carried { Slot: var slot, Carrier: var carrier } => EmittedCarried<T>(slot, carrier),
                Listed { Slot: var slot, Carrier: var carrier } => EmittedListed<T>(slot, carrier),
                Nested { Slot: var slot } => EmittedNested<T>(slot),
                Column { Slot: var slot } => EmittedColumn<T>(slot),
                Failed { Slot: var slot } => Failures<T>(slot),
            };
    }

    private sealed record Keys<TValue>(Slot Slot) : IShapeReader<Inlet> where TValue : notnull {
        public Inlet Read<T>() where T : notnull => Mapped<T, TValue>(Slot);
    }

    private sealed record Pairs<TValue>(Slot Slot) : IShapeReader<Outlet> where TValue : notnull {
        public Outlet Read<T>() where T : notnull => PairsOut<T, TValue>(Slot);
    }

    private sealed record Tagging<TItem>(Pear<TItem> Pear) : IShapeReader<Fin<object?>> where TItem : notnull {
        public Fin<object?> Read<T>() where T : notnull => Tagged<TItem, T>.Of(Pear).Map(static object? (tagged) => tagged);
    }

    private sealed record Untagging<TItem>(object? Value) : IShapeReader<Fin<Pear<TItem>>> where TItem : notnull {
        public Fin<Pear<TItem>> Read<T>() where T : notnull => Conversions.Cast<Tagged<TItem, T>>(Value, typeof(TItem)).Bind(static tagged => tagged.ToPear());
    }

    private sealed record Ranged<TState>(Property<TState> Leaf) : IShapeReader<Option<Rule<TState>>> where TState : notnull {
        public Option<Rule<TState>> Read<T>() where T : notnull
            => from typed in Conversions.Cast<Property<TState, T>>(Leaf, Leaf.Key).ToOption()
               from write in typed.Write
               select (Rule<TState>)new Rule<TState>.Rectify(
                   state => Outside(typed, state).IsNone,
                   state => Outside(typed, state)
                       .Bind(number => Domain.Numbered(typed.Read(state), number))
                       .Bind(made => made.Bind(value => write(state, value)).ToOption())
                       .IfNone(state),
                   $"{typed.Name} lies outside its range");

        private static Option<double> Outside<T>(Property<TState, T> property, TState state) where T : notnull
            => from value in property.Read(state)
               from number in Domain.Number(value)
               from scale in property.Domain(state) switch {
                   Domain<T>.Measured { Scale: var measured } => Some(measured),
                   Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File => None,
               }
               let stop = scale.Nearest(number)
               where stop.Refusal.IsSome
               select stop.At;
    }

    private static class Ranges<T> where T : notnull {
        internal static Seq<Rule<T>> Rules { get; } = Property.Derived<T>().Choose(static leaf => leaf.Open(new Ranged<T>(leaf))).Strict();
    }
}
