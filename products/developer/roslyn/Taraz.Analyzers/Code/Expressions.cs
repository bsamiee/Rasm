using System.Collections.Immutable;
using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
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

public sealed class IntegralParityRule() : RuleSource(Descriptors.s_integralParity) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? expression = types.Resolved(typeof(Expression<>));
        INamedTypeSymbol? caller = types.Resolved(typeof(CallerArgumentExpressionAttribute));
        ImmutableDictionary<(SpecialType Type, bool Even), IMethodSymbol> predicates =
            (from primitive in new[] { SpecialType.System_Int32, SpecialType.System_UInt32, SpecialType.System_Int64, SpecialType.System_UInt64, SpecialType.System_IntPtr, SpecialType.System_UIntPtr }
             let owner = compilation.GetSpecialType(primitive)
             from member in Members(owner, "IsEvenInteger", "IsOddInteger")
             where member is { IsStatic: true, ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [var parameter] }
                 && Same(parameter.Type, owner)
             select (member, Key: (primitive, string.Equals(member.Name, "IsEvenInteger", StringComparison.Ordinal))))
            .ToImmutableDictionary(static found => found.Key, static found => found.member);
        return predicates.IsEmpty ? [] : [new SyntaxRule([SyntaxKind.ModuloExpression], (node, analysis) =>
            node is BinaryExpressionSyntax {
                Right: LiteralExpressionSyntax or ParenthesizedExpressionSyntax,
                Parent: BinaryExpressionSyntax or IsPatternExpressionSyntax or ParenthesizedExpressionSyntax,
            }
            && analysis.SemanticModel.GetOperation(node, analysis.CancellationToken) is IBinaryOperation {
                IsLifted: false, OperatorMethod: null, ConstantValue.HasValue: false, Type: { } integral, LeftOperand: var dividend, RightOperand: var divisor,
            } arithmetic
            && Stripped(divisor) is ILiteralOperation literal && Small(literal) is 2 && dividend.Syntax is ExpressionSyntax operand
            && Chain<IOperation>(arithmetic, static held => held.Parent is IParenthesizedOperation or IConversionOperation { IsImplicit: true, OperatorMethod: null } ? held.Parent : null).Last().Parent is { } test
            && Test(test, arithmetic, 0) is { } even && Test(test, arithmetic, 1) is { } odd && even != odd
            && (integral.SpecialType is SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr
                || Stripped(dividend).Type?.SpecialType is SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_Char
                || Test(test, arithmetic, -1) == odd)
            && predicates.TryGetValue((integral.SpecialType, even), out IMethodSymbol? target)
            && test.Syntax is ExpressionSyntax { ContainsDirectives: false } syntax
            && syntax.DescendantTrivia().All(trivia => operand.Span.Contains(trivia.Span) || trivia.IsKind(SyntaxKind.WhitespaceTrivia) || trivia.IsKind(SyntaxKind.EndOfLineTrivia))
            && Ancestor<IConversionOperation>(test, conversion => Same(conversion.Type, expression)) is null
            && !CapturesText(test, caller)
            && target.ContainingType.ToDisplayString(s_shown) is var type
            && SyntaxFactory.InvocationExpression(
                SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParseExpression(type), SyntaxFactory.IdentifierName(target.Name)),
                SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(operand.WithoutTrivia())))) is var replacement
            && Same(analysis.SemanticModel.GetSpeculativeSymbolInfo(syntax.SpanStart, replacement, SpeculativeBindingOption.BindAsExpression).Symbol, target)
                ? [Edit.Report(Descriptors.s_integralParity, syntax.GetLocation(), syntax.GetLocation(), $"{type}.{target.Name}({operand})", syntax, type, target.Name, operand)]
                : [])];
    }

    private static int? Small(IOperation value) => Stripped(value).ConstantValue is { HasValue: true, Value: var constant } ? constant switch {
        sbyte held => held,
        byte held => held,
        short held => held,
        ushort held => held,
        int held => held,
        uint held when held <= int.MaxValue => (int)held,
        long held when held is >= int.MinValue and <= int.MaxValue => (int)held,
        ulong held when held <= int.MaxValue => (int)held,
        _ => null,
    } : null;

    private static bool? Test(IOperation test, IOperation reduced, int value)
        => test switch {
            IIsPatternOperation matched => Pattern(matched.Pattern, value),
            IBinaryOperation { IsLifted: false, OperatorMethod: null } comparison
                when comparison.LeftOperand.Type?.SpecialType is SpecialType.System_Int32 or SpecialType.System_UInt32
                    or SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_IntPtr or SpecialType.System_UIntPtr
                => comparison.LeftOperand.Syntax.Span.Contains(reduced.Syntax.Span)
                    ? Compare(comparison.OperatorKind, value, Small(comparison.RightOperand))
                    : Compare(comparison.OperatorKind, Small(comparison.LeftOperand), value),
            _ => null,
        };

    private static bool? Compare(BinaryOperatorKind kind, int? left, int? right)
        => (left, right) is (int first, int second) ? kind switch {
            BinaryOperatorKind.Equals => first == second,
            BinaryOperatorKind.NotEquals => first != second,
            BinaryOperatorKind.LessThan => first < second,
            BinaryOperatorKind.LessThanOrEqual => first <= second,
            BinaryOperatorKind.GreaterThan => first > second,
            BinaryOperatorKind.GreaterThanOrEqual => first >= second,
            _ => null,
        } : null;

    private static bool? Pattern(IPatternOperation pattern, int value)
        => pattern switch {
            IConstantPatternOperation constant => Compare(BinaryOperatorKind.Equals, value, Small(constant.Value)),
            IRelationalPatternOperation compared => Compare(compared.OperatorKind, value, Small(compared.Value)),
            INegatedPatternOperation negated => !Pattern(negated.Pattern, value),
            IBinaryPatternOperation both when Pattern(both.LeftPattern, value) is bool left && Pattern(both.RightPattern, value) is bool right => both.OperatorKind switch {
                BinaryOperatorKind.And => left && right,
                BinaryOperatorKind.Or => left || right,
                _ => null,
            },
            _ => null,
        };
}

