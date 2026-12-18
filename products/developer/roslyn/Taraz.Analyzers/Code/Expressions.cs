using System.Collections.Immutable;
using System.Globalization;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Numeric {
    internal static bool? Compare(BinaryOperatorKind kind, double? left, double? right)
        => (left, right) is (double first, double second)
            ? kind switch {
                BinaryOperatorKind.Equals => first == second,
                BinaryOperatorKind.NotEquals => first != second,
                BinaryOperatorKind.LessThan => first < second,
                BinaryOperatorKind.LessThanOrEqual => first <= second,
                BinaryOperatorKind.GreaterThan => first > second,
                BinaryOperatorKind.GreaterThanOrEqual => first >= second,
                _ => null,
            }
            : null;

    internal static bool? Pattern(IPatternOperation pattern, double? value, Func<IOperation, double?> number)
        => pattern switch {
            IDiscardPatternOperation or IDeclarationPatternOperation { MatchesNull: true } => true,
            IConstantPatternOperation constant => Compare(BinaryOperatorKind.Equals, value, number(constant.Value)),
            IRelationalPatternOperation relation => Compare(relation.OperatorKind, value, number(relation.Value)),
            INegatedPatternOperation negated => !Pattern(negated.Pattern, value, number),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And } both => Pattern(both.LeftPattern, value, number) & Pattern(both.RightPattern, value, number),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Pattern(either.LeftPattern, value, number) | Pattern(either.RightPattern, value, number),
            _ => null,
        };
}

file static class Closures {
    internal static bool Static(SemanticModel model, ExpressionSyntax body, ISymbol? parameter)
        => model.AnalyzeDataFlow(body) is { Succeeded: true } flow && flow.DataFlowsIn.All(symbol => SymbolEqualityComparer.Default.Equals(symbol, parameter))
        && flow.UsedLocalFunctions.All(static method => method.IsStatic);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class IntegralParityRule() : RuleSource(Descriptors.s_integralParity) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ImmutableArray<IPropertySymbol> measures = [
            .. new[] { typeof(Array), typeof(string), typeof(Span<>), typeof(ReadOnlySpan<>), typeof(Memory<>), typeof(ReadOnlyMemory<>),
                    typeof(ICollection<>), typeof(IReadOnlyCollection<>), typeof(System.Collections.ICollection) }
                .Select(host.Type).OfType<INamedTypeSymbol>().SelectMany(static type => type.GetMembers().OfType<IPropertySymbol>())
                .Where(static property => property.Name is nameof(Array.Length) or nameof(Array.LongLength) or nameof(ICollection<>.Count)),
        ];
        return [new Rule.Syntax([SyntaxKind.ModuloExpression], (node, analysis) => {
            if (node is BinaryExpressionSyntax {
                    Parent: BinaryExpressionSyntax or IsPatternExpressionSyntax or ParenthesizedExpressionSyntax,
                } remainder
                && analysis.SemanticModel.GetOperation(remainder, analysis.CancellationToken) is IBinaryOperation {
                    IsLifted: false, OperatorMethod: null, ConstantValue.HasValue: false,
                    Type.SpecialType: SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_IntPtr,
                    LeftOperand: var dividend, RightOperand: var divisor,
                } arithmetic
                && Small(divisor) is 2 or -2
                && Stripped(dividend) is { Type.SpecialType: not (SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_Char or SpecialType.System_UInt32) }
                    && !(Stripped(dividend) is IPropertyReferenceOperation property && Fulfilled(property.Property).Any(member => Among(member, measures)))
                && Chain<IOperation>(arithmetic, static held => held.Parent is IConversionOperation { IsImplicit: true, OperatorMethod: null } ? held.Parent : null)
                    .Last().Parent is
                    { Syntax: ExpressionSyntax { ContainsDirectives: false } tested } test
                && Test(test, arithmetic, value: 1) is { } odd && Test(test, arithmetic, value: 0) is { } even && even != odd
                && Test(test, arithmetic, value: -1) is { } negative && negative != odd
                && !Quoted(test, host))
                analysis.ReportDiagnostic(Descriptors.s_integralParity.With(
                    tested.GetLocation(), analysis.SemanticModel,
                    [odd ? Edits.Replace(tested, $"{remainder} != 0") : Edits.Replace(tested, $"{remainder} == 0")],
                    analysis.CancellationToken, tested, dividend.Syntax, FormattableString.Invariant($"{remainder} {(odd ? "!=" : "==")} 0")));
        })];
    }

    private static int? Small(IOperation value)
        => Stripped(value).ConstantValue is { HasValue: true, Value: var constant }
            ? constant switch {
                sbyte held => held,
                byte held => held,
                short held => held,
                ushort held => held,
                int held => held,
                uint held when held <= int.MaxValue => (int)held,
                long held when held is >= int.MinValue and <= int.MaxValue => (int)held,
                ulong held when held <= int.MaxValue => (int)held,
                _ => null,
            }
            : null;

    private static bool? Test(IOperation test, IOperation reduced, int value)
        => test switch {
            IIsPatternOperation matched => Numeric.Pattern(matched.Pattern, value, static operand => Small(operand)),
            IBinaryOperation { IsLifted: false, OperatorMethod: null } comparison
                when comparison.LeftOperand.Type?.SpecialType is SpecialType.System_Int32 or SpecialType.System_UInt32
                    or SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_IntPtr or SpecialType.System_UIntPtr
                => comparison.LeftOperand.Syntax.Span.Contains(reduced.Syntax.Span)
                    ? Numeric.Compare(comparison.OperatorKind, value, Small(comparison.RightOperand))
                    : Numeric.Compare(comparison.OperatorKind, Small(comparison.LeftOperand), value),
            _ => null,
        };

}

