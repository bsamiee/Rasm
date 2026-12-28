using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using GrasshopperIO;
using PolyType.Abstractions;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Unicode;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PortSet {
    private sealed record Argument(Name Name, string Caption, Type State, Seq<Name> Origins, bool PerIteration) {
        internal string Id { get; } = new Key.Slot(Name.ToString()).Identifier;
    }

    private sealed record Binding<TArguments>(bool PerIteration, Func<Solving, Fin<object?>> Read, Func<Seq<object?>, object?> Joined, Setter<TArguments, object?> Set);

    internal Func<Solving, LanguageExt.Unit> Solve { get; }

    public Seq<Port> Inputs { get; private init; }
    public Seq<Port> Outputs { get; private init; }
    public Seq<Error> Unresolved => Issues + Conflicts;
    public bool IsWhole { get; private init; }
    public bool Timed { get; private init; }
    public bool HasPreview { get; init; }
    internal bool Refines { get; private init; }
    internal bool ReadsSolve { get; private init; }
    internal Seq<Port> Common { get; private init; }
    public Seq<Guid> Pins { get; private init; }
    public Seq<Port> Parameters { get; private init; }
    public bool Variable { get; private init; }
    private PortSet? Signature { get; init; }
    private Seq<Error> Issues { get; init; }
    private Seq<Error> Conflicts { get; init; }
    internal HashMap<Name, Seq<Seq<(Name Chooser, int Index)>>> CaseInputs { get; private init; }
    internal LanguageExt.HashSet<Name> CaseChoosers { get; private init; }
    internal Seq<WidgetSeat> Widgets { get; private init; }
    private Seq<Argument> Arguments { get; init; }
    private Seq<ViewportWidget> Handles { get; init; }
    private HashMap<(Side Side, Name Key), Port> Bindings { get; init; }

    private PortSet(Seq<Port> inputs, Seq<Port> outputs, Func<Solving, LanguageExt.Unit> solve)
        => (Inputs, Outputs, Solve) = (Coded(inputs), Coded(outputs), solve);

    // --- [LOOKUP]

    private Seq<Port> On(Option<Side> side) => side.Match(Some: selected => selected switch { Side.Input => Inputs, Side.Output => Outputs }, None: () => Inputs + Outputs);

    public Option<Port> Find(Side side, Name key) => On(side).Find(port => port.Key == key);

    public Seq<Port> Select(LambdaExpression member, Option<Side> side = default) => On(side).Filter(Matching(member));

    public Seq<Port<T>> Select<T>(Func<Port<T>, bool> match, Option<Side> side = default) where T : notnull
        => On(side).Choose(port => port is Port<T> typed && match(typed) ? Some(typed) : None);

    internal Port Bound(Side side, Port port) => Bindings.Find((side, port.Origin)).IfNone(port);

    // --- [CHANGES]

    public PortSet With<TState, T>(Expression<Func<TState, T>> member, Func<Port<T>, Port<T>> change) where T : notnull
        => With<T>(member, change);

    public PortSet With<T>(LambdaExpression member, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed(Select<T>(Matching(member)), change, member);

    public PortSet With<T>(Side side, Name key, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed(Select<T>(port => port.Key == key, side), change, (side, key, typeof(T)));

    public PortSet With(Side side, Name key, Func<Port, Port> change)
        => Changed(On(side).Filter(port => port.Key == key), change, (side, key));

    public PortSet With(Func<Port, bool> match, Func<Port, Port> change)
        => Changed((Inputs + Outputs).Filter(match), change, match);

    public PortSet With<T>(Func<Port<T>, bool> match, Func<Port<T>, Port<T>> change) where T : notnull
        => Changed(Select(match), change, (match, typeof(T)));

    private PortSet Changed<TPort>(IEnumerable<TPort> matches, Func<TPort, TPort> change, object subject) where TPort : Port
        => matches.ToDictionary<TPort, Port, Port>(static port => port, port => change(port) with {
            Origin = port.Origin,
            Shared = port.Shared,
            Cases = port.Cases,
            CaseVisibility = port.CaseVisibility,
            MemberPaths = port.MemberPaths,
        }, ReferenceEqualityComparer.Instance) switch {
            { Count: 0 } => this with { Issues = Issues.Add(Fault.Of(RhinoReason.Missing, subject)) },
            var changed => (this with {
                Inputs = Coded(Inputs.Map(port => changed.GetValueOrDefault(port, port))),
                Outputs = Coded(Outputs.Map(port => changed.GetValueOrDefault(port, port))),
            }).Configured(Signature),
        };

    internal PortSet Handled(Seq<ViewportWidget> widgets) => widgets.IsEmpty ? this : (this with { Handles = widgets }).Configured(Signature);

    private static Func<Port, bool> Matching(LambdaExpression member, Expression? body = null, Seq<string> path = default)
        => (body ?? member.Body) switch {
            MemberExpression { Expression: { } owner, Member.Name: var name } => Matching(member, owner, name.Cons(path)),
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked, Operand: var operand } => Matching(member, operand, path),
            ParameterExpression root when member.Parameters is [var parameter] && parameter == root => port => port.Reaches(root.Type, path),
            _ => static _ => false,
        };

    // --- [DERIVATION]

    public static PortSet Of(Seq<Port> inputs, Seq<Port> outputs, Func<Solving, IO<LanguageExt.Unit>> solve,
        Seq<Guid> pins = default, bool whole = false, bool timed = false) {
        PortSet declared = new(inputs, outputs, at => at.Finished(() => solve(at).RunSafe(at.Environment))) {
            Pins = pins, IsWhole = whole, Timed = timed, ReadsSolve = true,
        };
        return declared.BoundTo(declared);
    }

    public static Fin<PortSet> Of(Delegate function, Func<PortSet, PortSet>? configure = null, Option<Side> expansion = default)
        => Try.lift(() => Conversions.Cast<PortSet>(StateShape.Of(function.GetType()).Source.Accept(new Invocation(function, expansion)), function.GetType())
            .Map(signature => (configure?.Invoke(signature) ?? signature).BoundTo(signature))).Run();

    private sealed class Invocation(Delegate function, Option<Side> expansion) : TypeShapeVisitor {
        public override object VisitFunction<TFunction, TArgumentState, TResult>(IFunctionTypeShape<TFunction, TArgumentState, TResult> functionShape, object? state = null) {
            ParameterInfo[] declared = function.Method.GetParameters();
            IReadOnlyList<IParameterShape> parameters = functionShape.Parameters;
            Seq<(Slot Slot, Inlet Input)> slots = toSeq(parameters).Map(parameter =>
                Slot.Parameter(parameter, declared.ElementAtOrDefault(^(parameters.Count - parameter.Position))) switch {
                    var slot => (slot, Inlet.Of(parameter.ParameterType.Type, slot, expansion.Exists(static side => side is Side.Input))),
                }).Strict();
            Seq<Inlet> inlets = slots.Map(static row => row.Input).Strict();
            Seq<Argument> signature = slots.Zip(toSeq(parameters), static (row, parameter) => row.Input.Iteration.IfNone(parameter.ParameterType.Type) switch {
                var state => new Argument(row.Slot.Named(state), row.Slot.Category(state), state, row.Input.Ports.Map(static port => port.Origin).Strict(), row.Input.Iteration.IsSome),
            }).Strict();
            Outlet outlet = Outlet.Of(function, functionShape, inlets.Choose(static inlet => inlet.Iteration).Head, expansion.Exists(static side => side is Side.Output));
            Func<TArgumentState> start = functionShape.GetArgumentStateConstructor();
            MethodInvoker<TFunction, TArgumentState, TResult> invoke = functionShape.GetFunctionInvoker();
            bool whole = inlets.Exists(static inlet => inlet.Iteration.IsSome);
            (Seq<Binding<TArgumentState>> each, Seq<Binding<TArgumentState>> common) = toSeq(parameters).Map((parameter, index) => new Binding<TArgumentState>(
                !whole || inlets[index].Iteration.IsSome, Passed(signature[index].Id, inlets[index].Read), inlets[index].Joined,
                Conversions.Cast<Setter<TArgumentState, object?>>(parameter.Accept(this), parameter.Name).ThrowIfFail())).Strict().Partition(static binding => binding.PerIteration);
            return new PortSet(inlets.Bind(static inlet => inlet.Ports).Strict(), outlet.Ports, SolveAt) {
                Arguments = signature,
                Issues = (inlets.Bind(static inlet => inlet.Errors) + outlet.Errors).Strict(),
                Pins = inlets.Bind(static inlet => inlet.Pins).Strict(),
                IsWhole = whole,
                Timed = inlets.Exists(static inlet => inlet.Timed),
                HasPreview = outlet.HasPreview,
                Refines = outlet.Refines,
                ReadsSolve = toSeq(parameters).Exists(parameter =>
                    parameter.ParameterType.Type == typeof(Solving) || (outlet.Refines && parameter.ParameterType.Type == typeof(CancellationToken))),
            };

            LanguageExt.Unit SolveAt(Solving at) {
                Seq<(Solving At, Seq<object?> Values)> rows = at.Rows.Choose(row => Values(each, row, [row]).Map(values => (row, values))).Strict();
                return rows.IsEmpty ? unit : Called(at.Over(rows.Map(static row => row.At).Strict()), rows.Map(static row => row.Values).Strict());
            }

            LanguageExt.Unit Called(Solving at, Seq<Seq<object?>> rows)
                => Values(common, at, at.Rows).Iter(shared => at.Solved(changed => Try.lift(() => Invoked(at.Environment, shared, changed.Map(row => rows[row]).Strict())).Run()));

            Fin<IterationResult> Invoked(EnvIO environment, Seq<object?> shared, Seq<Seq<object?>> rows) {
                TArgumentState arguments = start();
                try {
                    foreach ((int index, Binding<TArgumentState> binding) in common.Index())
                        binding.Set(ref arguments, shared[index]);
                    foreach ((int index, Binding<TArgumentState> binding) in each.Index())
                        binding.Set(ref arguments, binding.Joined(rows.Map(row => row[index]).Strict()));
                    TFunction target = (TFunction)(object)function;
                    IO<TResult> invocation = LanguageExt.IO.liftVAsync(() => invoke(ref target, ref arguments));
                    return (functionShape.IsAsync ? Session.Run(invocation.Scoped(Some(environment))) : invocation.RunSafe(environment))
                        .Bind(value => outlet.Solved(environment, value)).Bind(result => result.Matching(rows.Count));
                } finally {
                    arguments.Return();
                }
            }

            static Option<Seq<object?>> Values(Seq<Binding<TArgumentState>> bindings, Solving at, Seq<Solving> refused)
                => Try.lift(() => bindings.Traverse(binding => binding.Read(at)).As()).Run()
                    .Match(Succ: static values => Some(values.Strict()), Fail: error => Solving.Rejected(refused, error, MessageLevel.Warning).Return(Option<Seq<object?>>.None));
        }

        private static Func<Solving, Fin<object?>> Passed(string argument, Func<Solving, Fin<object?>> read)
            => at => read(at).Bind(value => at.Widgets.Find(argument).Match(Some: widget => widget.ReadArgument(at, value), None: () => Fin.Succ(value)));

        public override object VisitParameter<TArgumentState, TParameterType>(IParameterShape<TArgumentState, TParameterType> parameterShape, object? state = null) {
            Setter<TArgumentState, TParameterType> set = parameterShape.GetSetter();
            return new Setter<TArgumentState, object?>((ref arguments, value) => set(ref arguments, (TParameterType)value!));
        }
    }

    private PortSet Configured(PortSet? signature) => signature is null ? this : BoundTo(signature);

    private PortSet BoundTo(PortSet signature) {
        HashMap<Name, Name> keys = toHashMap(Inputs.Map(static port => (port.Origin, port.Key)).DistinctBy(static row => row.Origin));
        Seq<Port> inputs = Inputs.Zip(signature.Inputs, (port, original) => port with {
            Cases = original.Cases.Map(branch => branch.Map(row => (keys.Find(row.Chooser).IfNone(row.Chooser), row.Index)).Strict()).Strict(),
        }).Strict();
        Seq<WidgetSeat> widgets = Seated(inputs);
        Seq<Port> parameters = Linked(inputs, widgets);
        Seq<Port> conditional = inputs.Filter(static port => port.CaseVisibility && port.Placement is Placement.Optional).Strict();
        return this with {
            Signature = signature,
            Inputs = inputs,
            Parameters = parameters,
            Common = IsWhole ? inputs.Filter(port => Arguments.Exists(argument => !argument.PerIteration && argument.Origins.Exists(origin => origin == port.Origin))).Strict() : [],
            Widgets = widgets,
            Variable = parameters.Exists(static port => port.Placement is Placement.Repeated),
            CaseInputs = toHashMap(conditional.Map(static port => (port.Key, port.Cases)).DistinctBy(static row => row.Key)),
            CaseChoosers = toHashSet(conditional.Bind(static port => port.Cases.Bind(static branch => branch.Map(static row => row.Chooser)))),
            Pins = (signature.Pins + (inputs + Outputs).Bind(static port => port.Pins)).Distinct().Strict(),
            Bindings = toHashMap((inputs.Map<((Side, Name), Port)>(static port => ((Side.Input, port.Origin), port))
                + Outputs.Map<((Side, Name), Port)>(static port => ((Side.Output, port.Origin), port))).DistinctBy(static row => row.Item1)),
            Conflicts = (Invalid(parameters, inputs, signature.Inputs, Side.Input) + Invalid(Outputs, Outputs, signature.Outputs, Side.Output) + Unseated).Strict(),
        };
    }

    private Seq<WidgetSeat> Seated(Seq<Port> inputs) {
        static Seq<(Key At, Port Port)> Reached(Port port)
            => port.MemberPaths.IsEmpty ? Seq((WidgetSeat.Whole, port))
                : port.MemberPaths.Map(path => (Property.Keyed(path.Map(static Key (step) => new Key.Named(step.Member)).Strict()), port));

        return (inputs.Choose(static port => port.Placement is Placement.Viewport { Widget: var widget } ? Some<WidgetSeat>(new WidgetSeat.Input(port, widget)) : None)
            + Arguments.Bind(argument => Handles.Filter(widget => widget.State == argument.State).Map<WidgetSeat>(widget => new WidgetSeat.Argument(
                argument.Id, argument.Name, argument.Caption, widget,
                inputs.Filter(port => argument.Origins.Exists(origin => origin == port.Origin)).Bind(Reached).Strict())))).Strict();
    }

    private Seq<Error> Unseated
        => Handles.Filter(widget => !Arguments.Exists(argument => argument.State == widget.State))
                .Map<Error>(static widget => Fault.Of(RhinoReason.Missing, (nameof(ComponentDefinition.Widgets), widget.State)))
            + toSeq(Handles.GroupBy(static widget => widget.State)).Filter(static group => group.Skip(1).Any())
                .Map<Error>(static group => Fault.Of(RhinoReason.Repeated, (nameof(ComponentDefinition.Widgets), group.Key)));

    private static Seq<Port> Linked(Seq<Port> inputs, Seq<WidgetSeat> widgets) {
        ILookup<Name, Port> linked = widgets.Bind(static seat => seat.Last.ToSeq().Bind(last => seat.Widget.Added(seat).Map(link => (Owner: last, Link: link))))
            .ToLookup(static row => row.Owner, static row => row.Link);
        FrozenSet<Name> aliases = linked.SelectMany(static links => links.SelectMany(static link => link.Formerly))
            .CountBy(static name => name).Where(static count => count.Value is 1).Select(static count => count.Key)
            .Except(inputs.SelectMany(static input => input.Formerly.Prepend(input.Key)))
            .Except(linked.SelectMany(static links => links.Select(static link => link.Key))).ToFrozenSet();
        return inputs.Bind(port => (port.Placement is Placement.Panel or Placement.Pinned ? [] : Seq(port))
            + toSeq(linked[port.Key].Select(link => link with { Formerly = link.Formerly.Filter(aliases.Contains).Strict() }))).Strict();
    }

    private static Seq<Error> Invalid(Seq<Port> parameters, Seq<Port> ports, Seq<Port> declared, Side side)
        => Conversions.Unique(parameters + ports.Filter(static port => port.Placement is Placement.Panel or Placement.Pinned), port => (side, port.Key)).Match(
                Succ: static _ => Seq<Error>(),
                Fail: static error => error is ManyErrors many ? many.Errors : Seq(error))
            + ports.Zip(declared, Option<Error> (port, expected) => (side, port.Placement) switch {
                _ when port.Key == Name.Empty => Some<Error>(Fault.Of(RhinoReason.Missing, (side, port.Nomen.Name))),
                _ when port.Codec.Item != port.ValueType => Some<Error>(Fault.Of(RhinoReason.Mismatched, (port.Key, port.ValueType, port.Codec.Item))),
                (Side.Output, _) when !port.Codec.CanWrite => Some<Error>(Fault.Of(RhinoReason.Unwritable, port.Key)),
                (Side.Output, Placement.Repeated or Placement.Panel or Placement.Pinned or Placement.Viewport) =>
                    Some<Error>(Fault.Of(RhinoReason.Unsupported, (side, port.Key, port.Placement))),
                (Side.Input, Placement.Panel) when !port.HasDefault => Some<Error>(Fault.Of(RhinoReason.Missing, port.Key)),
                (Side.Input, Placement.Panel or Placement.Pinned or Placement.Viewport) when port.Access is not Access.Item =>
                    Some<Error>(Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access))),
                (Side.Input, Placement.Repeated repeat) when repeat.Minimum < 0 || repeat.Maximum < repeat.Minimum || port.Key.IsIndexed =>
                    Some<Error>(Fault.Of(RhinoReason.Invalid, (port.Key, repeat))),
                (Side.Input, Placement.Repeated) when parameters.Exists(candidate => PortCodec.Repeats(candidate.Key, port.Key)) =>
                    Some<Error>(Fault.Of(RhinoReason.Repeated, (side, port.Key))),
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
        Seq<(Port Port, Seq<string> Prefixes)> rows = ports.Map(static port => (port, port.SuppliedCode.Match(
            Some: static code => Seq(code),
            None: () => TextBoundaries.Graphemes(port.Nomen.Name).Skip(1).Map(end => port.Nomen.Name[..end]).Strict()))).Strict();
        Dictionary<string, int> counts = rows.Bind(static row => row.Prefixes).CountBy(static text => text.Normalize(), StringComparer.OrdinalIgnoreCase)
            .ToDictionary(StringComparer.OrdinalIgnoreCase);
        return rows.Map(row => row.Port.SuppliedCode.IsSome ? row.Port : row.Port with {
            Prefix = row.Prefixes.Find(text => counts[text.Normalize()] is 1) || row.Prefixes.Last,
        }).Strict();
    }
}
