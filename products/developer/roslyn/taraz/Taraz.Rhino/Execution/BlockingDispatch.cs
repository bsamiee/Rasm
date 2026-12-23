using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents.Lifetimes;

namespace Taraz.Rhino.Execution;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BlockedReleaseRule() : CompilationStartAnalyzer(Descriptors.BlockedRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ImmutableArray<ISymbol> dispatchers = [
            .. sdk.AwaitableDispatchers, .. host.Members("O:Grasshopper2.Animation.AnimationServer.Run", "O:Grasshopper2.Framework.PackageRestore.Restore"),
        ];
        if (dispatchers.IsEmpty && sdk.BlockingDispatchers.IsEmpty) return [];

        EffectSdk effects = host.Table(static start => new EffectSdk(start));
        ImmutableArray<ISymbol> completions = host.Members(
            $"P:{typeof(Task).FullName}.{nameof(Task.IsCompleted)}", "P:System.Threading.Tasks.Task.IsCompletedSuccessfully",
            $"P:{typeof(Task).FullName}.{nameof(Task.IsFaulted)}", $"P:{typeof(Task).FullName}.{nameof(Task.IsCanceled)}");
        INamedTypeSymbol? duration = host.Type(typeof(TimeSpan));
        ImmutableArray<ISymbol> infinite = host.Members($"F:{typeof(Timeout).FullName}.{nameof(Timeout.InfiniteTimeSpan)}");

        static bool IsDisposePattern(IMethodSymbol method)
            => method is { MethodKind: MethodKind.Ordinary, Name: nameof(IDisposable.Dispose), ReturnsVoid: true, Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
            && method.ContainingType.AllInterfaces.Any(static contract => contract.SpecialType is SpecialType.System_IDisposable);

        bool RunsInFinalizer(IMethodSymbol method, CancellationToken cancellation)
            => method.MethodKind is MethodKind.Destructor || (IsDisposePattern(method)
                && BaseTypesAndSelf(method.ContainingType).Where(IsInSource).SelectMany(static type => type.GetMembers(WellKnownMemberNames.DestructorName))
                    .Where(static member => member is IMethodSymbol { MethodKind: MethodKind.Destructor }).SelectMany(static destructor => destructor.DeclaringSyntaxReferences)
                    .SelectMany(declaration => host.Operation(declaration.GetSyntax(cancellation), cancellation)?
                        .Descendants(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation)) ?? [])
                    .OfType<IInvocationOperation>().Any(call => call.Instance is IInstanceReferenceOperation && OverriddenMembersAndSelf(method).Any(target => IsSame(target, call.TargetMethod))
                        && Argument(call, 0)?.ConstantValue is { HasValue: true, Value: false }));

        string? ReleaseName(IOperation wait, ISymbol container)
            => (CallGraph.EnclosingFunction(wait), container) switch {
                (IAnonymousFunctionOperation lambda, _) when ExplicitParent(lambda) is IDelegateCreationOperation creation
                    && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation call, Parameter: { } parameter }
                    && effects.IsReleaseArgument(call, parameter) => $"the release passed to `{call.TargetMethod.Name}`",
                (null, IMethodSymbol { MethodKind: MethodKind.Destructor }) => "a finalizer",
                (null, IMethodSymbol method) when IsDisposePattern(method) || OverridesOrImplements(method, member => IsOneOf(member, sdk.Disposals)) => $"`{method.Name}`",
                _ => null,
            };

        IOperation? AwaitedTask(IOperation value) => value is IInvocationOperation { Instance: { } task } call && IsOneOf(call.TargetMethod, sdk.Awaiters) ? task : null;

        bool IsPending(IOperation task, IOperation wait, DataFlow flow) {
            ImmutableArray<IOperation> posts = flow.ReachingDefinitions(task, AwaitedTask);
            ImmutableHashSet<SyntaxNode> sites = [.. posts.Select(static origin => origin.Syntax)];
            bool SameTasks(IOperation value) => sites.SetEquals(flow.ReachingDefinitions(value, AwaitedTask).Select(static origin => origin.Syntax));

            return !posts.IsEmpty && posts.All(origin => origin is IInvocationOperation call && IsOneOf(call.TargetMethod, dispatchers))
                && !flow.Guarded(wait, (condition, outcome) => outcome && SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var property }
                    && IsOneOf(property, completions) && SameTasks(tested))
                && flow.Before(wait, step => step is IAwaitOperation { Operation: var awaited } && SameTasks(awaited)).FromEntry;
        }

        bool IsUnlimited(IArgumentOperation argument)
            => argument.Parameter?.Type.SpecialType is SpecialType.System_Int32
                ? argument.Value.ConstantValue is { HasValue: true, Value: Timeout.Infinite }
                : !IsSame(argument.Parameter?.Type, duration) || IsOneOf(TargetSymbol(SkipConversions(argument.Value)), infinite);

        return [
            new AnalyzerAction.MemberReference(dispatchers.IsEmpty ? [] : sdk.Waits, (wait, analysis)
                => wait is not IMethodReferenceOperation && CallGraph.Instance(wait) is { } task && CallGraph.Arguments(wait).All(IsUnlimited)
                    && ReleaseName(wait, analysis.ContainingSymbol) is { } release
                    && IsPending(task, wait, host.Flow(wait, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.BlockedRelease, wait.Syntax.GetLocation(), wait.Syntax, release)]
                    : []),
            new AnalyzerAction.MemberReference(sdk.BlockingDispatchers, (dispatch, analysis)
                => dispatch is IInvocationOperation { TargetMethod: var dispatcher } call && analysis.ContainingSymbol is IMethodSymbol release
                    && CallGraph.EnclosingFunction(call) is null && RunsInFinalizer(release, analysis.CancellationToken)
                    && (release.Parameters is not [var disposing] || !host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                        .Guarded(call, (condition, outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing)))
                    ? [Diagnostic.Create(Descriptors.BlockedRelease, NameLocation(call), DisplayName(dispatcher), "a finalizer")]
                    : []),
        ];
    }
}