public sealed class TypeParameterTestRule() : RuleSource(Descriptors.s_typeParameterTest) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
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

public sealed class EscapeCharacterRule() : RuleSource(Descriptors.s_escapeCharacter) {
    private static readonly Regex s_escape = new(@"\\(?:u(?<code>[0-9A-Fa-f]{4})|U(?<code>[0-9A-Fa-f]{8})|x(?<code>[0-9A-Fa-f]{1,4})|.)", RegexOptions.CultureInvariant | RegexOptions.ExplicitCapture | RegexOptions.Singleline, TimeSpan.FromSeconds(1));

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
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
                            .Select(escape => (escape.Value, Site: Location.Create(node.SyntaxTree, new TextSpan(token.SpanStart + escape.Index, escape.Length))))
                            .Select(static escape => Edit.Report(Descriptors.s_escapeCharacter, escape.Site, escape.Site, $@"\e", escape.Value))
                        : []),
                new Rule.Operations<IOperation>([OperationKind.Conversion, OperationKind.Invocation], (operation, _) =>
                    operation switch {
                        IConversionOperation { IsImplicit: false, Type.SpecialType: SpecialType.System_Char, Operand: ILiteralOperation,
                            ConstantValue: { HasValue: true, Value: '\e' } } => true,
                        IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, spellings) =>
                            Stripped(argument.Value) is ILiteralOperation { ConstantValue: { HasValue: true, Value: 0x1B } },
                        _ => false,
                    }
                        ? [Edit.Report(Descriptors.s_escapeCharacter, operation.Syntax.GetLocation(), operation.Syntax.GetLocation(),
                            FormattableStringFactory.Create(operation.Type?.SpecialType is SpecialType.System_String ? "\"\\e\"" : @"'\e'"), operation.Syntax)]
                        : []),
                ]
            : [];
}

public sealed class TrailingCommaRule() : RuleSource(Descriptors.s_trailingComma) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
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
                        (true, true, _) => [Edit.Report(Descriptors.s_trailingComma, last.GetLocation()!, last.GetLocation()!, $"", closing, "single-line", "drop")],
                        (false, false, true) when !node.DescendantTrivia(TextSpan.FromBounds(last.Span.End, closing.SpanStart)).Any(static trivia =>
                            trivia.Kind() is SyntaxKind.IfDirectiveTrivia or SyntaxKind.ElifDirectiveTrivia or SyntaxKind.ElseDirectiveTrivia or SyntaxKind.EndIfDirectiveTrivia) =>
                            Location.Create(tree, new TextSpan(last.Span.End, 0)) is var after ? [Edit.Report(Descriptors.s_trailingComma, after, after, $",", closing, "multi-line", "add")] : [],
                        _ => [],
                    }
                    : [])];
}

public sealed class QueryBindRule() : RuleSource(Descriptors.s_queryBind) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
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
                ? [Edit.Report(Descriptors.s_queryBind, node.GetLocation(), (node.Parent as ParenthesizedExpressionSyntax ?? node).GetLocation(),
                    $"{first.Expression}.{name}({(Closed(model, second.Expression, model.GetDeclaredSymbol(first, analysis.CancellationToken)) ? "static " : "")}{first.Identifier.Text} => {second.Expression})", second, selected, first.Expression, name, first.Identifier.ValueText, second.Expression)]
                : [])];
    }

    private static bool Closed(SemanticModel model, ExpressionSyntax body, ISymbol? range)
        => model.AnalyzeDataFlow(body) is { Succeeded: true } flow && flow.DataFlowsIn.All(symbol => SymbolEqualityComparer.Default.Equals(symbol, range)) && flow.UsedLocalFunctions.All(static method => method.IsStatic);
}

public sealed class FoldedSumRule() : RuleSource(Descriptors.s_foldedSum) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? enumerable = types.Resolved(typeof(Enumerable));
        INamedTypeSymbol? quoted = types.Resolved(typeof(Expression<>));
        ImmutableArray<IMethodSymbol> folds = [.. Members(enumerable, nameof(Enumerable.Aggregate)).Concat(LanguageExtTypes.For(compilation).Methods("Fold"))
            .Where(static method => method.Parameters.Length == (method.IsExtensionMethod ? 3 : 2))];
        return [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
            call.TargetMethod.Name is nameof(Enumerable.Aggregate) or "Fold"
            && Among(call.TargetMethod, folds)
            && Ancestor<IConversionOperation>(call, conversion => Same(conversion.Type, quoted)) is null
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
                ? [Edit.Report(Descriptors.s_foldedSum, Named(call), call.Syntax.GetLocation(),
                    $"{access.Expression}.{nameof(Enumerable.Sum)}({(lambda.Modifiers.Any(SyntaxKind.StaticKeyword) ? "static " : "")}{item.Name} => {expression})", access, access.Expression, item.Name, expression)]
                : [])];
    }
}
