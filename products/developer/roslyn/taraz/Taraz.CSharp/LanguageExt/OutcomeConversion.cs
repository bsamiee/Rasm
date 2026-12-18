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
    private readonly record struct Lift(IOperation Operation, SemanticModel Model, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope);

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
                ? new Lift(operation, model, target, implicitConversion, value, scope)
                : null;
        return [
            new AnalyzerAction.OperationBlock(block =>
                from lifts in block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf()).Select(FindLift).OfType<Lift>().GroupBy(static lift => lift.Scope)
                from lift in RemovableLifts(
                    [.. lifts.OrderByDescending(static lift => lift.Operation.Syntax.SpanStart).ThenBy(static lift => lift.Operation.Syntax.Span.Length)], block.CancellationToken)
                select Descriptors.ResultLift.With(
                    lift.Operation.Syntax.GetLocation(), lift.Model, [Edits.Replace(lift.Operation.Syntax, $"{lift.Value}")], block.CancellationToken,
                    lift.Operation.Syntax, lift.Value, lift.Target.ToDisplayString(s_displayFormat))),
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
                as AnonymousFunctionExpressionSyntax)
            .Last().Ancestors().FirstOrDefault(static ancestor => ancestor is (StatementSyntax and not BlockSyntax)
                or ArrowExpressionClauseSyntax { Parent: not LocalFunctionStatementSyntax }
                or EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or ParameterSyntax or VariableDeclaratorSyntax { Parent.Parent: FieldDeclarationSyntax } }
                or MemberDeclarationSyntax or AttributeSyntax) is { } scope and (StatementSyntax or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax)
            ? scope
            : null;

    // --- [REMOVAL]

    private static ImmutableArray<Lift> RemovableLifts(ImmutableArray<Lift> lifts, CancellationToken token) {
        ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls = Calls(lifts[0].Model.GetOperation(lifts[0].Scope, token));
        return CanRemove(lifts, calls, token) ? lifts
            : lifts is [_] ? []
            : lifts.Aggregate(ImmutableArray<Lift>.Empty, (removable, lift) => CanRemove(removable.Add(lift), calls, token) ? removable.Add(lift) : removable);
    }

    private static bool CanRemove(ImmutableArray<Lift> lifts, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, CancellationToken token) {
        (SyntaxNode scope, SemanticModel model) = (lifts[0].Scope, lifts[0].Model);
        SyntaxAnnotation root = new();
        SyntaxNode tracked = scope.TrackNodes(lifts.SelectMany(static lift => new[] { lift.Operation.Syntax, lift.Value }));
        ImmutableDictionary<SyntaxNode, (Lift Lift, SyntaxAnnotation Annotation)> sites = lifts.ToImmutableDictionary(
            lift => tracked.GetCurrentNode(lift.Operation.Syntax)!, static lift => (lift, new SyntaxAnnotation()));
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
            && calls.Where(call => !lifts.Any(lift => lift.Operation.Syntax == call.Site)).Select(static call => call.Symbol).SequenceEqual(
                Calls(speculative.GetOperation(boundScope, token)).Select(static call => call.Symbol), SymbolEqualityComparer.Default);
    }

    private static ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> Calls(IOperation? scope)
        => scope is null ? [] : [
            .. scope.DescendantsAndSelf().SelectMany<IOperation, (SyntaxNode Site, ISymbol? Symbol)>(static operation => operation switch {
                IInvocationOperation { Syntax: InvocationExpressionSyntax site } call => [(site, call.TargetMethod)],
                IObjectCreationOperation { Syntax: BaseObjectCreationExpressionSyntax site } creation => [(site, creation.Constructor)],
                _ => [],
            }),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValidationRoundTripRule() : CompilationStartAnalyzer(Descriptors.ValidationRoundTrip) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package is { Fin: null } or { Validation: null } or { Kind: null }) return [];

        ImmutableArray<ISymbol> applies = host.Members("O:LanguageExt.ApplicativeExtensions.Apply");
        ImmutableArray<IMethodSymbol> traversals = package.Methods("Traverse", "TraverseM");
        ImmutableArray<ISymbol> rebound = [.. package.Methods("As"), .. traversals, .. applies];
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
                    IInvocationOperation traversal when IsOneOf(traversal.TargetMethod, traversals)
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
                    Edits.Replace(exit.Syntax, $"{validation}") with { Rebound = rebound },
                    .. conversions.Select(static inner => Edits.Replace(inner.Syntax, $"{Receiver(inner)!}")),
                ], token, arguments);
        }

        return [
            new AnalyzerAction.MemberReference([.. package.Methods("ToFin")], (operation, analysis) =>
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
            new AnalyzerAction.MemberReference([.. package.Narrowings], (operation, analysis) =>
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
        if (package.Prelude is null) return [];

        ImmutableArray<IMethodSymbol> maps = package.Methods("Map");
        ImmutableArray<IMethodSymbol> binds = package.Methods("Bind");
        ImmutableArray<IMethodSymbol> flattens = package.Methods("Flatten");
        return maps.IsEmpty || binds.IsEmpty || flattens.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. flattens], (operation, analysis) =>
                operation is IInvocationOperation { SemanticModel: { } model } flatten && HasNoArguments(flatten) && Receiver(flatten) is { } receiver
                && SkipConversions(receiver) is IInvocationOperation map && IsOneOf(map.TargetMethod, maps) && Receiver(map) is { Syntax: ExpressionSyntax source } input
                && map.Arguments.RemoveAll(argument => argument.Value == input)
                    is [{ Parameter.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }, Value.Syntax: ExpressionSyntax step }]
                && !IsCapturedAsSyntax(flatten, host)
                && model.GetSpeculativeSymbolInfo(flatten.Syntax.SpanStart, SyntaxFactory.InvocationExpression(
                    SyntaxFactory.MemberAccessExpression(
                        SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParenthesizedExpression(source), SyntaxFactory.IdentifierName(binds[0].Name)),
                    SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(step)))), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bind
                && IsOneOf(bind, binds) && SymbolEqualityComparer.IncludeNullability.Equals(bind.ReturnType, flatten.Type)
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

        // --- [TYPES]

        bool IsOptionalFailure(ITypeSymbol? type)
            => type switch {
                { IsReferenceType: true, NullableAnnotation: NullableAnnotation.Annotated } => package.IsFailure(type),
                INamedTypeSymbol { TypeArguments: [var element] } when IsSame(type, package.Option) => package.IsFailure(element),
                INamedTypeSymbol { TypeArguments: [var element] } when IsSame(type, package.Fin) => IsSame(element, package.Unit),
                INamedTypeSymbol { TypeArguments: [var left, var right] } when IsSame(type, package.Either) || IsSame(type, package.Validation)
                    => package.IsFailure(left) && IsSame(right, package.Unit),
                _ => false,
            };
        static bool IsSetOnce(ISymbol member)
            => member is IFieldSymbol { IsReadOnly: true, IsStatic: false }
            || (member is IPropertySymbol { IsStatic: false, IsIndexer: false, GetMethod: { } getter, SetMethod: null } && IsNonVirtual(getter) && HasBackingField(member));

        // --- [VALUES]

        static IOperation WithoutNegation(IOperation value)
            => SkipConversions(value) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand }
                ? SkipConversions(operand)
                : SkipConversions(value);
        IOperation? TestedOutcome(IOperation value)
            => WithoutNegation(value) switch {
                IPropertyReferenceOperation { Property: var property } test when IsOneOf(property, package.SuccessTests) || IsOneOf(property, package.FailureTests) => test.Instance,
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
                } => IsNullConstant(right) ? SkipConversions(left) : IsNullConstant(left) ? SkipConversions(right) : null,
                IIsPatternOperation { Pattern: var pattern, Value: var operand }
                    when (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern) is IConstantPatternOperation constant && IsNullConstant(constant.Value)
                    => SkipConversions(operand),
                _ => null,
            };
        bool? HoldsFailure(IOperation value)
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

        // --- [ASSIGNMENTS]

        static (ISymbol Member, IOperation Value)? Assignment(IOperation operation)
            => operation switch {
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member,
                    }, Value: var value,
                } => (member, SkipConversions(value)),
                IFieldInitializerOperation { InitializedFields: [var field], Value: var value } => (field, SkipConversions(value)),
                IPropertyInitializerOperation { InitializedProperties: [var property], Value: var value } => (property, SkipConversions(value)),
                _ => null,
            };
        ConcurrentDictionary<IParameterSymbol, ISymbol?> initializedMembers = new(SymbolEqualityComparer.Default);
        ISymbol? InitializedMember(IParameterSymbol parameter, CancellationToken token)
            => initializedMembers.GetOrAdd(parameter, key => (
                from member in key.ContainingType.GetMembers()
                where IsSetOnce(member)
                from reference in member.DeclaringSyntaxReferences
                let initializer = reference.GetSyntax(token) switch {
                    VariableDeclaratorSyntax field => field.Initializer,
                    PropertyDeclarationSyntax property => property.Initializer,
                    _ => null,
                }
                where initializer is not null && host.Operation(initializer.Value, token) is { } value && IsSame(Variable(SkipConversions(value)), key)
                select member).FirstOrDefault());
        ISymbol? SourceMember(IOperation operation, CancellationToken token)
            => operation switch {
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member }
                    when IsSetOnce(member) => member,
                IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } parameter }
                    when InitializedMember(parameter, token) is { } initialized => initialized,
                IParameterReferenceOperation { Parameter: { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } parameter }
                    when Root(operation) is IConstructorBodyOperation { BlockBody.Operations: var statements } && !References(operation, parameter).Any(IsWrite)
                    => (from statement in statements.OfType<IExpressionStatementOperation>()
                        let assigned = Assignment(statement.Operation)
                        where assigned is (var member, var value) && IsSetOnce(member) && IsSame(Variable(value), parameter)
                        select assigned.Value.Member).FirstOrDefault(),
                _ => null,
            };
        (ISymbol? Failure, ISymbol? Flag) RepeatedOutcome(IOperation operation, CancellationToken token)
            => Assignment(operation) is (var target, var value) && IsSetOnce(target)
                ? (MemberType(target), value) switch {
                    ( { SpecialType: SpecialType.System_Boolean }, _) when TestedOutcome(value) is { } outcome && IsOptionalFailure(outcome.Type)
                        => (SourceMember(outcome, token), target),
                    (var type, IConditionalOperation { WhenFalse: { } whenFalse } conditional) when IsOptionalFailure(type)
                        && (HoldsFailure(conditional.WhenTrue), HoldsFailure(whenFalse)) is (true, false) or (false, true)
                        && WithoutNegation(conditional.Condition) is { Type.SpecialType: SpecialType.System_Boolean } flag => (target, SourceMember(flag, token)),
                    _ => default,
                }
                : default;
        bool RepeatsOutcome(IMethodSymbol constructor, ISymbol failure, ISymbol flag, bool isInitialized, CancellationToken token)
            => constructor.DeclaringSyntaxReferences.Select(reference => reference.GetSyntax(token)).OfType<ConstructorDeclarationSyntax>().All(declaration
                => host.Operation(declaration, token) is { } body
                && (body.Descendants().Any(step => RepeatedOutcome(step, token) is var (member, test) && IsSame(member, failure) && IsSame(test, flag))
                    || ((isInitialized || declaration.Initializer.IsKind(SyntaxKind.ThisConstructorInitializer))
                        && !body.Descendants().Any(step => Assignment(step) is (var target, _) && (IsSame(target, failure) || IsSame(target, flag))))));
        return [
            new AnalyzerAction.Operation([OperationKind.SimpleAssignment, OperationKind.FieldInitializer, OperationKind.PropertyInitializer], (operation, analysis) =>
                RepeatedOutcome(operation, analysis.CancellationToken) is ( { } failure, { } flag)
                && failure.ContainingType.InstanceConstructors.All(constructor
                    => RepeatsOutcome(constructor, failure, flag, operation is not ISimpleAssignmentOperation, analysis.CancellationToken))
                    ? [
                        Diagnostic.Create(Descriptors.OptionalFailureField, operation.Syntax.GetLocation(), failure.Name, flag.Name,
                            package.Fin is null ? "a union with one case per result state" : "a `Fin<T>` or a union with one case per result state"),
                    ]
                    : []),
        ];
    }
}
