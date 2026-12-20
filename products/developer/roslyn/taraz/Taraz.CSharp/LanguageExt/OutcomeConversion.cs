using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ResultLiftRule() : CompilationStartAnalyzer(Descriptors.ResultLift) {
    private readonly record struct Lift(SyntaxNode Site, SemanticModel Model, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope);

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ImmutableHashSet<ISymbol> targets = [with(DeclarationComparer.s_shared), .. new[] { package.Fin, package.Either, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        if (targets.IsEmpty) return [];

        ImmutableHashSet<ISymbol> factories = [
            with(DeclarationComparer.s_shared),
            .. host.Members(
                "M:LanguageExt.Fin.Succ``1(``0)", "M:LanguageExt.Fin.Fail``1(LanguageExt.Common.Error)",
                "M:LanguageExt.Try.Succ``1(``0)", "M:LanguageExt.Try.Fail``1(LanguageExt.Common.Error)",
                "M:LanguageExt.Either.Right``2(``1)", "M:LanguageExt.Either.Left``2(``0)",
                "M:LanguageExt.Validation.Success``2(``1)", "M:LanguageExt.Validation.Fail``2(``0)",
                "M:LanguageExt.Prelude.Right``2(``1)", "M:LanguageExt.Prelude.Right``1(``0)",
                "M:LanguageExt.Prelude.Left``2(``0)", "M:LanguageExt.Prelude.Left``1(``0)",
                "M:LanguageExt.Prelude.FinSucc``1(``0)", "M:LanguageExt.Prelude.FinFail``1(LanguageExt.Common.Error)",
                "M:LanguageExt.Prelude.Pure``1(``0)", "M:LanguageExt.Prelude.Fail``1(``0)",
                "M:LanguageExt.Prelude.Success``2(``1)", "M:LanguageExt.Prelude.Fail``2(``0)"),
        ];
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
                && SymbolEqualityComparer.Default.Equals(source, input.Type)
                && !operation.Syntax.ContainsDiagnostics && !InfersType(operation) && !IsCapturedAsSyntax(operation, host) && SpeculationScope(operation.Syntax) is { } scope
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
                    ? [Descriptors.ResultLift.With(lift.Site.GetLocation(), lift.Model, [Edits.Replace(lift.Site, $"{lift.Value}")], analysis.CancellationToken,
                        lift.Site, lift.Value, lift.Target.ToDisplayString(s_displayFormat))]
                    : []),
        ];
    }

    // --- [CANDIDATES]

    private static bool InfersType(IOperation lift)
        => ExplicitParent(lift) switch {
            IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation function } } when SingleOperation(function.Body) == lift
                => ExplicitParent(function) is IDelegateCreationOperation creation ? ExplicitParent(creation) : null,
            var parent => parent,
        } switch {
            IVariableInitializerOperation { Parent.Syntax: VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Type.IsVar: true } } } => true,
            IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { IsGenericMethod: true } method } call, Parameter: { } argument }
                when call.Syntax is InvocationExpressionSyntax { Expression: not (GenericNameSyntax or MemberAccessExpressionSyntax { Name: GenericNameSyntax }) }
                && (method.ReducedFrom ?? method).OriginalDefinition is { } definition
                && definition.Parameters[argument.Ordinal + (method.ReducedFrom is null ? 0 : 1)] is var parameter
                => definition.TypeParameters.Any(type => ContainsTypeParameter(parameter.Type, type)
                    && !definition.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, parameter) && ContainsTypeParameter(other.Type, type))),
            _ => false,
        };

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

    // --- [REMOVAL]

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
        ImmutableArray<ISymbol> asFin = host.Members("O:LanguageExt.FinExtensions.As");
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
        Diagnostic Finding(IInvocationOperation exit, IOperation validation, ImmutableArray<IInvocationOperation> conversions, SemanticModel model, CancellationToken token) {
            Location location = NameLocation(exit);
            ImmutableArray<object?> arguments = [
                TargetSymbol(ConvertedValue(validation, package.Kind, package.Validation) ?? validation)?.Name, conversions[0].TargetMethod.Name, exit.TargetMethod.Name,
            ];
            return (conversions is [var conversion] && conversion == validation && Receiver(conversion)?.Syntax is ParenthesizedExpressionSyntax { Expression: var value }
                    ? Descriptors.ValidationRoundTrip.TryWith(location, model, [Edits.Replace(exit.Syntax, $"{value}")], token, arguments)
                    : null)
                ?? Descriptors.ValidationRoundTrip.With(location, model, [
                    Edits.Replace(exit.Syntax, $"{validation}") with {
                        Rebound = [
                            .. asFin, .. applies,
                            .. validation.Descendants().OfType<IInvocationOperation>().Select(static call => call.TargetMethod)
                                .Where(method => method.Name is "Traverse" or "TraverseM" && InAssemblyOf(method, package.Prelude)),
                        ],
                    },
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
public sealed class OptionHandlerRule() : CompilationStartAnalyzer(Descriptors.OptionHandlerPassed, Descriptors.OptionHandlerNullable) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Matches.IsEmpty) return [];

        ISymbol? toNullable = host.Members("O:LanguageExt.OptionExtensions.ToNullable").FirstOrDefault();
        ISymbol? valueUnsafe = host.Members("O:LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions.ValueUnsafe")
            .FirstOrDefault(member => member is IMethodSymbol { Parameters: [{ Type: var type }, ..] } && IsSame(type, package.Option));
        ImmutableArray<ISymbol> identities = host.Members("O:LanguageExt.Prelude.identity");
        ISymbol? caseProperty = host.Members("P:LanguageExt.Option`1.Case").FirstOrDefault();

        // --- [HANDLERS]

        static bool IsNull(IOperation value)
            => SkipConversions(value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters.IsEmpty: true } function }
                    => SingleOperation(function.Body) is { } result && IsNull(result),
                IDefaultValueOperation { Type: { IsReferenceType: true } or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } }
                    or { ConstantValue: { HasValue: true, Value: null } } => true,
                _ => false,
            };
        static bool IsNullableOf(ITypeSymbol element, ITypeSymbol? type)
            => element.IsReferenceType ? SymbolEqualityComparer.Default.Equals(type, element)
            : type is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] }
                && SymbolEqualityComparer.Default.Equals(underlying, element);
        bool ReturnsInput(IArgumentOperation handler, CancellationToken token)
            => SkipConversions(handler.Value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: [var parameter] } function } => IsSame(parameter, SingleOperation(function.Body) switch {
                    IConversionOperation { OperatorMethod: null, Conversion.IsNullable: true, Operand: IParameterReferenceOperation input } => input.Parameter,
                    IParameterReferenceOperation input => input.Parameter,
                    _ => null,
                }),
                IDelegateCreationOperation { Target: IMethodReferenceOperation reference } => IsOneOf(reference.Method, identities),
                { Syntax: ExpressionSyntax expression, SemanticModel: { } model } when handler.Parameter?.Type.TypeKind is TypeKind.Delegate
                    => IsOneOf(model.GetSymbolInfo(expression, token).Symbol, identities),
                _ => false,
            };

        // --- [NULLABLE_READS]

        static bool IsImported(ISymbol extension, IOperation receiver)
            => receiver.SemanticModel?.LookupSymbols(receiver.Syntax.SpanStart, receiver.Type, extension.Name, includeReducedExtensionMethods: true)
                .Any(found => IsSame(found, extension)) is true;
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? NullableRead(IOperation site, IOperation option, ITypeSymbol element)
            => (element.IsReferenceType ? valueUnsafe : toNullable) is not { ContainingType: var extensions } conversion ? null
                : IsImported(conversion, option)
                    ? (Descriptors.OptionHandlerNullable, Edits.Replace(site.Syntax, $"{option}.{conversion}()"), [option.Syntax, $"{option.Syntax}.{conversion.Name}()"])
                    : (Descriptors.OptionHandlerNullable, Edits.Replace(site.Syntax, $"{extensions}.{conversion}({option})"),
                        [option.Syntax, $"{extensions.ToDisplayString()}.{conversion.Name}({option.Syntax})"]);
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? NullFallback(IInvocationOperation call, IOperation option, CancellationToken token)
            => call.TargetMethod.ContainingType is { TypeArguments: [var element] } type && IsSame(type, package.Option) && IsNullableOf(element, call.Type)
            && call.Arguments switch {
                [{ Value: var fallback }] => IsOneOf(call.TargetMethod, package.Fallbacks) && IsNull(fallback),
                [var first, var second] => IsOneOf(call.TargetMethod, package.Matches)
                    && ((ReturnsInput(first, token) && IsNull(second.Value)) || (ReturnsInput(second, token) && IsNull(first.Value))),
                _ => false,
            } ? NullableRead(call, option, element) : null;
        static bool IsAutomatic(IMethodSymbol getter, CancellationToken token)
            => getter.IsImplicitlyDeclared
            || (getter.DeclaringSyntaxReferences is { IsEmpty: false } declarations
                && declarations.All(reference => reference.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null }));
        static bool ReadsSameValue(IOperation? first, IOperation? second, CancellationToken token)
            => (first, second) switch {
                (IFieldReferenceOperation { Field: { IsVolatile: false } field } left, IFieldReferenceOperation right) when IsSame(field, right.Field)
                    => ReadsSameValue(left.Instance, right.Instance, token),
                (IPropertyReferenceOperation { Property: { GetMethod: { } getter } property } left, IPropertyReferenceOperation right)
                    when IsSame(property, right.Property) && IsNonVirtual(getter) && HasBackingField(property) && IsAutomatic(getter, token)
                    => ReadsSameValue(left.Instance, right.Instance, token),
                (ILocalReferenceOperation left, ILocalReferenceOperation right) => IsSame(left.Local, right.Local),
                (IParameterReferenceOperation left, IParameterReferenceOperation right) => IsSame(left.Parameter, right.Parameter),
                (IInstanceReferenceOperation, IInstanceReferenceOperation) or (null, null) => true,
                _ => false,
            };
        static bool IsCastOf(IOperation value, IOperation option, CancellationToken token)
            => SkipConversions(value) is IConversionOperation { IsImplicit: false, Operand: var operand } && ReadsSameValue(operand, option, token);
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? TestedCast(IConditionalOperation conditional, CancellationToken token)
            => conditional is {
                Condition: IPropertyReferenceOperation { Instance: { } option, Property: { ContainingType: { TypeArguments: [var element] } type } test },
                WhenTrue: var whenTrue,
                WhenFalse: { } whenFalse,
            }
            && IsSame(type, package.Option) && IsNullableOf(element, conditional.Type)
            && ((IsOneOf(test, package.SuccessTests) && IsCastOf(whenTrue, option, token) && IsNull(whenFalse))
                || (IsOneOf(test, package.FailureTests) && IsCastOf(whenFalse, option, token) && IsNull(whenTrue)))
                ? NullableRead(conditional, option, element)
                : null;
        IOperation? CaseOwner(IOperation value)
            => SkipConversions(value) is IPropertyReferenceOperation { Instance: { } option, Property: var property } && IsSame(property, caseProperty) ? option : null;
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? CastCase(IConversionOperation cast)
            => !cast.IsImplicit && CaseOwner(cast.Operand) is { Type: INamedTypeSymbol { TypeArguments: [var element] } } option && IsNullableOf(element, cast.Type)
                ? NullableRead(cast, option, element)
                : null;
        static (IOperation Site, IOperation Value)? TestedValue(IOperation test)
            => test switch {
                IIsTypeOperation { ValueOperand: var value } => (test, value),
                IIsPatternOperation { Value: var value } => (test, value),
                _ => SwitchArms(test) is ( { } subject, _) ? (subject, subject) : null,
            };

        // --- [PASSED_HANDLERS]

        static SymbolEqualityComparer AnnotationComparer(ITypeSymbol type)
            => type.NullableAnnotation is NullableAnnotation.None ? SymbolEqualityComparer.Default : SymbolEqualityComparer.IncludeNullability;
        (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? PassedHandler(IInvocationOperation call, IOperation receiver, CancellationToken token)
            => call is { Arguments: [_, _] arguments, TargetMethod: { ContainingType: var type, ReturnType: var result } match } && IsOneOf(match, package.Matches)
            && arguments.FirstOrDefault(argument => ReturnsInput(argument, token))
                is { Parameter: { Name: var name, Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var input }] } } } identity
            && SymbolEqualityComparer.Default.Equals(input, result) && arguments.Remove(identity) is [{ Value: var handler, Parameter.Type: var accepted }]
            && type.GetMembers().OfType<IMethodSymbol>().Where(member => member is { IsStatic: false, Parameters: [{ Type: var parameter }] } && !IsSame(member, match)
                && AnnotationComparer(result).Equals(parameter, accepted) && AnnotationComparer(result).Equals(member.ReturnType, result)).ToImmutableArray() is [var single]
                ? (Descriptors.OptionHandlerPassed, Edits.Replace(call.Syntax, $"{receiver}.{single}({handler})"),
                    [match.Name, name, $"{receiver.Syntax}.{single.Name}({handler.Syntax})"])
                : null;

        // --- [FINDINGS]

        IEnumerable<Diagnostic> Find(
            IOperation operation, (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? replacement, CancellationToken token)
            => replacement is (var rule, var edit, var arguments) && !IsCapturedAsSyntax(operation, host) && operation.SemanticModel is { } model
                ? [rule.With(operation.Syntax.GetLocation(), model, [edit], token, arguments)]
                : [];
        return [
            new AnalyzerAction.MemberReference([.. package.Matches, .. package.Fallbacks], (operation, analysis) =>
                operation is IInvocationOperation { Instance: { } receiver } call
                    ? Find(call, NullFallback(call, receiver, analysis.CancellationToken) ?? PassedHandler(call, receiver, analysis.CancellationToken), analysis.CancellationToken)
                    : []),
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis) => Find(operation, CastCase((IConversionOperation)operation), analysis.CancellationToken)),
            new AnalyzerAction.Operation([OperationKind.Conditional], (operation, analysis) =>
                Find(operation, TestedCast((IConditionalOperation)operation, analysis.CancellationToken), analysis.CancellationToken)),
            new AnalyzerAction.Operation([OperationKind.IsType, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, _) =>
                TestedValue(operation) is (var site, var value) && CaseOwner(value) is { Syntax: var option } && !IsCapturedAsSyntax(operation, host)
                    ? [Diagnostic.Create(Descriptors.OptionHandlerNullable, site.Syntax.GetLocation(), option, $"{option}.Match(Some: <present>, None: <absent>)")]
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionalFailureFieldRule() : CompilationStartAnalyzer(Descriptors.OptionalFailureField) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        bool IsOptionalFailure(ITypeSymbol? type)
            => type switch {
                { IsReferenceType: true, NullableAnnotation: NullableAnnotation.Annotated } => package.IsFailure(type),
                INamedTypeSymbol { TypeArguments: [var element] } when IsSame(type, package.Option) => package.IsFailure(element),
                INamedTypeSymbol { TypeArguments: [var element] } when IsSame(type, package.Fin) => IsSame(element, package.Unit),
                INamedTypeSymbol { TypeArguments: [var left, var right] } when IsSame(type, package.Either) || IsSame(type, package.Validation)
                    => package.IsFailure(left) && IsSame(right, package.Unit),
                _ => false,
            };
        return [
            new AnalyzerAction.NamedType(owner => {
                ImmutableArray<ISymbol> members = [
                    .. from field in owner.GetMembers().OfType<IFieldSymbol>()
                       where field is { IsStatic: false, IsReadOnly: true }
                       let member = field.AssociatedSymbol ?? field
                       where (member is IFieldSymbol || (member is IPropertySymbol { SetMethod: null, GetMethod: { } getter } && IsNonVirtual(getter)))
                           && (IsFlag(member) || IsOptionalFailure(field.Type))
                       select member,
                ];
                return members.Any(IsFlag) && members.Any(static member => !IsFlag(member)) ? new Outcomes(package, members) : null;
            }),
        ];
    }

    private static bool IsFlag(ISymbol member) => MemberType(member)?.SpecialType is SpecialType.System_Boolean;

    private sealed record Write(ISymbol Member, IMethodSymbol? Constructor, IOperation? Value, Location Site);

    private sealed class Outcomes(LanguageExtSymbols package, ImmutableArray<ISymbol> members) : ScopeAnalyzer<Write, SymbolAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.SimpleAssignment, OperationKind.FieldInitializer, OperationKind.PropertyInitializer];

        protected override IEnumerable<Write> Facts(IOperation operation, OperationAnalysisContext analysis)
            => SourceOperations.MemberWrite(operation) is (var member, var value) && IsOneOf(member, members)
                ? operation is ISymbolInitializerOperation ? [new(member, Constructor: null, value, operation.Syntax.GetLocation())]
                    : analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor } constructor
                        ? [new(member, constructor, operation.Parent is IExpressionStatementOperation { Parent.Parent: IConstructorBodyOperation } ? value : null, operation.Syntax.GetLocation())]
                        : []
                : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Write> facts, SymbolAnalysisContext end) {
            ILookup<ISymbol?, Write> writes = facts.ToLookup(static ISymbol? (write) => write.Constructor, SymbolEqualityComparer.Default);
            ImmutableArray<(Write Target, ISymbol Flag, ISymbol Failure, bool Failed)> pairs = [
                .. from target in facts
                   from source in writes[target.Constructor]
                   where IsFlag(target.Member) != IsFlag(source.Member)
                   let failed = Relationship(target, source)
                   where failed is not null
                   let flag = IsFlag(target.Member)
                   select (target, flag ? target.Member : source.Member, flag ? source.Member : target.Member, failed.GetValueOrDefault()),
            ];
            return from pair in pairs
                   where pair.Failure.ContainingType.InstanceConstructors.Where(static constructor => !constructor.IsImplicitlyDeclared).All(constructor =>
                       writes[constructor].Count(write => IsSame(write.Member, pair.Flag) || IsSame(write.Member, pair.Failure)) switch {
                           2 => pairs.Any(other => IsSame(other.Target.Constructor, constructor) && IsSame(other.Flag, pair.Flag) && IsSame(other.Failure, pair.Failure) && other.Failed == pair.Failed),
                           0 => pair.Target.Constructor is null || constructor.DeclaringSyntaxReferences.Any(reference =>
                               reference.GetSyntax(end.CancellationToken) is ConstructorDeclarationSyntax { Initializer.RawKind: (int)SyntaxKind.ThisConstructorInitializer }),
                           _ => false,
                       })
                   select Diagnostic.Create(Descriptors.OptionalFailureField, pair.Target.Site, pair.Failure.Name, pair.Flag.Name,
                       package.Fin is null ? "a union with one case per result state" : "a `Fin<T>` or a union with one case per result state");
        }

        private bool? Relationship(Write target, Write source)
            => source.Value is { } stored && target.Value is { } value && Test(SkipConversions(value)) is (var input, var failed)
                && SkipConversions(input) switch {
                    IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member }
                        => IsSame(member, source.Member) && source.Site.SourceSpan.Start < target.Site.SourceSpan.Start,
                    IParameterReferenceOperation { Parameter: var parameter } read => IsSame(Variable(SkipConversions(stored)), parameter) && !References(read, parameter).Any(IsWrite),
                    _ => false,
                } ? failed : null;

        private (IOperation Input, bool Failed)? Test(IOperation value)
            => value switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } when Test(SkipConversions(operand)) is (var input, var failed) => (input, !failed),
                IPropertyReferenceOperation { Property: var property, Instance: { } instance } when IsOneOf(property, package.SuccessTests) => (instance, IsSame(instance.Type, package.Option)),
                IPropertyReferenceOperation { Property: var property, Instance: { } instance } when IsOneOf(property, package.FailureTests) => (instance, !IsSame(instance.Type, package.Option)),
                IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals), OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
                    when IsNullConstant(left) || IsNullConstant(right) => (IsNullConstant(right) ? left : right, kind is BinaryOperatorKind.NotEquals),
                IIsPatternOperation { Value: var input, Pattern: IConstantPatternOperation { Value: var constant } } when IsNullConstant(constant) => (input, false),
                IIsPatternOperation { Value: var input, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation { Value: var constant } } }
                    when IsNullConstant(constant) => (input, true),
                IConditionalOperation { Condition: var condition, WhenTrue: var yes, WhenFalse: { } no }
                    when HoldsFailure(yes) is { } failed && HoldsFailure(no) == !failed
                    => SkipConversions(condition) is IUnaryOperation { OperatorMethod: null, OperatorKind: UnaryOperatorKind.Not, Operand: var operand } ? (operand, !failed) : (condition, failed),
                _ => null,
            };

        private bool? HoldsFailure(IOperation value)
            => SkipConversions(value) switch {
                var constant when IsNullConstant(constant) => false,
                IDefaultValueOperation { Type: var type } when IsSame(type, package.Option) => false,
                IFieldReferenceOperation { Field: var field } when IsOneOf(field, package.Nones) => false,
                IConversionOperation { Operand: IFieldReferenceOperation { Field: var field }, OperatorMethod.ContainingType: var type }
                    when IsSame(type, package.Option) && IsOneOf(field, package.Nones) => false,
                IInvocationOperation { TargetMethod: var method } when IsOneOf(method, package.Somes) => true,
                IObjectCreationOperation { Type: var type } when package.IsFailure(type) => true,
                _ => null,
            };
    }
}
