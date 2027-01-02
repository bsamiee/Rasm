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
        ReleasePaths releases = host.Table(static start => new ReleasePaths(start));
        INamedTypeSymbol? duration = host.Type(typeof(TimeSpan));
        ImmutableArray<ISymbol> infinite = host.Members($"F:{typeof(Timeout).FullName}.{nameof(Timeout.InfiniteTimeSpan)}");

        string? ReleaseName(IOperation wait, OperationAnalysisContext analysis)
            => (CallGraph.EnclosingFunction(wait), analysis.ContainingSymbol) switch {
                (IAnonymousFunctionOperation lambda, _) when ExplicitParent(lambda) is IDelegateCreationOperation creation
                    && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation call, Parameter: { } parameter }
                    && effects.IsReleaseArgument(call, parameter) => $"the release passed to `{call.TargetMethod.Name}`",
                (null, IMethodSymbol { MethodKind: MethodKind.Destructor }) => "a finalizer",
                (null, IMethodSymbol method) when releases.Reaches(method, wait, () => host.Flow(analysis), analysis.CancellationToken) => $"`{method.Name}`",
                _ => null,
            };

        bool IsPending(IOperation task, IOperation wait, DataFlow flow)
            => flow.ReachingDefinitions(task, sdk.Tasks.AwaitedTask) is { IsEmpty: false } posts
            && posts.All(origin => origin is IInvocationOperation call && IsOneOf(call.TargetMethod, dispatchers)) && !sdk.Tasks.Completed(task, wait, flow);

        bool IsUnlimited(IArgumentOperation argument)
            => argument.Parameter?.Type.SpecialType is SpecialType.System_Int32
                ? argument.Value.ConstantValue.Value is Timeout.Infinite
                : !IsSame(argument.Parameter?.Type, duration) || IsOneOf(TargetSymbol(SkipConversions(argument.Value)), infinite);

        return [
            new AnalyzerAction.MemberReference(dispatchers.IsEmpty ? [] : sdk.Waits, (wait, analysis)
                => wait is not IMethodReferenceOperation && CallGraph.Instance(wait) is { } task && CallGraph.Arguments(wait).All(IsUnlimited)
                    && ReleaseName(wait, analysis) is { } release
                    && IsPending(task, wait, host.Flow(analysis))
                    ? [Diagnostic.Create(Descriptors.BlockedRelease, wait.Syntax.GetLocation(), wait.Syntax, release)]
                    : []),
            new AnalyzerAction.MemberReference(sdk.BlockingDispatchers, (dispatch, analysis)
                => dispatch is IInvocationOperation { TargetMethod: var dispatcher } call && analysis.ContainingSymbol is IMethodSymbol release
                    && CallGraph.EnclosingFunction(call) is null && releases.Reaches(release, call, () => host.Flow(analysis), analysis.CancellationToken, finalizing: true)
                    ? [Diagnostic.Create(Descriptors.BlockedRelease, NameLocation(call), DisplayName(dispatcher), "a finalizer")]
                    : []),
        ];
    }
}
