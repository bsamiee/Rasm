using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Interop;

namespace Taraz.Rhino.Geometry;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MeshReports(CompilationStart start, RhinoCommonSymbols sdk) : ArgumentAnalysis(start) {
    internal IEnumerable<AnalyzerAction> Actions() {
        ImmutableDictionary<ISymbol, ISymbol> requests = (
            from row in new[] {
                (Outputs: Host.Members("P:Rhino.Geometry.MeshSplitOptions.OpenCutEnds"), Request: Host.Members("P:Rhino.Geometry.MeshSplitOptions.RequestOpenCutEnds")),
                (Outputs: Host.Members("P:Rhino.Geometry.MeshBooleanOptions.UnmergedResultPairs", "P:Rhino.Geometry.MeshBooleanOptions.OpenResults",
                    "P:Rhino.Geometry.MeshBooleanOptions.FailedInputPairs"), Request: Host.Members("P:Rhino.Geometry.MeshBooleanOptions.RequestReport")),
            }
            from output in row.Outputs
            from request in row.Request
            select (Output: output, Request: request)).ToImmutableDictionary(static row => row.Output, static row => row.Request, DeclarationComparer.s_shared);
        ImmutableArray<ISymbol> flags = [.. requests.Values.Distinct(DeclarationComparer.s_shared)];
        ImmutableHashSet<ISymbol> operations = [
            with(DeclarationComparer.s_shared),
            .. GetMethods(Host.Type("T:Rhino.Geometry.Mesh"), "Split", "SelfSplit", "CreateBooleanUnion", "CreateBooleanDifference", "CreateBooleanIntersection", "CreateBooleanSplit")
                .Where(method => method.Parameters.Any(parameter => flags.Any(flag => IsSame(parameter.Type, flag.ContainingType)))),
        ];
        ImmutableArray<ISymbol> observers = Host.Members("P:Rhino.Geometry.ReduceMeshParameters.CancelToken", "P:Rhino.Geometry.ReduceMeshParameters.ProgressReporter");
        INamedTypeSymbol? token = Host.Type(typeof(CancellationToken));
        ImmutableArray<ISymbol> none = Host.Members($"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.None)}");

        static bool Uses(DataFlow flow, IInvocationOperation call, IOperation options)
            => call.Arguments.Any(argument => flow.ReachingDefinitions(argument.Value) is [var source] && source.Syntax == options.Syntax);

        IEnumerable<IInvocationOperation> Scheduled(DataFlow flow, IInvocationOperation launch)
            => from argument in launch.Arguments
               where argument.Parameter?.Type.TypeKind is TypeKind.Delegate
               from task in flow.ReachingDefinitions(argument.Value).OfType<IAnonymousFunctionOperation>()
               from call in task.Body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>()
               where operations.Contains(call.TargetMethod)
               select call;

        bool Shared(DataFlow flow, IInvocationOperation site, IOperation storage, ISymbol request) {
            bool Launch(IOperation step)
                => step is IInvocationOperation call && IsOneOf(call.TargetMethod, sdk.Backgrounds) && Scheduled(flow, call).Any(work => Uses(flow, work, storage));
            bool Joined(IOperation step)
                => step is IAwaitOperation wait && flow.ReachingDefinitions(wait.Operation,
                    step => step is IInvocationOperation call && IsOneOf(call.TargetMethod, sdk.Awaiters) ? call.Instance : null) is [var task] && Launch(task);
            return AssignedValues(flow, site, storage, request).Any(static value => value.ConstantValue is { HasValue: true, Value: true })
                && flow.Before(site, step => step.Syntax == storage.Syntax || Launch(step) || Joined(step)).Nearest.Any(Launch);
        }

        IEnumerable<Diagnostic> Concurrent(IInvocationOperation site, DataFlow flow)
            => from call in operations.Contains(site.TargetMethod) ? [site] : Scheduled(flow, site)
               from argument in call.Arguments
               from request in flags
               where IsSame(argument.Parameter?.Type, request.ContainingType) && flow.ReachingDefinitions(argument.Value) is [IObjectCreationOperation storage]
                   && !site.Syntax.Span.Contains(storage.Syntax.Span) && Shared(flow, site, storage, request)
               select Ignored(call, argument.Value.Syntax, "each concurrent operation has its own report storage");

        IEnumerable<Diagnostic> Unrequested(IPropertyReferenceOperation read, ISymbol request, IOperation options, DataFlow flow)
            => flow.ReachingDefinitions(options) is [IObjectCreationOperation creation]
                ? flow.Before(read, step => step is IInvocationOperation call && Uses(flow, call, creation)).Nearest switch {
                    { IsEmpty: true } => [Ignored(read, read.Syntax, "the options are passed to a mesh operation with the report enabled", subject: creation.Syntax)],
                    var calls when calls.All(call => call is IInvocationOperation operation && operations.Contains(operation.TargetMethod)
                        && AssignedValues(flow, call, creation, request).All(static value => value.ConstantValue is { HasValue: true, Value: false }))
                            => [Ignored(read, read.Syntax, $"{request.Name} = true", subject: creation.Syntax)],
                    _ => [],
                } : [];

        bool IsObserver(IOperation value)
            => value switch {
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => false,
                IObjectCreationOperation { Type: { } type, Arguments: [] or [{ Value.ConstantValue: { HasValue: true, Value: false } }] } when IsSame(type, token) => false,
                _ => !IsOneOf(TargetSymbol(value), none),
            };

        return [
            Check<IInvocationOperation>([.. operations, .. sdk.Backgrounds], (site, flow)
                => !operations.IsEmpty && (operations.Contains(site.TargetMethod) || site.Arguments.Any(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate))
                    ? Concurrent(site, flow()) : []),
            Check<IPropertyReferenceOperation>([.. requests.Keys], (read, flow)
                => read.Instance is { } options && ReadsOutput(read) && requests.TryGetValue(read.Property, out ISymbol? request) ? Unrequested(read, request, options, flow()) : []),
            Check<IInvocationOperation>(Host.Members("M:Rhino.Geometry.Mesh.Reduce(Rhino.Geometry.ReduceMeshParameters,System.Boolean)"), (call, flow)
                => Argument(call, 0) is { } parameters && Argument(call, 1) is { } threaded && threaded.ConstantValue is not { HasValue: true, Value: false }
                    && flow() is var state && state.ReachingDefinitions(threaded) is { IsEmpty: false } modes && modes.All(static mode => mode.ConstantValue is { HasValue: true, Value: true })
                    && state.ReachingDefinitions(parameters) is [IObjectCreationOperation options]
                    ? from observer in observers
                      let writes = PropertyWrites(state, call, options, observer)
                      where !writes.FromEntry
                      from write in writes.Nearest.OfType<ISimpleAssignmentOperation>()
                          .Where(write => state.ReachingDefinitions(write.Value) is { IsEmpty: false } values && values.All(IsObserver)).Take(1)
                      select Ignored(call, write.Target.Syntax, "threaded: false")
                    : []),
        ];
    }

    private static bool ReadsOutput(IPropertyReferenceOperation read)
        => (ExplicitParent(read) switch {
            IArrayElementReferenceOperation array => array.ArrayReference,
            IForEachLoopOperation loop => loop.Collection,
            { } use => CallGraph.Instance(use),
            _ => null,
        }) is { } content && SkipConversions(content) == read;
}
