using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LiftedContinuationRule() : CompilationStartAnalyzer(Descriptors.LiftedContinuation) {
    private sealed record Mapping(LambdaExpressionSyntax Continuation, ExpressionSyntax Lifted, MemberAccessExpressionSyntax Access, ITypeSymbol Bound, bool Inferred) {
        internal string Head => Continuation.ToString()[..(Lifted.SpanStart - Continuation.SpanStart)];

        private SyntaxNode Parameters => Continuation.ChildNodes().First(static node => node is ParameterSyntax or ParameterListSyntax);

        internal Edit Replaced(SyntaxNode bind, IMethodSymbol map, TypeArgumentListSyntax? types, ExpressionSyntax body)
            => (Continuation.Modifiers.Any(SyntaxKind.StaticKeyword), types) switch {
                (true, null) => Edits.Replace(bind, $"{Access.Expression}.{map}(static {Parameters} => {body})"),
                (false, null) => Edits.Replace(bind, $"{Access.Expression}.{map}({Parameters} => {body})"),
                (true, { } stated) => Edits.Replace(bind, $"{Access.Expression}.{map}{stated}(static {Parameters} => {body})"),
                (false, { } stated) => Edits.Replace(bind, $"{Access.Expression}.{map}{stated}({Parameters} => {body})"),
            };
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<IMethodSymbol> lifts = GetMethods(package.IOModule, "lift");
        ImmutableArray<IMethodSymbol> binds = GetMethods(package.IO, "Bind");
        ImmutableArray<IMethodSymbol> pures = [.. GetMethods(package.IOModule, "pure"), .. GetMethods(package.Prelude, "Pure")];
        ImmutableArray<IMethodSymbol> continuations = [.. binds, .. GetMethods(package.IO, "SelectMany")];
        IMethodSymbol? map = GetMethods(package.IO, "Map").FirstOrDefault(static method => method.Parameters is [{ Type.TypeKind: TypeKind.Delegate }]);
        ImmutableArray<ITypeSymbol> values = [
            .. lifts.SelectMany(static lift
                => lift.Parameters is [{ Type: { TypeKind: not TypeKind.Delegate } accepted }] ? [accepted.OriginalDefinition] : Enumerable.Empty<ITypeSymbol>()),
        ];
        bool Valued(ITypeSymbol type) => values.Contains(type.OriginalDefinition, SymbolEqualityComparer.Default);
        static ITypeSymbol Produced(IInvocationOperation step)
            => step.TargetMethod.OriginalDefinition.Parameters[0].Type switch {
                INamedTypeSymbol { DelegateInvokeMethod: { } invoke } => invoke.ReturnType,
                var accepted => accepted,
            };
        (IOperation Body, ExpressionSyntax Syntax)? Lifted(IInvocationOperation step)
            => (step.Arguments is [var argument] ? Lambda(argument.Value) : null) switch {
                { Syntax: LambdaExpressionSyntax { ExpressionBody: { } thunked } and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null } } thunk
                    when !thunk.Body.Descendants().OfType<IParameterReferenceOperation>().Any(reference => IsSame(reference.Parameter.ContainingSymbol, thunk.Symbol))
                    => IsOneOf(step.TargetMethod, lifts) && SingleOperation(thunk.Body) is { } body ? (body, thunked) : null,
                _ => IsOneOf(step.TargetMethod, pures) && step.Arguments is [{ Value: { Syntax: ExpressionSyntax given } value }] ? (SkipConversions(value), given) : null,
            };
        (IAnonymousFunctionOperation Outer, IInvocationOperation Bind)? Continued(IInvocationOperation step)
            => ExplicitParent(step) is IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation outer } } && SingleOperation(outer.Body) == step
            && ExplicitParent(outer) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation bind }
            && IsOneOf(bind.TargetMethod, continuations)
                ? (outer, bind)
                : null;
        Mapping? Mapped(IOperation body, IAnonymousFunctionOperation outer, IInvocationOperation bind)
            => outer.Syntax is LambdaExpressionSyntax { AsyncKeyword.RawKind: 0, ExpressionBody: { } lifted } continuation
                and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
            && IsOneOf(bind.TargetMethod, binds) && bind.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }
            && bind.TargetMethod.TypeArguments is [var bound]
                ? new(continuation, lifted, access, bound, SymbolEqualityComparer.Default.Equals(body.Type, bound))
                : null;
        (string Text, Location Location, ImmutableArray<Edit> Edits)? IsWrite(
            IInvocationOperation step, IOperation body, ExpressionSyntax syntax, IAnonymousFunctionOperation outer, IInvocationOperation bind, IMethodSymbol map)
            => (Produced(step), RuntimeSymbols.Total(body), step.Syntax.Parent, Mapped(body, outer, bind), step.Syntax) switch {
                (ITypeParameterSymbol, true, FromClauseSyntax { Type: null, Parent: QueryBodySyntax } clause, _, _)
                    when !IsOneOf(bind.TargetMethod, binds) && SymbolEqualityComparer.Default.Equals(body.Type, step.TargetMethod.TypeArguments[0])
                    => (FormattableString.Invariant($"let {clause.Identifier.Text} = {syntax}"), step.Syntax.GetLocation(),
                        [Edits.Replace(clause, $"let {clause.Identifier} = {syntax}")]),
                (ITypeParameterSymbol, true, _, { Inferred: true } mapping, _)
                    when body is IParameterReferenceOperation reference && IsSame(reference.Parameter, outer.Symbol.Parameters.FirstOrDefault())
                    => (mapping.Access.Expression.ToString(), NameLocation(bind), [Edits.Replace(bind.Syntax, $"{mapping.Access.Expression}")]),
                (ITypeParameterSymbol, true, _, { Inferred: true } mapping, _)
                    => (FormattableString.Invariant($"{map.Name}({mapping.Head}{syntax})"), NameLocation(bind), [mapping.Replaced(bind.Syntax, map, types: null, syntax)]),
                (ITypeParameterSymbol, true, _, { } mapping,
                    InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: GenericNameSyntax { TypeArgumentList: var types } } })
                    => (FormattableString.Invariant($"{map.Name}{types}({mapping.Head}{syntax})"), NameLocation(bind), [mapping.Replaced(bind.Syntax, map, types, syntax)]),
                (ITypeParameterSymbol, true, _, { } mapping, _) when step.SemanticModel is { } model
                    => (FormattableString.Invariant($"{map.Name}<{mapping.Bound.ToMinimalDisplayString(model, step.Syntax.SpanStart)}>({mapping.Head}{syntax})"), NameLocation(bind), []),
                (INamedTypeSymbol produced, _, _, _, InvocationExpressionSyntax { Expression: var lift, ArgumentList.Arguments: [{ NameColon: null }] })
                    when Valued(produced) && Variable(body) is { } value
                    && !References(step, value).Any(static reference
                        => OperationFacts.IsWrite(reference) || reference.Parent is IAddressOfOperation || reference.Syntax.Parent is RefExpressionSyntax)
                    && lifts.FirstOrDefault(held => held.Parameters is [{ Type: var accepted }] && IsSame(accepted, produced)) is { } direct
                    => (FormattableString.Invariant($"{lift}({syntax})"), step.Syntax.GetLocation(), [
                        lift is MemberAccessExpressionSyntax { Expression: var owner }
                            ? Edits.Replace(step.Syntax, $"{owner}.{direct}({syntax})")
                            : Edits.Replace(step.Syntax, $"{direct}({syntax})"),
                    ]),
                _ => null,
            };
        return map is null || lifts.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. lifts, .. pures], (found, analysis) => {
            if (found is IInvocationOperation { SemanticModel: { } model } step && !IsCapturedAsSyntax(step, host) && Lifted(step) is { } lifted && Continued(step) is { } continued
                && IsWrite(step, lifted.Body, lifted.Syntax, continued.Outer, continued.Bind, map) is { } written)
                analysis.ReportDiagnostic(Descriptors.LiftedContinuation.With(
                    written.Location, model, written.Edits, analysis.CancellationToken, continued.Bind.TargetMethod.Name, step.Syntax, written.Text));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FinInEffectRule() : CompilationStartAnalyzer(Descriptors.FinInEffect) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<INamedTypeSymbol> results = [.. new[] { package.Fin, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        bool Result(ITypeSymbol type) => type is INamedTypeSymbol named && (IsOneOf(named, results) || (IsSame(named, package.Either) && IsSame(named.TypeArguments[0], package.Error)));
        bool Doubled(ITypeSymbol? type) => package.Effect(type) && type is INamedTypeSymbol { TypeArguments: [.., var value] } && Result(value);
        static (ITypeSymbol? Type, Location? At) Declared(ISymbol symbol)
            => symbol switch {
                IMethodSymbol { MethodKind: MethodKind.Ordinary, IsOverride: false, PartialDefinitionPart: null } method when !ImplementsInterfaceMember(method)
                    => (method.ReturnType, method.Locations.FirstOrDefault()),
                IPropertySymbol { IsOverride: false, PartialDefinitionPart: null } property when !ImplementsInterfaceMember(property) => (property.Type, property.Locations.FirstOrDefault()),
                IFieldSymbol { IsImplicitlyDeclared: false } field => (field.Type, field.Locations.FirstOrDefault()),
                IParameterSymbol { ContainingSymbol: IMethodSymbol { IsOverride: false, PartialDefinitionPart: null } owner } parameter when !ImplementsInterfaceMember(owner)
                    => (parameter.Type, parameter.Locations.FirstOrDefault()),
                _ => (null, null),
            };
        bool Matched(IVariableDeclaratorOperation declared)
            => declared.Initializer is { Value: var initial }
            && Iterate(SkipConversions(initial), held => package.Narrowed(held) is { } narrowed ? SkipConversions(narrowed) : null).Last()
                is IInvocationOperation { TargetMethod: { OriginalDefinition.ReturnType: INamedTypeSymbol { TypeArguments: [.., var yielded] } } run }
            && Result(yielded) && InAssemblyOf(run, package.Prelude)
            && References(declared, declared.Symbol).ToImmutableArray() is { IsEmpty: false } reads
            && reads.All(read => ExplicitParent(read) is { } taker && InAssemblyOf(TargetSymbol(taker is IArgumentOperation { Parent: { } call } ? call : taker), package.Prelude));
        return results.IsEmpty ? [] : [
            new AnalyzerAction.Symbol([SymbolKind.Method, SymbolKind.Property, SymbolKind.Field, SymbolKind.Parameter], (symbol, analysis) => {
                if (Declared(symbol) is ({ } type, { } at) && Doubled(type))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.FinInEffect, at, type.ToDisplayString(s_displayFormat)));
            }),
            new AnalyzerAction.Operation([OperationKind.VariableDeclarator, OperationKind.Invocation], (operation, analysis) => {
                if (operation switch {
                        IVariableDeclaratorOperation { Symbol.Type: var type } declared when Doubled(type) && !Matched(declared) => type,
                        IInvocationOperation { Type: { } type } call when call.Arguments.Any(argument => argument.Value.Type is { } value && Result(value))
                            && ExplicitParent(call) is not (IReturnOperation or IVariableInitializerOperation) => type,
                        _ => null,
                    } is { } doubled && Doubled(doubled))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.FinInEffect, operation.Syntax.GetLocation(), doubled.ToDisplayString(s_displayFormat)));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrownFailureInLiftRule() : CompilationStartAnalyzer(Descriptors.ThrownFailureInLift) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        bool Fallible(INamedTypeSymbol carrier)
            => carrier.AllInterfaces.Prepend(carrier)
                .Any(face => IsSame(face, package.Kind) && face.TypeArguments is [var trait, ..] && trait.AllInterfaces.Any(held => IsSame(held, package.Fallible)));
        bool Throws(IInvocationOperation call, ITypeSymbol element)
            => (call.TargetMethod.AssociatedExtensionImplementation ?? call.TargetMethod) is var method && package.Unwrap(method)
                ? (method.ReducedFrom ?? method).OriginalDefinition.ReturnType.NullableAnnotation is not NullableAnnotation.Annotated
                : SymbolEqualityComparer.Default.Equals(call.Type, element)
                    && (IsOneOf(call.TargetMethod, package.Matches) || IsSame(call.TargetMethod.ContainingAssembly, package.Prelude?.ContainingAssembly))
                    && call.Arguments.Any(static argument => Lambda(argument.Value) is { } handler && SingleOperation(handler.Body) is IThrowOperation);
        ITypeSymbol? Carried(IInvocationOperation call, INamedTypeSymbol carrier, CancellationToken token)
            => EnclosingReturnType(call, token) is { } returned && (package.Result(returned) || package.Effect(returned))
            && (IsSame(carrier, package.Option) || !IsSame(returned, package.Option))
                ? returned
                : FirstAncestor<IAnonymousFunctionOperation>(call, static _ => true) is { } thunk && SingleOperation(thunk.Body) == call
                    && ExplicitParent(thunk) is IDelegateCreationOperation creation
                    && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var consumer }, Parameter.Ordinal: var ordinal }
                    && consumer.ContainingType.GetMembers(consumer.Name).OfType<IMethodSymbol>().Any(sibling => sibling.Parameters.Length == consumer.Parameters.Length
                        && sibling.Parameters[ordinal].Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters: var taken, ReturnType: var accepted } }
                        && taken.Length == thunk.Symbol.Parameters.Length && IsSame(accepted, carrier))
                    ? carrier
                    : call.SemanticModel?.GetEnclosingSymbol(call.Syntax.SpanStart, token) is IMethodSymbol {
                        IsStatic: false, MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol { IsOverride: false } property,
                    } && !ImplementsInterfaceMember(property)
                        ? carrier.ConstructedFrom.Construct([.. carrier.TypeArguments.Take(carrier.TypeArguments.Length - 1), property.Type])
                        : null;
        bool Cased(IPatternOperation pattern, bool holds)
            => pattern switch {
                INegatedPatternOperation { Pattern: var negated } => Cased(negated, !holds),
                ITypePatternOperation { MatchedType: var tested } => IsOneOf(tested, holds ? package.SuccessCases : package.FailureCases),
                IDeclarationPatternOperation { MatchedType: var tested } => IsOneOf(tested, holds ? package.SuccessCases : package.FailureCases),
                IRecursivePatternOperation { MatchedType: var tested } => holds && IsOneOf(tested, package.SuccessCases),
                _ => false,
            };
        bool Proven(IInvocationOperation call, IOperation held, OperationAnalysisContext analysis)
            => Variable(SkipConversions(held)) is { } read && !References(call, read).Any(IsWrite)
            && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Guarded(call, (condition, holds) => SkipConversions(condition) switch {
                IPropertyReferenceOperation { Instance: { } tested, Property: var outcome }
                    => IsSame(Variable(SkipConversions(tested)), read) && IsOneOf(outcome, holds ? package.Succeeded : package.Failed),
                IIsTypeOperation { ValueOperand: var tested, TypeOperand: var kind, IsNegated: var negated }
                    => IsSame(Variable(SkipConversions(tested)), read) && IsOneOf(kind, holds != negated ? package.SuccessCases : package.FailureCases),
                IIsPatternOperation { Value: var tested, Pattern: var pattern } => IsSame(Variable(SkipConversions(tested)), read) && Cased(pattern, holds),
                _ => false,
            });
        return package.Fallible is null ? [] : [new AnalyzerAction.Operation([OperationKind.Invocation], (operation, analysis) => {
            if (operation is IInvocationOperation call && Receiver(call) is { Type: INamedTypeSymbol { TypeArguments: [.., var element] } carrier } held
                && Throws(call, element) && Fallible(carrier) && Carried(call, carrier, analysis.CancellationToken) is { } carried && !Proven(call, held, analysis))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.ThrownFailureInLift, call.Syntax.GetLocation(), call.Syntax, carried.ToDisplayString(s_displayFormat), held.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TriedDisposeRule() : CompilationStartAnalyzer(Descriptors.TriedDispose) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        return package.TryLifts.IsEmpty || package.TryRuns.IsEmpty ? [] : [new AnalyzerAction.MemberReference(package.TryRuns, (found, analysis) => {
            if (found is IInvocationOperation run && Receiver(run) is { } tried && SkipConversions(tried) is IInvocationOperation { Arguments: [var argument] } lift
                && IsOneOf(lift.TargetMethod, package.TryLifts) && runtime.Released(argument.Value) is { } released
                && host.Flow(run, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(released) is { IsEmpty: false } origins
                && origins.All(static origin => origin is IObjectCreationOperation))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TriedDispose, run.Syntax.GetLocation(), run.Syntax, released.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedReleaseRule() : CompilationStartAnalyzer(Descriptors.DroppedRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<ISymbol> leases = package.Leases.RemoveAll(static lease => lease is not IMethodSymbol { Parameters.Length: 1 });
        bool Fresh(IOperation acquired)
            => package.Opened(acquired) is IObjectCreationOperation { Initializer: null, Arguments: var given } && given.All(argument => runtime.Detached(argument.Value.Type));
        bool Adopted(IOperation work)
            => work.DescendantsAndSelf().Any(held => IsSame(held.Type, package.EnvIO)
                && (ExplicitParent(held) is not IFieldReferenceOperation { Field: var read } || !IsSame(read, package.Token)));
        bool Drawn(IOperation read)
            => ExplicitParent(read) switch {
                IMethodReferenceOperation { Method.ReturnType: var returned } => runtime.Detached(returned),
                (IInvocationOperation or IPropertyReferenceOperation) and { Type: var drawn } used => !IsWrite(used) && runtime.Detached(drawn),
                _ => false,
            };
        return package.BracketFail is null ? [] : [new AnalyzerAction.MemberReference(leases, (found, analysis) => {
            if (found is IInvocationOperation { Arguments: [{ Value: var acquired }], TargetMethod.TypeArguments: [.., var resource] } lease && Fresh(acquired)
                && package.Scope(lease) is { Instance: { } work } scope && IsSame(scope.TargetMethod, package.BracketFail) && !Adopted(work)
                && work.DescendantsAndSelf().Where(read => package.Leased(read, analysis.CancellationToken) == lease).ToImmutableArray() is { IsEmpty: false } reads
                && reads.All(Drawn))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.DroppedRelease, lease.Syntax.GetLocation(), [NameLocation(scope)], lease.Syntax, resource.ToDisplayString(s_displayFormat)));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StagedReleaseRule() : CompilationStartAnalyzer(Descriptors.StagedRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        bool Staged(ITypeSymbol? returned) => package.Effect(returned) && returned is INamedTypeSymbol { TypeArguments: [.., var inner] } && package.Effect(inner);
        IOperation? Created(IOperation held, CancellationToken token)
            => package.Bound(held, token) is { } source && package.Opened(source) is IObjectCreationOperation created && runtime.Releasing(created.Type) ? source : null;
        bool Deferred(IOperation lease, IOperation source, CancellationToken token)
            => Iterate(lease.Parent, static held => held.Parent).TakeWhile(held => !held.Syntax.Span.Contains(source.Syntax.Span)).OfType<IAnonymousFunctionOperation>()
                .Any(step => package.Effect(step.Symbol.ReturnType) && ExplicitParent(step) is IDelegateCreationOperation creation
                    && ExplicitParent(creation) is IArgumentOperation {
                        Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: ITypeParameterSymbol },
                        Parent: IInvocationOperation { TargetMethod: var map } projection,
                    } && InAssemblyOf(map, package.Prelude) && Staged(EnclosingReturnType(projection, token)));
        return package.Leases.IsEmpty ? [] : [new AnalyzerAction.MemberReference(package.Leases, (found, analysis) => {
            if (found is IInvocationOperation lease && Argument(lease, 0) is { } acquired && package.Opened(acquired) is { } held
                && Created(held, analysis.CancellationToken) is { } source && Deferred(lease, source, analysis.CancellationToken))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.StagedRelease, lease.Syntax.GetLocation(), [source.Syntax.GetLocation()], lease.Syntax, held.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SynchronousReleaseRule() : CompilationStartAnalyzer(Descriptors.SynchronousRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ITypeSymbol? Suspending(IInvocationOperation lease)
            => lease is { Arguments.Length: 1, TargetMethod.TypeArguments: [.., var resource] } ? runtime.Suspends(resource) ? resource : null
                : Argument(lease, 1)?.Descendants().OfType<IInvocationOperation>().FirstOrDefault(call => runtime.Frees(call.TargetMethod) && !call.TargetMethod.ReturnsVoid
                    && call.Instance is { } released && runtime.Suspends(SkipConversions(released).Type)) is { Instance: { } closed } ? SkipConversions(closed).Type
                : null;
        return package.Bracket is null ? [] : [new AnalyzerAction.MemberReference(package.Leases, (found, analysis) => {
            if (found is IInvocationOperation lease && Suspending(lease) is { } resource && package.Scope(lease) is { } scope && IsSame(scope.TargetMethod, package.Bracket))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.SynchronousRelease, lease.Syntax.GetLocation(), [NameLocation(scope)], lease.Syntax, resource.ToDisplayString(s_displayFormat)));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LeaseIdentityRule() : CompilationStartAnalyzer(Descriptors.LeaseIdentity) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<ISymbol> registrations = [.. package.Leases, .. host.Members("O:LanguageExt.Resources.Acquire", "O:LanguageExt.Resources.AcquireAsync")];
        static ITypeSymbol? Key(IInvocationOperation registration)
            => registration.TargetMethod.TypeArguments is [.., { TypeKind: TypeKind.Struct, SpecialType: SpecialType.None } key]
                && !key.GetMembers().Any(static member => member is IFieldSymbol { IsStatic: false }) ? key : null;
        bool Unrivaled(IInvocationOperation registration, ITypeSymbol key)
            => IsOneOf(registration.TargetMethod, package.Leases) && package.Scope(registration) is { } scope
            && !scope.Descendants().OfType<IInvocationOperation>().Any(other => other != registration && IsOneOf(other.TargetMethod, registrations)
                && SymbolEqualityComparer.Default.Equals(Key(other), key) && package.Scope(other) == scope);
        return registrations.IsEmpty ? [] : [new AnalyzerAction.MemberReference(registrations, (found, analysis) => {
            if (found is IInvocationOperation registration && Key(registration) is { } key && !Unrivaled(registration, key))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.LeaseIdentity, registration.Syntax.GetLocation(), registration.Syntax, key.ToDisplayString(s_displayFormat)));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnjoinedRaceRule() : CompilationStartAnalyzer(Descriptors.UnjoinedRace) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        INamedTypeSymbol? source = host.Type(typeof(CancellationTokenSource));
        INamedTypeSymbol? cancellation = host.Type(typeof(CancellationToken));
        ImmutableArray<ISymbol> tasks = host.Members("O:System.Threading.Tasks.Task.WhenAny");
        ImmutableArray<ISymbol> effects = host.Members("O:LanguageExt.Prelude.awaitAny").RemoveAll(race => !Raw(race));
        bool Raw(ISymbol race)
            => race is IMethodSymbol { Parameters: [{ Type: var given }, ..] } && given switch {
                IArrayTypeSymbol { ElementType: var element } => element,
                INamedTypeSymbol { TypeArguments: [var element] } => element,
                _ => null,
            } is INamedTypeSymbol { TypeArguments: [.., var yielded] } branch && !IsSame(branch, package.Fork) && !IsSame(yielded, package.Fork);
        bool Settled(IOperation read, IOperation race)
            => ContainingBody(read) == ContainingBody(race) && ExplicitParent(read) is IPropertyReferenceOperation { Type: var drawn } && (runtime.Detached(drawn) || IsSame(drawn, cancellation));
        IOperation? Leased(IInvocationOperation race, CancellationToken token)
            => package.Scope(race) is { } scope && IsSame(scope.TargetMethod, package.Bracket)
                ? race.Arguments.SelectMany(static argument => argument.Descendants()).FirstOrDefault(read => !IsSame(read.Type, package.Fork) && !Settled(read, race)
                    && package.Leased(read, token) is { } lease && package.Scope(lease) == scope)
                : null;
        static IEnumerable<IOperation> Branches(IInvocationOperation race)
            => race.Arguments.SelectMany(static argument => SkipConversions(argument.Value) switch {
                IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
                ICollectionExpressionOperation { Elements: var elements } => elements,
                var branch => [branch],
            }).Select(SkipConversions);
        static IOperation? Started(IOperation branch, IInvocationOperation race)
            => Variable(branch) is not ILocalSymbol { IsUsing: false } local ? branch
                : Root(race).Descendants().OfType<IVariableDeclaratorOperation>().FirstOrDefault(row => IsSame(row.Symbol, local)) is { Initializer.Value: var started } declared
                    && References(race, local).All(read => race.Syntax.Span.Contains(read.Syntax.Span))
                    && FirstAncestor<ILoopOperation>(race, loop => !loop.Syntax.Span.Contains(declared.Syntax.Span)) is null ? SkipConversions(started)
                : null;
        IOperation? Usages(IInvocationOperation race)
            => Branches(race).Select(branch => Started(branch, race)).OfType<IOperation>().SelectMany(static started => started.DescendantsAndSelf())
                .FirstOrDefault(read => read is ILocalReferenceOperation { Local: { IsUsing: true, Type: var held } } && !IsSame(held, source) && !Settled(read, race)
                    && !(ContainingBody(read) == ContainingBody(race)
                        && ExplicitParent(Iterate(read, static held => ExplicitParent(held) as IPropertyReferenceOperation).Last()) is IInvocationOperation));
        return tasks.IsEmpty && effects.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. tasks, .. effects], (found, analysis) => {
            if (found is IInvocationOperation race && (IsOneOf(race.TargetMethod, tasks) ? Usages(race) : Leased(race, analysis.CancellationToken)) is { } read)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnjoinedRace, NameLocation(race), [read.Syntax.GetLocation()], DisplayName(race.TargetMethod), read.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EarlyRunRule() : CompilationStartAnalyzer(Descriptors.EarlyRun) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol? cancellation = host.Type(typeof(CancellationToken));
        ISymbol? none = cancellation?.GetMembers(nameof(CancellationToken.None)).SingleOrDefault();
        bool Supplied(IOperation origin)
            => !IsNullConstant(origin) && !IsSame(TargetSymbol(origin), none) && origin switch {
                IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true } => false,
                IInvocationOperation made when IsOneOf(made.TargetMethod, package.Environments)
                    => made.Arguments.Any(argument => argument.ArgumentKind is not ArgumentKind.DefaultValue && Supplied(SkipConversions(argument.Value))),
                _ => true,
            };
        bool Environed(IArgumentOperation argument, DataFlow flow)
            => argument is { ArgumentKind: not ArgumentKind.DefaultValue, Parameter.Type: var type, Value: var value }
            && (IsSame(type, package.EnvIO) || IsSame(type, cancellation)) && flow.ReachingDefinitions(value).Any(Supplied);
        IInvocationOperation? Consuming(IOperation run)
            => FirstAncestor<IOperation>(run, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is IAnonymousFunctionOperation function
            && ExplicitParent(function) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation member }
                ? package.Effect(member.TargetMethod.ContainingType) || package.Effect(Receiver(member)?.Type) ? member
                    : package.Result(Receiver(member)?.Type) ? Consuming(member)
                    : null
                : null;
        return package.Runs.IsEmpty ? [] : [new AnalyzerAction.MemberReference(package.Runs, (found, analysis) => {
            if (found is IInvocationOperation run && Consuming(run) is { } member
                && host.Flow(run, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && !run.Arguments.Any(argument => Environed(argument, flow)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.EarlyRun, run.Syntax.GetLocation(), run.Syntax, DisplayName(member.TargetMethod)));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DiscardedValueRule() : CompilationStartAnalyzer(Descriptors.DiscardedValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<IMethodSymbol> maps = package.Methods("Map");
        ITypeSymbol? Carried(ITypeSymbol? type)
            => type is INamedTypeSymbol named
                ? named.AllInterfaces.Prepend(named).FirstOrDefault(face => IsSame(face.OriginalDefinition, package.Kind))?.TypeArguments[1]
                : null;
        bool Discards(IMethodSymbol? method)
            => method is { OriginalDefinition.Parameters: [{ Type: INamedTypeSymbol kept }, { Type: INamedTypeSymbol { TypeArguments: [_, ITypeParameterSymbol] } next }] }
            && IsSame(method.ContainingAssembly, package.Kind?.ContainingAssembly)
            && IsSame(kept.OriginalDefinition, package.Kind) && IsSame(next.OriginalDefinition, package.Kind);
        Diagnostic? Dropped(IBinaryOperation sequence, SemanticModel model, CancellationToken token)
            => SkipConversions(sequence.LeftOperand) switch {
                IInvocationOperation { Arguments: [{ Value: var lifted }] } call when IsOneOf(call.TargetMethod, package.Pures) && RuntimeSymbols.Total(lifted)
                    && (!IsOneOf(call.TargetMethod, package.Somes) || lifted.Type?.IsValueType is true || lifted.ConstantValue is { HasValue: true, Value: not null })
                    => Descriptors.DiscardedValue.With(
                        call.Syntax.GetLocation(), model, [Edits.Replace(sequence.Syntax, $"{sequence.RightOperand}")], token, call.Syntax, sequence.RightOperand.Syntax),
                IInvocationOperation call when IsOneOf(call.TargetMethod, maps) && Receiver(call) is { } source
                    && call.Arguments.Where(argument => argument.Value != source).ToImmutableArray() is [{ Value: var mapper }]
                    && Lambda(mapper) is { Body: var body } && SingleOperation(body) is { } mapped && RuntimeSymbols.Total(mapped)
                    => Descriptors.DiscardedValue.With(call.Syntax.GetLocation(), model, [Edits.Replace(call.Syntax, $"{source}")], token, call.Syntax, source.Syntax),
                _ => null,
            };
        ImmutableArray<ISymbol> sequences = package.Sequences.RemoveAll(held => !Discards(held as IMethodSymbol));
        return sequences.IsEmpty ? [] : [new AnalyzerAction.MemberReference(sequences, (found, analysis) => {
            if (found is IBinaryOperation { LeftOperand: var left, SemanticModel: { } model } sequence && !IsCapturedAsSyntax(sequence, host)
                && Carried(SkipConversions(left).Type) is { } value && !IsSame(value, package.Unit) && Dropped(sequence, model, analysis.CancellationToken) is { } finding)
                analysis.ReportDiagnostic(finding);
        })];
    }
}
