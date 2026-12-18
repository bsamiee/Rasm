using System.Collections;
using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using static Grasshopper2.Prose;
using Grasshopper2.Types;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.UI;
using GrasshopperIO;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using SuperLinq;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Inlet(Seq<Port> Ports, Func<Solving, Fin<object?>> Read) {
    public Seq<Guid> Pins { get; init; }
    public Option<Type> Iteration { get; init; }
    public Seq<Error> Errors { get; init; }

    internal static Inlet Failed(Error error) => new([], _ => error) { Errors = [error] };
}

internal sealed record Outlet(Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write) {
    public Seq<Error> Errors { get; init; }
    public bool HasPreview { get; init; }

    internal static Outlet Failed(Error error) => new([], (_, _) => error) { Errors = [error] };
}

internal sealed record Slot(Option<Name> Key, Option<string> Title, Option<object> Fallback, Option<string> Help) {
    internal static Slot Unnamed { get; } = new(None, None, None, None);

    internal Option<(double Low, double High)> Range { get; init; }
    internal Seq<(Type Owner, string Member)> Path { get; private init; }

    private Seq<Type> Open { get; init; }

    internal Option<string> Group => Title.Filter(_ => !Path.IsEmpty);

    internal string Category(Type type) => Title.IfNone(() => StateShape.Worded(type.Name));

    internal Slot Within(Type type) => this with { Open = Open.Add(type) };

    internal bool Holds(Type type) => Open.Exists(held => held == type);

    internal Fault<RhinoReason> Repeated(Type type) => Fault.Of(RhinoReason.Repeated, (Named(type), type));

    internal Slot Under(StateMember member, Option<(double Low, double High)> range = default)
        => this with {
            Key = Some(Joined(member.Key.Identifier)),
            Title = Some(member.Name),
            Fallback = Fallback.Bind(value => ShapeArchive.Held(member, value)) || member.Fallback,
            Help = member.Help,
            Range = range || RangeOf(member.Owner.GetProperties(BindingFlags.Public | BindingFlags.Instance)
                .FirstOrDefault(property => string.Equals(property.Name, member.Key.Identifier, StringComparison.Ordinal))),
            Path = Path.Add((member.Owner, member.Key.Identifier)),
        };

    internal Slot Under(Type owner, string identifier)
        => this with {
            Key = Some(Joined(identifier)),
            Title = Some(StateShape.Worded(identifier)),
            Fallback = None,
            Help = None,
            Range = None,
            Path = Path.Add((owner, identifier)),
        };

    internal Name Named(Type type) => Key.IfNone(() => new Name(type.Name));

    internal static Option<(double Low, double High)> RangeOf(ICustomAttributeProvider? provider)
        => Optional(provider?.GetCustomAttributes(typeof(RangeAttribute), inherit: true).OfType<RangeAttribute>().FirstOrDefault())
            .Bind(static range => (Try.lift(() => Convert.ToDouble(range.Minimum, CultureInfo.InvariantCulture)).Run().ToOption(),
                Try.lift(() => Convert.ToDouble(range.Maximum, CultureInfo.InvariantCulture)).Run().ToOption())
                .Apply(static (low, high) => (Low: low, High: high)).As());

    private Name Joined(string identifier) => Key.Map(owner => new Name($"{owner}_{identifier}")).IfNone(() => new Name(identifier));
}

public sealed record PortSet {
    private static readonly Seq<Guid> s_tolerances = [AbsoluteTolerancePin.Id, RelativeTolerancePin.Id, AngularTolerancePin.Id];
    private static readonly HashMap<Type, Inlet> s_contexts = toHashMap(Seq<(Type, Inlet)>(
        (typeof(Solving), new([], static at => at)),
        (typeof(Conditions), new([], static at => at.Conditions.Map(static object? (held) => held)) { Pins = s_tolerances }),
        (typeof(Tolerances), new([], static at => at.Tolerance.Map(static object? (held) => held)) { Pins = s_tolerances }),
        (typeof(LengthUnit), new([], static at => at.Length.Map(static object? (held) => held)) { Pins = [UnitSystemPin.Id] }),
        (typeof(Language), new([], static at => at.Language) { Pins = [LinguisticCulturePin.Id] }),
        (typeof(CultureInfo), new([], static at => at.Language.Info()) { Pins = [LinguisticCulturePin.Id] }),
        (typeof(CancellationToken), new([], static at => at.Token)),
        (typeof(AnimationFrame), new([], static at => at.Animation.ToFin(Fault.Of(RhinoReason.Missing, typeof(AnimationFrame)))
            .Map(static object? (frame) => frame))),
        (typeof(Option<AnimationFrame>), new([], static at => Fin.Succ<object?>(at.Animation))),
        (typeof(IProgress<double>), new([], static at => Fin.Succ<object?>(at.Progress))),
        (typeof(Option<IProgress<double>>), new([], static at => Some(at.Progress)))));

    public Seq<Port> Inputs { get; private init; }
    public Seq<Port> Outputs { get; private init; }
    public Seq<Error> Unresolved { get; private init; }

    internal bool IsWhole { get; private init; }
    internal bool HasPreview { get; private init; }
    internal Seq<Guid> Pins { get; private init; }
    internal Seq<Port> Parameters { get; private init; }
    internal bool Variable { get; private init; }
    internal HashMap<Name, Seq<Seq<(Name Chooser, int Index)>>> CaseInputs { get; private init; }
    internal LanguageExt.HashSet<Name> CaseChoosers { get; private init; }

    private HashMap<(Side Side, Name Key), Port> Bindings { get; init; }
    private Seq<Func<Solving, Fin<object?>>> Arguments { get; init; }
    private Func<object?[], object?> Solve { get; init; } = static _ => null;
    private Func<Solving, object?, Fin<Unit>> Result { get; init; } = static (_, _) => unit;

    // --- [CHANGES]

    public Option<Port> Find(Side side, Name key)
        => (side switch {
            Side.Input => Inputs,
            Side.Output => Outputs,
        }).Find(port => port.Key == key);

    public PortSet With<TState, T>(Expression<Func<TState, T>> member, Func<Port<T>, Port<T>> change) where T : notnull
        => With<T>(member, change);

