using System.Collections.Immutable;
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
        ImmutableDictionary<(SpecialType Type, bool Even), IMethodSymbol> predicates =
            (from primitive in new[] { SpecialType.System_Int32, SpecialType.System_Int64, SpecialType.System_IntPtr }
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
            && integral.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_IntPtr
            && Stripped(dividend).Type?.SpecialType is not (SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_Char or SpecialType.System_UInt32)
            && Stripped(dividend) is not IPropertyReferenceOperation { Property.Name: nameof(Array.Length) or nameof(ICollection<>.Count) }
            && Test(test, arithmetic, -1) is { } negative && negative != odd
            && predicates.TryGetValue((integral.SpecialType, even), out IMethodSymbol? target)
            && test.Syntax is ExpressionSyntax { ContainsDirectives: false } syntax
            && syntax.DescendantTrivia().All(trivia => operand.Span.Contains(trivia.Span) || trivia.IsKind(SyntaxKind.WhitespaceTrivia) || trivia.IsKind(SyntaxKind.EndOfLineTrivia))
            && !Quoted(test)
            && target.ContainingType.ToDisplayString(s_shown) is var type
            && SyntaxFactory.InvocationExpression(
                SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParseExpression(type), SyntaxFactory.IdentifierName(target.Name)),
                SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(operand.WithoutTrivia())))) is var replacement
            && Same(analysis.SemanticModel.GetSpeculativeSymbolInfo(syntax.SpanStart, replacement, SpeculativeBindingOption.BindAsExpression).Symbol, target)
                ? [Edit.Report(Descriptors.s_integralParity, syntax.GetLocation(), $"{type}.{target.Name}({operand})", syntax, type, target.Name, operand)]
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
                        (true, true, _) => [Edit.Report(Descriptors.s_trailingComma, last.GetLocation()!, $"", closing, "single-line", "drop")],
                        (false, false, true) when !node.DescendantTrivia(TextSpan.FromBounds(last.Span.End, closing.SpanStart)).Any(static trivia =>
                            trivia.Kind() is SyntaxKind.IfDirectiveTrivia or SyntaxKind.ElifDirectiveTrivia or SyntaxKind.ElseDirectiveTrivia or SyntaxKind.EndIfDirectiveTrivia) =>
                            [Edit.Report(Descriptors.s_trailingComma, Location.Create(tree, new TextSpan(last.Span.End, 0)), $",", closing, "multi-line", "add")],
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
        ImmutableArray<IMethodSymbol> folds = [.. Members(enumerable, nameof(Enumerable.Aggregate)).Concat(LanguageExtTypes.For(compilation).Methods("Fold"))
            .Where(static method => method.Parameters.Length == (method.IsExtensionMethod ? 3 : 2))];
        return [new Rule.Members<IInvocationOperation>([.. folds], (call, analysis) =>
            !Quoted(call)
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

public sealed class WidenedProductRule() : RuleSource(Descriptors.s_widenedProduct) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<INamedTypeSymbol> wide = types.Present("System.Int128", "System.UInt128");
        ImmutableArray<IMethodSymbol> sizes = Members(types.GetOrCreateTypeByMetadataName("System.Runtime.CompilerServices.Unsafe"), "SizeOf");
        int Bits(ITypeSymbol? type)
            => type?.SpecialType switch {
                SpecialType.System_SByte => 7,
                SpecialType.System_Byte => 8,
                SpecialType.System_Int16 => 15,
                SpecialType.System_UInt16 or SpecialType.System_Char => 16,
                SpecialType.System_Int32 => 31,
                SpecialType.System_UInt32 => 32,
                SpecialType.System_Int64 or SpecialType.System_IntPtr => 63,
                SpecialType.System_UInt64 or SpecialType.System_UIntPtr => 64,
                _ when Among(type, wide) => 127,
                _ => 0,
            };
        bool Small(IOperation operand) => operand.ConstantValue.HasValue || operand is ISizeOfOperation || (operand is IInvocationOperation call && Among(call.TargetMethod, sizes));
        bool Overflows(IBinaryOperation formed)
            => (Stripped(formed.LeftOperand), Stripped(formed.RightOperand), Bits(formed.Type)) is var (left, right, held)
            && (formed.OperatorKind, Bits(left.Type)) switch {
                (BinaryOperatorKind.Multiply, var bits) => !Small(left) && !Small(right) && bits + Bits(right.Type) > held,
                (BinaryOperatorKind.LeftShift, var bits) => right.ConstantValue is { HasValue: true, Value: int amount } ? bits < held && bits + amount > held : bits > 0,
                _ => false,
            };
        return [new Rule.Operations<IConversionOperation>([OperationKind.Conversion], (widened, _) =>
            widened is { Type: { } target, Operand: IBinaryOperation { OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type: { } narrow } formed }
            && Bits(narrow) is > 0 and var held && Bits(target) > held + 1 && Overflows(formed) && !Quoted(widened)
            && (Edit.Bound(widened, $"({target}){formed.LeftOperand} {(formed.OperatorKind is BinaryOperatorKind.Multiply ? "*" : "<<")} {formed.RightOperand}") is { IsEmpty: false } single ? single
                : Edit.Bound(widened, $"({target}){formed.LeftOperand} * ({target}){formed.RightOperand}")) is var edits
                ? [Edit.Report(Descriptors.s_widenedProduct, formed.Syntax.GetLocation(), edits, formed.Syntax, narrow.ToDisplayString(s_shown), target.ToDisplayString(s_shown))]
                : [])];
    }
}

