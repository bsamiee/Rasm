using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BlockedReleaseRule() : CompilationStartAnalyzer(Descriptors.BlockedRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        EffectSdk effects = host.Table(static host => new EffectSdk(host));
        ImmutableArray<ISymbol> completion = host.Members(
            "P:System.Threading.Tasks.Task.IsCompleted", "P:System.Threading.Tasks.Task.IsCompletedSuccessfully",
            "P:System.Threading.Tasks.Task.IsFaulted", "P:System.Threading.Tasks.Task.IsCanceled");
        ImmutableArray<ISymbol> dispatched = [
            .. sdk.Posting, .. host.Members("O:Grasshopper2.Animation.AnimationServer.Run", "O:Grasshopper2.Framework.PackageRestore.Restore"),
        ];
        INamedTypeSymbol? duration = host.Type(typeof(TimeSpan));
        ImmutableArray<ISymbol> infinite = host.Members("F:System.Threading.Timeout.InfiniteTimeSpan");

        static bool Disposing(IMethodSymbol method)
            => method is { MethodKind: MethodKind.Ordinary, Name: nameof(IDisposable.Dispose), ReturnsVoid: true, Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
            && method.ContainingType.AllInterfaces.Any(static face => face.SpecialType is SpecialType.System_IDisposable);

        static bool Finalizing(IMethodSymbol method)
            => method.MethodKind is MethodKind.Destructor
            || (Disposing(method) && BaseTypesAndSelf(method.ContainingType).Where(static type => type.SpecialType is not SpecialType.System_Object)
                .SelectMany(static type => type.GetMembers(WellKnownMemberNames.DestructorName)).Any(static member => member is IMethodSymbol { MethodKind: MethodKind.Destructor }));

        string? Release(IOperation found, ISymbol container)
            => FirstAncestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
                IAnonymousFunctionOperation lambda when ExplicitParent(lambda) is IDelegateCreationOperation made
                    && ExplicitParent(made) is IArgumentOperation { Parent: IInvocationOperation taker, Parameter: { } parameter }
                    && effects.Releasing(taker, parameter) => $"the release passed to `{taker.TargetMethod.Name}`",
                null when container is IMethodSymbol { MethodKind: MethodKind.Destructor } => "a finalizer",
                null when container is IMethodSymbol method && (Disposing(method) || OverridesOrImplements(method, held => IsOneOf(held, sdk.Disposals))) => $"`{method.Name}`",
                _ => null,
            };

        IOperation? TaskSource(IOperation value) => value is IInvocationOperation { Instance: { } task } call && IsOneOf(call.TargetMethod, sdk.Awaiters) ? task : null;

        bool Pending(DataFlow flow, IOperation wait, IOperation task)
            => flow.ReachingDefinitions(task, TaskSource) is { IsEmpty: false } posts
            && posts.All(origin => origin is IInvocationOperation call && IsOneOf(call.TargetMethod, dispatched))
            && !flow.Guarded(wait, (condition, outcome) => outcome && SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } instance } property
                && IsOneOf(property.Property, completion) && flow.ReachingDefinitions(instance) is [var completed] && posts is [var posted] && completed.Syntax == posted.Syntax)
            && flow.Before(wait, held => held is IAwaitOperation awaited && flow.ReachingDefinitions(awaited.Operation, TaskSource) is [var done]
                && posts is [var posted] && done.Syntax == posted.Syntax).FromEntry;

        bool Unlimited(IArgumentOperation argument)
            => argument.Parameter?.Type.SpecialType is SpecialType.System_Int32
                ? argument.Value.ConstantValue is { HasValue: true, Value: Timeout.Infinite }
                : !IsSame(argument.Parameter?.Type, duration) || IsOneOf(TargetSymbol(argument.Value), infinite);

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
            new AnalyzerAction.MemberReference(sdk.Blocking, (found, analysis) => {
                if (found is IInvocationOperation call && analysis.ContainingSymbol is IMethodSymbol release && Finalizing(release)
                    && !IsInside<IAnonymousFunctionOperation>(call) && !IsInside<ILocalFunctionOperation>(call)
                    && (release.Parameters is not [var disposing] || !host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                        .Guarded(call, (condition, outcome) => outcome && IsSame(Variable(SkipConversions(condition)), disposing))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.BlockedRelease, NameLocation(call), DisplayName(call.TargetMethod), "a finalizer"));
            }),
        ];
    }
}
