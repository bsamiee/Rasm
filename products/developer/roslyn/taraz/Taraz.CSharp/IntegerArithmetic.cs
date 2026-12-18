using System.Collections.Immutable;
using System.Globalization;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class SignSymbols(CompilationStart host) {
    private readonly INamedTypeSymbol? _enumerable = host.Type(typeof(Enumerable));
    private readonly INamedTypeSymbol? _prelude = host.Table(static held => new LanguageExtSymbols(held)).Prelude;
    private readonly ImmutableArray<ISymbol> _measures = [
        .. new[] { typeof(Array), typeof(string), typeof(Span<>), typeof(ReadOnlySpan<>), typeof(Memory<>), typeof(ReadOnlyMemory<>),
                typeof(ICollection<>), typeof(IReadOnlyCollection<>), typeof(System.Collections.ICollection) }
            .Select(host.Type).OfType<INamedTypeSymbol>().SelectMany(static type => type.GetMembers().OfType<IPropertySymbol>())
            .Where(static property => property.Name is nameof(Array.Length) or nameof(Array.LongLength) or nameof(ICollection<>.Count)),
        .. host.Members(
            "O:System.Linq.Enumerable.Count", "O:System.Linq.Enumerable.LongCount",
            "O:System.Math.Abs", "O:System.Int32.Abs", "O:System.Int64.Abs", "O:System.IntPtr.Abs", "O:System.Int128.Abs"),
    ];

    private bool Position(IOperation origin)
        => origin is IParameterReferenceOperation { Parameter: { Ordinal: var ordinal, ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } function } }
        && FirstAncestor<IArgumentOperation>(origin, argument => IsSame(Lambda(argument.Value)?.Symbol, function)) is {
            Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [_, _] pair }, Parent: IInvocationOperation { TargetMethod: var method },
        }
        && pair[ordinal].Type.SpecialType is SpecialType.System_Int32 && pair[1 - ordinal].Type is ITypeParameterSymbol
        && (IsSame(method.ContainingType, _enumerable) || InAssemblyOf(method, _prelude));

    internal bool Nonnegative(DataFlow flow, IOperation value)
        => SkipConversions(value) switch {
            { Type.SpecialType: SpecialType.System_UInt32 } => true,
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Multiply or BinaryOperatorKind.Divide, OperatorMethod: null,
                LeftOperand: var left, RightOperand: var right,
            } => Nonnegative(flow, left) && Nonnegative(flow, right),
            var held => flow.ReachingDefinitions(held, Grown) is { IsEmpty: false } origins && origins.All(origin
                => Small(origin) >= 0 || Position(origin)
                || origin.Type?.SpecialType is SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_Char
                || (TargetSymbol(origin) is { } measure && OverriddenOrImplementedMembers(measure).Any(member => IsOneOf(member, _measures)))),
        };

    internal static int? Small(IOperation value)
        => (SkipConversions(value) is IConversionOperation { IsImplicit: true, Operand: var given } ? SkipConversions(given) : SkipConversions(value))
            .ConstantValue is { HasValue: true, Value: var constant }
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

    private static IOperation? Grown(IOperation held)
        => held switch {
            IIncrementOrDecrementOperation { Kind: OperationKind.Increment, OperatorMethod: null, Target: var target } => target,
            ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Target: var target, Value: var added } when Small(added) >= 0 => target,
            _ => null,
        };
}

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

    internal static bool? Condition(IOperation condition, ISymbol variable, double value)
        => SkipConversions(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => !Condition(operand, variable, value),
            IBinaryOperation { OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) and var joined, LeftOperand: var left, RightOperand: var right }
                => (Condition(left, variable, value), Condition(right, variable, value)) switch {
                    (null, var other) => other,
                    (var other, null) => other,
                    (var first, var second) => joined is BinaryOperatorKind.ConditionalAnd ? first & second : first | second,
                },
            IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsSame(Variable(SkipConversions(left)), variable)
                => Compare(kind, value, Constant(right) ?? 0d),
            IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsSame(Variable(SkipConversions(right)), variable)
                => Compare(kind, Constant(left) ?? 0d, value),
            IIsPatternOperation { Value: var tested, Pattern: var pattern } when IsSame(Variable(SkipConversions(tested)), variable)
                => Pattern(pattern, value, static operand => Constant(operand) ?? 0d),
            _ => null,
        };

    internal static double? Constant(IOperation value)
        => SkipConversions(value).ConstantValue is { HasValue: true, Value: IConvertible stated and not (string or char or bool) } ? stated.ToDouble(CultureInfo.InvariantCulture) : null;

    internal static bool Relational(IOperation operation)
        => operation is IRelationalPatternOperation or IBinaryOperation {
            OperatorKind: BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual,
        };

    internal static bool Unsigned(ITypeSymbol? type)
        => type?.SpecialType is SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_Char
            or SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr;

    internal static bool Screened(IOperation site, ISymbol variable, INamedTypeSymbol? exception)
        => References(site, variable).Any(read => ExplicitParent(read) switch {
            IArgumentOperation { Parameter.RefKind: not RefKind.Out, Parent: IInvocationOperation { TargetMethod: var method } call }
                => method.ReturnType.SpecialType is SpecialType.System_Boolean || (method.ReturnsVoid
                    && (call.Syntax.SpanStart < site.Syntax.SpanStart || (exception is not null && InheritsFrom(method.ContainingType, exception)))),
            IInvocationOperation { TargetMethod.ReturnType.SpecialType: SpecialType.System_Boolean } => true,
            _ => false,
        });

    internal static IOperation? Scaled(IOperation held)
        => held switch {
            ICompoundAssignmentOperation { OperatorMethod: null, Target: var target, Value.ConstantValue.HasValue: true } => target,
            IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand.ConstantValue.HasValue: true } => left,
            IBinaryOperation { OperatorMethod: null, LeftOperand.ConstantValue.HasValue: true, RightOperand: var right } => right,
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class IntegralParityRule() : CompilationStartAnalyzer(Descriptors.IntegralParity) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? wide = host.Type("T:System.Int128");
        SignSymbols signs = host.Table(static held => new SignSymbols(held));
        return [new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
            if (found is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Remainder, IsLifted: false, ConstantValue.HasValue: false, SemanticModel: { } model, Type: { } type,
                    LeftOperand: var dividend, RightOperand: var divisor,
                } arithmetic
                && (arithmetic.OperatorMethod is null
                    ? type.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_IntPtr
                    : IsSame(type, wide))
                && SignSymbols.Small(divisor) is 2 or -2
                && Usages(arithmetic) is [var reduced] && ExplicitParent(reduced) is { Syntax: ExpressionSyntax { ContainsDirectives: false } tested } test
                && Test(test, reduced, value: 1) is { } odd && Test(test, reduced, value: 0) is { } even && even != odd
                && Test(test, reduced, value: -1) is { } negative && negative != odd
                && !Signed(test, arithmetic) && !IsCapturedAsSyntax(test, host)
                && !signs.Nonnegative(host.Flow(arithmetic, analysis.GetControlFlowGraph(), analysis.CancellationToken), dividend))
                analysis.ReportDiagnostic(Descriptors.IntegralParity.With(
                    tested.GetLocation(), model,
                    [odd ? Edits.Replace(tested, $"{reduced.Syntax} != 0") : Edits.Replace(tested, $"{reduced.Syntax} == 0")],
                    analysis.CancellationToken, tested, dividend.Syntax, FormattableString.Invariant($"{reduced.Syntax} {(odd ? "!=" : "==")} 0")));
        })];
    }

    private static bool Signed(IOperation test, IOperation arithmetic)
        => Iterate(test, static held => ExplicitParent(held) is IConditionalOperation { Type: not null } or IUnaryOperation { OperatorKind: UnaryOperatorKind.Not }
                or IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr } ? ExplicitParent(held) : null)
            .Last().Descendants().OfType<IBinaryOperation>().Any(held => held != arithmetic && OperationShape.Equivalent(held, arithmetic));

    private static bool? Test(IOperation test, IOperation reduced, int value)
        => test switch {
            IIsPatternOperation matched => Numeric.Pattern(matched.Pattern, value, static operand => SignSymbols.Small(operand)),
            IBinaryOperation { IsLifted: false } comparison when comparison.OperatorMethod is null || IsSame(comparison.LeftOperand.Type, reduced.Type)
                => comparison.LeftOperand.Syntax.Span.Contains(reduced.Syntax.Span)
                    ? Numeric.Compare(comparison.OperatorKind, value, SignSymbols.Small(comparison.RightOperand))
                    : Numeric.Compare(comparison.OperatorKind, SignSymbols.Small(comparison.LeftOperand), value),
            _ => null,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WidenedProductRule() : CompilationStartAnalyzer(Descriptors.WidenedProduct) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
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
                _ when IsOneOf(type, runtime.Wide) => 127,
                _ => 0,
            };
        bool Scale(IOperation operand) => operand is ISizeOfOperation || (operand is IInvocationOperation call && IsOneOf(call.TargetMethod, sizes));
        bool Product(IOperation input, IOperation factor, int held)
            => !Scale(input) && !Scale(factor) && factor.ConstantValue switch {
                { HasValue: false } => Bits(input.Type) + Bits(factor.Type) > held,
                { Value: IConvertible stated and not char } when new BigInteger(stated.ToDecimal(CultureInfo.InvariantCulture)) is var scale
                    => ((BigInteger.One << Bits(input.Type)) - (Numeric.Unsigned(input.Type) ? 1 : 0)) * BigInteger.Abs(scale)
                        > (BigInteger.One << held) - (Numeric.Unsigned(input.Type) == (scale.Sign < 0) ? 0 : 1),
                _ => false,
            };
        bool Overflows(IBinaryOperation formed)
            => (SkipConversions(formed.LeftOperand), SkipConversions(formed.RightOperand), Bits(formed.Type)) is var (left, right, held)
            && (formed.OperatorKind, Bits(left.Type)) switch {
                (BinaryOperatorKind.Multiply, _) => left.ConstantValue.HasValue ? Product(right, left, held) : Product(left, right, held),
                (BinaryOperatorKind.LeftShift, var bits)
                    => right.ConstantValue is { HasValue: true, Value: int amount } ? bits + (amount & (held <= 32 ? 31 : 63)) > held : bits > 0,
                _ => false,
            };
        return [new AnalyzerAction.Operation([OperationKind.Conversion], (found, analysis) => {
            if (found is IConversionOperation {
                    Type: { } target, SemanticModel: { } model,
                    Operand: IBinaryOperation { OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type: { } narrow } formed,
                } widened
                && Bits(narrow) is > 0 and var held
                && (target.SpecialType is SpecialType.System_Double or SpecialType.System_Decimal
                    ? formed is { OperatorKind: BinaryOperatorKind.Multiply, LeftOperand.ConstantValue.HasValue: false, RightOperand.ConstantValue.HasValue: false }
                    : Bits(target) > held + 1)
                && Overflows(formed) && !IsCapturedAsSyntax(widened, host))
                analysis.ReportDiagnostic(widened.Syntax
                    is CastExpressionSyntax { Type: var written, Expression: ParenthesizedExpressionSyntax { Expression: BinaryExpressionSyntax product } }
                    && product == formed.Syntax
                        ? Descriptors.WidenedProduct.With(
                            formed.Syntax.GetLocation(), model,
                            [Edits.Replace(widened.Syntax, $"({written}){product.Left} {product.OperatorToken} {product.Right}")],
                            analysis.CancellationToken, formed.Syntax, narrow.ToDisplayString(s_displayFormat), target.ToDisplayString(s_displayFormat))
                        : Diagnostic.Create(
                            Descriptors.WidenedProduct, formed.Syntax.GetLocation(), formed.Syntax, narrow.ToDisplayString(s_displayFormat), target.ToDisplayString(s_displayFormat)));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnorderedComparisonRule() : CompilationStartAnalyzer(Descriptors.UnorderedComparison) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? contract = host.Type("T:System.Numerics.IFloatingPointIeee754`1");
        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        ImmutableArray<ISymbol> readers = host.Members(
            "O:System.Double.Parse", "O:System.Double.TryParse", "O:System.Single.Parse", "O:System.Single.TryParse", "O:System.Half.Parse", "O:System.Half.TryParse",
            "M:System.Convert.ToDouble(System.String)", "M:System.Convert.ToDouble(System.String,System.IFormatProvider)",
            "M:System.Convert.ToSingle(System.String)", "M:System.Convert.ToSingle(System.String,System.IFormatProvider)",
            "O:System.Xml.XmlConvert.ToDouble", "O:System.Xml.XmlConvert.ToSingle",
            "O:System.BitConverter.ToDouble", "O:System.BitConverter.ToSingle", "O:System.BitConverter.ToHalf",
            "O:System.BitConverter.Int64BitsToDouble", "O:System.BitConverter.UInt64BitsToDouble", "O:System.BitConverter.Int32BitsToSingle",
            "O:System.BitConverter.UInt32BitsToSingle", "O:System.BitConverter.Int16BitsToHalf", "O:System.BitConverter.UInt16BitsToHalf",
            "O:System.IO.BinaryReader.ReadDouble", "O:System.IO.BinaryReader.ReadSingle", "O:System.IO.BinaryReader.ReadHalf",
            "O:System.Buffers.Binary.BinaryPrimitives.ReadDoubleBigEndian", "O:System.Buffers.Binary.BinaryPrimitives.ReadDoubleLittleEndian",
            "O:System.Buffers.Binary.BinaryPrimitives.ReadSingleBigEndian", "O:System.Buffers.Binary.BinaryPrimitives.ReadSingleLittleEndian",
            "O:System.Buffers.Binary.BinaryPrimitives.ReadHalfBigEndian", "O:System.Buffers.Binary.BinaryPrimitives.ReadHalfLittleEndian",
            "P:System.Half.NaN");

        bool Floating(ISymbol? variable) => MemberType(variable) is { } type && type.AllInterfaces.Any(face => IsSame(face, contract));

        ISymbol? Source(IOperation origin)
            => (origin is IArgumentOperation { Parameter.RefKind: RefKind.Out, Parent: IInvocationOperation call } ? call.TargetMethod : TargetSymbol(origin)) is { } member
                && (Undefined(origin) || IsOneOf(member, readers)) ? member : null;

        IEnumerable<(ISymbol Variable, IOperation Test, IOperation? Passing, IOperation? Refusing)> Refusals(IOperation choice)
            => choice switch {
                IConditionalOperation { Condition: var condition, WhenTrue: var yes, WhenFalse: var no }
                    => from variable in Bounded(condition).Where(Floating).Distinct(SymbolEqualityComparer.Default).OfType<ISymbol>()
                       let held = Numeric.Condition(condition, variable, double.NaN)
                       where held is not null
                       select (variable, condition, held is true ? yes : no, held is true ? no : yes),
                ISwitchExpressionOperation { Value: var value, Arms: var arms } when Variable(SkipConversions(value)) is { } variable && Floating(variable)
                    && arms.FirstOrDefault(static arm => arm.Guard is null && Unordered(arm.Pattern) is true) is { } passing
                    => from arm in arms.TakeWhile(arm => arm != passing)
                       where arm.Pattern.DescendantsAndSelf().Any(Numeric.Relational)
                       select (variable, (IOperation)arm.Pattern, (IOperation?)passing.Value, (IOperation?)arm.Value),
                _ => [],
            };

        bool Checked(IOperation choice, ISymbol variable)
            => Numeric.Screened(choice, variable, exception) || References(choice, variable).Any(read => ExplicitParent(read) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    => IsSame(Variable(SkipConversions(left)), Variable(SkipConversions(right))),
                IIsPatternOperation { Pattern: var pattern } => Stated(pattern),
                ISwitchExpressionOperation { Arms: var arms } => arms.Any(static arm => Stated(arm.Pattern)),
                _ => false,
            });

        return contract is null ? [] : [new AnalyzerAction.Operation([OperationKind.Conditional, OperationKind.SwitchExpression], (choice, analysis) => {
            foreach (Diagnostic finding in
                from row in Refusals(choice)
                from refusing in row.Refusing is { } branch ? [branch] : Enumerable.Empty<IOperation>()
                let last = Last(refusing)
                let leaves = last is IThrowOperation or IReturnOperation or IBranchOperation
                where !Checked(choice, row.Variable) && !IsCapturedAsSyntax(choice, host)
                let flow = host.Flow(choice, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                from source in (
                    from read in References(choice, row.Variable)
                    where ContainingBody(read) == ContainingBody(choice) && read.Syntax.SpanStart >= row.Test.Syntax.Span.End && !IsWrite(read)
                        && !refusing.Syntax.Span.Contains(read.Syntax.Span) && (leaves || row.Passing?.Syntax.Span.Contains(read.Syntax.Span) is true)
                        && ExplicitParent(read) is var use && use is not (IIsPatternOperation or IBinaryOperation { Type.SpecialType: SpecialType.System_Boolean })
                        && (last is IThrowOperation || use is IConversionOperation { OperatorMethod: null, Type.SpecialType: >= SpecialType.System_SByte and <= SpecialType.System_Decimal })
                        && !flow.Guarded(read, (condition, outcome) => Numeric.Condition(condition, row.Variable, double.NaN) == !outcome)
                    from origin in flow.ReachingDefinitions(read, Numeric.Scaled)
                    select Source(origin)).OfType<ISymbol>().Take(1)
                select Diagnostic.Create(Descriptors.UnorderedComparison, row.Test.Syntax.GetLocation(), row.Test.Syntax, DisplayName(source), row.Variable.Name))
                analysis.ReportDiagnostic(finding);
        })];
    }

    private static IEnumerable<ISymbol?> Bounded(IOperation condition)
        => condition.DescendantsAndSelf().SelectMany(static held => held switch {
            IBinaryOperation { LeftOperand: var left, RightOperand: var right } when Numeric.Relational(held) => [Variable(SkipConversions(left)), Variable(SkipConversions(right))],
            IIsPatternOperation { Value: var value, Pattern: var pattern } when pattern.DescendantsAndSelf().Any(Numeric.Relational)
                => [Variable(SkipConversions(value))],
            _ => Enumerable.Empty<ISymbol?>(),
        });

    private static bool? Unordered(IPatternOperation pattern) => Numeric.Pattern(pattern, double.NaN, static _ => 0d);

    private static bool Undefined(IOperation value) => value.ConstantValue is { HasValue: true, Value: double.NaN or float.NaN };

    private static bool Stated(IPatternOperation pattern) => pattern.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static held => Undefined(held.Value));

    private static IOperation Last(IOperation branch) => branch is IBlockOperation { Operations: [.., var last] } ? Last(last) : SkipConversions(branch);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CheckedRangeFoldRule() : CompilationStartAnalyzer(Descriptors.CheckedRangeFold) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        SignSymbols signs = host.Table(static held => new SignSymbols(held));
        bool Proven(DataFlow flow, IOperation value)
            => (!Numeric.Unsigned(value.Type) && signs.Nonnegative(flow, value))
                || flow.Guarded(value, (condition, outcome) => (Variable(SkipConversions(value)), SkipConversions(value), condition) switch {
                    ( { } variable, _, _) => Numeric.Condition(condition, variable, -1d) == !outcome && Numeric.Condition(condition, variable, long.MinValue) == !outcome,
                    (_, IBinaryOperation { OperatorKind: BinaryOperatorKind.Subtract } shifted, IBinaryOperation compared) when Numeric.Relational(compared)
                        => (IsSameValue(shifted.LeftOperand, compared.LeftOperand) && IsSameValue(shifted.RightOperand, compared.RightOperand))
                            || (IsSameValue(shifted.LeftOperand, compared.RightOperand) && IsSameValue(shifted.RightOperand, compared.LeftOperand)),
                    (_, IBinaryOperation { OperatorKind: BinaryOperatorKind.Subtract, LeftOperand: var minuend, RightOperand: var offset }, IIsPatternOperation)
                        when Variable(SkipConversions(minuend)) is { } variable && Numeric.Constant(offset) is { } limit
                        => Numeric.Condition(condition, variable, limit - 1d) == !outcome,
                    _ => false,
                });

        return [new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
            if (found is IBinaryOperation { OperatorMethod: null, IsLifted: false, LeftOperand: var left, RightOperand: var right } && Numeric.Relational(found) && !IsCapturedAsSyntax(found, host)
                && new[] { Folded(left, right), Folded(right, left) }.OfType<IOperation>().ToImmutableArray() is { IsEmpty: false } folds
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && folds.FirstOrDefault(value => !Proven(flow, value)) is { } unproven)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.CheckedRangeFold, found.Syntax.GetLocation(), found.Syntax, unproven.Syntax));
        })];
    }

    private static IOperation? Folded(IOperation operand, IOperation limit)
        => SkipConversions(operand) switch {
            IConversionOperation { IsChecked: true } folded when limit.ConstantValue.HasValue || Reinterpreted(SkipConversions(limit)) is not null => Reinterpreted(folded),
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Subtract, OperatorMethod: null, IsChecked: true, IsLifted: false, RightOperand.ConstantValue.HasValue: true,
                Type.SpecialType: SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr,
            } shifted when limit.ConstantValue.HasValue => shifted,
            _ => null,
        };

    private static IOperation? Reinterpreted(IOperation operation)
        => operation is IConversionOperation {
            IsImplicit: false, OperatorMethod: null, ConstantValue.HasValue: false, Operand: { Type.SpecialType: var from } value, Type.SpecialType: var to,
        } && (from, to) is
            (SpecialType.System_SByte or SpecialType.System_Int16 or SpecialType.System_Int32, SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr)
            or (SpecialType.System_Int64 or SpecialType.System_IntPtr, SpecialType.System_UInt64 or SpecialType.System_UIntPtr)
            ? value : null;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LateRangeTestRule() : CompilationStartAnalyzer(Descriptors.LateRangeTest) {
    private static readonly ImmutableArray<string> s_numbers = ["System.Math", "System.MathF", "System.Double", "System.Single", "System.Decimal"];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        ImmutableArray<ISymbol> roundings = [
            .. from owner in s_numbers
               from member in host.Members($"O:{owner}.Round", $"O:{owner}.Floor", $"O:{owner}.Ceiling", $"O:{owner}.Truncate")
               select member,
        ];
        IOperation? Rounded(IOperation held) => held is IInvocationOperation call && IsOneOf(call.TargetMethod, roundings) ? Receiver(call) : Numeric.Scaled(held);

        return [new AnalyzerAction.Operation([OperationKind.Conversion], (found, analysis) => {
            if (found is IConversionOperation {
                    IsImplicit: false, ConstantValue.HasValue: false, Operand: { Type.SpecialType: var from } source,
                    Type.SpecialType: >= SpecialType.System_SByte and <= SpecialType.System_UInt64,
                } converted
                && (converted.OperatorMethod is null ? converted.IsChecked && from is SpecialType.System_Double or SpecialType.System_Single : from is SpecialType.System_Decimal)
                && Usages(converted) is { IsEmpty: false } reads && !reads.Any(IsWrite)
                && reads.Select(Ranged).FirstOrDefault(static test => test is not null) is { } ranged
                && !IsCapturedAsSyntax(converted, host) && FirstAncestor<ITryOperation>(converted, static attempt => !attempt.Catches.IsEmpty) is null
                && host.Flow(converted, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(source, Rounded).OfType<IParameterReferenceOperation>().FirstOrDefault() is { Parameter: var given }
                && source.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().Append(given).ToImmutableArray() is var variables
                && !variables.Any(variable => Numeric.Screened(converted, variable, exception))
                && !flow.Guarded(converted, (condition, _) => condition.DescendantsAndSelf().Any(held => IsOneOf(Variable(held), variables))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.LateRangeTest, converted.Syntax.GetLocation(), converted.Syntax, ranged.Syntax, given.Name));
        })];
    }

    private static IOperation? Ranged(IOperation read)
        => ExplicitParent(read) switch {
            IIsPatternOperation { Pattern: var pattern } test when pattern.DescendantsAndSelf().Where(Numeric.Relational).Skip(1).Any() => test,
            IBinaryOperation compared when Numeric.Relational(compared)
                && Iterate<IOperation>(compared, static held => ExplicitParent(held) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not }
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr } ? ExplicitParent(held) : null).Last() is var whole
                && whole.DescendantsAndSelf().OfType<IBinaryOperation>().Any(other => other != compared && Numeric.Relational(other)
                    && (OperationShape.Equivalent(SkipConversions(other.LeftOperand), read) || OperationShape.Equivalent(SkipConversions(other.RightOperand), read))) => whole,
            _ => null,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EnumRangeRule() : CompilationStartAnalyzer(Descriptors.EnumRange) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<(ISymbol Method, decimal Least, decimal Greatest)> conversions = [
            .. from row in new (string Name, decimal Least, decimal Greatest)[] {
                   (nameof(Convert.ToSByte), sbyte.MinValue, sbyte.MaxValue), (nameof(Convert.ToByte), byte.MinValue, byte.MaxValue),
                   (nameof(Convert.ToInt16), short.MinValue, short.MaxValue), (nameof(Convert.ToUInt16), ushort.MinValue, ushort.MaxValue),
                   (nameof(Convert.ToInt32), int.MinValue, int.MaxValue), (nameof(Convert.ToUInt32), uint.MinValue, uint.MaxValue),
                   (nameof(Convert.ToInt64), long.MinValue, long.MaxValue), (nameof(Convert.ToUInt64), ulong.MinValue, ulong.MaxValue),
               }
               from method in host.Members($"M:System.Convert.{row.Name}(System.Object)", $"M:System.Convert.{row.Name}(System.Object,System.IFormatProvider)")
               select (method, row.Least, row.Greatest),
        ];
        ImmutableArray<ISymbol> widths = host.Members(
            "O:System.Enum.GetUnderlyingType", "M:System.Enum.GetTypeCode", "M:System.Type.GetEnumUnderlyingType", "O:System.Type.GetTypeCode", "O:System.Convert.GetTypeCode",
            "O:System.Runtime.CompilerServices.Unsafe.SizeOf");

        return [new AnalyzerAction.MemberReference([.. conversions.Select(static row => row.Method)], (found, analysis) => {
            if (found is IInvocationOperation { TargetMethod: var method } call
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var boxed }
                && SkipConversions(boxed).Type is { } type
                && conversions.First(held => IsSame(held.Method, method)) is var row
                && (type switch {
                    INamedTypeSymbol { EnumUnderlyingType: not null } declared => declared.GetMembers().OfType<IFieldSymbol>()
                        .FirstOrDefault(member => member.ConstantValue is IConvertible stated
                            && stated.ToDecimal(CultureInfo.InvariantCulture) is var value && (value < row.Least || value > row.Greatest))?.Name,
                    { SpecialType: SpecialType.System_Enum } or ITypeParameterSymbol when Open(type) && IsExternallyVisible(analysis.ContainingSymbol)
                        && !Root(call).Descendants().OfType<IInvocationOperation>().Any(read => IsOneOf(read.TargetMethod, widths)) => row.Least < 0m ? "ulong.MaxValue" : "-1",
                    _ => null,
                }) is { } outside
                && !IsCapturedAsSyntax(call, host) && FirstAncestor<ITryOperation>(call, static attempt => !attempt.Catches.IsEmpty) is null)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.EnumRange, call.Syntax.GetLocation(), call.Syntax, type.ToDisplayString(s_displayFormat), outside));
        })];
    }

    private static bool Open(ITypeSymbol type)
        => type is { SpecialType: SpecialType.System_Enum }
        || (type is ITypeParameterSymbol { ConstraintTypes: var bounds } && bounds.Any(static bound => bound.SpecialType is SpecialType.System_Enum));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EpsilonDivisorRule() : CompilationStartAnalyzer(Descriptors.EpsilonDivisor) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> floors = host.Members(
            "O:System.Math.Max", "O:System.MathF.Max", "O:System.Double.Max", "O:System.Single.Max", "O:System.Double.MaxNumber", "O:System.Single.MaxNumber");
        ImmutableArray<ISymbol> clamps = host.Members("O:System.Math.Clamp", "O:System.Double.Clamp", "O:System.Single.Clamp");

        double? Least(DataFlow flow, IOperation divisor)
            => flow.ReachingDefinitions(divisor) is [var origin] ? origin switch {
                IInvocationOperation { TargetMethod: var method, Arguments: var given } when IsOneOf(method, floors)
                    => given.Select(static argument => Numeric.Constant(argument.Value)).FirstOrDefault(static limit => limit > 0d),
                IInvocationOperation { TargetMethod: var method, Arguments: var given } when IsOneOf(method, clamps)
                    => given.Where(static argument => argument.Parameter?.Ordinal is 1).Select(static argument => Numeric.Constant(argument.Value)).FirstOrDefault(static limit => limit > 0d),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, LeftOperand: var left, RightOperand: var right } => Numeric.Constant(left) ?? Numeric.Constant(right),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply, LeftOperand: var left, RightOperand: var right }
                    => Numeric.Constant(left) is { } factor ? Math.Abs(factor) * Least(flow, right) : Numeric.Constant(right) is { } scale ? Math.Abs(scale) * Least(flow, left) : null,
                _ => null,
            } : null;

        return [new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
            if (found is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Divide, OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type.SpecialType: var type,
                    LeftOperand: var dividend, RightOperand: var divisor,
                }
                && type switch { SpecialType.System_Double => double.MaxValue, SpecialType.System_Single => float.MaxValue, _ => 0d } is > 0d and var greatest
                && Numeric.Constant(dividend) is { } numerator and not 0d && !IsCapturedAsSyntax(found, host)
                && Least(host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken), divisor) is > 0d and var least
                && Math.Abs(numerator) / least > greatest)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.EpsilonDivisor, divisor.Syntax.GetLocation(), divisor.Syntax, dividend.Syntax));
        })];
    }
}