public sealed class TypeParameterTestRule() : RuleSource(Descriptors.s_typeParameterTest) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? type = host.Type(typeof(Type));
        ImmutableArray<IMethodSymbol> runtime = Members(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
        bool Concrete(ITypeSymbol? tested)
            => tested is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsAbstract: false } && Same(tested.ContainingAssembly, host.Compilation.Assembly);
        ITypeParameterSymbol? Origin(IOperation produced)
            => Stripped(produced) switch {
                ITypeOfOperation { TypeOperand: ITypeParameterSymbol input } => input,
                IInvocationOperation { Instance: { } instance } call when Among(call.TargetMethod, runtime) => Stripped(instance).Type as ITypeParameterSymbol,
                _ => null,
            };
        return [
            new Rule.Operation(
                [OperationKind.DeclarationPattern, OperationKind.TypePattern, OperationKind.RecursivePattern, OperationKind.IsType, OperationKind.Conversion],
                (found, analysis) => {
                    if (Test(found) is ({ } site, ITypeParameterSymbol input, { } tested) && Concrete(tested) && !External(Member(analysis.ContainingSymbol)))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_typeParameterTest, site.Syntax.GetLocation(), site.Syntax, input.Name, tested.Name));
                }),
            new Rule.Operation([OperationKind.Binary], (found, analysis) => {
                if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } binary
                    && Same(binary.LeftOperand.Type, type) && Same(binary.RightOperand.Type, type)
                    && (Stripped(binary.LeftOperand), Stripped(binary.RightOperand)) switch {
                        (ITypeOfOperation typed, var other) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                        (var other, ITypeOfOperation typed) when Concrete(typed.TypeOperand) => (Other: other, Typed: typed.TypeOperand),
                        _ => default,
                    } is { Other: { } compared, Typed: { } concrete }
                    && !External(Member(analysis.ContainingSymbol))
                    && host.Flow(compared, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(compared)
                        .Select(Origin).Distinct(SymbolEqualityComparer.Default).ToImmutableArray()
                        is [ITypeParameterSymbol parameter])
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_typeParameterTest, binary.Syntax.GetLocation(), binary.Syntax, parameter.Name, concrete.Name));
            }),
        ];
    }

    private static bool External(ISymbol owner) => Fulfilled(owner).Any(static contract => !Sourced(contract));

    private static (IOperation Site, ITypeSymbol? Input, ITypeSymbol? Tested)? Test(IOperation operation)
        => operation switch {
            IDeclarationPatternOperation { MatchesNull: true } => null,
            IPatternOperation { Parent: IIsPatternOperation test } pattern => (test, pattern.InputType, pattern.NarrowedType),
            IPatternOperation pattern => (pattern, pattern.InputType, pattern.NarrowedType),
            IIsTypeOperation test => (test, test.ValueOperand.Type, test.TypeOperand),
            IConversionOperation { IsTryCast: true } cast => (cast, cast.Operand.Type, cast.Type),
            _ => null,
        };
}

