using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;

namespace Taraz.Rhino.CallReachability;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ComponentThreading(CompilationStart host, GrasshopperSymbols grasshopper) {
    internal IEnumerable<Observation> Facts(OperationBlockAnalysisContext block)
        => block.OwningSymbol switch {
            IFieldSymbol field when IsModeField(field)
                => block.OperationBlocks.OfType<IFieldInitializerOperation>().Select(initial => Mode(field, initial.Value)),
            IMethodSymbol { MethodKind: MethodKind.StaticConstructor } constructor when constructor.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(IsModeField)
                => block.OperationBlocks.Select(Root).Distinct().SelectMany(static root => root.DescendantsAndSelf(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation)))
                    .OfType<ISimpleAssignmentOperation>().Select(write => write.Target is IFieldReferenceOperation { Field: var field } && IsModeField(field) ? Mode(field, write.Value) : null)
                    .OfType<Observation.Mode>(),
            IMethodSymbol { IsStatic: false } method when (method.MethodKind is MethodKind.Constructor && InheritsFrom(method.ContainingType, grasshopper.Component))
                || (method.IsOverride && OverriddenMembersAndSelf(method).Any(hook => IsOneOf(hook, grasshopper.Hooks)))
                => from body in block.OperationBlocks.GroupBy(Root)
                   from fact in MethodModes(method, body.Key, body.First(), block)
                   select fact,
            _ => [],
        };

    private bool IsModeField(IFieldSymbol field) => field is { IsStatic: true, IsReadOnly: true } && IsSame(field.Type, grasshopper.InterfaceThread?.ContainingType);

    private Observation.Mode Mode(ISymbol owner, IOperation value)
        => value switch {
            { ConstantValue: { HasValue: true, Value: var constant } }
                => new(owner, Equals(constant, grasshopper.InterfaceThread?.ConstantValue) ? ExecutionThread.Interface : ExecutionThread.Worker),
            IFieldReferenceOperation { Field: var field } when IsModeField(field) => new(owner, ExecutionThread.Unknown, field),
            _ => new(owner, ExecutionThread.Unknown),
        };

    private IEnumerable<Observation> MethodModes(IMethodSymbol method, IOperation root, IOperation body, OperationBlockAnalysisContext block)
        => [
            .. root is IConstructorBodyOperation { Initializer: { } initializer }
                ? initializer.DescendantsAndSelf().OfType<IInvocationOperation>().Where(static call => call.TargetMethod.MethodKind is MethodKind.Constructor)
                    .Take(1).Select(call => new Observation.Constructor(method, call.TargetMethod))
                : [],
            .. root.DescendantsAndSelf(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).Any(WritesMode)
                ? FinalModes(method, root, host.Flow(root, block.GetControlFlowGraph(body), block.CancellationToken))
                : [],
        ];

    private IEnumerable<Observation> FinalModes(IMethodSymbol method, IOperation root, DataFlow flow) {
        (ImmutableArray<IOperation> writes, bool inherited) = flow.Before(root, WritesMode);
        return [
            .. writes.OfType<IAssignmentOperation>().SelectMany(write => AssignedMode(write.Target, write.Value) is { } value
                ? flow.ReachingDefinitions(value).Select(origin => Mode(method, origin)).DefaultIfEmpty(new(method, ExecutionThread.Unknown))
                : [new Observation.Mode(method, ExecutionThread.Unknown)]),
            .. inherited ? new[] { new Observation.Mode(method, ExecutionThread.Inherited) } : [],
        ];
    }

    private bool WritesMode(IOperation operation)
        => operation is IAssignmentOperation { Target: var target } && (IsMode(target) || (target is ITupleOperation && target.Descendants().Any(IsMode)));

    private bool IsMode(IOperation target)
        => target is IPropertyReferenceOperation { Property: var property, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
        && IsOneOf(property, grasshopper.Threading);

    private IOperation? AssignedMode(IOperation target, IOperation value)
        => (target, SkipConversions(value)) switch {
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, AssignedMode).OfType<IOperation>().LastOrDefault(),
            _ => IsMode(target) ? value : null,
        };

    internal IEnumerable<(IMethodSymbol Process, ImmutableArray<ExecutionThread> Threads)> Solves(CallGraph graph, ImmutableArray<Observation> facts) {
        ILookup<ISymbol, Observation.Mode> modes = facts.OfType<Observation.Mode>().ToLookup(static mode => mode.Owner, DeclarationComparer.s_shared);
        ILookup<ISymbol, IMethodSymbol> constructors = facts.OfType<Observation.Constructor>().ToLookup(static call => call.Owner, static call => call.Target, DeclarationComparer.s_shared);
        return from solve in graph.Implementations(grasshopper.Processes)
               let hooks = from hook in grasshopper.Hooks
                           from method in BaseTypesAndSelf(solve.Type).SelectMany(type => type.GetMembers(hook.Name)).OfType<IMethodSymbol>()
                               .Where(method => OverriddenMembersAndSelf(method).Any(overridden => IsSame(overridden, hook))).Take(1)
                           select method
               select (solve.Method, solve.Method.Parameters is [{ Type: var access }] && IsSame(access, grasshopper.DataAccess)
                   ? hooks.Aggregate(
                       solve.Type.InstanceConstructors.SelectMany(constructor => Constructed(constructor, [with(DeclarationComparer.s_shared)])).Distinct().ToImmutableArray(),
                       (current, hook) => [.. Apply(hook, () => current).Distinct()])
                   : [ExecutionThread.Worker]);

        IEnumerable<ExecutionThread> Apply(IMethodSymbol method, Func<IEnumerable<ExecutionThread>> inherited)
            => modes[method].SelectMany(mode => mode.Field is { } field
                    ? modes[field].Select(static definition => definition.Thread).DefaultIfEmpty(ExecutionThread.Unknown)
                    : [mode.Thread])
                .DefaultIfEmpty(IsInSource(method) || InAssemblyOf(method, grasshopper.Component) ? ExecutionThread.Inherited : ExecutionThread.Unknown)
                .SelectMany(thread => thread is ExecutionThread.Inherited ? inherited() : [thread]);

        IEnumerable<ExecutionThread> Constructed(IMethodSymbol constructor, ImmutableHashSet<ISymbol> seen)
            => seen.Contains(constructor) ? [] : Apply(constructor, () => (constructors[constructor].FirstOrDefault()
                ?? constructor.ContainingType.BaseType?.InstanceConstructors.OrderBy(static candidate => candidate.Parameters.Length)
                    .FirstOrDefault(static candidate => candidate.Parameters.All(static parameter => parameter.IsOptional || parameter.IsParams))) switch {
                        var target when IsSame(target?.ContainingType ?? constructor.ContainingType.BaseType, grasshopper.Component) => [ExecutionThread.Worker],
                        null => [ExecutionThread.Unknown],
                        var target => Constructed(target, seen.Add(constructor)),
                    });
    }
}
