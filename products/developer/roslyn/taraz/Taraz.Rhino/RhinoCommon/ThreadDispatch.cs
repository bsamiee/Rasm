using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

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

        static bool RunsInFinalizer(IMethodSymbol method)
            => method.MethodKind is MethodKind.Destructor
            || (IsDisposePattern(method) && BaseTypesAndSelf(method.ContainingType).Where(static type => type.SpecialType is not SpecialType.System_Object)
                .SelectMany(static type => type.GetMembers(WellKnownMemberNames.DestructorName)).Any(static member => member is IMethodSymbol { MethodKind: MethodKind.Destructor }));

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

        static bool HasSameOrigins(ImmutableArray<IOperation> origins, ImmutableArray<IOperation> posts)
            => origins.Length == posts.Length
            && origins.All(origin => posts.Any(posted => posted.Syntax == origin.Syntax))
            && posts.All(posted => origins.Any(origin => origin.Syntax == posted.Syntax));

        bool IsPending(IOperation task, IOperation wait, DataFlow flow)
            => flow.ReachingDefinitions(task, AwaitedTask) is { IsEmpty: false } posts
            && posts.All(origin => origin is IInvocationOperation call && IsOneOf(call.TargetMethod, dispatchers))
            && !flow.Guarded(wait, (condition, outcome) => outcome && SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var property }
                && IsOneOf(property, completions) && HasSameOrigins(flow.ReachingDefinitions(tested), posts))
            && flow.Before(wait, step => step is IAwaitOperation { Operation: var awaited } && HasSameOrigins(flow.ReachingDefinitions(awaited, AwaitedTask), posts)).FromEntry;

        bool IsUnlimited(IArgumentOperation argument)
            => argument.Parameter?.Type.SpecialType is SpecialType.System_Int32
                ? argument.Value.ConstantValue is { HasValue: true, Value: Timeout.Infinite }
                : !IsSame(argument.Parameter?.Type, duration) || IsOneOf(TargetSymbol(SkipConversions(argument.Value)), infinite);

        return [
            .. !dispatchers.IsEmpty
                ? [new AnalyzerAction.MemberReference(sdk.Waits, (wait, analysis)
                    => wait is not IMethodReferenceOperation && CallGraph.Instance(wait) is { } task && CallGraph.Arguments(wait).All(IsUnlimited)
                        && ReleaseName(wait, analysis.ContainingSymbol) is { } release
                        && IsPending(task, wait, host.Flow(wait, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                        ? [Diagnostic.Create(Descriptors.BlockedRelease, wait.Syntax.GetLocation(), wait.Syntax, release)]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
            .. !sdk.BlockingDispatchers.IsEmpty
                ? [new AnalyzerAction.MemberReference(sdk.BlockingDispatchers, (dispatch, analysis)
                    => dispatch is IInvocationOperation { TargetMethod: var dispatcher } call && analysis.ContainingSymbol is IMethodSymbol release && RunsInFinalizer(release)
                        && CallGraph.EnclosingFunction(call) is null
                        && (release.Parameters is not [var disposing] || !host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                            .Guarded(call, (condition, outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing)))
                        ? [Diagnostic.Create(Descriptors.BlockedRelease, NameLocation(call), DisplayName(dispatcher), "a finalizer")]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
        ];
    }
}