public sealed class QueryBindRule() : RuleSource(Descriptors.s_queryBind) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        IAssemblySymbol? effects = host.Table(static held => new LanguageExtTypes(held)).Prelude?.ContainingAssembly;
        INamedTypeSymbol? sequence = host.Type(typeof(Enumerable));
        return [new Rule.Syntax([SyntaxKind.QueryExpression], (node, analysis) => {
            if (node is QueryExpressionSyntax {
                    ContainsDirectives: false,
                    FromClause: { Type: null } first,
                    Body: { Clauses: [FromClauseSyntax { Type: null } second], Continuation: null,
                        SelectOrGroup: SelectClauseSyntax { Expression: IdentifierNameSyntax selected } },
                }
                && analysis.SemanticModel is var model
                && model.GetSymbolInfo(selected, analysis.CancellationToken).Symbol is IRangeVariableSymbol returned
                && model.GetDeclaredSymbol(first, analysis.CancellationToken) is var range
                && Same(returned, model.GetDeclaredSymbol(second, analysis.CancellationToken))
                && model.GetOperation(node, analysis.CancellationToken)
                    is ITranslatedQueryOperation { Operation: IInvocationOperation { TargetMethod: var query, Type: { } result } } translated
                && !Quoted(translated, host)
                && (Same(query.ContainingAssembly, effects) ? "Bind" : Same(query.ContainingType, sequence) ? nameof(Enumerable.SelectMany) : null) is { } name
                && SyntaxFactory.InvocationExpression(
                    SyntaxFactory.MemberAccessExpression(
                        SyntaxKind.SimpleMemberAccessExpression, SyntaxFactory.ParenthesizedExpression(first.Expression.WithoutTrivia()), SyntaxFactory.IdentifierName(name)),
                    SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                        SyntaxFactory.SimpleLambdaExpression(SyntaxFactory.Parameter(first.Identifier.WithoutTrivia()), second.Expression.WithoutTrivia()))))) is var bound
                && model.GetSpeculativeSymbolInfo(node.SpanStart, bound, SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol target
                && Same(query.ContainingAssembly, target.ContainingAssembly) && SymbolEqualityComparer.Default.Equals(target.ReturnType, result)
                && (node.Parent as ParenthesizedExpressionSyntax ?? node) is var held)
                analysis.ReportDiagnostic(Descriptors.s_queryBind.With(
                    node.GetLocation(), model,
                    [
                        Closures.Static(model, second.Expression, range)
                            ? Edits.Replace(held, $"{first.Expression}.{target}(static {first.Identifier} => {second.Expression})")
                            : Edits.Replace(held, $"{first.Expression}.{target}({first.Identifier} => {second.Expression})"),
                    ],
                    analysis.CancellationToken, second, selected, first.Expression, name, first.Identifier.ValueText, second.Expression));
        })];
    }
}

