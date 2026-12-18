using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LiftedContinuationRule() : CompilationStartAnalyzer(Descriptors.LiftedContinuation) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ImmutableArray<IMethodSymbol> lifts = GetMethods(package.IOModule, "lift");
        ImmutableArray<IMethodSymbol> pures = [.. GetMethods(package.IOModule, "pure"), .. GetMethods(package.Prelude, "Pure")];
        ImmutableArray<IMethodSymbol> binds = GetMethods(package.IO, "Bind");
        ImmutableArray<IMethodSymbol> continuations = [.. binds, .. GetMethods(package.IO, "SelectMany")];
        IMethodSymbol? map = GetMethods(package.IO, "Map").FirstOrDefault(static method => method.Parameters is [{ Type.TypeKind: TypeKind.Delegate }]);

        // --- [OPERANDS]

        (IOperation Value, ExpressionSyntax Syntax)? LiftedValue(IInvocationOperation step)
            => step.Arguments is not [{ Value: var argument }] ? null
                : Lambda(argument) is { } thunk
                    ? IsOneOf(step.TargetMethod, lifts) && SingleOperation(thunk.Body) is { } result
                        && thunk.Syntax is LambdaExpressionSyntax { ExpressionBody: { } body } and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
                        && !thunk.Body.Descendants().OfType<IParameterReferenceOperation>().Any(reference => IsSame(reference.Parameter.ContainingSymbol, thunk.Symbol))
                            ? (result, body)
                            : null
                : IsOneOf(step.TargetMethod, pures) && argument.Syntax is ExpressionSyntax value ? (SkipConversions(argument), value)
                : null;
        (IAnonymousFunctionOperation Function, IInvocationOperation Bind)? Continuation(IInvocationOperation step)
            => ExplicitParent(step) is IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation function } } && SingleOperation(function.Body) == step
            && LanguageExtSymbols.DelegateArgument(function) is { Parent: IInvocationOperation bind } && IsOneOf(bind.TargetMethod, continuations)
                ? (function, bind)
                : null;

        // --- [REPLACEMENTS]

        static (string Text, Location Location, ImmutableArray<Edit> Edits)? LetClause(IInvocationOperation step, IOperation value, ExpressionSyntax syntax)
            => step.Syntax.Parent is FromClauseSyntax { Type: null, Parent: QueryBodySyntax } clause
            && SymbolEqualityComparer.IncludeNullability.Equals(value.Type, step.TargetMethod.TypeArguments.FirstOrDefault())
                ? (FormattableString.Invariant($"let {clause.Identifier.Text} = {syntax}"), step.Syntax.GetLocation(), [Edits.Replace(clause, $"let {clause.Identifier} = {syntax}")])
                : null;
        static (string Text, Location Location, ImmutableArray<Edit> Edits)? MappedBind(
            IInvocationOperation step, IOperation value, ExpressionSyntax syntax, IAnonymousFunctionOperation function, IInvocationOperation bind, IMethodSymbol map, SemanticModel model)
            => bind is { TargetMethod.TypeArguments: [var result], Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Expression: var source } } }
            && function.Syntax is LambdaExpressionSyntax { AsyncKeyword.RawKind: 0, ExpressionBody: not null } lambda and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
                ? (SymbolEqualityComparer.IncludeNullability.Equals(value.Type, result), IsSame(Variable(value), function.Symbol.Parameters.FirstOrDefault())) switch {
                    (true, true) => (source.ToString(), NameLocation(bind), [Edits.Replace(bind.Syntax, $"{source}")]),
                    (true, false) => (FormattableString.Invariant($"{map.Name}({lambda.WithExpressionBody(syntax)})"), NameLocation(bind),
                        [Edits.Replace(bind.Syntax, $"{source}.{map}({lambda})"), Edits.Replace(step.Syntax, $"{syntax}")]),
                    (false, _) => (FormattableString.Invariant($"{map.Name}<{result.ToMinimalDisplayString(model, step.Syntax.SpanStart)}>({lambda.WithExpressionBody(syntax)})"), NameLocation(bind),
                        [Edits.Replace(bind.Syntax, $"{source}.{map}<{result}>({lambda})"), Edits.Replace(step.Syntax, $"{syntax}")]),
                }
                : null;
        (string Text, Location Location, ImmutableArray<Edit> Edits)? DirectLift(IInvocationOperation step, IOperation value, ExpressionSyntax syntax, ITypeSymbol result)
            => step.Syntax is InvocationExpressionSyntax { Expression: var lift, ArgumentList.Arguments: [{ NameColon: null }] } && Variable(value) is { } variable
            && lifts.FirstOrDefault(method => method.Parameters is [{ Type: var accepted }] && IsSame(accepted, result)) is { } direct
            && !References(step, variable).Any(static reference => IsWrite(reference) || reference.Parent is IAddressOfOperation || reference.Syntax.Parent is RefExpressionSyntax)
                ? (FormattableString.Invariant($"{lift}({syntax})"), step.Syntax.GetLocation(), [Edits.Replace(step.Syntax, $"{lift}({syntax})") with { Rebound = [direct] }])
                : null;
        (string Text, Location Location, ImmutableArray<Edit> Edits)? Replacement(
            IInvocationOperation step, IOperation value, ExpressionSyntax syntax, IAnonymousFunctionOperation function, IInvocationOperation bind, SemanticModel model)
            => step.TargetMethod.OriginalDefinition.Parameters[0].Type switch {
                INamedTypeSymbol { DelegateInvokeMethod.ReturnType: INamedTypeSymbol result } => DirectLift(step, value, syntax, result),
                ITypeParameterSymbol or INamedTypeSymbol { DelegateInvokeMethod.ReturnType: ITypeParameterSymbol } when RuntimeSymbols.IsTotal(value)
                    => IsOneOf(bind.TargetMethod, binds) ? MappedBind(step, value, syntax, function, bind, map, model) : LetClause(step, value, syntax),
                _ => null,
            };
        return map is null || lifts.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. lifts, .. pures], (operation, analysis) =>
                operation is IInvocationOperation { SemanticModel: { } model } step && !IsCapturedAsSyntax(step, host)
                && LiftedValue(step) is (var value, var syntax) && Continuation(step) is (var function, var bind)
                && Replacement(step, value, syntax, function, bind, model) is (var text, var location, var edits)
                    ? [Descriptors.LiftedContinuation.With(location, model, edits, analysis.CancellationToken, bind.TargetMethod.Name, step.Syntax, text)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FinInEffectRule() : CompilationStartAnalyzer(Descriptors.FinInEffect) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        bool IsFailureResult(ITypeSymbol? type)
            => type is INamedTypeSymbol named
            && (IsSame(named, package.Fin) || IsSame(named, package.Try)
                || ((IsSame(named, package.Either) || IsSame(named, package.Validation)) && IsSame(named.TypeArguments[0], package.Error)));
        bool HasNestedResult(ITypeSymbol? type) => package.IsEffect(type) && type is INamedTypeSymbol { TypeArguments: [.., var value] } && IsFailureResult(value);
        static (ITypeSymbol Type, Location? Location)? DeclaredType(ISymbol symbol)
            => symbol switch {
                IMethodSymbol { MethodKind: MethodKind.Ordinary, IsOverride: false, PartialDefinitionPart: null } method when !ImplementsInterfaceMember(method)
                    => (method.ReturnType, method.Locations.FirstOrDefault()),
                IPropertySymbol { IsOverride: false, PartialDefinitionPart: null } property when !ImplementsInterfaceMember(property) => (property.Type, property.Locations.FirstOrDefault()),
                IFieldSymbol { IsImplicitlyDeclared: false } field => (field.Type, field.Locations.FirstOrDefault()),
                IParameterSymbol { ContainingSymbol: IMethodSymbol { IsOverride: false, PartialDefinitionPart: null } method } parameter when !ImplementsInterfaceMember(method)
                    => (parameter.Type, parameter.Locations.FirstOrDefault()),
                _ => null,
            };
        bool IsReadByPackage(IVariableDeclaratorOperation local)
            => local.Initializer is { Value: var initial }
            && TargetSymbol(Iterate(SkipConversions(initial), value => package.NarrowedOperand(value) is { } operand ? SkipConversions(operand) : null).Last())
                is { OriginalDefinition: var member }
            && MemberType(member) is INamedTypeSymbol { TypeArguments: [.., var result] } && IsFailureResult(result) && InAssemblyOf(member, package.Prelude)
            && References(local, local.Symbol).ToImmutableArray() is { IsEmpty: false } reads
            && reads.All(read => ExplicitParent(read) is { } parent && InAssemblyOf(TargetSymbol(parent is IArgumentOperation { Parent: { } call } ? call : parent), package.Prelude));
        static IEnumerable<Diagnostic> Report(ITypeSymbol type, Location? location)
            => location is null ? [] : [Diagnostic.Create(Descriptors.FinInEffect, location, type.ToDisplayString(s_displayFormat))];
        return [
            new AnalyzerAction.Symbol([SymbolKind.Method, SymbolKind.Property, SymbolKind.Field, SymbolKind.Parameter], (symbol, _) =>
                DeclaredType(symbol) is (var type, var location) && HasNestedResult(type) ? Report(type, location) : []),
            new AnalyzerAction.Operation([OperationKind.VariableDeclarator], (operation, _) =>
                operation is IVariableDeclaratorOperation { Symbol.Type: var type } local && HasNestedResult(type) && !IsReadByPackage(local)
                    ? Report(type, operation.Syntax.GetLocation())
                    : []),
            new AnalyzerAction.Operation([OperationKind.Invocation], (operation, _) =>
                operation is IInvocationOperation { Type: { } type } call && HasNestedResult(type)
                && call.Arguments.Any(argument => IsFailureResult(argument.Value.Type))
                && ExplicitParent(call) is not (IReturnOperation or IVariableInitializerOperation)
                    ? Report(type, operation.Syntax.GetLocation())
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrownFailureInLiftRule() : CompilationStartAnalyzer(Descriptors.ThrownFailureInLift) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        INamedTypeSymbol? fallible = host.Type("T:LanguageExt.Traits.Fallible`2");
        if (fallible is null) return [];

        ImmutableArray<ISymbol> successCases = host.Members("T:LanguageExt.Fin`1.Succ", "T:LanguageExt.Either`2.Right", "T:LanguageExt.Validation`2.Success");
        ImmutableArray<ISymbol> failureCases = host.Members("T:LanguageExt.Fin`1.Fail", "T:LanguageExt.Either`2.Left", "T:LanguageExt.Validation`2.Fail");
        ConcurrentDictionary<INamedTypeSymbol, bool> fallibles = new(SymbolEqualityComparer.Default);
        bool HasFailureChannel(INamedTypeSymbol carrier)
            => fallibles.GetOrAdd(carrier.OriginalDefinition, definition => definition.AllInterfaces.Prepend(definition).Any(type
                => IsSame(type, package.Kind) && type.TypeArguments is [var trait, ..] && trait.AllInterfaces.Any(contract => IsSame(contract, fallible))));
        bool ThrowsFailure(IInvocationOperation call)
            => package.IsUnwrap(call.TargetMethod)
                ? OriginalDeclaration(call.TargetMethod) is IMethodSymbol { ReturnType.NullableAnnotation: not NullableAnnotation.Annotated }
                : InAssemblyOf(call.TargetMethod, package.Prelude)
                    && call.Arguments.Any(static argument => Lambda(argument.Value) is { } handler && SingleOperation(handler.Body) is IThrowOperation);

        // --- [TARGETS]

        static bool AcceptsCarrier(IInvocationOperation call, INamedTypeSymbol carrier)
            => FirstAncestor<IAnonymousFunctionOperation>(call, static _ => true) is { } function
            && LanguageExtSymbols.DelegateArgument(function) is { Parent: IInvocationOperation { TargetMethod: var method }, Parameter.Ordinal: var ordinal }
            && method.ContainingType.GetMembers(method.Name).OfType<IMethodSymbol>().Any(overload => overload.Parameters.Length == method.Parameters.Length
                && overload.Parameters[ordinal].Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters: var inputs, ReturnType: var output } }
                && inputs.Length == function.Symbol.Parameters.Length && IsSame(output, carrier));
        ITypeSymbol? ResultType(IInvocationOperation call, INamedTypeSymbol carrier, CancellationToken token)
            => EnclosingReturnType(call, token) is { } type && (package.IsResult(type) || package.IsEffect(type))
            && (IsSame(carrier, package.Option) || !IsSame(type, package.Option)) ? type
                : AcceptsCarrier(call, carrier) ? carrier
                : call.SemanticModel?.GetEnclosingSymbol(call.Syntax.SpanStart, token) is IMethodSymbol {
                    IsStatic: false, MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol { IsOverride: false } property,
                } && !ImplementsInterfaceMember(property)
                    ? carrier.ConstructedFrom.Construct([.. carrier.TypeArguments.RemoveAt(carrier.TypeArguments.Length - 1), property.Type])
                    : null;

        // --- [GUARDS]

        bool IsGuarded(IInvocationOperation call, IOperation receiver, DataFlow flow)
            => Variable(SkipConversions(receiver)) is { } variable && !References(call, variable).Any(IsWrite)
            && flow.Guarded(call, (condition, outcome) => SkipConversions(condition) switch {
                IPropertyReferenceOperation { Instance: { } tested, Property: var test }
                    => IsSame(Variable(SkipConversions(tested)), variable) && IsOneOf(test, outcome ? package.SuccessTests : package.FailureTests),
                IIsTypeOperation { ValueOperand: var tested, TypeOperand: var type, IsNegated: var negated }
                    => IsSame(Variable(SkipConversions(tested)), variable) && IsOneOf(type, outcome != negated ? successCases : failureCases),
                ITypePatternOperation { MatchedType: var type } pattern when MatchedValue(pattern) is { } tested
                    => IsSame(Variable(SkipConversions(tested)), variable) && IsOneOf(type, outcome ? successCases : failureCases),
                IDeclarationPatternOperation { MatchedType: var type } pattern when MatchedValue(pattern) is { } tested
                    => IsSame(Variable(SkipConversions(tested)), variable) && IsOneOf(type, outcome ? successCases : failureCases),
                IRecursivePatternOperation { MatchedType: var type, PropertySubpatterns: var properties, DeconstructionSubpatterns: var positions } pattern
                    when MatchedValue(pattern) is { } tested
                    => IsSame(Variable(SkipConversions(tested)), variable)
                    && (outcome ? IsOneOf(type, successCases) : properties.IsEmpty && positions.IsEmpty && IsOneOf(type, failureCases)),
                _ => false,
            });
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation], (operation, analysis) =>
                operation is IInvocationOperation call && Receiver(call) is { Type: INamedTypeSymbol { TypeArguments: [.., var element] } carrier } receiver
                && SymbolEqualityComparer.Default.Equals(call.Type, element) && HasFailureChannel(carrier) && ThrowsFailure(call)
                && ResultType(call, carrier, analysis.CancellationToken) is { } result
                && !IsGuarded(call, receiver, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Diagnostic.Create(Descriptors.ThrownFailureInLift, call.Syntax.GetLocation(), call.Syntax, result.ToDisplayString(s_displayFormat), receiver.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TriedDisposeRule() : CompilationStartAnalyzer(Descriptors.TriedDispose) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Try is null) return [];

        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        ImmutableArray<ISymbol> tryLifts = host.Members("O:LanguageExt.Try.lift");
        return [
            new AnalyzerAction.MemberReference(package.TryRuns, (operation, analysis) =>
                operation is IInvocationOperation run && Receiver(run) is { } receiver && SkipConversions(receiver) is IInvocationOperation { Arguments: [{ Value: var callback }] } lift
                && IsOneOf(lift.TargetMethod, tryLifts) && runtime.DisposedValue(callback) is { } resource
                && host.Flow(run, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(resource) is { IsEmpty: false } origins
                && origins.All(static origin => origin is IObjectCreationOperation)
                    ? [Diagnostic.Create(Descriptors.TriedDispose, run.Syntax.GetLocation(), run.Syntax, resource.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedReleaseRule() : CompilationStartAnalyzer(Descriptors.DroppedRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ISymbol? bracketFail = host.Members("M:LanguageExt.IO`1.BracketFail").FirstOrDefault();
        if (bracketFail is null) return [];

        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        ISymbol? envIOToken = host.Members("F:LanguageExt.EnvIO.Token").FirstOrDefault();
        bool IsPlainCreation(IOperation acquisition)
            => package.AcquiredValue(acquisition) is IObjectCreationOperation { Initializer: null, Arguments: var arguments }
            && arguments.All(argument => runtime.IsPlainData(argument.Value.Type));
        bool SharesEnvironment(IOperation work)
            => work.DescendantsAndSelf().Any(operation => IsSame(operation.Type, package.EnvIO)
                && (ExplicitParent(operation) is not IFieldReferenceOperation { Field: var field } || !IsSame(field, envIOToken)));
        bool ReadsPlainData(IOperation read)
            => ExplicitParent(read) switch {
                IMethodReferenceOperation { Method.ReturnType: var result } => runtime.IsPlainData(result),
                IInvocationOperation { Type: var result, Arguments: var arguments } call
                    => runtime.IsPlainData(result) && arguments.All(argument => runtime.IsPlainData(argument.Value.Type)),
                IPropertyReferenceOperation { Type: var result } property => !IsWrite(property) && runtime.IsPlainData(result),
                _ => false,
            };
        return [
            new AnalyzerAction.MemberReference(package.Acquisitions, (operation, analysis) =>
                operation is IInvocationOperation { TargetMethod.TypeArguments: [.., var resource] } call && Argument(call, 0) is { } acquisition && IsPlainCreation(acquisition)
                && package.EnclosingScope(call) is { Instance: { } work } scope && IsSame(scope.TargetMethod, bracketFail) && !SharesEnvironment(work)
                && work.DescendantsAndSelf().Where(read => package.AcquiringCall(read, analysis.CancellationToken) == call).ToImmutableArray() is var reads
                && reads.All(ReadsPlainData)
                && (!reads.IsEmpty || (work.Type is INamedTypeSymbol { TypeArguments: [.., var output] } && (runtime.IsPlainData(output) || IsSame(output, package.Unit))))
                    ? [
                        Diagnostic.Create(
                            Descriptors.DroppedRelease, call.Syntax.GetLocation(), [NameLocation(scope)], call.Syntax, resource.ToDisplayString(s_displayFormat)),
                    ]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class StagedReleaseRule() : CompilationStartAnalyzer(Descriptors.StagedRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Acquisitions.IsEmpty) return [];

        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        bool IsNestedEffect(ITypeSymbol? type) => package.IsEffect(type) && type is INamedTypeSymbol { TypeArguments: [.., var inner] } && package.IsEffect(inner);
        IOperation? CreationSource(IOperation resource, CancellationToken token)
            => package.BoundSource(resource, token) is { } source && package.AcquiredValue(source) is IObjectCreationOperation { Type: var type } && runtime.IsDisposable(type) ? source : null;
        bool IsDeferred(IOperation acquisition, IOperation source)
            => Iterate(acquisition.Parent, static operation => operation.Parent).TakeWhile(ancestor => !ancestor.Syntax.Span.Contains(source.Syntax.Span))
                .OfType<IAnonymousFunctionOperation>()
                .Any(function => package.IsEffect(function.Symbol.ReturnType) && LanguageExtSymbols.DelegateArgument(function) is {
                    Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: ITypeParameterSymbol },
                    Parent: IInvocationOperation { TargetMethod: var method } map,
                } && InAssemblyOf(method, package.Prelude) && IsNestedEffect(map.Type));
        return [
            new AnalyzerAction.MemberReference(package.Acquisitions, (operation, analysis) =>
                operation is IInvocationOperation call && Argument(call, 0) is { } acquisition && package.AcquiredValue(acquisition) is { } resource
                && CreationSource(resource, analysis.CancellationToken) is { } source && IsDeferred(call, source)
                    ? [Diagnostic.Create(Descriptors.StagedRelease, call.Syntax.GetLocation(), [source.Syntax.GetLocation()], call.Syntax, resource.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SynchronousReleaseRule() : CompilationStartAnalyzer(Descriptors.SynchronousRelease) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Bracket is null) return [];

        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        ITypeSymbol? ReleasedType(IInvocationOperation call)
            => call is { Arguments.Length: 1, TargetMethod.TypeArguments: [.., var resource] }
                ? runtime.HasAsyncDispose(resource) ? resource : null
                : Argument(call, 1)?.Descendants().OfType<IInvocationOperation>()
                    .Where(release => release is { Instance: not null, TargetMethod.ReturnsVoid: false } && runtime.IsDispose(release.TargetMethod))
                    .Select(static release => SkipConversions(release.Instance!).Type).FirstOrDefault(runtime.HasAsyncDispose);
        return [
            new AnalyzerAction.MemberReference(package.Acquisitions, (operation, _) =>
                operation is IInvocationOperation call && ReleasedType(call) is { } type
                && package.EnclosingScope(call) is { } scope && IsSame(scope.TargetMethod, package.Bracket)
                    ? [
                        Diagnostic.Create(
                            Descriptors.SynchronousRelease, call.Syntax.GetLocation(), [NameLocation(scope)], call.Syntax, type.ToDisplayString(s_displayFormat)),
                    ]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LeaseIdentityRule() : CompilationStartAnalyzer(Descriptors.LeaseIdentity) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ImmutableArray<ISymbol> registrations = [.. package.Acquisitions, .. host.Members("O:LanguageExt.Resources.Acquire", "O:LanguageExt.Resources.AcquireAsync")];
        ImmutableArray<INamedTypeSymbol> contentEqualities = [.. host.Members(MemberRole.ContentEquality).OfType<INamedTypeSymbol>()];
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
        return [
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
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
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
            => ContainingBody(read) == ContainingBody(race) && ExplicitParent(read) is IPropertyReferenceOperation { Type: var type } && (runtime.IsPlainData(type) || IsSame(type, tokenType));

        // --- [EFFECTS]

        IOperation? AcquiredRead(IInvocationOperation race, CancellationToken token)
            => package.EnclosingScope(race) is { } scope && IsSame(scope.TargetMethod, package.Bracket)
                ? race.Arguments.SelectMany(static argument => argument.Descendants()).FirstOrDefault(read => !IsSame(read.Type, fork) && !CopiesValue(read, race)
                    && package.AcquiringCall(read, token) is { } call && package.EnclosingScope(call) == scope)
                : null;

        // --- [TASKS]

        static IEnumerable<IOperation> Branches(IInvocationOperation race)
            => race.Arguments.SelectMany(static argument => SkipConversions(argument.Value) switch {
                IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
                ICollectionExpressionOperation { Elements: var elements } => elements,
                var branch => [branch],
            }).Select(SkipConversions);
        static IOperation? StartedTask(IOperation branch, IInvocationOperation race)
            => Variable(branch) is not ILocalSymbol { IsUsing: false } local ? branch
                : Root(race).Descendants().OfType<IVariableDeclaratorOperation>().FirstOrDefault(declaration => IsSame(declaration.Symbol, local))
                        is { Initializer.Value: var value } declaration
                    && References(race, local).All(read => race.Syntax.Span.Contains(read.Syntax.Span))
                    && FirstAncestor<ILoopOperation>(race, loop => !loop.Syntax.Span.Contains(declaration.Syntax.Span)) is null ? SkipConversions(value)
                : null;
        static bool IsCallReceiver(IOperation read) => ExplicitParent(Iterate(read, static operation => ExplicitParent(operation) as IPropertyReferenceOperation).Last()) is IInvocationOperation;
        static bool IsUsingLocal(ILocalSymbol local, IInvocationOperation race)
            => local.IsUsing || FirstAncestor<IUsingOperation>(race, scope => SkipConversions(scope.Resources) is ILocalReferenceOperation resource && IsSame(resource.Local, local)) is not null;
        IOperation? DisposedRead(IInvocationOperation race)
            => Branches(race).Select(branch => StartedTask(branch, race)).OfType<IOperation>().SelectMany(static task => task.DescendantsAndSelf())
                .FirstOrDefault(read => read is ILocalReferenceOperation { Local: { Type: var type } local } && IsUsingLocal(local, race)
                    && !IsSame(type, tokenSource) && !CopiesValue(read, race)
                    && !(ContainingBody(read) == ContainingBody(race) && IsCallReceiver(read)));
        return [
            new AnalyzerAction.MemberReference([.. taskRaces, .. effectRaces], (operation, analysis) =>
                operation is IInvocationOperation race && (IsOneOf(race.TargetMethod, taskRaces) ? DisposedRead(race) : AcquiredRead(race, analysis.CancellationToken)) is { } read
                    ? [Diagnostic.Create(Descriptors.UnjoinedRace, NameLocation(race), [read.Syntax.GetLocation()], DisplayName(race.TargetMethod), read.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EarlyRunRule() : CompilationStartAnalyzer(Descriptors.EarlyRun) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Runs.IsEmpty) return [];

        INamedTypeSymbol? tokenType = host.Type(typeof(CancellationToken));
        ISymbol? noToken = tokenType?.GetMembers(nameof(CancellationToken.None)).SingleOrDefault();
        ImmutableArray<INamedTypeSymbol> envSources = [
            .. new[] { host.Type("T:LanguageExt.Resources"), tokenType, host.Type(typeof(CancellationTokenSource)) }.OfType<INamedTypeSymbol>(),
        ];
        bool IsLiveValue(IOperation origin)
            => !IsNullConstant(origin) && !IsSame(TargetSymbol(origin), noToken)
            && origin is not (IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true });
        bool SuppliesEnvironment(IOperation origin, DataFlow flow)
            => IsLiveValue(origin) && (origin is not IInvocationOperation factory || !IsOneOf(factory.TargetMethod, package.EnvIOFactories)
                || factory.Arguments.Any(argument => argument.ArgumentKind is not ArgumentKind.DefaultValue
                    && IsOneOf(argument.Parameter?.Type, envSources) && flow.ReachingDefinitions(argument.Value).Any(IsLiveValue)));
        bool PassesCancellation(IArgumentOperation argument, DataFlow flow)
            => argument is { ArgumentKind: not ArgumentKind.DefaultValue, Parameter.Type: var type, Value: var value }
            && (IsSame(type, package.EnvIO) || IsSame(type, tokenType)) && flow.ReachingDefinitions(value).Any(origin => SuppliesEnvironment(origin, flow));
        IInvocationOperation? EnclosingStep(IOperation run)
            => CallGraph.EnclosingFunction(run) is IAnonymousFunctionOperation function && LanguageExtSymbols.DelegateArgument(function) is { Parent: IInvocationOperation step }
                ? package.IsEffect(step.TargetMethod.ContainingType) || package.IsEffect(Receiver(step)?.Type)
                    || (InAssemblyOf(step.TargetMethod, package.Prelude) && package.IsEffect(step.Type)) ? step
                    : package.IsResult(Receiver(step)?.Type) ? EnclosingStep(step)
                    : null
                : null;
        return [
            new AnalyzerAction.MemberReference(package.Runs, (operation, analysis) =>
                operation is IInvocationOperation run && EnclosingStep(run) is { } step
                && host.Flow(run, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && !run.Arguments.Any(argument => PassesCancellation(argument, flow))
                    ? [Diagnostic.Create(Descriptors.EarlyRun, run.Syntax.GetLocation(), run.Syntax, DisplayName(step.TargetMethod))]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DiscardedValueRule() : CompilationStartAnalyzer(Descriptors.DiscardedValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ImmutableArray<IMethodSymbol> maps = package.Methods("Map");
        bool DropsFirstValue(IMethodSymbol method)
            => method is {
                MethodKind: MethodKind.UserDefinedOperator,
                OriginalDefinition.Parameters: [{ Type: INamedTypeSymbol first }, { Type: INamedTypeSymbol { TypeArguments: [_, ITypeParameterSymbol] } second }],
            }
            && IsSame(method.ContainingAssembly, package.Kind?.ContainingAssembly) && IsSame(first, package.Kind) && IsSame(second, package.Kind);
        ImmutableArray<ISymbol> sequences = [.. package.Methods(WellKnownMemberNames.RightShiftOperatorName).Where(DropsFirstValue)];
        ITypeSymbol? ValueType(ITypeSymbol? type)
            => type is INamedTypeSymbol named ? named.AllInterfaces.Prepend(named).FirstOrDefault(contract => IsSame(contract, package.Kind))?.TypeArguments[1] : null;
        (IOperation Value, SyntaxNode Target, IOperation Replacement)? DiscardedValue(IBinaryOperation sequence)
            => SkipConversions(sequence.LeftOperand) switch {
                IInvocationOperation { Arguments: [{ Value: var value }] } call when IsOneOf(call.TargetMethod, package.Pures) && RuntimeSymbols.IsTotal(value)
                    && SymbolEqualityComparer.Default.Equals(SkipConversions(sequence.RightOperand).Type, sequence.Type)
                    && (!IsOneOf(call.TargetMethod, package.Somes) || value.Type?.IsValueType is true || value.ConstantValue is { HasValue: true, Value: not null })
                    => (call, sequence.Syntax, sequence.RightOperand),
                IInvocationOperation call when IsOneOf(call.TargetMethod, maps) && Receiver(call) is { } source
                    && call.Arguments.RemoveAll(argument => argument.Value == source) is [{ Value: var mapper }]
                    && Lambda(mapper) is { Body: var body } && SingleOperation(body) is { } result && RuntimeSymbols.IsTotal(result) => (call, call.Syntax, source),
                _ => null,
            };
        return [
            new AnalyzerAction.MemberReference(sequences, (operation, analysis) =>
                operation is IBinaryOperation { LeftOperand: var left, SemanticModel: { } model } sequence && !IsCapturedAsSyntax(sequence, host)
                && ValueType(SkipConversions(left).Type) is { } type && !IsSame(type, package.Unit) && DiscardedValue(sequence) is (var value, var target, var replacement)
                    ? [
                        Descriptors.DiscardedValue.With(
                            value.Syntax.GetLocation(), model, [Edits.Replace(target, $"{replacement}")], analysis.CancellationToken, value.Syntax, replacement.Syntax),
                    ]
                    : []),
        ];
    }
}
