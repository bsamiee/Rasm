using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.CSharp;

namespace Taraz.Analyzers.LanguageExt;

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
        ImmutableArray<IMethodSymbol> lifts = Members(package.IOModule, "lift");
        ImmutableArray<IMethodSymbol> binds = Members(package.IO, "Bind");
        ImmutableArray<IMethodSymbol> pures = [.. Members(package.IOModule, "pure"), .. Members(package.Prelude, "Pure")];
        ImmutableArray<IMethodSymbol> continuations = [.. binds, .. Members(package.IO, "SelectMany")];
        IMethodSymbol? map = Members(package.IO, "Map").FirstOrDefault(static method => method.Parameters is [{ Type.TypeKind: TypeKind.Delegate }]);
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
                    when !thunk.Body.Descendants().OfType<IParameterReferenceOperation>().Any(reference => Same(reference.Parameter.ContainingSymbol, thunk.Symbol))
                    => Among(step.TargetMethod, lifts) && Sole(thunk.Body) is { } body ? (body, thunked) : null,
                _ => Among(step.TargetMethod, pures) && step.Arguments is [{ Value: { Syntax: ExpressionSyntax given } value }] ? (Stripped(value), given) : null,
            };
        (IAnonymousFunctionOperation Outer, IInvocationOperation Bind)? Continued(IInvocationOperation step)
            => Consumer(step) is IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation outer } } && Sole(outer.Body) == step
            && Consumer(outer) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation bind }
            && Among(bind.TargetMethod, continuations)
                ? (outer, bind)
                : null;
        Mapping? Mapped(IOperation body, IAnonymousFunctionOperation outer, IInvocationOperation bind)
            => outer.Syntax is LambdaExpressionSyntax { AsyncKeyword.RawKind: 0, ExpressionBody: { } lifted } continuation
                and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
            && Among(bind.TargetMethod, binds) && bind.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }
            && bind.TargetMethod.TypeArguments is [var bound]
                ? new(continuation, lifted, access, bound, SymbolEqualityComparer.Default.Equals(body.Type, bound))
                : null;
        (string Text, Location Location, ImmutableArray<Edit> Edits)? Written(
            IInvocationOperation step, IOperation body, ExpressionSyntax syntax, IAnonymousFunctionOperation outer, IInvocationOperation bind, IMethodSymbol map)
            => (Produced(step), RuntimeSymbols.Total(body), step.Syntax.Parent, Mapped(body, outer, bind), step.Syntax) switch {
                (ITypeParameterSymbol, true, FromClauseSyntax { Type: null, Parent: QueryBodySyntax } clause, _, _)
                    when !Among(bind.TargetMethod, binds) && SymbolEqualityComparer.Default.Equals(body.Type, step.TargetMethod.TypeArguments[0])
                    => (FormattableString.Invariant($"let {clause.Identifier.Text} = {syntax}"), step.Syntax.GetLocation(),
                        [Edits.Replace(clause, $"let {clause.Identifier} = {syntax}")]),
                (ITypeParameterSymbol, true, _, { Inferred: true } mapping, _)
                    when body is IParameterReferenceOperation reference && Same(reference.Parameter, outer.Symbol.Parameters.FirstOrDefault())
                    => (mapping.Access.Expression.ToString(), Named(bind), [Edits.Replace(bind.Syntax, $"{mapping.Access.Expression}")]),
                (ITypeParameterSymbol, true, _, { Inferred: true } mapping, _)
                    => (FormattableString.Invariant($"{map.Name}({mapping.Head}{syntax})"), Named(bind), [mapping.Replaced(bind.Syntax, map, types: null, syntax)]),
                (ITypeParameterSymbol, true, _, { } mapping,
                    InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: GenericNameSyntax { TypeArgumentList: var types } } })
                    => (FormattableString.Invariant($"{map.Name}{types}({mapping.Head}{syntax})"), Named(bind), [mapping.Replaced(bind.Syntax, map, types, syntax)]),
                (ITypeParameterSymbol, true, _, { } mapping, _) when step.SemanticModel is { } model
                    => (FormattableString.Invariant($"{map.Name}<{mapping.Bound.ToMinimalDisplayString(model, step.Syntax.SpanStart)}>({mapping.Head}{syntax})"), Named(bind), []),
                (INamedTypeSymbol produced, _, _, _, InvocationExpressionSyntax { Expression: var lift, ArgumentList.Arguments: [{ NameColon: null }] })
                    when Valued(produced) && Variable(body) is { } value
                    && !References(step, value).Any(static reference
                        => OperationFacts.Written(reference) || reference.Parent is IAddressOfOperation || reference.Syntax.Parent is RefExpressionSyntax)
                    && lifts.FirstOrDefault(held => held.Parameters is [{ Type: var accepted }] && Same(accepted, produced)) is { } direct
                    => (FormattableString.Invariant($"{lift}({syntax})"), step.Syntax.GetLocation(), [
                        lift is MemberAccessExpressionSyntax { Expression: var owner }
                            ? Edits.Replace(step.Syntax, $"{owner}.{direct}({syntax})")
                            : Edits.Replace(step.Syntax, $"{direct}({syntax})"),
                    ]),
                _ => null,
            };
        return map is null || lifts.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. lifts, .. pures], (found, analysis) => {
            if (found is IInvocationOperation { SemanticModel: { } model } step && !Quoted(step, host) && Lifted(step) is { } lifted && Continued(step) is { } continued
                && Written(step, lifted.Body, lifted.Syntax, continued.Outer, continued.Bind, map) is { } written)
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
        bool Result(ITypeSymbol type)
            => type is INamedTypeSymbol named && (Among(named, results) || (Same(named, package.Either) && Same(named.TypeArguments[0], package.Error)));
        bool Doubled(ITypeSymbol? type) => package.Effect(type) && type is INamedTypeSymbol { TypeArguments: [.., var value] } && Result(value);
        static (ITypeSymbol? Type, Location? At) Declared(ISymbol symbol)
            => symbol switch {
                IMethodSymbol { MethodKind: MethodKind.Ordinary, IsOverride: false, PartialDefinitionPart: null } method when !Contracted(method)
                    => (method.ReturnType, method.Locations.FirstOrDefault()),
                IPropertySymbol { IsOverride: false } property when !Contracted(property) => (property.Type, property.Locations.FirstOrDefault()),
                IFieldSymbol { IsImplicitlyDeclared: false } field => (field.Type, field.Locations.FirstOrDefault()),
                IParameterSymbol { ContainingSymbol: IMethodSymbol { IsOverride: false, PartialDefinitionPart: null } owner } parameter when !Contracted(owner)
                    => (parameter.Type, parameter.Locations.FirstOrDefault()),
                _ => (null, null),
            };
        return results.IsEmpty ? [] : [
            new AnalyzerAction.Symbol([SymbolKind.Method, SymbolKind.Property, SymbolKind.Field, SymbolKind.Parameter], (symbol, analysis) => {
                if (Declared(symbol) is ({ } type, { } at) && Doubled(type))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.FinInEffect, at, type.ToDisplayString(s_shown)));
            }),
            new AnalyzerAction.Operation([OperationKind.VariableDeclarator, OperationKind.Invocation], (operation, analysis) => {
                if (operation switch {
                        IVariableDeclaratorOperation { Symbol.Type: var type } => type,
                        IInvocationOperation { Type: { } type } call when call.Arguments.Any(argument => argument.Value.Type is { } value && Result(value))
                            && Consumer(call) is not (IReturnOperation or IVariableInitializerOperation) => type,
                        _ => null,
                    } is { } doubled && Doubled(doubled))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.FinInEffect, operation.Syntax.GetLocation(), doubled.ToDisplayString(s_shown)));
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
                .Any(face => Same(face, package.Kind) && face.TypeArguments is [var trait, ..] && trait.AllInterfaces.Any(held => Same(held, package.Fallible)));
        bool Throws(IInvocationOperation call, ITypeSymbol element)
            => (call.TargetMethod.AssociatedExtensionImplementation ?? call.TargetMethod) is var method && package.Unwrap(method)
                ? (method.ReducedFrom ?? method).OriginalDefinition.ReturnType.NullableAnnotation is not NullableAnnotation.Annotated
                : SymbolEqualityComparer.Default.Equals(call.Type, element)
                    && (Among(call.TargetMethod, package.Matches) || Same(call.TargetMethod.ContainingAssembly, package.Prelude?.ContainingAssembly))
                    && call.Arguments.Any(static argument => Lambda(argument.Value) is { } handler && Sole(handler.Body) is IThrowOperation);
        ITypeSymbol? Carried(IInvocationOperation call, INamedTypeSymbol carrier, CancellationToken token)
            => Returning(call, token) is { } returned && (package.Result(returned) || package.Effect(returned))
            && (Same(carrier, package.Option) || !Same(returned, package.Option))
                ? returned
                : Ancestor<IAnonymousFunctionOperation>(call, static _ => true) is { } thunk && Sole(thunk.Body) == call
                    && Consumer(thunk) is IDelegateCreationOperation creation
                    && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var consumer }, Parameter.Ordinal: var ordinal }
                    && consumer.ContainingType.GetMembers(consumer.Name).OfType<IMethodSymbol>().Any(sibling => sibling.Parameters.Length == consumer.Parameters.Length
                        && sibling.Parameters[ordinal].Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters: var taken, ReturnType: var accepted } }
                        && taken.Length == thunk.Symbol.Parameters.Length && Same(accepted, carrier))
                    ? carrier
                    : call.SemanticModel?.GetEnclosingSymbol(call.Syntax.SpanStart, token) is IMethodSymbol {
                        IsStatic: false, MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol { IsOverride: false } property,
                    } && !Contracted(property)
                        ? carrier.ConstructedFrom.Construct([.. carrier.TypeArguments.Take(carrier.TypeArguments.Length - 1), property.Type])
                        : null;
        bool Proven(IInvocationOperation call, IOperation held, OperationAnalysisContext analysis)
            => Variable(Stripped(held)) is { } read && !References(call, read).Any(Written)
            && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Guarded(call, (condition, holds) =>
                Stripped(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var outcome }
                && Same(Variable(Stripped(tested)), read) && Among(outcome, holds ? package.Succeeded : package.Failed));
        return package.Fallible is null ? [] : [new AnalyzerAction.Operation([OperationKind.Invocation], (operation, analysis) => {
            if (operation is IInvocationOperation call && Receiver(call) is { Type: INamedTypeSymbol { TypeArguments: [.., var element] } carrier } held
                && Throws(call, element) && Fallible(carrier) && Carried(call, carrier, analysis.CancellationToken) is { } carried && !Proven(call, held, analysis))
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.ThrownFailureInLift, call.Syntax.GetLocation(), call.Syntax, carried.ToDisplayString(s_shown), held.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TriedDisposeRule() : CompilationStartAnalyzer(Descriptors.TriedDispose) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        IOperation? Released(IOperation value)
            => Stripped(value) switch {
                IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method, Instance: { } instance } }
                    when Fulfilled(method).Any(contract => Among(contract, runtime.Releases)) => instance,
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation function }
                    when (Sole(function.Body) switch { IAwaitOperation awaited => awaited.Operation, var direct => direct })
                        is IInvocationOperation { Instance: { } released } called
                    && Fulfilled(called.TargetMethod).Any(contract => Among(contract, runtime.Releases)) => released,
                _ => null,
            };
        return package.TryLifts.IsEmpty || package.TryRuns.IsEmpty ? [] : [new AnalyzerAction.MemberReference(package.TryRuns, (found, analysis) => {
            if (found is IInvocationOperation run && Receiver(run) is { } tried && Stripped(tried) is IInvocationOperation { Arguments: [var argument] } lift
                && Among(lift.TargetMethod, package.TryLifts) && Released(argument.Value) is { } released)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TriedDispose, run.Syntax.GetLocation(), run.Syntax, released.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EarlyRunRule() : CompilationStartAnalyzer(Descriptors.EarlyRun) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol? cancellation = host.Type(typeof(CancellationToken));
        ISymbol? none = cancellation?.GetMembers(nameof(CancellationToken.None)).SingleOrDefault();
        bool Environed(IArgumentOperation argument)
            => argument is { ArgumentKind: not ArgumentKind.DefaultValue, Parameter.Type: var type, Value: var value }
            && (Same(type, package.EnvIO) || Same(type, cancellation)) && !Null(value) && Stripped(value) is not IDefaultValueOperation
            && !Same(Target(Stripped(value)), none);
        IInvocationOperation? Consuming(IInvocationOperation run)
            => Ancestor<IOperation>(run, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is IAnonymousFunctionOperation function
            && Consumer(function) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation member }
            && (package.Effect(member.TargetMethod.ContainingType) || package.Effect(Receiver(member)?.Type))
                ? member
                : null;
        return [new AnalyzerAction.MemberReference(package.Runs, (found, analysis) => {
            if (found is IInvocationOperation run && !run.Arguments.Any(Environed) && Consuming(run) is { } member)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.EarlyRun, run.Syntax.GetLocation(), run.Syntax, Label(member.TargetMethod)));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DiscardedValueRule() : CompilationStartAnalyzer(Descriptors.DiscardedValue) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<IMethodSymbol> lifts = [
            .. Members(package.IOModule, "pure"), .. Members(LanguageExtSymbols.Module(package.Fin), "Succ"), .. package.Somes.OfType<IMethodSymbol>(),
        ];
        ImmutableArray<IMethodSymbol> maps = package.Methods("Map");
        ITypeSymbol? Carried(ITypeSymbol? type)
            => type is INamedTypeSymbol named
                ? named.AllInterfaces.Prepend(named).FirstOrDefault(face => Same(face.OriginalDefinition, package.Kind))?.TypeArguments[1]
                : null;
        bool Discards(IMethodSymbol? method)
            => method is { OriginalDefinition.Parameters: [{ Type: INamedTypeSymbol kept }, { Type: INamedTypeSymbol { TypeArguments: [_, ITypeParameterSymbol] } next }] }
            && Same(method.ContainingAssembly, package.Kind?.ContainingAssembly)
            && Same(kept.OriginalDefinition, package.Kind) && Same(next.OriginalDefinition, package.Kind);
        Diagnostic? Dropped(IBinaryOperation sequence, SemanticModel model, CancellationToken token)
            => Stripped(sequence.LeftOperand) switch {
                IInvocationOperation { Arguments: [{ Value: var lifted }] } call when Among(call.TargetMethod, lifts) && RuntimeSymbols.Total(lifted)
                    && (!Among(call.TargetMethod, package.Somes) || lifted.Type?.IsValueType is true || lifted.ConstantValue is { HasValue: true, Value: not null })
                    => Descriptors.DiscardedValue.With(
                        call.Syntax.GetLocation(), model, [Edits.Replace(sequence.Syntax, $"{sequence.RightOperand}")], token, call.Syntax, sequence.RightOperand.Syntax),
                IInvocationOperation { Instance: { } source, Arguments: [{ Value: var mapper }] } call when Among(call.TargetMethod, maps)
                    && Lambda(mapper) is { Body: var body } && Sole(body) is { } mapped && RuntimeSymbols.Total(mapped)
                    => Descriptors.DiscardedValue.With(call.Syntax.GetLocation(), model, [Edits.Replace(call.Syntax, $"{source}")], token, call.Syntax, source.Syntax),
                _ => null,
            };
        return package.Kind is null ? [] : [new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
            if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.RightShift, OperatorMethod: var method, LeftOperand: var left, SemanticModel: { } model } sequence
                && Discards(method) && !Quoted(sequence, host)
                && Carried(Stripped(left).Type) is { } value && !Same(value, package.Unit) && Dropped(sequence, model, analysis.CancellationToken) is { } finding)
                analysis.ReportDiagnostic(finding);
        })];
    }
}