public sealed class FoldedSumRule() : RuleSource(Descriptors.s_foldedSum) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        ImmutableArray<ISymbol> folds = [
            .. host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Aggregate)}").OfType<IMethodSymbol>()
                .Concat(host.Table(static held => new LanguageExtTypes(held)).Methods("Fold"))
                .Where(static method => method.Parameters.Length == (method.IsExtensionMethod ? 3 : 2)),
        ];
        return [new Rule.Call(folds, (found, analysis) => {
            if (found is IInvocationOperation { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }, SemanticModel: { } model } call
                && !Quoted(call, host)
                && Receiver(call) is { } receiver && receiver.Syntax == access.Expression
                && call.Arguments.FirstOrDefault(static argument => Lambda(argument.Value) is not null) is {
                    Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters: [var left, var right], ReturnType: var state } },
                } stepped
                && Lambda(stepped.Value) is {
                    Symbol: {
                        Parameters: [var head, var tail],
                        ReturnType: { SpecialType: SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_Double or SpecialType.System_Decimal } total,
                    },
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
                    LeftOperand: var leftTerm, RightOperand: var rightTerm, IsChecked: var checkedAddition, Type: var sum,
                }
                && Same(sum, total)
                && (checkedAddition || total.SpecialType is SpecialType.System_Double or SpecialType.System_Decimal)
                && (Same(Variable(leftTerm), accumulator) ? rightTerm
                    : total.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 && Same(Variable(rightTerm), accumulator) ? leftTerm
                    : null) is { } term
                && !term.DescendantsAndSelf().Any(held => Same(Variable(held), accumulator))
                && term.Syntax is ExpressionSyntax expression
                && (!expression.Ancestors().TakeWhile(ancestor => ancestor != lambda).Any(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax)
                    || !term.DescendantsAndSelf().Any(static part => part is IBinaryOperation or IUnaryOperation or IConversionOperation
                        or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
                && item.DeclaringSyntaxReferences is [var declared] && declared.GetSyntax(analysis.CancellationToken) is ParameterSyntax parameter
                && Same(model.GetTypeInfo(expression, analysis.CancellationToken).Type, total)
                && SyntaxFactory.InvocationExpression(
                    access.WithName(SyntaxFactory.IdentifierName(nameof(Enumerable.Sum))),
                    SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                        SyntaxFactory.SimpleLambdaExpression(default, lambda.Modifiers, SyntaxFactory.Parameter(parameter.Identifier.WithoutTrivia()),
                            SyntaxFactory.Token(SyntaxKind.EqualsGreaterThanToken), block: null, expression.WithoutTrivia()))))) is var invocation
                && model.GetSpeculativeSymbolInfo(call.Syntax.SpanStart, invocation, SpeculativeBindingOption.BindAsExpression).Symbol is
                    IMethodSymbol { Parameters: [{ Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var element }] } }], ReturnType: var result } target
                && Same(target.ContainingType, enumerable) && Same(result, total) && SymbolEqualityComparer.Default.Equals(element, item.Type))
                analysis.ReportDiagnostic(Descriptors.s_foldedSum.With(
                    Named(call), model,
                    [
                        Closures.Static(model, expression, item)
                            ? Edits.Replace(call.Syntax, $"{access.Expression}.{target}(static {parameter.Identifier} => {expression})")
                            : Edits.Replace(call.Syntax, $"{access.Expression}.{target}({parameter.Identifier} => {expression})"),
                    ],
                    analysis.CancellationToken, access, access.Expression, item.Name, expression));
        })];
    }
}

