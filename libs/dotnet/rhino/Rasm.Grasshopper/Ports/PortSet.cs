using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Prose;
using Grasshopper2.Types.Linguistic;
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

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PortSet {
    private const char Joint = '_';

    public Seq<Port> Inputs { get; private init; }
    public Seq<Port> Outputs { get; private init; }
    public Seq<Error> Unresolved { get; private init; }

    internal Seq<Guid> Pins { get; private init; }
    internal Option<Type> Whole { get; private init; }

    private Seq<Func<Solving, Fin<object?>>> Arguments { get; init; }
    private Func<Solving, object?, Fin<Unit>> Result { get; init; } = static (_, _) => unit;

    // --- [CHANGES]

    public PortSet With<TOwner, TMember>(Expression<Func<TOwner, TMember>> member, Func<Port<TMember>, Port<TMember>> change) where TMember : notnull {
        string key = Keyed(member);
        return this with {
            Inputs = Inputs.Map(port => Changed(port, key, change)).Strict(),
            Outputs = Outputs.Map(port => Changed(port, key, change)).Strict(),
        };
    }

    private static Port Changed<TMember>(Port port, string key, Func<Port<TMember>, Port<TMember>> change) where TMember : notnull
        => port is Port<TMember> typed && typed.Key.ToString() is var held && (string.Equals(held, key, StringComparison.Ordinal) || held.EndsWith(Joint + key, StringComparison.Ordinal))
            ? change(typed)
            : port;

    internal static string Keyed(LambdaExpression member) => string.Join(Joint, Chain(member.Body));

    private static Seq<string> Chain(Expression body)
        => body switch {
            MemberExpression { Expression: { } owner, Member.Name: var name } => Chain(owner).Add(name),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Chain(operand),
            _ => [],
        };

    internal static string Worded(string name) => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(JsonNamingPolicy.SnakeCaseLower.ConvertName(name).Replace(Joint, ' '));

    // --- [SOLVES]

    internal Fin<object?[]> Read(Solving at) => Arguments.Traverse(argument => argument(at)).As().Map(static values => values.ToArray());

    internal Fin<Unit> Write(Solving at, object? result) => Result(at, result);

    // --- [DERIVATION]

    internal static PortSet Of(Delegate function) {
        Seq<ParameterInfo> parameters = toSeq(function.Method.GetParameters());
        Seq<(Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors)> slots = parameters.Map(static parameter => Slot(parameter)).Strict();
        (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) result = Emitted(function.Method.ReturnParameter.ParameterType, Optional(function.Method.ReturnParameter.GetCustomAttribute<TupleElementNamesAttribute>()));
        return new PortSet {
            Inputs = Coded(slots.Bind(static slot => slot.Ports)),
            Outputs = Coded(result.Ports),
            Unresolved = slots.Bind(static slot => slot.Errors).Strict() + result.Errors,
            Pins = slots.Bind(static slot => slot.Pins).Distinct().Strict(),
            Whole = parameters.Choose(static parameter => Iterated(parameter.ParameterType)).Head,
            Arguments = slots.Map(static slot => slot.Read).Strict(),
            Result = result.Write,
        };
    }

    private static Seq<Port> Coded(Seq<Port> ports)
        => ports.Map(port => port with {
            Code = toSeq(Enumerable.Range(1, port.Nomen.Name.Length))
                .Map(length => port.Nomen.Name[..length])
                .Find(prefix => !ports.Exists(other => !ReferenceEquals(other, port) && other.Nomen.Name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)))
                .IfNone(port.Nomen.Name),
        }).Strict();

    private static Option<Type> Generic(Type type, Type definition)
        => Conversions.Present(type.IsConstructedGenericType && type.GetGenericTypeDefinition() == definition, type).Map(static held => held.GenericTypeArguments[0]);

    private static Option<Type> Iterated(Type type) => Generic(type, typeof(Seq<>)).Bind(static element => Generic(element, typeof(Iteration<>)));

    private static TSlot Dispatched<TSlot>(string method, Type[] arguments, object?[] values, Func<Error, TSlot> failed) where TSlot : notnull
        => (from declared in Conversions.Required(typeof(PortSet).GetMethod(method, BindingFlags.NonPublic | BindingFlags.Static), subject: method)
            from made in Try.lift(() => declared.MakeGenericMethod(arguments).Invoke(obj: null, BindingFlags.DoNotWrapExceptions, binder: null, values, culture: null)).Run()
            from slot in Conversions.Cast<TSlot>(made, (method, arguments))
            select slot).IfFail(failed);

    private static Port<T> Leaf<T>(Name key, Access access, Requirement requirement, Option<T> fallback, Wire wire, Option<string> help) where T : notnull
        => new() {
            Key = key,
            Nomen = new Grasshopper2.UI.Nomen(Worded(key.ToString()), help.IfNone(() => Grasshopper2.Types.Naming.Format(typeof(T), GrammarNumber.Singular, GrammarArticle.None, GrammarCasing.Sentence))),
            Code = key.ToString(),
            Access = access,
            Requirement = requirement,
            Wire = wire,
            Default = fallback,
        };

    private static Option<Wire> Wired<T>(bool input) where T : notnull
        => TypeDefinition.Declared(typeof(T)).Map(static _ => (Wire)new Wire<T>())
            || Conversions.Present(Grasshopper2.Framework.ObjectProxies.StandardParameterIoId(typeof(T))).Map(static _ => (Wire)new Wire<T>())
            || (input ? HostValues.Read(typeof(T)) : HostValues.Written(typeof(T)));

    private static Name Joined(Name owner, string member) => new(string.Concat(owner.ToString(), Joint.ToString(), member));

    private static Seq<Error> Labelled(Port port)
        => Name.IsAllowedLabel(port.Key.ToString(), out string reason) ? [] : [Fault.Of(RhinoReason.Invalid, (port.Key, reason))];

    private static Error Missing(Name key, Type type) => Fault.Of(RhinoReason.Missing, (key, type));

    // --- [INPUTS]

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Slot(ParameterInfo parameter)
        => parameter.ParameterType switch {
            var type when type == typeof(Solving) => ([], static at => at, [], []),
            var type when type == typeof(Conditions) => ([], static at => at.Conditions.Map(static object? (held) => held), [AbsoluteTolerancePin.Id, RelativeTolerancePin.Id, AngularTolerancePin.Id], []),
            var type when type == typeof(Tolerances) => ([], static at => at.Tolerances.Map(static object? (held) => held), [AbsoluteTolerancePin.Id, RelativeTolerancePin.Id, AngularTolerancePin.Id], []),
            var type when type == typeof(LengthUnit) => ([], static at => at.Length, [UnitSystemPin.Id], []),
            var type when type == typeof(Language) => ([], static at => at.Language, [LinguisticCulturePin.Id], []),
            var type when type == typeof(CancellationToken) => ([], static at => at.Token, [], []),
            var type when type == typeof(IProgress<double>) => ([], static at => Fin.Succ<object?>(at.Progress), [], []),
            var type when type == typeof(Option<IProgress<double>>) => ([], static at => Some(at.Progress), [], []),
            var type when type == typeof(Indexing) => Indexed(new Name(parameter.Name ?? nameof(Indexing))),
            var type when Iterated(type) is { IsSome: true } whole => Read(nameof(Iterations), [(Type)whole], parameter),
            var type when Generic(type, typeof(Once<>)) is { IsSome: true } once => Read(nameof(Onced), [(Type)once], parameter),
            { IsConstructedGenericType: true } type when type.GetGenericTypeDefinition() == typeof(Pinned<,>) => Read(nameof(Pinning), type.GenericTypeArguments, parameter),
            var type => Read(nameof(Parameter), [type], parameter),
        };

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Read(string method, Type[] arguments, params object?[] values)
        => Dispatched<(Seq<Port>, Func<Solving, Fin<object?>>, Seq<Guid>, Seq<Error>)>(method, arguments, values, static error => ([], _ => error, [], [error]));

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Indexed(Name key) {
        Port<int> port = Leaf<int>(key, Access.Twig, Requirement.MustExist, None, new Wire<int> { Source = static held => new IntegerParameter(held.Nomen, held.Access) { IsIndex = true } }, None);
        return ([port], at => at.Located(port, Side.Input).Bind(index => port.Wire.Read(at, index, port)
            .Bind(held => Conversions.Cast<Twig<int>>(held, port.Key))
            .Map(object? (twig) => new Indexing(toSeq(twig.NonNullItems), at.Access.GetIndexing(index)))), [], Labelled(port));
    }

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Pinning<TPin, T>(ParameterInfo parameter) where TPin : Pin<T>, new() where T : notnull
        => ([], static at => Pinned<TPin, T>.Read(at.Access), [Pinned<TPin, T>.Pin], []);

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Onced<T>(ParameterInfo parameter) where T : notnull {
        (Seq<Port> ports, Func<Solving, Fin<object?>> read, Seq<Guid> pins, Seq<Error> errors) = Parameter<T>(parameter);
        string stored = string.Concat(nameof(Once<T>), Joint.ToString(), parameter.Name);
        return (
            ports,
            at => at.Access.CustomData.Get(stored, out Once<T>? held) && held is not null
                ? held
                : read(at).Bind(value => Conversions.Cast<T>(value, typeof(T))).Map(value => at.Kept(stored, new Once<T>(value))),
            pins,
            errors + ports.Filter(static port => port.Access is not Access.Tree).Map(static port => (Error)Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access))));
    }

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Iterations<T>(ParameterInfo parameter) where T : notnull {
        (Seq<Port> ports, Func<Solving, Fin<object?>> read, Seq<Guid> pins, Seq<Error> errors) = Parameter<T>(parameter);
        return (ports, at => at.Iterations.Traverse(peer => read(peer).Bind(value => Conversions.Cast<T>(value, typeof(T))).Map(value => new Iteration<T>(value, peer))).As().Map(static object? (rows) => rows), pins, errors);
    }

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Parameter<T>(ParameterInfo parameter) where T : notnull
        => Shaped<T>(
            new Name(parameter.Name ?? typeof(T).Name),
            parameter.HasDefaultValue ? Optional(parameter.DefaultValue) : None,
            Optional(parameter.GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()).Map(static held => held.Description));

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Shaped<T>(Name key, Option<object> fallback, Option<string> help) where T : notnull
        => (Wired<T>(input: true), typeof(T), StateShape.Of<T>()) switch {
            ( { IsSome: true } wire, _, _) => Single<T>(key, fallback, help, (Wire)wire, Access.Item, Requirement.MustExist, static held => Conversions.Cast<Pear<T>>(held, typeof(T)).Map(static object? (pear) => pear.Item)),
            (_, { IsConstructedGenericType: true } type, _) when type.GetGenericTypeDefinition() is var definition
                && (definition == typeof(Pear<>) || definition == typeof(Twig<>) || definition == typeof(Tree<>) || definition == typeof(Tagged<,>))
                => Read(nameof(Carried), [type.GenericTypeArguments[0], type], key, fallback, help),
            (_, _, StateShape.Maybe { Inner.Type: var inner }) => Read(nameof(Carried), [inner, typeof(T)], key, fallback, help),
            (_, _, StateShape.Sequence { Element.Type: var element }) => Read(nameof(Carried), [element, typeof(T)], key, fallback, help),
            (_, _, StateShape.Record { Members: var members }) => Recorded<T>(key, members),
            (_, _, StateShape.Choice { Items: var items }) => Chosen<T>(key, fallback, help, items),
            (_, _, StateShape.Value or StateShape.Cases) => ([], _ => Missing(key, typeof(T)), [], [Missing(key, typeof(T))]),
        };

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Carried<T, TCarrier>(Name key, Option<object> fallback, Option<string> help) where T : notnull
        => Wired<T>(input: true).Map(wire => typeof(TCarrier) switch {
            var carrier when carrier == typeof(Pear<T>) => Single<T>(key, fallback, help, wire, Access.Item, Requirement.MustExist, static held => Fin.Succ(held)),
            var carrier when carrier == typeof(Option<T>) => Single<T>(key, fallback, help, wire, Access.Item, Requirement.MayBeMissing,
                static held => Fin.Succ<object?>(held is Pear<T> pear ? Some(pear.Item) : Option<T>.None)),
                { IsConstructedGenericType: true } carrier when carrier.GetGenericTypeDefinition() == typeof(Tagged<,>) => Single<T>(key, fallback, help, wire, Access.Item, Requirement.MustExist,
                    held => Conversions.Cast<Pear<T>>(held, typeof(T)).Bind(pear => Tagging(carrier, pear))),
            var carrier when carrier == typeof(Tree<T>) => Single<T>(key, fallback, help, wire, Access.Tree, Requirement.MayBeMissing, static held => Fin.Succ(held)),
            var carrier when carrier == typeof(Twig<T>) => Single<T>(key, fallback, help, wire, Access.Twig, Requirement.MayBeMissing, static held => Fin.Succ(held)),
            _ => Single<T>(key, fallback, help, wire, Access.Twig, Requirement.MayBeMissing,
                static held => Conversions.Cast<Twig<T>>(held, typeof(T)).Map(static object? (twig) => toSeq(twig.NonNullItems).Strict())),
        })
            .IfNone(() => ([], _ => Missing(key, typeof(T)), [], [Missing(key, typeof(T))]));

    private static Fin<object?> Tagging<T>(Type carrier, Pear<T> pear) where T : notnull
        => from method in Conversions.Required(carrier.GetMethod(nameof(Tagged<T, T>.Of), BindingFlags.Public | BindingFlags.Static), subject: carrier)
           from made in Try.lift(() => method.Invoke(obj: null, BindingFlags.DoNotWrapExceptions, binder: null, [pear], culture: null)).Run()
           from tagged in Conversions.Cast<object>(made, carrier)
           select (object?)tagged;

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Recorded<T>(Name key, Seq<StateMember> members) where T : notnull {
        Seq<(StateMember Member, (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Slot)> slots = members
            .Map(member => (member, Read(nameof(Shaped), [member.Shape.Type], Joined(key, member.Key.Identifier), member.Default, member.Help)))
            .Strict();
        return (
            slots.Bind(static row => row.Slot.Ports).Strict(),
            at => slots.Traverse(row => row.Slot.Read(at).Map(value => (row.Member.Key, Value: value))).As()
                .Bind(values => ShapeArchive.Built(StateShape.Of<T>(), member => values.Find(row => row.Key == member.Key).Bind(static row => Optional(row.Value))))
                .Map(static object? (made) => made),
            slots.Bind(static row => row.Slot.Pins).Strict(),
            slots.Bind(static row => row.Slot.Errors).Strict());
    }

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Chosen<T>(Name key, Option<object> fallback, Option<string> help, Seq<(string Name, object Item)> items) where T : notnull
        => Single<T>(
            key,
            fallback.Bind(held => items.Map(static row => row.Item).IndexOf(held) switch { >= 0 and var index => Some((object)index), _ => None }),
            help,
            new Wire<int> { Presets = items.Map(static (item, index) => new Preset<int>(item.Name, index)).Strict() }.Map<T>(
                (_, index) => items.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, (key, index))).Bind(item => Conversions.Cast<T>(item.Item, key)),
                (_, value) => items.Map(static row => row.Item).IndexOf(value)),
            Access.Item,
            Requirement.MustExist,
            static held => Conversions.Cast<Pear<T>>(held, typeof(T)).Map(static object? (pear) => pear.Item));

    private static (Seq<Port> Ports, Func<Solving, Fin<object?>> Read, Seq<Guid> Pins, Seq<Error> Errors) Single<T>(
        Name key, Option<object> fallback, Option<string> help, Wire wire, Access access, Requirement requirement, Func<object?, Fin<object?>> shaped) where T : notnull {
        Port<T> port = Leaf(key, access, fallback.IsSome ? Requirement.MayBeMissing : requirement, fallback.Bind(static held => held is T value ? Some(value) : None), wire, help);
        return ([port], at => Fetched(at, at.Ports.Inputs.Find(held => held.Key.ToString() == port.Key.ToString()).IfNone(port), fallback, shaped), [], Labelled(port));
    }

    private static Fin<object?> Fetched(Solving at, Port port, Option<object> fallback, Func<object?, Fin<object?>> shaped)
        => port.Placed(at).Match(
            Some: placed => placed.Bind(held => shaped(held)),
            None: () => at.Located(port, Side.Input).Bind(index => (port.Requirement, port.Access, at.Access.GetNull(index)) switch {
                (Requirement.MayBeMissing, Access.Item, true) => fallback.Match(Some: static held => Fin.Succ<object?>(held), None: () => shaped(null)),
                _ => port.Wire.Read(at, index, port).Map(held => port.Checked(at.Access, held)).Bind(held => port.Viewed(at, held)).Bind(held => shaped(held)),
            }));

    // --- [OUTPUTS]

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Emitted(Type type, Option<TupleElementNamesAttribute> names)
        => type switch {
            _ when type == typeof(void) || type == typeof(Unit) => ([], static (_, _) => unit, []),
            { IsConstructedGenericType: true } when type.GetGenericTypeDefinition() is var definition && (definition == typeof(IO<>) || definition == typeof(Fin<>) || definition == typeof(Reported<>))
                => Write(nameof(Report), [type.GenericTypeArguments[0]], new Name(type.GenericTypeArguments[0].Name), names),
            { IsValueType: true, IsConstructedGenericType: true } when type.IsAssignableTo(typeof(ITuple)) => Tupled(type, names.Map(static held => toSeq(held.TransformNames)).IfNone([])),
            _ => Emitted(type, new Name(type.Name)),
        };

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Emitted(Type type, Name key)
        => type.IsAssignableTo(typeof(Shapes)) ? Shaping(key) : Write(nameof(Emission), [type], key);

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Write(string method, Type[] arguments, params object?[] values)
        => Dispatched<(Seq<Port>, Func<Solving, object?, Fin<Unit>>, Seq<Error>)>(method, arguments, values, static error => ([], (_, _) => error, [error]));

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Report<T>(Name key, Option<TupleElementNamesAttribute> names) where T : notnull {
        (Seq<Port> ports, Func<Solving, object?, Fin<Unit>> write, Seq<Error> errors) = Emitted(typeof(T), names) is { Ports.IsEmpty: false } tupled && typeof(T).IsValueType
            ? tupled
            : Emitted(typeof(T), key);
        return (ports, (at, value) => value switch {
            Reported<T> { Value: var held, Notices: var notices } => at.Notify(notices).RunSafe().Bind(_ => write(at, held)),
            _ => write(at, value),
        }, errors);
    }

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Shaping(Name key) {
        Port<GeometryBase> port = Leaf<GeometryBase>(new Name(nameof(Shapes.Geometry)), Access.Twig, Requirement.MayBeMissing, None, new Wire<GeometryBase>(), None);
        return ([port], (at, value) => Conversions.Cast<Shapes>(value, key)
            .Bind(shapes => at.Notify(
                    shapes.Findings.Map(static finding => SolveNotice.Remark(finding.ToString() ?? nameof(Finding)))
                    + Optional(shapes.GetType().GetProperty(nameof(Batch<Shapes>.Refused))).Bind(property => Optional(property.GetValue(shapes) as Seq<(int Source, Error Error)>?))
                        .Map(static refused => refused.Map(static row => SolveNotice.Warning(row.Error.Message, row.Source.ToString(CultureInfo.InvariantCulture))))
                        .IfNone([]))
                .RunSafe()
                .Bind(_ => at.Located(port, Side.Output))
                .Map(index => port.Wire.Write(at, index, port, shapes.Geometry))), Labelled(port));
    }

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Tupled(Type type, Seq<string?> names) {
        Seq<(int Index, (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Slot)> slots = toSeq(type.GenericTypeArguments)
            .Map((element, index) => (index, Emitted(element, new Name(names.At(index).Bind(Optional).IfNone(element.Name)))))
            .Strict();
        return (
            slots.Bind(static row => row.Slot.Ports).Strict(),
            (at, value) => Conversions.Cast<ITuple>(value, type).Bind(tuple => slots.Traverse(row => row.Slot.Write(at, tuple[row.Index])).As()).Map(static _ => unit),
            slots.Bind(static row => row.Slot.Errors).Strict());
    }

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Emission<T>(Name key) where T : notnull
        => (Wired<T>(input: false), StateShape.Of<T>()) switch {
            ( { IsSome: true } wire, _) => Out<T>(key, (Wire)wire, Access.Item),
            (_, StateShape.Sequence { Element.Type: var element }) when Generic(element, typeof(Fin<>)) is { IsSome: true } failed => Write(nameof(Failures), [(Type)failed], key),
            (_, StateShape.Sequence { Element.Type: var element }) => Write(nameof(Twigs), [element], key),
            (_, StateShape.Record { Members: var members }) => Membered<T>(key, members),
            (_, StateShape.Maybe or StateShape.Choice or StateShape.Value or StateShape.Cases) => ([], (_, _) => Missing(key, typeof(T)), [Missing(key, typeof(T))]),
        };

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Twigs<T>(Name key) where T : notnull
        => Wired<T>(input: false).Map(wire => Out<T>(key, wire, Access.Twig)).IfNone(() => ([], (_, _) => Missing(key, typeof(T)), [Missing(key, typeof(T))]));

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Failures<T>(Name key) where T : notnull
        => Wired<T>(input: false).Map(wire => Leaf<T>(key, Access.Twig, Requirement.MayBeMissing, None, wire, None)).Map(port => (
                Seq<Port>(port),
                new Func<Solving, object?, Fin<Unit>>((at, value) => Conversions.Cast<Seq<Fin<T>>>(value, port.Key)
                    .Bind(results => at.Notify(results.Choose(static (index, result) => result.Match(
                            Succ: static _ => Option<SolveNotice>.None,
                            Fail: error => Some(SolveNotice.Warning(error.Message, index.ToString(CultureInfo.InvariantCulture))))))
                        .RunSafe()
                        .Bind(_ => at.Located(port, Side.Output))
                        .Map(index => port.Wire.Write(at, index, port, results.Map(static result => result.ToOption()).Strict())))),
                Labelled(port)))
            .IfNone(() => ([], (_, _) => Missing(key, typeof(T)), [Missing(key, typeof(T))]));

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Membered<T>(Name key, Seq<StateMember> members) where T : notnull {
        Seq<(StateMember Member, Option<PropertyInfo> Property, (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Slot)> slots = members
            .Map(member => (member, Optional(typeof(T).GetProperty(member.Key.Identifier)), Emitted(member.Shape.Type, Joined(key, member.Key.Identifier))))
            .Strict();
        return (
            slots.Bind(static row => row.Slot.Ports).Strict(),
            (at, value) => Conversions.Cast<T>(value, key)
                .Bind(record => slots.Traverse(row => row.Slot.Write(at, row.Property.Map(property => property.GetValue(record)).IfNoneUnsafe((object?)null))).As())
                .Map(static _ => unit),
            slots.Bind(static row => row.Slot.Errors).Strict());
    }

    private static (Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write, Seq<Error> Errors) Out<T>(Name key, Wire wire, Access access) where T : notnull {
        Port<T> port = Leaf<T>(key, access, Requirement.MayBeMissing, None, wire, None);
        return ([port], (at, value) => at.Located(port, Side.Output).Map(index => port.Wire.Write(at, index, port, value)), Labelled(port));
    }
}