public sealed class NamedValueRule() : RuleSource(Descriptors.s_namedValue) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) => [new Rule.Operations<ISwitchExpressionOperation>([OperationKind.SwitchExpression], static (switched, _) =>
        switched is { Arms: [{ Pattern: var pattern, Guard: null, Value: var result } arm], Value: var subject } && CatchAllArmRule.CatchesAll(pattern, guard: null)
            ? [Edit.Report(
                Descriptors.s_namedValue, switched.Syntax.GetLocation(),
                Stable(subject) && Reads(arm) is { } reads
                    ? [(switched.Syntax.GetLocation(), $"{result}"), .. reads.Select(read => (read.Syntax.GetLocation(), (FormattableString)$"{subject}"))]
                    : [],
                subject.Syntax,
                arm.Locals switch {
                    [] => "write the arm",
                    [var sole] when References(arm, sole).ToImmutableArray() is [var read] && Immediate(read, arm) => $"write the value where `{sole.Name}` is read",
                    _ => $"declare {string.Join(", ", arm.Locals.Select(static local => $"`{local.Name}`"))} in a local or a query `let`",
                })]
            : [])];

    private static ImmutableArray<IOperation>? Reads(ISwitchExpressionArmOperation arm)
        => arm switch {
            { Locals.IsEmpty: true, Pattern: IDiscardPatternOperation } => [],
            { Locals: [var named], Pattern: IDeclarationPatternOperation } when References(arm, named).ToImmutableArray() is [var read] && Immediate(read, arm) => [read],
            _ => null,
        };

    private static bool Immediate(IOperation read, IOperation arm)
        => Chain(read.Parent, static held => held.Parent).TakeWhile(held => held != arm)
            .All(static held => held is not (IAnonymousFunctionOperation or IConditionalOperation or ISwitchExpressionOperation or ICoalesceOperation or IConditionalAccessOperation
                or INameOfOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr }));

    private static bool Stable(IOperation value)
        => value.DescendantsAndSelf().All(static part => part is ILocalReferenceOperation or IParameterReferenceOperation or IInstanceReferenceOperation or ILiteralOperation
            or IFieldReferenceOperation { Field.IsReadOnly: true } or IFieldReferenceOperation { Field.IsConst: true } or IPropertyReferenceOperation { Property.SetMethod: null, Arguments.IsEmpty: true }
            or ITupleOperation or IUnaryOperation or IBinaryOperation or IConversionOperation { OperatorMethod: null });
}
