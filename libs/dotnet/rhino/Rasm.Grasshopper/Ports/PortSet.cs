using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using Grasshopper2.Components;
using Grasshopper2.Parameters;
using GrasshopperIO;
using Rasm.Grasshopper.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PortSet {
    private readonly Seq<Func<Solving, Fin<object?>>> _arguments;
    private readonly Func<object?[], object?> _solve;
    private readonly Func<Solving, object?, Fin<Unit>> _result;

    private PortSet(Delegate function, MethodInfo invoke, Seq<Inlet> inlets, Outlet outlet) {
        MethodInvoker call = MethodInvoker.Create(invoke);
        _arguments = inlets.Map(static inlet => inlet.Read).Strict();
        _solve = arguments => call.Invoke(function, arguments.AsSpan());
        _result = outlet.Write;
        Inputs = Coded(inlets.Bind(static inlet => inlet.Ports).Strict());
        Outputs = Coded(outlet.Ports);
        Unresolved = (inlets.Bind(static inlet => inlet.Errors) + outlet.Errors).Strict();
        Pins = inlets.Bind(static inlet => inlet.Pins).Strict();
        IsWhole = inlets.Exists(static inlet => inlet.Iteration.IsSome);
        Timed = inlets.Exists(static inlet => inlet.Timed);
        HasPreview = outlet.HasPreview;
    }

    public Seq<Port> Inputs { get; private init; }
    public Seq<Port> Outputs { get; private init; }
    public Seq<Error> Unresolved { get; private init; }
    internal bool IsWhole { get; }
    internal bool Timed { get; }
    internal bool HasPreview { get; }
    internal Seq<Guid> Pins { get; private init; }
    internal Seq<Port> Parameters { get; private init; }
    internal bool Variable { get; private init; }
    internal HashMap<Name, Seq<Seq<(Name Chooser, int Index)>>> CaseInputs { get; private init; }
    internal LanguageExt.HashSet<Name> CaseChoosers { get; private init; }
    private HashMap<(Side Side, Name Key), Port> Bindings { get; init; }

    // --- [CHANGES]

    private Seq<Port> On(Side side) => side switch { Side.Input => Inputs, Side.Output => Outputs };

    public Option<Port> Find(Side side, Name key) => On(side).Find(port => port.Key == key);

    public PortSet With<TState, T>(Expression<Func<TState, T>> member, Func<Port<T>, Port<T>> change) where T : notnull
        => With<T>(member, change);

    public PortSet With<T>(LambdaExpression member, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed((Inputs + Outputs).Filter(Matching(member)).OfType<Port<T>>(), change, member);

    public PortSet With<T>(Side side, Name key, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed(On(side).OfType<Port<T>>().Where(port => port.Key == key), change, (side, key, typeof(T)));

    public PortSet With(Side side, Name key, Func<Port, Port> change)
        => Changed(On(side).Filter(port => port.Key == key), change, (side, key));

    public PortSet With(Func<Port, bool> match, Func<Port, Port> change)
        => Changed((Inputs + Outputs).Filter(match), change, match);

    public PortSet With<T>(Func<Port<T>, bool> match, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed((Inputs + Outputs).OfType<Port<T>>().Where(match), change, (match, typeof(T)));

    private PortSet Changed<TPort>(IEnumerable<TPort> matches, Func<TPort, TPort> change, object subject) where TPort : Port
        => matches.ToDictionary<TPort, Port, Port>(static port => port, port => change(port) with {
            Origin = port.Origin, Shared = port.Shared, Cases = port.Cases, CaseVisibility = port.CaseVisibility, MemberPaths = port.MemberPaths,
        }, ReferenceEqualityComparer.Instance) switch {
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

    internal Fin<object?[]> Read(Solving at) => _arguments.Traverse(argument => argument(at)).As().Map(static values => values.ToArray());

    internal Fin<Unit> Apply(Solving at, object?[] arguments) => Try.lift(() => _result(at, _solve(arguments))).Run();

    // --- [DERIVATION]

    internal static Fin<PortSet> Of(Delegate function, Func<PortSet, PortSet> configure, Option<Side> expansion)
        => from invoke in Conversions.Required(function.GetType().GetMethod(nameof(Action.Invoke)), subject: function.GetType())
           let invoked = invoke.GetParameters()
           let declared = function.Method.GetParameters()
           let inlets = toSeq(invoked).Map(parameter => Inlet.Of(parameter.ParameterType,
               Slot.Parameter(parameter, declared.ElementAtOrDefault(^(invoked.Length - parameter.Position))), expansion.Contains(Side.Input))).Strict()
           let outlet = Outlet.Of(invoke, function.Method, inlets.Choose(static inlet => inlet.Iteration).Head, expansion.Contains(Side.Output))
           let signature = new PortSet(function, invoke, inlets, outlet)
           select configure(signature).Configured(signature);

    private PortSet Configured(PortSet signature) {
        HashMap<Name, Name> keys = toHashMap(Inputs.Map(static port => (port.Origin, port.Key)).DistinctBy(static row => row.Origin));
        Seq<Port> inputs = Inputs.Map(port => port with {
            Requirement = port.Access is Access.Item && port.HasDefault ? Requirement.MayBeMissing : port.Requirement,
            Cases = port.Cases.Map(branch => branch.Map(row => (keys.Find(row.Chooser).IfNone(row.Chooser), row.Index)).Strict()).Strict(),
        }).Strict();
        Seq<Port> parameters = Linked(inputs);
        Seq<Port> conditional = inputs.Filter(static port => port.CaseVisibility && port.Placement is Placement.Optional).Strict();
        return this with {
            Inputs = inputs,
            Parameters = parameters,
            Variable = parameters.Exists(static port => port.Placement is Placement.Repeated),
            CaseInputs = toHashMap(conditional.Map(static port => (port.Key, port.Cases)).DistinctBy(static row => row.Key)),
            CaseChoosers = toHashSet(conditional.Bind(static port => port.Cases.Bind(static branch => branch.Map(static row => row.Chooser)))),
            Pins = (Pins + (inputs + Outputs).Bind(static port => port.Pins)).Distinct().Strict(),
            Bindings = toHashMap((inputs.Map<((Side, Name), Port)>(static port => ((Side.Input, port.Origin), port))
                + Outputs.Map<((Side, Name), Port)>(static port => ((Side.Output, port.Origin), port))).DistinctBy(static row => row.Item1)),
            Unresolved = (Unresolved + Invalid(parameters, inputs, signature.Inputs, Side.Input) + Invalid(Outputs, Outputs, signature.Outputs, Side.Output)).Strict(),
        };
    }

    private static Seq<Port> Linked(Seq<Port> inputs) {
        ILookup<Name, Port> linked = inputs.SelectMany(static port => port.Placement is Placement.Viewport { Widget: var widget }
            ? widget.Ports(port).Select(link => (Owner: port.Key, Link: link)) : []).ToLookup(static row => row.Owner, static row => row.Link);
        FrozenSet<Name> aliases = linked.SelectMany(static links => links.SelectMany(static link => link.Formerly))
            .CountBy(static name => name).Where(static count => count.Value == 1).Select(static count => count.Key)
            .Except(inputs.SelectMany(static input => input.Formerly.Prepend(input.Key)))
            .Except(linked.SelectMany(static links => links.Select(static link => link.Key))).ToFrozenSet();
        return inputs.Bind(port => port.Placement switch {
            Placement.Panel or Placement.Pinned => Seq<Port>(),
            Placement.Viewport => Seq(port) + toSeq(linked[port.Key].Select(link => link with { Formerly = link.Formerly.Filter(aliases.Contains).Strict() })),
            Placement.Wired or Placement.Optional or Placement.Repeated => Seq(port),
        }).Strict();
    }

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
        (int Index, string Name)[] sorted = [.. ports.Map(static (port, index) => (index, Name: port.Nomen.Name.ToUpperInvariant())).OrderBy(static row => row.Name, StringComparer.Ordinal)];
        Dictionary<int, int> lengths = sorted.Select((row, index) => {
            int prior = index == 0 ? 0 : row.Name.AsSpan().CommonPrefixLength(sorted[index - 1].Name.AsSpan());
            int next = index == sorted.Length - 1 ? 0 : row.Name.AsSpan().CommonPrefixLength(sorted[index + 1].Name.AsSpan());
            return (row.Index, Length: int.Min(row.Name.Length, int.Max(prior, next) + 1));
        }).ToDictionary(static row => row.Index, static row => row.Length);
        return ports.Map((port, index) => port with { Code = port.Nomen.Name[..lengths[index]] }).Strict();
    }
}
