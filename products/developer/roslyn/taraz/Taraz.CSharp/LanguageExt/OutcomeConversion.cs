using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ResultLiftRule() : CompilationStartAnalyzer(Descriptors.ResultLift) {
    private readonly record struct Lift(SyntaxNode Site, SemanticModel Model, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope);

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ImmutableHashSet<ISymbol> targets = [with(DeclarationComparer.s_shared), .. new[] { package.Fin, package.Either, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        if (targets.IsEmpty) return [];

        ImmutableHashSet<ISymbol> factories = [with(DeclarationComparer.s_shared), .. package.Pures, .. package.Failures];
        ImmutableHashSet<ISymbol> cases = [
            with(DeclarationComparer.s_shared),
            .. targets.OfType<INamedTypeSymbol>().SelectMany(static target => target.GetTypeMembers().Where(nested => InheritsFrom(nested, target))),
        ];
        Lift? FindLift(IOperation operation)
            => operation switch {
                IInvocationOperation { Arguments: [{ Parameter: var parameter, Syntax: ArgumentSyntax argument }] } call when factories.Contains(call.TargetMethod)
                    => (parameter, argument.Expression),
                IObjectCreationOperation { Arguments: [{ Parameter: var parameter, Syntax: ArgumentSyntax argument }], Initializer: null, Constructor: { } constructor }
                    when cases.Contains(constructor.ContainingType) => (parameter, argument.Expression),
                IConversionOperation {
                    IsImplicit: false, Syntax: CastExpressionSyntax cast, OperatorMethod.Parameters: [var parameter], Parent: IConditionalOperation or ISwitchExpressionArmOperation,
                } => (parameter, cast.Expression),
                _ => default,
            } is ( { } input, { } value)
                && (operation.Parent is IConversionOperation { IsImplicit: true } conversion ? conversion.Type : operation.Type) is INamedTypeSymbol target
                && targets.Contains(target)
                && operation.SemanticModel is { } model
                && model.ClassifyConversion(value, target) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: { Parameters: [{ Type: var source }] } implicitConversion }
                && SymbolEqualityComparer.Default.Equals(source, input.Type) && package.IsRefusal(operation) == package.IsFailureConversion(implicitConversion)
                && !operation.Syntax.ContainsDiagnostics && !IsCapturedAsSyntax(operation, host) && SpeculationScope(operation.Syntax) is { } scope
                ? new Lift(operation.Syntax, model, target, implicitConversion, value, scope)
                : null;
        ConcurrentDictionary<SyntaxNode, ImmutableHashSet<SyntaxNode>> removals = new();
        ImmutableHashSet<SyntaxNode> InScope(Lift lift, CancellationToken cancellation) {
            IOperation? body = lift.Model.GetOperation(lift.Scope, cancellation);
            IEnumerable<Lift> peers = body?.DescendantsAndSelf().Where(part => part.Syntax != lift.Site).Select(FindLift).OfType<Lift>().Where(peer => peer.Scope == lift.Scope) ?? [];
            ImmutableArray<Lift> group = [.. peers.Append(lift).OrderByDescending(static item => item.Site.SpanStart).ThenBy(static item => item.Site.Span.Length)];
            return [.. RemovableLifts(group, Calls(body), cancellation).Select(static item => item.Site)];
        }

        return [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.Conversion], (operation, analysis)
                => FindLift(operation) is { } lift && removals.GetOrAdd(lift.Scope, _ => InScope(lift, analysis.CancellationToken)).Contains(lift.Site)
                    ? [Descriptors.ResultLift.With(lift.Site.GetLocation(), lift.Model,
                        [Edits.Replace(lift.Site, $"{lift.Value}") with { Conversion = lift.Conversion }], analysis.CancellationToken,
                        lift.Site, lift.Value, lift.Target.ToDisplayString(s_displayFormat))]
                    : []),
        ];
    }

    private static SyntaxNode? SpeculationScope(SyntaxNode node)
        => Iterate(node, static inner => inner.Ancestors()
                .FirstOrDefault(static ancestor => ancestor is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or MemberDeclarationSyntax or AttributeSyntax)
                is AnonymousFunctionExpressionSyntax lambda ? lambda : null)
            .Last().Ancestors().FirstOrDefault(static ancestor => ancestor is (StatementSyntax and not BlockSyntax)
                or ArrowExpressionClauseSyntax { Parent: not LocalFunctionStatementSyntax }
                or EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or ParameterSyntax or VariableDeclaratorSyntax { Parent.Parent: FieldDeclarationSyntax } }
                or MemberDeclarationSyntax or AttributeSyntax) is { } scope and (StatementSyntax or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax)
            ? scope
            : null;

    private static ImmutableArray<Lift> RemovableLifts(ImmutableArray<Lift> lifts, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, CancellationToken token)
        => CanRemove(lifts, calls, token) ? lifts
            : lifts is [_] ? []
            : lifts.Aggregate(ImmutableArray<Lift>.Empty, (kept, lift) => kept.Add(lift) is var next && CanRemove(next, calls, token) ? next : kept);

    private static bool CanRemove(ImmutableArray<Lift> lifts, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, CancellationToken token) {
        (SyntaxNode scope, SemanticModel model) = (lifts[0].Scope, lifts[0].Model);
        SyntaxAnnotation root = new();
        SyntaxNode tracked = scope.TrackNodes(lifts.SelectMany(static lift => new[] { lift.Site, lift.Value }));
        ImmutableDictionary<SyntaxNode, (Lift Lift, SyntaxAnnotation Annotation)> sites = lifts.ToImmutableDictionary(
            lift => tracked.GetCurrentNode(lift.Site)!, static lift => (lift, new SyntaxAnnotation()));
        SyntaxNode edited = tracked.ReplaceNodes(sites.Keys, (site, rewritten) =>
            rewritten.GetCurrentNode(sites[site].Lift.Value) is { } value
                ? rewritten.CopyAnnotationsTo(SyntaxFactory.ParenthesizedExpression(value.WithoutTrivia()).WithTriviaFrom(rewritten)).WithAdditionalAnnotations(sites[site].Annotation)
                : rewritten).WithAdditionalAnnotations(root);
        bool KeepsConversion(SyntaxNode bound, SemanticModel speculative, (Lift Lift, SyntaxAnnotation Annotation) site)
            => bound.GetAnnotatedNodes(site.Annotation).OfType<ExpressionSyntax>().FirstOrDefault() is { } value
            && speculative.GetConversion(value, token) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: var conversion }
            && SymbolEqualityComparer.Default.Equals(conversion, site.Lift.Conversion)
            && SymbolEqualityComparer.Default.Equals(speculative.GetTypeInfo(value, token).ConvertedType, site.Lift.Target);
        return edited switch {
            StatementSyntax statement when model.TryGetSpeculativeSemanticModel(scope.SpanStart, statement, out SemanticModel? bound) => bound,
            ArrowExpressionClauseSyntax body when model.TryGetSpeculativeSemanticModel(scope.SpanStart, body, out SemanticModel? bound) => bound,
            EqualsValueClauseSyntax initializer when model.TryGetSpeculativeSemanticModel(scope.SpanStart, initializer, out SemanticModel? bound) => bound,
            _ => null,
        } is { } speculative
            && speculative.SyntaxTree.GetRoot(token).GetAnnotatedNodes(root).FirstOrDefault() is { } boundScope
            && sites.Values.All(site => KeepsConversion(boundScope, speculative, site))
            && calls.Where(call => !lifts.Any(lift => lift.Site == call.Site)).Select(static call => call.Symbol).SequenceEqual(
                Calls(speculative.GetOperation(boundScope, token)).Select(static call => call.Symbol), SymbolEqualityComparer.Default);
    }

    private static ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> Calls(IOperation? scope)
        => scope is null ? [] : [
            .. scope.DescendantsAndSelf().Where(static operation => operation is IInvocationOperation { Syntax: InvocationExpressionSyntax }
                or IObjectCreationOperation { Syntax: BaseObjectCreationExpressionSyntax }).Select(static operation => (operation.Syntax, TargetSymbol(operation))),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValidationRoundTripRule() : CompilationStartAnalyzer(Descriptors.ValidationRoundTrip) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package is { Fin: null } or { Validation: null } or { Kind: null }) return [];

        ImmutableArray<ISymbol> applies = host.Members("O:LanguageExt.ApplicativeExtensions.Apply");
        IMethodSymbol? asFin = host.Members("O:LanguageExt.FinExtensions.As").OfType<IMethodSymbol>().SingleOrDefault();
        IOperation? ConvertedValue(IOperation operation, INamedTypeSymbol? from, INamedTypeSymbol? to)
            => operation is IInvocationOperation call && InAssemblyOf(call.TargetMethod, package.Fin) && HasNoArguments(call)
            && Receiver(call) is { } receiver && IsSame(receiver.Type, from) && IsSame(call.Type, to) ? SkipConversions(receiver) : null;
        ImmutableArray<IInvocationOperation> FinConversions(IOperation operand)
            => SkipConversions(operand) switch {
                IInvocationOperation conversion when ConvertedValue(conversion, package.Fin, package.Validation) is not null => [conversion],
                var value => ConvertedValue(value, package.Kind, package.Validation) switch {
                    IInvocationOperation apply when IsOneOf(apply.TargetMethod, applies) && Receiver(apply) is { } operands
                        && SkipConversions(operands) is ITupleOperation { Elements: var elements }
                        && elements.Select(FinConversions).ToImmutableArray() is var nested && nested.All(static items => !items.IsEmpty)
                        => [.. nested.SelectMany(static items => items)],
                    IInvocationOperation { TargetMethod.Name: "Traverse" or "TraverseM" } traversal when InAssemblyOf(traversal.TargetMethod, package.Prelude)
                        && traversal.Arguments.FirstOrDefault(static argument => argument.Parameter is { Type.TypeKind: TypeKind.Delegate })?.Value is { } step
                        && Lambda(step) is { } function && SingleOperation(function.Body) is { } result => FinConversions(result),
                    _ => [],
                },
            };
        IEnumerable<Edit> Rebind(IOperation validation)
            => from call in validation.DescendantsAndSelf().OfType<IInvocationOperation>()
               let target = IsOneOf(call.TargetMethod, applies)
                   || (call.TargetMethod.Name is "Traverse" or "TraverseM" && InAssemblyOf(call.TargetMethod, package.Prelude))
                       ? OriginalDeclaration(call.TargetMethod) as IMethodSymbol
                       : ConvertedValue(call, package.Kind, package.Validation) is not null ? asFin : null
               where target is not null
               from edit in DeclaredOperations.Retarget(call, target!)
               select edit;
        Diagnostic Finding(IInvocationOperation exit, IOperation validation, ImmutableArray<IInvocationOperation> conversions, SemanticModel model, CancellationToken token) {
            Location location = NameLocation(exit);
            ImmutableArray<object?> arguments = [
                TargetSymbol(ConvertedValue(validation, package.Kind, package.Validation) ?? validation)?.Name, conversions[0].TargetMethod.Name, exit.TargetMethod.Name,
            ];
            return (conversions is [var conversion] && conversion == validation && Receiver(conversion)?.Syntax is ParenthesizedExpressionSyntax { Expression: var value }
                    ? Descriptors.ValidationRoundTrip.TryWith(location, model, [Edits.Replace(exit.Syntax, $"{value}")], token, arguments)
                    : null)
                ?? Descriptors.ValidationRoundTrip.With(location, model, [
                    Edits.Replace(exit.Syntax, $"{validation}"),
                    .. Rebind(validation),
                    .. conversions.Select(static inner => Edits.Replace(inner.Syntax, $"{Receiver(inner)!}")),
                ], token, arguments);
        }

        return [
            new AnalyzerAction.MemberReference(host.Members("O:LanguageExt.ValidationExtensions.ToFin"), (operation, analysis) =>
                operation is IInvocationOperation { SemanticModel: { } model } exit && ConvertedValue(exit, package.Validation, package.Fin) is { } validation
                && FinConversions(validation) is { IsEmpty: false } conversions && !IsCapturedAsSyntax(exit, host)
                    ? [Finding(exit, validation, conversions, model, analysis.CancellationToken)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RedundantNarrowingRule() : CompilationStartAnalyzer(Descriptors.RedundantNarrowing) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        return package.Kind is null ? [] : [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.Unary, OperationKind.Binary], (operation, analysis) =>
                package.NarrowedOperand(operation) is IConversionOperation { IsImplicit: true, Type: var target, Operand: { Type: { } type } operand }
                && IsSame(target, package.Kind) && SymbolEqualityComparer.IncludeNullability.Equals(type, operation.Type)
                && !IsCapturedAsSyntax(operation, host) && operation.SemanticModel is { } model
                    ? [
                        Descriptors.RedundantNarrowing.With(
                            NameLocation(operation), model, [Edits.Replace(operation.Syntax, $"{operand}")], analysis.CancellationToken,
                            operation.Syntax, type.ToDisplayString(s_displayFormat), operand.Syntax),
                    ]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MapFlattenRule() : CompilationStartAnalyzer(Descriptors.MapFlatten) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        return package.Prelude is null ? [] : [
            new AnalyzerAction.Operation([OperationKind.Invocation], (operation, analysis) =>
                operation is IInvocationOperation { TargetMethod.Name: "Flatten", SemanticModel: { } model } flatten && InAssemblyOf(flatten.TargetMethod, package.Prelude)
                && HasNoArguments(flatten) && Receiver(flatten) is { } receiver
                && SkipConversions(receiver) is IInvocationOperation { TargetMethod.Name: "Map" } map && InAssemblyOf(map.TargetMethod, package.Prelude)
                && Receiver(map) is { Syntax: ExpressionSyntax source } input
                && map.Arguments.RemoveAll(argument => argument.Value == input)
                    is [{ Parameter.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }, Value.Syntax: ExpressionSyntax step }]
                && !IsCapturedAsSyntax(flatten, host)
                && new SelectorCall(source, step).Bind(model, flatten.Syntax.SpanStart, "Bind") is { } bind
                && InAssemblyOf(bind, package.Prelude) && SymbolEqualityComparer.IncludeNullability.Equals(bind.ReturnType, flatten.Type)
                    ? [
                        Descriptors.MapFlatten.With(
                            flatten.Syntax.GetLocation(), model, [Edits.Replace(flatten.Syntax, $"{source}.{bind}({step})")], analysis.CancellationToken, flatten.Syntax),
                    ]
                    : []),
        ];
    }
}
