using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Resources;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EffectReleaseRule() : CompilationStartAnalyzer(
    Descriptors.TriedDispose, Descriptors.DroppedRelease, Descriptors.StagedRelease, Descriptors.SynchronousRelease, Descriptors.LeaseIdentity) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ValueSemantics values = host.Table(static start => new ValueSemantics(start));
        Disposal disposal = host.Table(static start => new Disposal(start));
        ImmutableArray<ISymbol> tryLifts = host.Members("O:LanguageExt.Try.lift");
        ISymbol? bracketFail = host.Members("M:LanguageExt.IO`1.BracketFail").FirstOrDefault();
        ISymbol? envIOToken = host.Members("F:LanguageExt.EnvIO.Token").FirstOrDefault();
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

        // --- [SCOPE]

        bool SharesEnvironment(IOperation work)
            => work.DescendantsAndSelf().Any(operation => IsSame(operation.Type, package.EnvIO)
                && (ExplicitParent(operation) is not IFieldReferenceOperation { Field: var field } || !IsSame(field, envIOToken)));
        bool ReadsPlainData(IOperation read)
            => ExplicitParent(read) switch {
                IMethodReferenceOperation { Method.ReturnType: var result } => values.IsPlainData(result),
                IInvocationOperation { Type: var result, Arguments: var arguments }
                    => values.IsPlainData(result) && arguments.All(argument => values.IsPlainData(argument.Value.Type)),
                IPropertyReferenceOperation { Type: var result } property => !IsWrite(property) && values.IsPlainData(result),
                _ => false,
            };
        bool IsNestedEffect(ITypeSymbol? type) => package.IsEffect(type) && type is INamedTypeSymbol { TypeArguments: [.., var inner] } && package.IsEffect(inner);
        IOperation? CreationSource(IOperation resource, CancellationToken token)
            => package.BoundSource(resource, token) is { } source && package.AcquiredValue(source) is IObjectCreationOperation { Type: var type } && disposal.IsDisposable(type) ? source : null;
        bool IsDeferred(IOperation acquisition, IOperation source)
            => Iterate(acquisition.Parent, static operation => operation.Parent).TakeWhile(ancestor => !ancestor.Syntax.Span.Contains(source.Syntax.Span))
                .OfType<IAnonymousFunctionOperation>()
                .Any(function => package.IsEffect(function.Symbol.ReturnType) && DeclaredOperations.DelegateArgument(function) is {
                    Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: ITypeParameterSymbol },
                    Parent: IInvocationOperation { TargetMethod: var method } map,
                } && InAssemblyOf(method, package.Prelude) && IsNestedEffect(map.Type));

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
        IEnumerable<Diagnostic> Releases(IInvocationOperation call, IOperation acquisition, CancellationToken cancellation)
            => (package.EnclosingScope(call), package.AcquiredValue(acquisition)) switch {
                ( { Instance: { } work } scope, IObjectCreationOperation { Initializer: null, Arguments: var arguments })
                    when IsSame(scope.TargetMethod, bracketFail) && call.TargetMethod.TypeArguments is [.., var resource]
                        && arguments.All(argument => values.IsPlainData(argument.Value.Type)) && !SharesEnvironment(work)
                        && work.DescendantsAndSelf().Where(read => package.AcquiringCall(read, cancellation) == call).ToImmutableArray() is var reads
                        && reads.All(ReadsPlainData)
                        && (!reads.IsEmpty || (work.Type is INamedTypeSymbol { TypeArguments: [.., var output] } && (values.IsPlainData(output) || IsSame(output, package.Unit))))
                    => [Diagnostic.Create(Descriptors.DroppedRelease, call.Syntax.GetLocation(), [NameLocation(scope)], call.Syntax, resource.ToDisplayString(s_displayFormat))],
                ( { } scope, _) when IsSame(scope.TargetMethod, package.Bracket) && ReleasedType(call) is { } type
                    => [Diagnostic.Create(Descriptors.SynchronousRelease, call.Syntax.GetLocation(), [NameLocation(scope)], call.Syntax, type.ToDisplayString(s_displayFormat))],
                (_, { } resource) when CreationSource(resource, cancellation) is { } source && IsDeferred(call, source)
                    => [Diagnostic.Create(Descriptors.StagedRelease, call.Syntax.GetLocation(), [source.Syntax.GetLocation()], call.Syntax, resource.Syntax)],
                _ => [],
            };

        return [
            new AnalyzerAction.MemberReference(package.TryRuns, (operation, analysis) =>
                operation is IInvocationOperation run && Receiver(run) is { } receiver && SkipConversions(receiver) is IInvocationOperation { Arguments: [{ Value: var callback }] } lift
                && IsOneOf(lift.TargetMethod, tryLifts) && disposal.ReleasedValue(callback) is { } resource
                && host.Flow(run, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(resource) is { IsEmpty: false } origins
                && origins.All(static origin => origin is IObjectCreationOperation)
                    ? [Diagnostic.Create(Descriptors.TriedDispose, run.Syntax.GetLocation(), run.Syntax, resource.Syntax)]
                    : []),
            new AnalyzerAction.MemberReference(package.Acquisitions, (operation, analysis)
                => operation is IInvocationOperation call && Argument(call, 0) is { } acquisition ? Releases(call, acquisition, analysis.CancellationToken) : []),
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnjoinedRaceRule() : CompilationStartAnalyzer(Descriptors.UnjoinedRace) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        ValueSemantics values = host.Table(static start => new ValueSemantics(start));
        INamedTypeSymbol? fork = package.Prelude is null ? null : host.Type("T:LanguageExt.ForkIO`1");
        INamedTypeSymbol? tokenSource = host.Type(typeof(CancellationTokenSource));
        INamedTypeSymbol? tokenType = host.Type(typeof(CancellationToken));
        ImmutableArray<ISymbol> taskRaces = host.Members($"O:{typeof(Task).FullName}.{nameof(Task.WhenAny)}");
        ImmutableArray<ISymbol> effectRaces = package.Prelude is null ? [] : host.Members("O:LanguageExt.Prelude.awaitAny").RemoveAll(method => !TakesEffects(method));
        bool TakesEffects(ISymbol method)
            => method is IMethodSymbol { Parameters: [{ Type: var type }, ..] } && type switch {
                IArrayTypeSymbol { ElementType: var element } => element,
                INamedTypeSymbol { TypeArguments: [var element] } => element,
                _ => null,
            } is INamedTypeSymbol { TypeArguments: [.., var result] } branch && !IsSame(branch, fork) && !IsSame(result, fork);
        bool CopiesValue(IOperation read, IOperation race)
            => ContainingBody(read) == ContainingBody(race) && ExplicitParent(read) is IPropertyReferenceOperation { Type: var type } && (values.IsPlainData(type) || IsSame(type, tokenType));

        IOperation? AcquiredRead(IInvocationOperation race, CancellationToken token)
            => package.EnclosingScope(race) is { } scope && IsSame(scope.TargetMethod, package.Bracket)
                ? race.Arguments.SelectMany(static argument => argument.Descendants()).FirstOrDefault(read => !IsSame(read.Type, fork) && !CopiesValue(read, race)
                    && package.AcquiringCall(read, token) is { } call && package.EnclosingScope(call) == scope)
                : null;

        IOperation? StartedTask(IOperation branch, IInvocationOperation race, CancellationToken cancellation)
            => Variable(branch) is not ILocalSymbol { IsUsing: false } local ? branch
                : host.Declaration(local, cancellation, race.SemanticModel) is IVariableDeclaratorOperation { Initializer.Value: var value } declaration
                    && References(race, local).All(read => race.Syntax.Span.Contains(read.Syntax.Span))
                    && FirstAncestor<ILoopOperation>(race, loop => !loop.Syntax.Span.Contains(declaration.Syntax.Span)) is null ? SkipConversions(value)
                : null;
        static bool IsCallReceiver(IOperation read) => ExplicitParent(Iterate(read, static operation => ExplicitParent(operation) is IPropertyReferenceOperation property ? property : null).Last()) is IInvocationOperation;
        static bool IsUsingLocal(ILocalSymbol local, IInvocationOperation race)
            => local.IsUsing || FirstAncestor<IUsingOperation>(race, scope => SkipConversions(scope.Resources) is ILocalReferenceOperation resource && IsSame(resource.Local, local)) is not null;
        IOperation? DisposedRead(IInvocationOperation race, CancellationToken cancellation)
            => DeclaredOperations.ExpandedArguments(race).Select(branch => StartedTask(branch, race, cancellation)).OfType<IOperation>().SelectMany(static task => task.DescendantsAndSelf())
                .FirstOrDefault(read => read is ILocalReferenceOperation { Local: { Type: var type } local } && IsUsingLocal(local, race)
                    && !IsSame(type, tokenSource) && !CopiesValue(read, race)
                    && !(ContainingBody(read) == ContainingBody(race) && IsCallReceiver(read)));
        return [
            new AnalyzerAction.MemberReference([.. taskRaces, .. effectRaces], (operation, analysis) =>
                operation is IInvocationOperation race && (IsOneOf(race.TargetMethod, taskRaces) ? DisposedRead(race, analysis.CancellationToken) : AcquiredRead(race, analysis.CancellationToken)) is { } read
                    ? [Diagnostic.Create(Descriptors.UnjoinedRace, NameLocation(race), [read.Syntax.GetLocation()], DisplayName(race.TargetMethod), read.Syntax)]
                    : []),
        ];
    }
}
