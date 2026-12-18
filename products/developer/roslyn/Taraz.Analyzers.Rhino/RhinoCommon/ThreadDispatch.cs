using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BlockedReleaseRule() : CompilationStartAnalyzer(Descriptors.BlockedRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        EffectSdk effects = host.Table(static host => new EffectSdk(host));
        ImmutableArray<ISymbol> completion = host.Members(
            "P:System.Threading.Tasks.Task.IsCompleted", "P:System.Threading.Tasks.Task.IsCompletedSuccessfully",
            "P:System.Threading.Tasks.Task.IsFaulted", "P:System.Threading.Tasks.Task.IsCanceled");
        INamedTypeSymbol? duration = host.Type(typeof(TimeSpan));
        ImmutableArray<ISymbol> infinite = host.Members("F:System.Threading.Timeout.InfiniteTimeSpan");

        string? Release(IOperation found, ISymbol container)
            => Ancestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
                IAnonymousFunctionOperation lambda when Consumer(lambda) is IDelegateCreationOperation made
                    && Consumer(made) is IArgumentOperation { Parent: IInvocationOperation taker, Parameter: { } parameter }
                    && effects.Releasing(taker, parameter) => $"the release passed to `{taker.TargetMethod.Name}`",
                null when container is IMethodSymbol { MethodKind: MethodKind.Destructor } => "a finalizer",
                null when container is IMethodSymbol method && Fulfills(method, held => Among(held, sdk.Disposals)) => $"`{method.Name}`",
                _ => null,
            };

        IOperation? TaskSource(IOperation value)
            => value is IInvocationOperation { Instance: { } task } call && Among(call.TargetMethod, sdk.Awaiters) ? task : null;

        bool Pending(DataFlow flow, IOperation wait, IOperation task)
            => flow.ReachingDefinitions(task, TaskSource) is { IsEmpty: false } posts
            && posts.All(origin => origin is IInvocationOperation call && Among(call.TargetMethod, sdk.Posting))
            && !flow.Guarded(wait, (condition, outcome) => outcome && Stripped(condition) is IPropertyReferenceOperation { Instance: { } instance } property
                && Among(property.Property, completion) && flow.ReachingDefinitions(instance) is [var completed] && posts is [var posted] && completed.Syntax == posted.Syntax)
            && flow.Before(wait, held => held is IAwaitOperation awaited && flow.ReachingDefinitions(awaited.Operation, TaskSource) is [var done]
                && posts is [var posted] && done.Syntax == posted.Syntax).FromEntry;

        bool Unlimited(IArgumentOperation argument)
            => argument.Parameter?.Type.SpecialType is SpecialType.System_Int32
                ? argument.Value.ConstantValue is { HasValue: true, Value: Timeout.Infinite }
                : !Same(argument.Parameter?.Type, duration) || Among(Target(argument.Value), infinite);

        return [
            new AnalyzerAction.MemberReference(sdk.Waits, (found, analysis) => {
                if ((found switch {
                        IInvocationOperation { Instance: { } held } call when call.Arguments.All(Unlimited) => held,
                        IPropertyReferenceOperation { Instance: { } held } => held,
                        _ => null,
                    }) is { } waited && Release(found, analysis.ContainingSymbol) is { } release
                    && Pending(host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken), found, waited))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.BlockedRelease, found.Syntax.GetLocation(), found.Syntax, release));
            }),
            new AnalyzerAction.MemberReference(sdk.Blocking, static (found, analysis) => {
                if (found is IInvocationOperation call && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Destructor }
                    && !Inside<IAnonymousFunctionOperation>(call) && !Inside<ILocalFunctionOperation>(call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.BlockedRelease, Named(call), Label(call.TargetMethod), "a finalizer"));
            }),
        ];
    }
}
