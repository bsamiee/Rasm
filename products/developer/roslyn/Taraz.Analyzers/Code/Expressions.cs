using System.Collections.Immutable;
using System.Globalization;
using System.Text.RegularExpressions;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeParameterTestAnalyzer() : RuleAnalyzer(Descriptors.s_typeParameterTest) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        INamedTypeSymbol? type = WellKnownTypeProvider.GetOrCreate(compilation).GetOrCreateTypeByMetadataName("System.Type");
        ControlFlow flow = ControlFlow.For(compilation);
        ImmutableArray<IMethodSymbol> runtime = Members(compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
        bool Concrete(ITypeSymbol? tested) => tested is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } && Same(tested.ContainingAssembly, compilation.Assembly);
        static bool External(ISymbol owner) => Overridden(owner).LastOrDefault() is { } origin && !Sourced(origin);
        (IEnumerable<ControlFlow.Value> Next, IEnumerable<ITypeParameterSymbol?> Found) Visited(ControlFlow.Value current, CancellationToken token)
            => Stripped(current.Operation) switch {
                ITypeOfOperation { TypeOperand: ITypeParameterSymbol input } => ([], [input]),
                IInvocationOperation { Instance: { } instance } call when Among(call.TargetMethod, runtime) && Stripped(instance).Type is ITypeParameterSymbol input => ([], [input]),
                (ILocalReferenceOperation or IParameterReferenceOperation or IFlowCaptureReferenceOperation) and var value
                    when flow.Values(current.With(value), token) is { IsEmpty: false } definitions && definitions.All(static definition => definition.HasValue) =>
                    (definitions.Select(static definition => definition.Value), []),
                _ => ([], [null]),
            };
        ITypeParameterSymbol? Parameter(IOperation source, CancellationToken token)
            => ControlFlow.Trace(flow.Evaluations(source, token), current => Visited(current, token), depthFirst: false, token)
                .Distinct<ITypeParameterSymbol?>(SymbolEqualityComparer.Default).Take(2).ToArray() is { Length: 1 } origins ? origins[0] : null;
        static (IOperation Site, ITypeSymbol? Input, ITypeSymbol? Tested)? Test(IOperation operation)
            => operation switch {
                IDeclarationPatternOperation { MatchesNull: true } => null,
                IPatternOperation { Parent: IIsPatternOperation test } pattern => (test, pattern.InputType, pattern.NarrowedType),
                IPatternOperation pattern => (pattern, pattern.InputType, pattern.NarrowedType),
                IIsTypeOperation test => (test, test.ValueOperand.Type, test.TypeOperand),
                IConversionOperation { IsTryCast: true } cast => (cast, cast.Operand.Type, cast.Type),
                _ => null,
            };
        return [
            new Rule.Operations<IOperation>(
                [OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern, OperationKind.IsType, OperationKind.Conversion],
                (operation, _) =>
                    Test(operation) is ( { } site, ITypeParameterSymbol input, var tested) && Concrete(tested)
                        ? [Diagnostic.Create(Descriptors.s_typeParameterTest, site.Syntax.GetLocation(), site.Syntax, input.Name, tested!.Name)]
                        : []),
            new Rule.Operations<IBinaryOperation>([OperationKind.Binary], (binary, analysis) =>
            binary is { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } && Same(binary.LeftOperand.Type, type) && Same(binary.RightOperand.Type, type)
            && !External(Member(analysis.ContainingSymbol))
            && (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) switch {
                (ITypeOfOperation typed, var other) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                (var other, ITypeOfOperation typed) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                _ => default,
            } is { Other: { } compared, Typed: { } concrete }
            && Parameter(compared, analysis.CancellationToken) is { } parameter
                ? [Diagnostic.Create(Descriptors.s_typeParameterTest, binary.Syntax.GetLocation(), binary.Syntax, parameter.Name, concrete.Name)]
                : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EscapeCharacterAnalyzer() : RuleAnalyzer(Descriptors.s_escapeCharacter) {
    private static readonly Regex s_escape = new(@"\\(?:u(?<code>[0-9A-Fa-f]{4})|U(?<code>[0-9A-Fa-f]{8})|x(?<code>[0-9A-Fa-f]{1,4})|.)", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture | RegexOptions.Singleline, TimeSpan.FromSeconds(1));

    private protected override IEnumerable<Rule> Rules(Compilation compilation)
        => compilation is CSharpCompilation { LanguageVersion: >= LanguageVersion.CSharp13 }
        && Declared(compilation, "M:System.Convert.ToChar(System.Int32)", "M:System.Char.ConvertFromUtf32(System.Int32)") is var spellings
            ? [
                new SyntaxRule(
                    [SyntaxKind.CharacterLiteralExpression, SyntaxKind.StringLiteralExpression, SyntaxKind.Utf8StringLiteralExpression, SyntaxKind.InterpolatedStringText],
                    static (node, _) => node switch {
                        LiteralExpressionSyntax { Token: var literal } when literal.Kind() is SyntaxKind.CharacterLiteralToken or SyntaxKind.StringLiteralToken or SyntaxKind.Utf8StringLiteralToken && literal.Text[0] is not '@' => literal,
                        InterpolatedStringTextSyntax { TextToken: var text, Parent: InterpolatedStringExpressionSyntax { StringStartToken: var opening } } when opening.IsKind(SyntaxKind.InterpolatedStringStartToken) => text,
                        _ => default,
                    } is var token
                        ? s_escape.Matches(token.Text).Cast<Match>()
                            .Where(static escape => escape.Groups["code"] is { Success: true, Value: var code } && int.Parse(code, NumberStyles.HexNumber, CultureInfo.InvariantCulture) is 0x1B)
                            .Select(escape => Diagnostic.Create(Descriptors.s_escapeCharacter, Location.Create(node.SyntaxTree, new TextSpan(token.SpanStart + escape.Index, escape.Length)), escape.Value))
                        : []),
                new Rule.Operations<IOperation>([OperationKind.Conversion, OperationKind.Invocation], (operation, _) =>
                    operation switch {
                        IConversionOperation { IsImplicit: false, Type.SpecialType: SpecialType.System_Char, Operand: var code } => code,
                        IInvocationOperation { Arguments: { Length: 1 } arguments } call when Among(call.TargetMethod, spellings) => Stripped(arguments[0].Value),
                        _ => null,
                    } is ILiteralOperation { ConstantValue: { HasValue: true, Value: 0x1B } }
                        ? [Diagnostic.Create(Descriptors.s_escapeCharacter, operation.Syntax.GetLocation(), operation.Syntax)]
                        : []),
                ]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrailingCommaAnalyzer() : RuleAnalyzer(Descriptors.s_trailingComma) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation)
        => [new SyntaxRule(
            [
                SyntaxKind.ObjectInitializerExpression, SyntaxKind.CollectionInitializerExpression, SyntaxKind.ArrayInitializerExpression, SyntaxKind.WithInitializerExpression,
                SyntaxKind.CollectionExpression, SyntaxKind.AnonymousObjectCreationExpression, SyntaxKind.SwitchExpression, SyntaxKind.PropertyPatternClause, SyntaxKind.EnumDeclaration,
            ],
            static (node, analysis) =>
                node switch {
                    InitializerExpressionSyntax initializer => (initializer.OpenBraceToken, initializer.Expressions.GetWithSeparators(), initializer.CloseBraceToken),
                    CollectionExpressionSyntax collection => (collection.OpenBracketToken, collection.Elements.GetWithSeparators(), collection.CloseBracketToken),
                    AnonymousObjectCreationExpressionSyntax anonymous => (anonymous.OpenBraceToken, anonymous.Initializers.GetWithSeparators(), anonymous.CloseBraceToken),
                    SwitchExpressionSyntax switched => (switched.OpenBraceToken, switched.Arms.GetWithSeparators(), switched.CloseBraceToken),
                    PropertyPatternClauseSyntax pattern => (pattern.OpenBraceToken, pattern.Subpatterns.GetWithSeparators(), pattern.CloseBraceToken),
                    EnumDeclarationSyntax declaration => (declaration.OpenBraceToken, declaration.Members.GetWithSeparators(), declaration.CloseBraceToken),
                    _ => default,
                } is var (opening, items, closing)
                && items.LastOrDefault() is { RawKind: not 0 } last && closing.SyntaxTree is { } tree && tree.GetText(analysis.CancellationToken).Lines is var lines
                && (lines.GetLinePosition(opening.SpanStart).Line, lines.GetLinePosition(last.Span.End).Line, lines.GetLinePosition(closing.SpanStart).Line) is var (open, end, close)
                    ? (last.IsToken, open == close, end < close) switch {
                        (true, true, _) => [Diagnostic.Create(Descriptors.s_trailingComma, last.GetLocation(), closing, "single-line", "drop")],
                        (false, false, true) => [Diagnostic.Create(Descriptors.s_trailingComma, Location.Create(tree, new TextSpan(last.Span.End, 0)), closing, "multi-line", "add")],
                        _ => [],
                    }
                    : [])];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QueryBindAnalyzer() : RuleAnalyzer(Descriptors.s_queryBind) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        IAssemblySymbol? effects = LanguageExtTypes.For(compilation).Prelude?.ContainingAssembly;
        INamedTypeSymbol? sequence = compilation.GetTypeByMetadataName(typeof(Enumerable).FullName);
        return [new SyntaxRule([SyntaxKind.QueryExpression], (node, analysis) =>
            node is QueryExpressionSyntax {
                ContainsDirectives: false,
                FromClause: { Type: null } first,
                Body: { Clauses: [FromClauseSyntax { Type: null } second], Continuation: null, SelectOrGroup: SelectClauseSyntax { Expression: IdentifierNameSyntax selected } },
            }
            && analysis.SemanticModel is var model
            && model.GetSymbolInfo(selected, analysis.CancellationToken).Symbol is IRangeVariableSymbol returned
            && Same(returned, model.GetDeclaredSymbol(second, analysis.CancellationToken))
            && model.GetOperation(node, analysis.CancellationToken) is ITranslatedQueryOperation { Operation: IInvocationOperation { TargetMethod: var query, Type: { } result } }
            && (Same(query.ContainingAssembly, effects) ? "Bind" : Same(query.ContainingType, sequence) ? nameof(Enumerable.SelectMany) : null) is { } name
            && SyntaxFactory.InvocationExpression(
                SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParenthesizedExpression(first.Expression.WithoutTrivia()), SyntaxFactory.IdentifierName(name)),
                SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                    SyntaxFactory.SimpleLambdaExpression(SyntaxFactory.Parameter(first.Identifier.WithoutTrivia()), second.Expression.WithoutTrivia()))))) is var bound
            && model.GetSpeculativeSymbolInfo(node.SpanStart, bound, SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol target
            && Same(query.ContainingAssembly, target.ContainingAssembly) && SymbolEqualityComparer.Default.Equals(target.ReturnType, result)
                ? [Diagnostic.Create(Descriptors.s_queryBind, node.GetLocation(), ImmutableDictionary<string, string?>.Empty.Add(nameof(Descriptors.s_queryBind), name),
                    second, selected, first.Expression, name, first.Identifier.ValueText, second.Expression)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FoldedSumAnalyzer() : RuleAnalyzer(Descriptors.s_foldedSum) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        INamedTypeSymbol? enumerable = WellKnownTypeProvider.GetOrCreate(compilation).Resolved(typeof(Enumerable));
        ImmutableArray<IMethodSymbol> folds = [.. Members(enumerable, nameof(Enumerable.Aggregate)).Concat(LanguageExtTypes.For(compilation).Methods("Fold"))
            .Where(static method => method.Parameters.Length == (method.IsExtensionMethod ? 3 : 2))];
        return [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
            call.TargetMethod.Name is nameof(Enumerable.Aggregate) or "Fold"
            && Among(call.TargetMethod, folds)
            && call.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access, ArgumentList: var arguments }
            && arguments.DescendantTrivia().All(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia) || trivia.IsKind(SyntaxKind.EndOfLineTrivia))
            && Receiver(call) is { } receiver && receiver.Syntax == access.Expression
            && call.Arguments.FirstOrDefault(static argument => Lambda(argument.Value) is not null) is {
                Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters: [var left, var right], ReturnType: var state } },
            } stepped
            && Lambda(stepped.Value) is {
                Symbol: { Parameters: [var head, var tail], ReturnType: { SpecialType: SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_Double or SpecialType.System_Decimal } total },
                Syntax: LambdaExpressionSyntax lambda,
            } step
            && (Same(left.Type, state), Same(right.Type, state)) switch {
                (true, false) => (Total: head, Item: tail),
                (false, true) => (Total: tail, Item: head),
                _ => default,
            } is ({ } accumulator, { } item)
            && call.Arguments.Any(argument => argument != stepped && argument.Parameter is { } seedParameter && Same(seedParameter.OriginalDefinition.Type, state)
                && argument.Value.ConstantValue is { HasValue: true, Value: var seed } && seed switch {
                    0 or 0L => true,
                    double floating => BitConverter.DoubleToInt64Bits(floating) is 0L,
                    decimal exact => exact is 0m && decimal.GetBits(exact)[3] is 0,
                    _ => false,
                })
            && Sole(step.Body) is IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null or { ContainingType.SpecialType: SpecialType.System_Decimal },
                LeftOperand: var augend, RightOperand: var term, IsChecked: var checkedAddition, Type: var sum,
            } && Same(sum, total)
            && (checkedAddition || total.SpecialType is SpecialType.System_Double or SpecialType.System_Decimal)
            && Same(Variable(augend), accumulator)
            && !term.DescendantsAndSelf().Any(held => Same(Variable(held), accumulator))
            && term.Syntax is ExpressionSyntax expression
            && (!expression.Ancestors().TakeWhile(ancestor => ancestor != lambda).Any(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax)
                || !term.DescendantsAndSelf().Any(static part => part is IBinaryOperation or IUnaryOperation or IConversionOperation
                    or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
            && item.DeclaringSyntaxReferences is [var parameterSyntax] && parameterSyntax.GetSyntax(analysis.CancellationToken) is ParameterSyntax parameter
            && call.SemanticModel is { } model && Same(model.GetTypeInfo(expression, analysis.CancellationToken).Type, total)
            && SyntaxFactory.InvocationExpression(access.WithName(SyntaxFactory.IdentifierName(nameof(Enumerable.Sum))),
                SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                    SyntaxFactory.SimpleLambdaExpression(default, lambda.Modifiers, SyntaxFactory.Parameter(parameter.Identifier.WithoutTrivia()),
                        SyntaxFactory.Token(SyntaxKind.EqualsGreaterThanToken), block: null, expression.WithoutTrivia()))))) is var invocation
            && model.GetSpeculativeSymbolInfo(call.Syntax.SpanStart, invocation, SpeculativeBindingOption.BindAsExpression).Symbol is
                IMethodSymbol { Parameters: [{ Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var element }] } }], ReturnType: var result } target
            && Same(target.ContainingType, enumerable) && Same(result, total) && SymbolEqualityComparer.Default.Equals(element, item.Type)
                ? [Diagnostic.Create(Descriptors.s_foldedSum, Named(call), [expression.GetLocation(), item.Locations[0]], access, access.Expression, item.Name, expression)]
                : [])];
    }
}