    public PortSet With<T>(LambdaExpression member, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed((Inputs + Outputs).Filter(Matching(member)).OfType<Port<T>>(), change, member);

    public PortSet With<T>(Side side, Name key, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed((side switch {
            Side.Input => Inputs,
            Side.Output => Outputs,
        }).OfType<Port<T>>().Where(port => port.Key == key), change, (side, key, typeof(T)));

    public PortSet With(Side side, Name key, Func<Port, Port> change)
        => Changed((side switch {
            Side.Input => Inputs,
            Side.Output => Outputs,
        }).Where(port => port.Key == key), change, (side, key));

    public PortSet With(Func<Port, bool> match, Func<Port, Port> change)
        => Changed((Inputs + Outputs).Filter(match), change, match);

    public PortSet With<T>(Func<Port<T>, bool> match, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed((Inputs + Outputs).OfType<Port<T>>().Where(match), change, (match, typeof(T)));

    private PortSet Changed<TPort>(IEnumerable<TPort> matches, Func<TPort, TPort> change, object subject) where TPort : Port
        => matches.ToFrozenDictionary<TPort, Port, Port>(static port => port,
            port => change(port) with { Origin = port.Origin, Shared = port.Shared }, ReferenceEqualityComparer.Instance) switch {
            { Count: 0 } => this with { Unresolved = Unresolved.Add(Fault.Of(RhinoReason.Missing, subject)) },
                var changed => this with {
                    Inputs = Inputs.Map(port => changed.GetValueOrDefault(port, port)).Strict(),
                    Outputs = Outputs.Map(port => changed.GetValueOrDefault(port, port)).Strict(),
                },
            };

    internal static Func<Port, bool> Matching(LambdaExpression member, Expression? body = null, Seq<string> path = default)
        => (body ?? member.Body) switch {
            MemberExpression { Expression: { } owner, Member.Name: var name } => Matching(member, owner, name.Cons(path)),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Matching(member, operand, path),
            ParameterExpression root when member.Parameters is [var parameter] && parameter == root => port => port.Reaches(root.Type, path),
            _ => static _ => false,
        };

    // --- [SOLVES]

    internal Port Bound(Side side, Port port) => Bindings.Find((side, port.Key)).IfNone(port);

    internal Fin<object?[]> Read(Solving at) => Arguments.Traverse(argument => argument(at)).As().Map(static values => values.ToArray());

    internal Fin<Unit> Apply(Solving at, object?[] arguments) => Try.lift(() => Solve(arguments)).Run().Bind(value => Try.lift(() => Result(at, value)).Run());

    // --- [DERIVATION]

    internal static Inlet Plain(Type type, Slot slot) => StateShape.Of(type).Read(new Opening.Plain(slot));

    internal static Fin<PortSet> Of(Delegate function, Func<PortSet, PortSet> configure, Option<Side> expansion)
        => from invoke in Conversions.Required(function.GetType().GetMethod(nameof(Action.Invoke)), subject: function.GetType())
           let call = MethodInvoker.Create(invoke)
           let invoked = invoke.GetParameters()
           let declared = function.Method.GetParameters()
           let inlets = (from parameter in toSeq(invoked)
                         let source = declared.ElementAtOrDefault(^(invoked.Length - parameter.Position))
                         let name = Conversions.Present(source?.Name) || Conversions.Present(parameter.Name)
                         let slot = new Slot(
                             name.Map(static held => new Name(held)),
                             name.Map(static held => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(StateShape.Worded(held))),
                             (Optional(parameter.HasDefaultValue ? parameter.DefaultValue : null)
                                 || Optional(source is { HasDefaultValue: true } ? source.DefaultValue : null))
                                 .Filter(parameter.ParameterType.IsInstanceOfType),
                             Optional(parameter.GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()
                                 ?? source?.GetCustomAttribute<System.ComponentModel.DescriptionAttribute>()).Map(static held => held.Description)) {
                             Range = Slot.RangeOf(parameter) || Slot.RangeOf(source),
                         }
                         select expansion.Exists(static side => side is Side.Input) && StateShape.Of(parameter.ParameterType) is StateShape.Record record
                             ? record.Read(new Opening.Members(slot, record.Stored))
                             : Supplied(parameter.ParameterType, slot)).Strict()
           let whole = inlets.Choose(static inlet => inlet.Iteration).Head
           let outlet = invoke.ReturnType switch {
               var type when type == typeof(void) => new Outlet([], static (_, _) => unit),
               var type when expansion.Exists(static side => side is Side.Output) && StateShape.Of(type) is StateShape.Record output =>
                   Membered(Slot.Unnamed.Within(output.Type), output.Members),
               var type => StateShape.Of(type).Read(new Emitting.Result(Slot.Unnamed,
                   Optional(invoke.ReturnParameter.GetCustomAttribute<TupleElementNamesAttribute>()
                       ?? (type == function.Method.ReturnType ? function.Method.ReturnParameter.GetCustomAttribute<TupleElementNamesAttribute>() : null))
                       .Map(static held => toSeq(held.TransformNames)).IfNone([]), whole)),
           }
           let signature = new PortSet {
               Inputs = Coded(inlets.Bind(static inlet => inlet.Ports).Strict()),
               Outputs = Coded(outlet.Ports),
               Unresolved = (inlets.Bind(static inlet => inlet.Errors) + outlet.Errors).Strict(),
               Pins = inlets.Bind(static inlet => inlet.Pins).Strict(),
               IsWhole = whole.IsSome,
               HasPreview = outlet.HasPreview,
               Arguments = inlets.Map(static inlet => inlet.Read).Strict(),
               Solve = arguments => call.Invoke(function, arguments.AsSpan()),
               Result = outlet.Write,
           }
           let ports = configure(signature)
           let keys = toHashMap(ports.Inputs.Map(static port => (port.Origin, port.Key)).DistinctBy(static row => row.Origin))
           let inputs = ports.Inputs.Map(port => port with {
               Requirement = port.Access is Access.Item && port.HasDefault
                   ? Requirement.MayBeMissing : port.Requirement,
               Cases = port.Cases.Map(branch => branch.Map(row => (keys.Find(row.Chooser).IfNone(row.Chooser), row.Index)).Strict()).Strict(),
           }).Strict()
           let linked = inputs.SelectMany(static port => port.Placement is Placement.Viewport { Widget: var widget }
               ? widget.Ports(port).Select(link => (Owner: port.Key, Link: link))
               : []).ToLookup(static row => row.Owner, static row => row.Link)
           let aliases = linked.SelectMany(static group => group.SelectMany(static link => link.Formerly))
               .GroupBy(static name => name)
               .Where(static group => !group.Skip(1).Any())
               .Select(static group => group.Key)
               .Except(inputs.SelectMany(static input => input.Formerly.Prepend(input.Key)))
               .Except(linked.SelectMany(static group => group.Select(static link => link.Key))).ToFrozenSet()
           let parameters = inputs.Bind(port => port.Placement switch {
               Placement.Panel or Placement.Pinned => Seq<Port>(),
               Placement.Viewport => Seq(port) + toSeq(linked[port.Key].Select(link => link with { Formerly = link.Formerly.Filter(aliases.Contains).Strict() })),
               Placement.Wired or Placement.Optional or Placement.Repeated => Seq(port),
           }).Strict()
           let caseInputs = inputs.Filter(static port => port.CaseVisibility && port.Placement is Placement.Optional)
           select ports with {
               Inputs = inputs,
               Parameters = parameters,
               Variable = parameters.Exists(static port => port.Placement is Placement.Repeated),
               CaseInputs = toHashMap(caseInputs.Map(static port => (port.Key, port.Cases)).DistinctBy(static row => row.Key)),
               CaseChoosers = toHashSet(caseInputs.Bind(static port => port.Cases.Bind(static branch => branch.Map(static row => row.Chooser)))),
               Pins = (ports.Pins + inputs.Bind(static port => port.Pins) + ports.Outputs.Bind(static port => port.Pins)).Distinct().Strict(),
               Bindings = toHashMap((inputs.Map<((Side, Name), Port)>(static port => ((Side.Input, port.Origin), port))
                   + ports.Outputs.Map<((Side, Name), Port)>(static port => ((Side.Output, port.Origin), port)))
                   .DistinctBy(static row => row.Item1)),
               Unresolved = (ports.Unresolved + Invalid(parameters, inputs, signature.Inputs, Side.Input)
                   + Invalid(ports.Outputs, ports.Outputs, signature.Outputs, Side.Output)).Strict(),
           };

    private static Seq<Error> Invalid(Seq<Port> parameters, Seq<Port> ports, Seq<Port> declared, Side side)
        => Conversions.Unique(parameters + ports.Filter(static port => port.Placement is Placement.Panel or Placement.Pinned), port => (side, port.Key)).Match(
                Succ: static _ => Seq<Error>(),
                Fail: static error => error is ManyErrors many ? many.Errors : Seq(error))
            + ports.Zip(declared, Option<Error> (port, expected) => (side, port.Placement) switch {
                _ when port.Key == Name.Empty => Some<Error>(Fault.Of(RhinoReason.Missing, (side, port.Nomen.Name))),
                _ when port.Wire.Item != port.ValueType => Some<Error>(Fault.Of(RhinoReason.Mismatched, (port.Key, port.ValueType, port.Wire.Item))),
                (Side.Output, Placement.Repeated or Placement.Panel or Placement.Pinned or Placement.Viewport) =>
                    Some<Error>(Fault.Of(RhinoReason.Unsupported, (side, port.Key, port.Placement))),
                (Side.Input, Placement.Panel) when !port.HasDefault => Some<Error>(Fault.Of(RhinoReason.Missing, port.Key)),
                (Side.Input, Placement.Panel or Placement.Pinned or Placement.Viewport) when port.Access is not Access.Item =>
                    Some<Error>(Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access))),
                (Side.Input, Placement.Repeated repeat) when repeat.Minimum < 0 || repeat.Maximum < repeat.Minimum || port.Key.IsIndexed =>
                    Some<Error>(Fault.Of(RhinoReason.Invalid, (port.Key, repeat))),
                (Side.Input, Placement.Repeated) when port.Access is not Access.Twig => Some<Error>(Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access))),
                (Side.Input, Placement.Wired or Placement.Optional) when !expected.Shared && port.Access == expected.Access
                    && (port.Access, port.Variability) is (Access.Twig, AccessVariability.ItemsAndTwigs)
                        or (Access.Tree, AccessVariability.ItemsAndTrees or AccessVariability.TwigsAndTrees or AccessVariability.ItemsAndTwigsAndTrees) => None,
                (_, Placement.Wired or Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport) =>
                    port.Access == expected.Access && port.Variability is AccessVariability.None
                        ? None
                        : Some<Error>(Fault.Of(RhinoReason.Mismatched, (side, port.Key, expected.Access, port.Access, port.Variability))),
            }).Somes()
            + toSeq(parameters.SelectMany(port => port.Formerly.Prepend(port.Key).Distinct().Select(key => (Key: key, Port: port.Key)))
                .GroupBy(static row => row.Key)
                .Where(static group => group.Select(static row => row.Port).Distinct().Skip(1).Any())
                .Select(group => (Error)Fault.Of(RhinoReason.Repeated, (side, group.Key, toSeq(group.Select(static row => row.Port)).Strict()))));

    private static Seq<Port> Coded(Seq<Port> ports) {
        Port[] ordered = [.. ports.OrderBy(static port => port.Nomen.Name, StringComparer.OrdinalIgnoreCase)];
        FrozenDictionary<Port, string> codes = ordered.Select((port, index) => {
            string name = port.Nomen.Name;
            int prior = index == 0 ? 0 : Prefix(ordered[index - 1].Nomen.Name, name);
            int next = index == ordered.Length - 1 ? 0 : Prefix(ordered[index + 1].Nomen.Name, name);
            return (port, Code: name[..Math.Min(name.Length, Math.Max(prior, next) + 1)]);
        }).ToFrozenDictionary(static row => row.port, static row => row.Code, ReferenceEqualityComparer.Instance);
        return ports.Map(port => port with {
            Origin = port.Key,
            Code = codes[port],
        }).Strict();

        static int Prefix(string neighbour, string name)
            => Enumerable.Range(1, Math.Min(neighbour.Length, name.Length))
                .TakeWhile(length => name.AsSpan(0, length).Equals(neighbour.AsSpan(0, length), StringComparison.OrdinalIgnoreCase)).Count();
    }

    private static Option<Type> Argument(Type type, Type definition)
        => Conversions.Present(type.IsConstructedGenericType && type.GetGenericTypeDefinition() == definition, type).Map(static held => held.GenericTypeArguments[0]);

    private static bool Carrier(Type type)
        => type.IsConstructedGenericType && type.GetGenericTypeDefinition() is var definition
            && (definition == typeof(Pear<>) || definition == typeof(Twig<>) || definition == typeof(Tree<>) || definition == typeof(Tagged<,>));

    private static Port<T> Leaf<T>(Slot slot, Access access, Requirement requirement, Wire wire) where T : notnull {
        Option<T> fallback = slot.Fallback.Bind(held => held switch {
            T value => Some(value),
            Option<T> option when !wire.CanInitialize => option,
            _ => None,
        });
        return new() {
            Key = slot.Named(typeof(T)),
            Nomen = new Nomen(
                slot.Title.IfNone(() => Naming.Format<T>(access is Access.Item ? GrammarNumber.Singular : GrammarNumber.Plural, GrammarArticle.None, GrammarCasing.Upper)),
                slot.Help.IfNone(() => Naming.Format<T>(GrammarNumber.Singular, GrammarArticle.None, GrammarCasing.Upper))),
            Code = slot.Named(typeof(T)).ToString(),
            Access = access,
            Requirement = requirement,
            Wire = wire,
            Default = fallback,
            Initial = slot.Fallback.Bind(held => (access, held) switch {
                (_, Tree<T> tree) => Some(tree),
                (Access.Item, Pear<T> pear) => Some(Garden.TreeFromPears([pear])),
                (Access.Item, Option<T> option) when wire.CanInitialize => option.Map(static value => Garden.TreeFromList([value])),
                (Access.Twig, Twig<T> twig) => Some(Garden.TreeFromTwigs<T>([twig])),
                (Access.Twig, IEnumerable<T> items) => Some(Garden.TreeFromList(items)),
                (Access.Twig, IEnumerable<Option<T>> items) => Some(Garden.TreeFromPears(items.Select(static item =>
                    item.Map(static value => Garden.Pear(value)).ValueUnsafe()))),
                (Access.Tree, IEnumerable<Seq<T>> branches) => Some(Garden.TreeFromTwigs(branches.Select(static branch => Garden.TwigFromList(branch)))),
                _ => None,
            }),
            Hint = slot.Range.Bind(range => Port.Bounds(range.Low, range.High, fallback)),
            MemberPaths = slot.Path.IsEmpty ? [] : [slot.Path],
        };
    }

    private static Option<Wire> Wired<T>(Side side) where T : notnull
        => TypeDefinition.Declared(typeof(T)).Map(static _ => (Wire)new Wire<T>())
            || Conversions.Present(Wire.IsStandard(typeof(T)), unit).Map(static _ => (Wire)new Wire<T>())
            || HostValues.For(side, typeof(T));

    private static Seq<string> CaseIds(StateShape.Cases cases)
        => cases.Source is PolyType.Abstractions.IUnionTypeShape union
            ? toSeq(union.UnionCases).Map(static held => held.Name).Strict()
            : cases.Variants.Map(static variant => variant.Shape.Type.Name).Strict() is var shortNames
                && shortNames.ToImmutableHashSet(StringComparer.Ordinal).Count == shortNames.Count
                ? shortNames
                : cases.Variants.Map(static variant => variant.Shape.Type.FullName ?? variant.Shape.Type.Name).Strict();

    private static Wire<int> Choices(StateShape.Cases cases) {
        Seq<string> ids = CaseIds(cases);
        return new() {
            Presets = cases.Variants.Map((variant, index) => new Preset<int>(ids[index], variant.Name, index)).Strict(),
        };
    }

    internal static Seq<Port> Placed(Seq<Port> ports, Placement.Optional placement) => ports.Map(port => port with { Placement = placement, Requirement = Requirement.MayBeMissing }).Strict();

    private static Seq<Port> Grouped(Slot slot, Seq<Port> ports)
        => slot.Group
            .Map(category => ports.Map(port => port.Placement switch {
                Placement.Wired => port with { Placement = new Placement.Optional(category) { Hidden = false } },
                Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport => port,
            }).Strict())
            .IfNone(ports);

    private static bool Clashing(Seq<Inlet> inlets)
        => inlets.Bind(static inlet => inlet.Ports).GroupBy(static port => port.Key)
            .Any(static group => group.Select(static port => (port.Wire.Item, port.Access)).Distinct().Skip(1).Any());

    internal static Fault<RhinoReason> Missing(Slot slot, Type type) => Fault.Of(RhinoReason.Missing, (slot.Named(type), type));

    // --- [INPUTS]

    private static Inlet Supplied(Type type, Slot slot)
        => s_contexts.Find(type).IfNone(() => type switch {
            var held when held == typeof(Indexing) => Indexed(slot),
            var held when held.IsAssignableTo(typeof(IPinned)) => StateShape.Of(held).Read(new Pinning()),
            var held => Argument(held, typeof(Seq<>)).Bind(static element => Argument(element, typeof(Iteration<>))).Match(
                Some: whole => StateShape.Of(whole).Read(new Opening.Whole(slot)),
                None: () => Argument(held, typeof(Once<>)).Match(
                    Some: once => StateShape.Of(once).Read(new Opening.Kept(slot)),
                    None: () => StateShape.Of(held).Read(new Opening.Plain(slot)))),
        });

    private sealed record Pinning : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull
            => StateShape.Of<T>().Built<T>(static _ => None)
                .Bind(static value => Conversions.Cast<IPinned>(value))
                .Map(static pin => new Inlet([], at => pin.Read(at)) { Pins = [pin.Id] })
                .IfFail(Inlet.Failed);
    }

    private static Inlet Indexed(Slot slot) {
        Port<int> port = Leaf<int>(slot, Access.Twig, Requirement.MustExist,
            new Wire<int> { Source = Some<Func<Port, Parameter<int>>>(static held => new IntegerParameter(held.Nomen, held.Access) { IsIndex = true }) });
        return new([port], at => {
            Port bound = at.Ports.Bound(Side.Input, port);
            return from index in at.Located(bound, Side.Input)
                   from held in bound.Read(at)
                   from twig in Conversions.Cast<Twig<int>>(held, bound.Key)
                   select (object?)new Indexing(toSeq(twig.NonNullItems).Strict(), at.Access.GetIndexing(index));
        });
    }

    private static Inlet Iterations<T>(Slot slot) where T : notnull {
        Inlet inlet = Shaped<T>(slot);
        return inlet with {
            Iteration = Some(typeof(T)),
            Read = at => at.Iterations
                .Traverse(peer => inlet.Read(peer).Bind(value => Conversions.Cast<T>(value, typeof(T))).Map(value => new Iteration<T>(value, peer)))
                .As().Map(static object? (rows) => rows),
        };
    }

    private static Inlet Shaped<T>(Slot slot) where T : notnull
        => Wired<T>(Side.Input).Match(
            Some: wire => Single<T>(slot, wire, Access.Item, Requirement.MustExist,
                static held => Conversions.Cast<Pear<T>>(held, typeof(T)).Map(static object? (pear) => pear.Item)),
            None: () => slot.Holds(typeof(T))
                ? Inlet.Failed(slot.Repeated(typeof(T)))
                : Carrier(typeof(T))
                    ? StateShape.Of(typeof(T).GenericTypeArguments[0]).Read(new Opening.Carried(slot, typeof(T)))
                    : StateShape.Of<T>() switch {
                        StateShape.Maybe { Inner: var inner } => inner.Read(new Opening.Carried(slot, typeof(T))),
                        StateShape.Sequence { Element: var element } => element.Read(new Collection<T>(slot)),
                        StateShape.Mapping map => Mapped(slot, map),
                        StateShape.Record record => Recorded<T>(slot.Within(typeof(T)), record.Stored),
                        StateShape.Choice => Single<T>(slot, Selected<T>(slot.Named(typeof(T))), Access.Item, Requirement.MustExist,
                            static held => Conversions.Cast<Pear<T>>(held, typeof(T)).Map(static object? (pear) => pear.Item)),
                        StateShape.Cases { HasPayloads: true } cases => Unioned<T>(slot.Within(typeof(T)), cases),
                        StateShape.Cases cases => Cased<T>(slot.Within(typeof(T)), cases),
                        StateShape.Value => Argument(typeof(T), typeof(Func<>))
                            .Map(options => StateShape.Of(options).Read(new Opening.Optioned(slot)))
                            .IfNone(() => Inlet.Failed(Missing(slot, typeof(T)))),
                    });

    private static Inlet Carried<T>(Slot slot, Type carrier) where T : notnull
        => Wired<T>(Side.Input).Map(wire => (carrier.IsConstructedGenericType ? carrier.GetGenericTypeDefinition() : carrier) switch {
                var kind when kind == typeof(Pear<>) => Single<T>(slot, wire, Access.Item, Requirement.MustExist, static Fin<object?> (held) => held),
                var kind when kind == typeof(Option<>) => Single<T>(slot, wire, Access.Item, Requirement.MayBeMissing,
                    static Fin<object?> (held) => Optional(held as Pear<T>).Map(static pear => pear.Item)),
                var kind when kind == typeof(Tagged<,>) => Single<T>(slot, wire, Access.Item, Requirement.MustExist,
                    held => Conversions.Cast<Pear<T>>(held, typeof(T)).Bind(pear => StateShape.Of(carrier.GenericTypeArguments[1]).Read(new Tagging<T>(pear)))),
                var kind when kind == typeof(Tree<>) => Single<T>(slot, wire, Access.Tree, Requirement.MayBeMissing, static Fin<object?> (held) => held),
                var kind when kind == typeof(Twig<>) => Single<T>(slot, wire, Access.Twig, Requirement.MayBeMissing, static Fin<object?> (held) => held),
                _ => Inlet.Failed(Missing(slot, carrier)),
            }).IfNone(() => Inlet.Failed(Missing(slot, typeof(T))));

    private sealed record Collection<TCollection>(Slot Slot) : IShapeReader<Inlet> where TCollection : notnull {
        public Inlet Read<T>() where T : notnull
            => Wired<T>(Side.Input).Match(
                Some: wire => typeof(TCollection) == typeof(Seq<T>)
                    ? Items<T>(wire, static values => values)
                    : StateShape.Collection<TCollection, T>().Bind(static form => form.Made)
                        .Map(make => Items<T>(wire, values => make(values)))
                        .IfNone(() => Inlet.Failed(Missing(Slot, typeof(TCollection)))),
                None: () => StateShape.Of<T>() switch {
                    StateShape.Sequence { Element: var inner } => inner.Read(new Opening.Nested(Slot, typeof(TCollection))),
                    StateShape.Maybe { Inner: var inner } when Argument(typeof(T), typeof(Option<>)).IsSome => inner.Read(new OptionalCollection<TCollection>(Slot)),
                    StateShape.Record record when typeof(TCollection) == typeof(Seq<T>) => Rows<T>(Slot, record.Stored),
                    StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Mapping or StateShape.Maybe
                        => Inlet.Failed(Missing(Slot, typeof(TCollection))),
                });

        private Inlet Items<T>(Wire wire, Func<Seq<T>, object> make) where T : notnull
            => Single<T>(Slot, wire, Access.Twig, Requirement.MayBeMissing, held => Conversions.Cast<Twig<T>>(held, Slot.Key)
                .Map(object? (twig) => make(toSeq(twig.NonNullItems).Strict())));
    }

    private sealed record OptionalCollection<TCollection>(Slot Slot) : IShapeReader<Inlet> where TCollection : notnull {
        public Inlet Read<T>() where T : notnull
            => (from wire in Wired<T>(Side.Input)
                from make in typeof(TCollection) == typeof(Seq<Option<T>>)
                    ? Some<Func<Seq<Option<T>>, object>>(static values => values)
                    : StateShape.Collection<TCollection, Option<T>>().Bind(static form => form.Made)
                        .Map(static build => new Func<Seq<Option<T>>, object>(values => build(values)))
                select Single<T>(Slot, wire, Access.Twig, Requirement.MayBeMissing, held => Conversions.Cast<Twig<T>>(held, Slot.Key)
                    .Map(object? (twig) => make(toSeq(twig.Pears).Map(static pear => Optional(pear).Map(static item => item.Item)).Strict()))))
                .IfNone(() => Inlet.Failed(Missing(Slot, typeof(TCollection))));
    }

    private static Inlet Nested<T>(Slot slot, Type carrier) where T : notnull
        => Wired<T>(Side.Input).Filter(_ => carrier == typeof(Seq<Seq<T>>))
            .Map(wire => Single<T>(slot, wire, Access.Tree, Requirement.MayBeMissing, static held => Conversions.Cast<Tree<T>>(held, typeof(T))
                .Map(static object? (tree) => toSeq(tree.AllTwigs).Map(static twig => toSeq(twig.NonNullItems).Strict()).Strict())))
            .IfNone(() => Inlet.Failed(Missing(slot, carrier)));

    private static Inlet Column<T>(Slot slot) where T : notnull
        => Wired<T>(Side.Input).Match(
            Some: wire => Single<T>(slot, wire, Access.Twig, Requirement.MayBeMissing, static held => Conversions.Cast<Twig<T>>(held, typeof(T))
                .Map(static object? (twig) => toSeq(twig.Pears).Map(static object? (pear) => pear is null ? null : pear.Item).Strict())),
            None: () => StateShape.Of<T>() switch {
                StateShape.Sequence { Element: var inner } => inner.Read(new Opening.Branched(slot, typeof(T))),
                StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Mapping or StateShape.Maybe
                    => Inlet.Failed(Missing(slot, typeof(T))),
            });

    private static Inlet Branched<T>(Slot slot, Type carrier) where T : notnull
        => Wired<T>(Side.Input).Filter(_ => carrier == typeof(Seq<T>))
            .Map(wire => Single<T>(slot, wire, Access.Tree, Requirement.MayBeMissing, static held => Conversions.Cast<Tree<T>>(held, typeof(T))
                .Map(static object? (tree) => toSeq(tree.AllTwigs).Map(static object? (twig) => toSeq(twig.NonNullItems).Strict()).Strict())))
            .IfNone(() => Inlet.Failed(Missing(slot, carrier)));

    private static Inlet Rows<T>(Slot slot, Seq<StateMember> members) where T : notnull {
        HashMap<Key, int> indices = toHashMap(members.Map(static (member, index) => (member.Key, index)));
        return Zipped(slot, members.Map(member => member.Shape.Read(new Opening.Column(slot.Under(member)))).Strict(),
            cells => StateShape.Of<T>().Built<T>(member => indices.Find(member.Key).Bind(index => Optional(cells[index]))),
            static rows => rows);
    }

    private static Inlet Mapped(Slot slot, StateShape.Mapping map)
        => Zipped(slot,
            [map.Index.Read(new Opening.Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Key)))),
             map.Element.Read(new Opening.Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Value))))],
            cells => (Conversions.Required(cells[0], subject: map.Index.Type), Conversions.Required(cells[1], subject: map.Element.Type))
                .Apply(static (object Key, object? Value) (key, value) => (key, value)).As(),
            rows => map.Indexed.FromEntries(rows).Map(static object? (value) => value));

    private static Inlet Zipped<TRow>(Slot slot, Seq<Inlet> columns, Func<Seq<object?>, Fin<TRow>> row, Func<Seq<TRow>, Fin<object?>> whole)
        => new(columns.Bind(static column => column.Ports).Strict(), at =>
            from read in columns.Traverse(column => column.Read(at).Bind(held => Conversions.Cast<Seq<object?>>(held, slot.Named(typeof(TRow))))).As()
            let counts = read.Map(static cells => cells.Count).Strict()
            from matched in Fault.Unless(counts.Distinct().Count <= 1, RhinoReason.Mismatched, (slot.Named(typeof(TRow)), counts))
            from rows in toSeq(read.Map(static IEnumerable<object?> (cells) => cells).Transpose()).Traverse(cells => row(toSeq(cells).Strict())).As()
            from made in whole(rows)
            select made) {
            Errors = columns.Bind(static column => column.Errors).Strict(),
        };

    private static Inlet Recorded<T>(Slot slot, Seq<StateMember> members) where T : notnull {
        HashMap<Key, (double Low, double High)> bounds = Ranges<T>.Bounds(slot.Fallback);
        Seq<(StateMember Member, Inlet Inlet)> parts = members
            .Map(member => (member, member.Shape.Read(new Opening.Plain(slot.Under(member, bounds.Find(member.Key))))))
            .Strict();
        return new(Grouped(slot, parts.Bind(static part => part.Inlet.Ports)), at => parts
                .Traverse(part => part.Inlet.Read(at).Map(value => (part.Member.Key, Value: Optional(value))))
                .As()
                .Map(static values => toHashMap(values))
                .Bind(values => StateShape.Of<T>().Built<T>(member => values.Find(member.Key).Bind(static held => held)))
                .Bind(made => Ranges<T>.Rules.FoldM(made, (held, rule) => rule(at.Access, held)).As())
                .Map(static object? (made) => made)) {
            Errors = parts.Bind(static part => part.Inlet.Errors).Strict(),
        };
    }

    private static Wire<T> Selected<T>(Name key) where T : notnull {
        Seq<Preset<T>> presets = DerivedDefaults<T>.Presets;
        Seq<T> choices = presets.Map(static preset => preset.Value).Strict();
        return new Wire<int> { Presets = presets.Map(static (preset, index) => new Preset<int>(preset.Name, preset.Info, index)).Strict() }.Map(
            index => Conversions.Within(index, choices.Count).Map(_ => choices[index]),
            value => Conversions.Present(choices.IndexOf(value)).ToFin(Fault.Of(RhinoReason.Missing, (key, value)))) with { Presets = presets };
    }

    private static Inlet Cased<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Seq<string> ids = CaseIds(cases);
        Option<(int Index, object Payload)> preferred = slot.Fallback.Bind(cases.Unmarshal);
        Slot OfCase(int index, bool separate) => (separate ? slot.Under(typeof(T), ids[index]) : slot) with {
            Fallback = preferred.Filter(held => held.Index == index).Map(static held => held.Payload),
        };
        Seq<Inlet> shared = cases.Variants.Map((variant, index) => Variant(OfCase(index, variant.Shape is not StateShape.Record), cases, index)).Strict();
        Seq<Inlet> variants = Clashing(shared) switch {
            true => cases.Variants.Map((_, index) => Variant(OfCase(index, separate: true), cases, index)).Strict(),
            false => shared,
        };
        int selected = preferred.Map(static row => row.Index).IfNone(0);
        Inlet chooser = Single<int>(
            slot with { Key = Some(key), Fallback = Some<object>(selected), Range = None },
            Choices(cases),
            Access.Item,
            Requirement.MustExist,
            static held => Conversions.Cast<Pear<int>>(held, typeof(int)).Map(static object? (pear) => pear.Item));
        Seq<Port> ports = toSeq(variants
                .Map((inlet, index) => inlet.Ports.Map(port => (Port: port, Index: index)))
                .Bind(static held => held)
                .GroupBy(static row => row.Port.Key)
                .Select(group => {
                    Port offered = group.FirstOrDefault(row => row.Index == selected).Port ?? group.First().Port;
                    Placement.Optional placement = offered.Placement as Placement.Optional ?? new Placement.Optional(slot.Category(typeof(T)));
                    return offered with {
                        MemberPaths = toSeq(group.SelectMany(static row => row.Port.MemberPaths)).Distinct().Strict(),
                        Cases = toSeq(group.SelectMany(row => row.Port.Cases.IsEmpty
                            ? Seq(Seq((key, row.Index)))
                            : row.Port.Cases.Map(branch => branch.Add((key, row.Index))))).Distinct().Strict(),
                        CaseVisibility = group.Any(static row => row.Port.CaseVisibility || row.Port.Placement is not Placement.Optional { Hidden: true }),
                        Placement = placement with { Hidden = !group.Any(row => row.Index == selected && row.Port.Placement is not Placement.Optional { Hidden: true }) },
                        Requirement = Requirement.MayBeMissing,
                    };
                }))
            .Strict();
        return new(chooser.Ports + ports, at => chooser.Read(at)
                .Bind(held => Conversions.Cast<int>(held, key))
                .Bind(index => Conversions.Within(index, variants.Count)
                    .MapFail(_ => Fault.Of(RhinoReason.OutOfRange, (key, index)))
                    .Bind(_ => variants[index].Read(at))
                    .Bind(payload => Optional(payload).Bind(held => cases.Marshal(index, held)).ToFin(Fault.Of(RhinoReason.Mismatched, (key, index))))
                    .Map(static object? (made) => made))) {
            Errors = variants.Bind(static variant => variant.Errors).Strict(),
        };
    }

    private static Inlet Variant(Slot slot, StateShape.Cases cases, int index)
        => (cases.Variants[index].Shape, cases.Instances.Find(instance => cases.Unmarshal(instance).Exists(row => row.Index == index))) switch {
            (StateShape.Record { Members.IsEmpty: true } or StateShape.Value, { IsSome: true } instance)
                => new Inlet([], _ => instance.ToFin(Fault.Of(RhinoReason.Missing, cases.Variants[index].Shape.Type)).Map(static object? (held) => held)),
            (StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe, _)
                => cases.Variants[index].Shape.Read(new Opening.Plain(slot)),
        };

    private static Inlet Unioned<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Seq<string> ids = CaseIds(cases);
        Seq<Inlet> payloads = cases.Variants.Map((variant, index) => variant.Shape.Read(new Opening.Payload(slot.Under(typeof(T), ids[index])))).Strict();
        return new(Placed(payloads.Bind(static payload => payload.Ports), new Placement.Optional(slot.Category(typeof(T))) { Hidden = false }), at => payloads
                .Traverse(payload => payload.Read(at))
                .As()
                .Bind(Fin<object?> (values) => values.Choose((index, value) => Optional(value).Map(held => (Index: index, Payload: held))) switch {
                    { Count: 1 } single => cases.Marshal(single[0].Index, single[0].Payload)
                        .ToFin(Fault.Of(RhinoReason.Mismatched, (key, single[0].Payload.GetType()))).Map(static object? (made) => made),
                    { IsEmpty: true } => slot.Fallback.ToFin(Fault.Of(RhinoReason.Missing, key)).Map(static object? (held) => held),
                    var many => Fault.Of(RhinoReason.Repeated, (key, many.Map(static row => row.Index))),
                })) {
            Errors = payloads.Bind(static payload => payload.Errors).Strict(),
        };
    }

    private static Inlet Payload<T>(Slot slot) where T : notnull
        => Wired<T>(Side.Input).Match(
            Some: wire => Single<T>(slot, wire, Access.Item, Requirement.MayBeMissing,
                static held => Optional(held as Pear<T>).Match(Some: static object? (pear) => pear.Item, None: static () => null)),
            None: () => Inlet.Failed(Missing(slot, typeof(T))));

    private static Inlet Single<T>(Slot slot, Wire wire, Access access, Requirement requirement, Func<object?, Fin<object?>> shaped) where T : notnull {
        Port<T> port = Leaf<T>(slot, access, requirement, wire);
        return new([port], at => at.Ports.Bound(Side.Input, port).Read(at).Bind(shaped));
    }

    // --- [OUTPUTS]

    private static Outlet Resulted<T>(Slot slot, Seq<string?> names, Option<Type> whole) where T : notnull
        => typeof(T) switch {
            var type when type == typeof(Unit) => new([], static (_, _) => unit),
            { IsConstructedGenericType: true } type when type.GetGenericTypeDefinition() is var kind
                && (kind == typeof(IO<>) || kind == typeof(Fin<>) || kind == typeof(Reported<>))
                => StateShape.Of(type.GenericTypeArguments[0]).Read(new Emitting.Wrapped(slot, names, whole)),
            { IsConstructedGenericType: true } type when type.GetGenericTypeDefinition() == typeof(Previewed<>)
                => StateShape.Of(type.GenericTypeArguments[0]).Read(new Emitting.Preview(slot, names, whole)),
            var type when whole.IsSome => StateShape.Of<T>() is StateShape.Sequence sequence
                ? Distributed(sequence.Element.Read(new Emitting.Result(slot, names)), type)
                : Outlet.Failed(Fault.Of(RhinoReason.Mismatched, (whole, type))),
            { IsValueType: true, IsConstructedGenericType: true } when StateShape.Of<T>().Source is PolyType.Abstractions.IObjectTypeShape { IsTupleType: true } tuple
                => Tupled(slot, tuple, names),
            _ => Emitted<T>(slot),
        };

    private static Outlet Wrapped<T>(Slot slot, Seq<string?> names, Option<Type> whole) where T : notnull {
        Outlet inner = Resulted<T>(slot, names, whole);
        return inner with {
            Write = (at, value) => (value switch {
                IO<T> effect => effect.RunSafe(at.Environment),
                Fin<T> result => result,
                Reported<T> reported => at.Notify(reported.Notices).RunSafe(at.Environment).Map(_ => reported.Value),
                _ => Fault.Of(RhinoReason.Mismatched, (typeof(T), value?.GetType())),
            }).Bind(held => inner.Write(at, held)),
        };
    }

    private static Outlet Previewed<T>(Slot slot, Seq<string?> names, Option<Type> whole) where T : notnull {
        Outlet inner = Resulted<T>(slot, names, whole);
        return inner with {
            HasPreview = true,
            Write = (at, value) => Conversions.Cast<Previewed<T>>(value, slot.Key)
                .Bind(preview => inner.Write(at, preview.Value).Map(_ => at.Preview(preview.Draw))),
        };
    }

    private static Outlet Distributed(Outlet item, Type type)
        => item with {
            Write = (at, value) =>
                from sequence in Conversions.Cast<IEnumerable>(value, type)
                let rows = toSeq(sequence.Cast<object?>()).Strict()
                from matched in Fault.Unless(rows.Count == at.Iterations.Count, RhinoReason.Mismatched, (type, at.Iterations.Count, rows.Count))
                from written in at.Iterations.Zip(rows).Traverse(row => item.Write(row.First, row.Second)
                    .MapFail(error => Fault.Of(RhinoReason.Failed, type, row.First.Index, error))).As()
                select unit,
        };

    private static Outlet Tupled(Slot slot, PolyType.Abstractions.IObjectTypeShape tuple, Seq<string?> names) {
        Seq<(int Index, Outlet Outlet)> parts = toSeq(tuple.Properties).Map((property, index) => {
            string name = names.At(index).Bind(Optional).IfNone(property.Name);
            return (index, StateShape.Of(property.PropertyType.Type).Read(new Emitting.Result(slot.Under(tuple.Type, name))));
        }).Strict();
        return new(parts.Bind(static part => part.Outlet.Ports).Strict(), (at, value) => Conversions.Cast<ITuple>(value, tuple.Type)
                .Bind(values => parts.Traverse(part => part.Outlet.Write(at, values[part.Index])).As())
                .Map(static _ => unit)) {
            Errors = parts.Bind(static part => part.Outlet.Errors).Strict(),
            HasPreview = parts.Exists(static part => part.Outlet.HasPreview),
        };
    }

    private static Outlet Emitted<T>(Slot slot) where T : notnull
        => Wired<T>(Side.Output).Match(
            Some: wire => Out<T>(slot, wire, Access.Item, static Fin<object?> (held) => held),
            None: () => slot.Holds(typeof(T))
                ? Outlet.Failed(slot.Repeated(typeof(T)))
                : typeof(T).IsAssignableTo(typeof(Shapes))
                    ? Shaping<T>(slot, StateShape.Of<T>())
                    : Carrier(typeof(T))
                        ? StateShape.Of(typeof(T).GenericTypeArguments[0]).Read(new Emitting.Carried(slot, typeof(T)))
                        : StateShape.Of<T>() switch {
                            StateShape.Maybe { Inner: var inner } => inner.Read(new Emitting.Carried(slot, typeof(T))),
                            StateShape.Sequence { Element: var element } => element.Read(new Emitting.Listed(slot, typeof(T))),
                            StateShape.Mapping map => PairsOut(slot, map),
                            StateShape.Record { Members: var members } => Membered(slot.Within(typeof(T)), members),
                            StateShape.Choice => Out<T>(slot, Selected<T>(slot.Named(typeof(T))), Access.Item, static Fin<object?> (held) => held),
                            StateShape.Cases { HasPayloads: true } cases => UnionedOut<T>(slot.Within(typeof(T)), cases),
                            StateShape.Cases cases => CasedOut<T>(slot.Within(typeof(T)), cases),
                            StateShape.Value => Outlet.Failed(Missing(slot, typeof(T))),
                        });

    private static Outlet EmittedCarried<T>(Slot slot, Type carrier) where T : notnull
        => Wired<T>(Side.Output).Map(wire => (carrier.IsConstructedGenericType ? carrier.GetGenericTypeDefinition() : carrier) switch {
            var kind when kind == typeof(Pear<>) => Out<T>(slot, wire, Access.Item, static Fin<object?> (held) => held),
            var kind when kind == typeof(Option<>) => Out<T>(slot, wire, Access.Item,
                static held => Conversions.Cast<Option<T>>(held, typeof(T)).Map(static option => option.Match(Some: static object? (value) => value, None: static () => null))),
            var kind when kind == typeof(Tagged<,>) => Out<T>(slot, wire, Access.Item,
                held => StateShape.Of(carrier.GenericTypeArguments[1]).Read(new Untagging<T>(held)).Map(static object? (pear) => pear)),
            var kind when kind == typeof(Tree<>) => Out<T>(slot, wire, Access.Tree, static Fin<object?> (held) => held),
            var kind when kind == typeof(Twig<>) => Out<T>(slot, wire, Access.Twig, static Fin<object?> (held) => held),
            _ => Outlet.Failed(Missing(slot, carrier)),
        }).IfNone(() => Outlet.Failed(Missing(slot, typeof(T))));

    private static Outlet EmittedListed<T>(Slot slot, Type carrier) where T : notnull
        => Argument(typeof(T), typeof(Fin<>))
            .Map(failed => StateShape.Of(failed).Read(new Emitting.Failed(slot)))
            .IfNone(() => Argument(typeof(T), typeof(Option<>))
                .Map(inner => StateShape.Of(inner).Read(new Emitting.OptionalItems(slot, carrier)))
                .IfNone(() => Wired<T>(Side.Output).Match(
                    Some: wire => Out<T>(slot, wire, Access.Twig, held => Conversions.Cast<IEnumerable<T>>(held, carrier)
                        .Map(static object? (items) => items)),
                    None: () => StateShape.Of<T>() switch {
                        StateShape.Sequence { Element: var inner } => inner.Read(new Emitting.Nested(slot)),
                        StateShape.Record { Members: var members } => RowsOut(slot, members),
                        StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Mapping or StateShape.Maybe
                            => Outlet.Failed(Missing(slot, typeof(T))),
                    })));

    private static Outlet EmittedOptional<T>(Slot slot, Type carrier) where T : notnull
        => Wired<T>(Side.Output).Map(wire => Out<T>(slot, wire, Access.Twig,
                held => Conversions.Cast<IEnumerable<Option<T>>>(held, carrier).Map(static object? (items) => items)))
            .IfNone(() => Outlet.Failed(Missing(slot, carrier)));

    private static Outlet EmittedNested<T>(Slot slot) where T : notnull
        => Wired<T>(Side.Output).Map(wire => Out<T>(slot, wire, Access.Tree, static held => Conversions.Cast<IEnumerable>(held, typeof(T))
                .Map(static object? (rows) => Garden.TreeFromTwigs(rows.Cast<IEnumerable<T>>().Select(static row => Garden.TwigFromList(row))))))
            .IfNone(() => Outlet.Failed(Missing(slot, typeof(T))));

    private static Outlet EmittedColumn<T>(Slot slot) where T : notnull
        => Wired<T>(Side.Output).Map(wire => Out<T>(slot, wire, Access.Twig, static held => Conversions.Cast<Seq<Option<object>>>(held, typeof(T))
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

    private static Outlet PairsOut(Slot slot, StateShape.Mapping map) {
        Outlet keys = map.Index.Read(new Emitting.Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Key))));
        Outlet values = map.Element.Read(new Emitting.Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Value))));
        return new(keys.Ports + values.Ports, (at, value) =>
            from dictionary in Conversions.Required(value, subject: slot.Key)
            from entries in map.Indexed.ToEntries(dictionary)
            let pairs = entries.Strict()
            from written in keys.Write(at, pairs.Map(static row => Some(row.Key)).Strict())
            from assigned in values.Write(at, pairs.Map(static row => Some(row.Value)).Strict())
            select unit) { Errors = keys.Errors + values.Errors };
    }

    private static Outlet Membered(Slot slot, Seq<StateMember> members) {
        Seq<(StateMember Member, Outlet Outlet)> parts = members.Filter(member => !slot.Holds(member.Shape.Type))
            .Map(member => (member, member.Shape.Read(new Emitting.Result(slot.Under(member))))).Strict();
        return new(Grouped(slot, parts.Bind(static part => part.Outlet.Ports)), (at, value) => Optional(value).ToFin(Fault.Of(RhinoReason.Missing, slot.Key))
                .Bind(record => parts.Traverse(part => part.Outlet.Write(at, part.Member.Held(record).ValueUnsafe())).As())
                .Map(static _ => unit)) {
            Errors = parts.Bind(static part => part.Outlet.Errors).Strict(),
            HasPreview = parts.Exists(static part => part.Outlet.HasPreview),
        };
    }

    private static Outlet CasedOut<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Seq<string> ids = CaseIds(cases);
        Seq<Outlet> variants = cases.Variants
            .Map((variant, index) => variant.Shape switch {
                StateShape.Record { Members.IsEmpty: true } or StateShape.Value when cases.Instances.Exists(instance => cases.Unmarshal(instance).Exists(row => row.Index == index))
                    => new Outlet([], static (_, _) => unit),
                StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe
                    => variant.Shape.Read(new Emitting.Result(slot.Under(typeof(T), ids[index]))),
            })
            .Strict();
        Outlet chooser = Out<int>(slot with { Key = Some(key), Range = None }, Choices(cases), Access.Item, static Fin<object?> (held) => held);
        return new(chooser.Ports + variants.Map((variant, index) => Placed(variant.Ports, new Placement.Optional(cases.Variants[index].Name))).Bind(static ports => ports),
            (at, value) => Optional(value)
                .Bind(cases.Unmarshal)
                .Bind(row => Conversions.Present(row.Index).Bind(variants.At).Map(variant => (Variant: variant, row.Index, row.Payload)))
                .ToFin(Fault.Of(RhinoReason.Mismatched, (key, value?.GetType())))
                .Bind(row => chooser.Write(at, row.Index).Bind(_ => row.Variant.Write(at, row.Payload)))) {
            Errors = variants.Bind(static variant => variant.Errors).Strict(),
            HasPreview = variants.Exists(static variant => variant.HasPreview),
        };
    }

    private static Outlet UnionedOut<T>(Slot slot, StateShape.Cases cases) where T : notnull {
        Name key = slot.Named(typeof(T));
        Seq<string> ids = CaseIds(cases);
        Seq<Outlet> payloads = cases.Variants.Map((variant, index) => variant.Shape.Read(new Emitting.Result(slot.Under(typeof(T), ids[index])))).Strict();
        return new(Placed(payloads.Bind(static payload => payload.Ports), new Placement.Optional(slot.Category(typeof(T))) { Hidden = false }), (at, value) => Optional(value)
                .Bind(cases.Unmarshal)
                .Bind(row => Conversions.Present(row.Index).Bind(payloads.At).Map(payload => (Outlet: payload, row.Payload)))
                .ToFin(Fault.Of(RhinoReason.Mismatched, (key, value?.GetType())))
                .Bind(row => row.Outlet.Write(at, row.Payload))) {
            Errors = payloads.Bind(static payload => payload.Errors).Strict(),
            HasPreview = payloads.Exists(static payload => payload.HasPreview),
        };
    }

    private static Outlet Failures<T>(Slot slot) where T : notnull
        => Wired<T>(Side.Output).Map(wire => {
            Port<T> port = Leaf<T>(slot, Access.Twig, Requirement.MayBeMissing, wire);
            return new Outlet([port], (at, value) =>
                from source in Conversions.Cast<IEnumerable<Fin<T>>>(value, port.Key)
                let results = toSeq(source).Strict()
                from notified in at.Notify(results.Choose(static (index, result) => result.Match(
                    Succ: static _ => Option<SolveNotice>.None,
                    Fail: error => Some(SolveNotice.Warning(error.Message, index.ToString(CultureInfo.InvariantCulture)))))).RunSafe(at.Environment)
                from written in Assigned(at, port, results.Map(static result => result.ToOption()).Strict())
                select unit);
        }).IfNone(() => Outlet.Failed(Missing(slot, typeof(T))));

    private static Outlet Shaping<T>(Slot slot, StateShape shape) where T : notnull {
        Port<GeometryBase> port = Leaf<GeometryBase>(slot.Under(typeof(Shapes), nameof(Shapes.Geometry)),
            Access.Twig, Requirement.MayBeMissing, new Wire<GeometryBase>());
        Outlet named = Membered(slot.Within(typeof(T)), shape switch {
            StateShape.Record { Source: PolyType.Abstractions.IObjectTypeShape source, Members: var members } when Argument(typeof(T), typeof(Batch<>)).IsNone
                => toSeq(source.Properties)
                    .Filter(static property => (property.MemberInfo switch {
                        PropertyInfo { GetMethod: { } getter } => getter.GetBaseDefinition().DeclaringType,
                        var member => member?.DeclaringType,
                    } ?? property.DeclaringType.Type) == typeof(T)
                        && property.Name is not nameof(Shapes<>.Only))
                    .Choose(property => members.Find(member => member.Key == new Key.Named(property.Name))).Strict(),
            StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        });
        return new([port, .. named.Ports], (at, value) =>
            from shapes in Conversions.Cast<Shapes>(value, slot.Named(typeof(T)))
            let warnings = shapes.Refusals.Map(static row => SolveNotice.Warning(row.Error.Message, row.Source.ToString(CultureInfo.InvariantCulture)))
            from notified in at.Notify(shapes.Findings.Map(static finding => SolveNotice.Remark(finding.ToString() ?? nameof(Finding))) + warnings).RunSafe(at.Environment)
            from geometry in Assigned(at, port, shapes.Geometry)
            from written in named.Write(at, shapes)
            select unit) { Errors = named.Errors };
    }

    private static Outlet Out<T>(Slot slot, Wire wire, Access access, Func<object?, Fin<object?>> shaped) where T : notnull {
        Port<T> port = Leaf<T>(slot with { Fallback = None }, access, Requirement.MayBeMissing, wire);
        return new([port], (at, value) => shaped(value).Bind(held => Assigned(at, port, held)));
    }

    private static Fin<Unit> Assigned(Solving at, Port port, object? value) {
        Port bound = at.Ports.Bound(Side.Output, port);
        return at.Located(bound, Side.Output).Bind(index => bound.Wire.Write(at, index, bound, value));
    }

    // --- [READERS]

    private closed record Opening : IShapeReader<Inlet> {
        public sealed record Plain(Slot Slot) : Opening;

        public sealed record Members(Slot Slot, Seq<StateMember> Stored) : Opening;

        public sealed record Whole(Slot Slot) : Opening;

        public sealed record Kept(Slot Slot) : Opening {
            private readonly ConditionalWeakTable<Grasshopper2.Doc.FleetingCustomData, Lazy<Fin<object?>>> _values = [];

            internal Inlet Shared<T>(Inlet inlet, string key) where T : notnull
                => inlet with {
                    Ports = inlet.Ports.Map(static port => port with { Shared = true }).Strict(),
                    Read = at => _values.GetOrAdd(at.Access.CustomData, data => new(() =>
                        data.Get(key, out Once<T> prior)
                            ? prior
                            : from value in inlet.Read(at)
                              from item in Conversions.Cast<T>(value, typeof(T))
                              let held = new Once<T>(item)
                              select fun(() => data.Set(key, held))().Return<object?>(held))).Value,
                    Errors = inlet.Errors + inlet.Ports.Filter(static port => port.Access is not Access.Tree)
                        .Map(static port => (Error)Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access))),
                };
        }

        public sealed record Carried(Slot Slot, Type Carrier) : Opening;

        public sealed record Nested(Slot Slot, Type Carrier) : Opening;

        public sealed record Column(Slot Slot) : Opening;

        public sealed record Branched(Slot Slot, Type Carrier) : Opening;

        public sealed record Optioned(Slot Slot) : Opening;

        public sealed record Payload(Slot Slot) : Opening;

        public Inlet Read<T>() where T : notnull
            => this switch {
                Plain { Slot: var slot } => Shaped<T>(slot),
                Members members => Recorded<T>(members.Slot.Within(typeof(T)), members.Stored),
                Whole { Slot: var slot } => Iterations<T>(slot),
                Kept kept => kept.Shared<T>(Shaped<T>(kept.Slot), $"{nameof(Once<>)}_{kept.Slot.Named(typeof(T))}"),
                Carried { Slot: var slot, Carrier: var carrier } => Carried<T>(slot, carrier),
                Nested { Slot: var slot, Carrier: var carrier } => Nested<T>(slot, carrier),
                Column { Slot: var slot } => Column<T>(slot),
                Branched { Slot: var slot, Carrier: var carrier } => Branched<T>(slot, carrier),
                Optioned { Slot: var slot } => OptionPorts.Of<T>(slot),
                Payload { Slot: var slot } => Payload<T>(slot),
            };
    }

    private closed record Emitting : IShapeReader<Outlet> {
        public sealed record Result(Slot Slot, Seq<string?> Names = default, Option<Type> Whole = default) : Emitting;

        public sealed record Wrapped(Slot Slot, Seq<string?> Names, Option<Type> Whole) : Emitting;

        public sealed record Preview(Slot Slot, Seq<string?> Names, Option<Type> Whole) : Emitting;

        public sealed record Carried(Slot Slot, Type Carrier) : Emitting;

        public sealed record Listed(Slot Slot, Type Carrier) : Emitting;

        public sealed record OptionalItems(Slot Slot, Type Carrier) : Emitting;

        public sealed record Nested(Slot Slot) : Emitting;

        public sealed record Column(Slot Slot) : Emitting;

        public sealed record Failed(Slot Slot) : Emitting;

        public Outlet Read<T>() where T : notnull
            => this switch {
                Result result => Resulted<T>(result.Slot, result.Names, result.Whole),
                Wrapped wrapped => Wrapped<T>(wrapped.Slot, wrapped.Names, wrapped.Whole),
                Preview preview => Previewed<T>(preview.Slot, preview.Names, preview.Whole),
                Carried { Slot: var slot, Carrier: var carrier } => EmittedCarried<T>(slot, carrier),
                Listed { Slot: var slot, Carrier: var carrier } => EmittedListed<T>(slot, carrier),
                OptionalItems { Slot: var slot, Carrier: var carrier } => EmittedOptional<T>(slot, carrier),
                Nested { Slot: var slot } => EmittedNested<T>(slot),
                Column { Slot: var slot } => EmittedColumn<T>(slot),
                Failed { Slot: var slot } => Failures<T>(slot),
            };
    }

    private sealed record Tagging<TItem>(Pear<TItem> Pear) : IShapeReader<Fin<object?>> where TItem : notnull {
        public Fin<object?> Read<T>() where T : notnull => Tagged.Of<TItem, T>(Pear).Map(static object? (tagged) => tagged);
    }

    private sealed record Untagging<TItem>(object? Value) : IShapeReader<Fin<Pear<TItem>>> where TItem : notnull {
        public Fin<Pear<TItem>> Read<T>() where T : notnull => Conversions.Cast<Tagged<TItem, T>>(Value, typeof(TItem)).Bind(static tagged => tagged.ToPear());
    }

    private sealed record Ranged<TState>(Property<TState> Leaf) : IShapeReader<Option<Func<IDataAccess, TState, Fin<TState>>>> where TState : notnull {
        public Option<Func<IDataAccess, TState, Fin<TState>>> Read<T>() where T : notnull
            => from typed in Optional(Leaf as Property<TState, T>)
               from write in typed.Write
               select new Func<IDataAccess, TState, Fin<TState>>((access, state) =>
                   (from value in typed.Read(state)
                    from domain in Optional(typed.Domain(state) as Domain<T>.Measured)
                    let nearest = domain.Nearest(value)
                    from error in nearest.Refusal
                    select write(state, nearest.At).Map(next => {
                        access.AddWarning($"{typed.Name} lies outside its range", error.Message);
                        return next;
                    })).IfNone(state));
    }

    private sealed record RangeBounds<TState>(Property<TState> Leaf, TState Seed) : IShapeReader<Option<(Key Key, (double Low, double High) Range)>> where TState : notnull {
        public Option<(Key Key, (double Low, double High) Range)> Read<T>() where T : notnull
            => from typed in Optional(Leaf as Property<TState, T>)
               from domain in Optional(typed.Domain(Seed) as Domain<T>.Measured)
               let scale = domain.Scale
               let range = scale.Usual.IfNone((scale.Signed ? -scale.High.At : scale.Low.At, scale.High.At))
               where double.IsFinite(range.Low) && double.IsFinite(range.High) && range.High > range.Low
               select (Leaf.Key, range);
    }

    private static class Ranges<T> where T : notnull {
        internal static Seq<Func<IDataAccess, T, Fin<T>>> Rules { get; } = Property.Derived<T>().Choose(static leaf => leaf.Open(new Ranged<T>(leaf))).Strict();

        internal static HashMap<Key, (double Low, double High)> Bounds(Option<object> fallback)
            => (fallback.Bind(static held => held is T typed ? Some(typed) : None) || StateShape.Of<T>().Built<T>(static _ => None).ToOption())
                .Map(static seed => toHashMap(Property.Derived<T>().Choose(leaf => leaf.Open(new RangeBounds<T>(leaf, seed))).DistinctBy(static row => row.Key)))
                .IfNone(HashMap<Key, (double Low, double High)>.Empty);
    }
}
