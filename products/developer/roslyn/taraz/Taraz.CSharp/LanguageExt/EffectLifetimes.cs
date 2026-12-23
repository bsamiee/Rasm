using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Resources;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EffectReleaseRule() : CompilationStartAnalyzer(
    Descriptors.TriedDispose, Descriptors.SynchronousRelease, Descriptors.LeaseIdentity) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        Disposal disposal = host.Table(static start => new Disposal(start));
        ImmutableArray<ISymbol> tryLifts = host.Members("O:LanguageExt.Try.lift");
        ImmutableArray<ISymbol> registrations = [.. package.Acquisitions, .. host.Members("O:LanguageExt.Resources.Acquire", "O:LanguageExt.Resources.AcquireAsync")];
        ImmutableArray<ISymbol> blockingReleases = host.Members(MemberRole.BlockingRelease);
        ImmutableArray<ISymbol> suspendingDisposals = host.Members(MemberRole.SuspendingDisposal);
        ImmutableArray<ISymbol> awaitableUnits = host.Members(
            "M:LanguageExt.ValueTaskExtensions.ToUnit(System.Threading.Tasks.ValueTask)", "M:LanguageExt.TaskExtensions.ToUnit(System.Threading.Tasks.Task)");
        ImmutableArray<INamedTypeSymbol> contentEqualities = [.. host.Members(MemberRole.ContentEquality).OfType<INamedTypeSymbol>()];

        // --- [REGISTRATION]

        ITypeSymbol? EqualityType(ITypeSymbol? key)
            => key switch {
                { TypeKind: TypeKind.Struct, SpecialType: SpecialType.None } when !key.GetMembers().Any(static member => member is IFieldSymbol { IsStatic: false }) => key,
                _ => contentEqualities.FirstOrDefault(root => InheritsFrom(key, root)),
            };
        bool IsShared(IInvocationOperation registration, ITypeSymbol equality)
            => IsOneOf(registration.TargetMethod, package.Acquisitions) && package.EnclosingScope(registration) is { } scope
                ? scope.Descendants().OfType<IInvocationOperation>().Any(other => other != registration && IsOneOf(other.TargetMethod, registrations)
                    && SymbolEqualityComparer.Default.Equals(EqualityType(other.TargetMethod.TypeArguments.LastOrDefault()), equality) && package.EnclosingScope(other) == scope)
                : equality.TypeKind is TypeKind.Struct;

        // --- [RELEASES]

        ITypeSymbol? ReleasedType(IInvocationOperation call)
            => call is { Arguments.Length: 1, TargetMethod.TypeArguments: [.., var resource] }
                ? disposal.HasAsyncDispose(resource) ? resource : null
                : Argument(call, 1)?.DescendantsAndSelf().Where(step => TargetSymbol(step) is IMethodSymbol { ReturnsVoid: false } method && disposal.IsDispose(method))
                    .Select(CallGraph.Instance).OfType<IOperation>().Select(static instance => SkipConversions(instance).Type).FirstOrDefault(disposal.HasAsyncDispose);
        IInvocationOperation? AwaitedDisposal(IOperation? operation)
            => operation switch {
                IAwaitOperation awaited => AwaitedDisposal(SkipConversions(awaited.Operation)),
                IInvocationOperation call when IsOneOf(call.TargetMethod, awaitableUnits) && Receiver(call) is { } input => AwaitedDisposal(SkipConversions(input)),
                IInvocationOperation { TargetMethod: { ReturnsVoid: false } method } call when disposal.IsDispose(method) => call,
                _ => null,
            };
        IEnumerable<Diagnostic> BlockingRelease(IInvocationOperation registration)
            => Argument(registration, 1) is { } release && Lambda(release) is { Symbol.Parameters: [var resource] } callback
                && SingleOperation(callback.Body) is IInvocationOperation lift && IsOneOf(lift.TargetMethod, package.Lifts)
                && lift.Arguments is [{ Value: var work }] && Lambda(work) is { } cleanup
                && AwaitedDisposal(SingleOperation(cleanup.Body)) is { Instance: { } receiver } call && IsSame(Variable(SkipConversions(receiver)), resource)
                && (IsOneOf(call.TargetMethod, suspendingDisposals) || disposal.HasAsyncDispose(resource.Type))
                ? [
                    Diagnostic.Create(Descriptors.SynchronousRelease, registration.Syntax.GetLocation(), [call.Syntax.GetLocation()],
                        registration.Syntax, resource.Type.ToDisplayString(s_displayFormat)),
                ]
                : [];

        return [
            new AnalyzerAction.MemberReference(package.TryRuns, (operation, analysis) =>
                operation is IInvocationOperation run && Receiver(run) is { } receiver && SkipConversions(receiver) is IInvocationOperation { Arguments: [{ Value: var callback }] } lift
                && IsOneOf(lift.TargetMethod, tryLifts) && disposal.ReleasedValue(callback) is { } resource
                && host.Flow(run, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(resource) is { IsEmpty: false } origins
                && origins.All(static origin => origin is IObjectCreationOperation)
                    ? [Diagnostic.Create(Descriptors.TriedDispose, run.Syntax.GetLocation(), run.Syntax, resource.Syntax)]
                    : []),
            new AnalyzerAction.MemberReference(package.Acquisitions, (operation, _)
                => operation is IInvocationOperation call && package.EnclosingScope(call) is { } scope && IsSame(scope.TargetMethod, package.Bracket) && ReleasedType(call) is { } type
                    ? [Diagnostic.Create(Descriptors.SynchronousRelease, call.Syntax.GetLocation(), [NameLocation(scope)], call.Syntax, type.ToDisplayString(s_displayFormat))]
                    : []),
            new AnalyzerAction.MemberReference(blockingReleases, (operation, _)
                => operation is IInvocationOperation registration ? BlockingRelease(registration) : []),
            new AnalyzerAction.MemberReference(registrations, (operation, _) =>
                operation is IInvocationOperation { TargetMethod.TypeArguments: [.., var key] } registration && EqualityType(key) is { } equality
                && IsShared(registration, equality)
                    ? [Diagnostic.Create(Descriptors.LeaseIdentity, registration.Syntax.GetLocation(), registration.Syntax, key.ToDisplayString(s_displayFormat))]
                    : []),
        ];
    }
}