public sealed class WidenedProductRule() : RuleSource(Descriptors.s_widenedProduct) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Runtime runtime = host.Table(static held => new Runtime(held));
        ImmutableArray<ISymbol> sizes = host.Members("O:System.Runtime.CompilerServices.Unsafe.SizeOf");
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
                _ when Among(type, runtime.Wide) => 127,
                _ => 0,
            };
        bool Scale(IOperation operand)
            => operand is ISizeOfOperation || (operand is IInvocationOperation call && Among(call.TargetMethod, sizes));
        bool Product(IOperation input, IOperation factor, int held)
            => !Scale(input) && !Scale(factor) && factor.ConstantValue switch {
                { HasValue: false } => Bits(input.Type) + Bits(factor.Type) > held,
                { Value: IConvertible signed and (sbyte or short or int or long) }
                    when signed.ToInt64(CultureInfo.InvariantCulture) is < 0 and var negative
                    => input.Type?.SpecialType is SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_UInt32 or SpecialType.System_Char
                        ? ((BigInteger.One << Bits(input.Type)) - 1) * -new BigInteger(negative) > BigInteger.One << held
                        : (BigInteger.One << Bits(input.Type)) * -new BigInteger(negative) >= BigInteger.One << held,
                _ => false,
            };
        bool Overflows(IBinaryOperation formed)
            => (Stripped(formed.LeftOperand), Stripped(formed.RightOperand), Bits(formed.Type)) is var (left, right, held)
            && (formed.OperatorKind, Bits(left.Type)) switch {
                (BinaryOperatorKind.Multiply, _) => left.ConstantValue.HasValue ? Product(right, left, held) : Product(left, right, held),
                (BinaryOperatorKind.LeftShift, var bits)
                    => right.ConstantValue is { HasValue: true, Value: int amount } ? bits + (amount & (held <= 32 ? 31 : 63)) > held : bits > 0,
                _ => false,
            };
        return [new Rule.Operation([OperationKind.Conversion], (found, analysis) => {
            if (found is IConversionOperation {
                    Type: { } target, SemanticModel: { } model,
                    Operand: IBinaryOperation { OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type: { } narrow } formed,
                } widened
                && Bits(narrow) is > 0 and var held && Bits(target) > held + 1 && Overflows(formed) && !Quoted(widened, host))
                analysis.ReportDiagnostic(widened.Syntax
                    is CastExpressionSyntax { Type: var written, Expression: ParenthesizedExpressionSyntax { Expression: BinaryExpressionSyntax product } }
                    && product == formed.Syntax
                        ? Descriptors.s_widenedProduct.With(
                            formed.Syntax.GetLocation(), model,
                            [Edits.Replace(widened.Syntax, $"({written}){product.Left} {product.OperatorToken} {product.Right}")],
                            analysis.CancellationToken, formed.Syntax, narrow.ToDisplayString(s_shown), target.ToDisplayString(s_shown))
                        : Diagnostic.Create(
                            Descriptors.s_widenedProduct, formed.Syntax.GetLocation(), formed.Syntax, narrow.ToDisplayString(s_shown), target.ToDisplayString(s_shown)));
        })];
    }
}

public sealed class NamedValueRule() : RuleSource(Descriptors.s_namedValue) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [new Rule.Operation([OperationKind.SwitchExpression], (found, analysis) => {
            if (found is ISwitchExpressionOperation {
                    IsExhaustive: true, Arms: [{ Guard: null } arm], Value: var subject, SemanticModel: { } model,
                    Syntax: SwitchExpressionSyntax { GoverningExpression: var governing, Arms: [{ Expression: var written }] } choice,
                } && !Quoted(found, host))
                analysis.ReportDiagnostic(arm switch {
                    { Pattern: IDiscardPatternOperation }
                        when subject is ILocalReferenceOperation or IParameterReferenceOperation or IInstanceReferenceOperation or ILiteralOperation
                        => Descriptors.s_namedValue.With(
                            choice.GetLocation(), model, [Edits.Replace(choice, $"{written}")], analysis.CancellationToken, governing, "write the arm"),
                    { Pattern: IDeclarationPatternOperation { MatchesNull: true }, Locals: [var named] }
                        when References(arm, named).ToImmutableArray() is [var read] && FirstRead(read, arm)
                        => Descriptors.s_namedValue.With(
                            choice.GetLocation(), model,
                            [Edits.Replace(choice, $"{written}"), Edits.Replace(read.Syntax, $"{governing}")],
                            analysis.CancellationToken, governing, $"write the value where `{named.Name}` is read"),
                    _ => Diagnostic.Create(Descriptors.s_namedValue, choice.GetLocation(), governing, arm.Locals.IsEmpty
                        ? "preserve evaluation of the subject before the arm"
                        : $"declare {string.Join(", ", arm.Locals.Select(static local => $"`{local.Name}`"))} in a local or a query `let`"),
                });
        })];

    private static bool FirstRead(IOperation read, ISwitchExpressionArmOperation arm)
        => Chain(read, static held => held.Parent).TakeWhile(held => held.Parent != arm)
            .All(static held => held.Parent is { } parent && parent.ChildOperations.First() == held
                && parent is not (IAnonymousFunctionOperation or INameOfOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                    or IArgumentOperation { Parameter.RefKind: not RefKind.None }));
}
