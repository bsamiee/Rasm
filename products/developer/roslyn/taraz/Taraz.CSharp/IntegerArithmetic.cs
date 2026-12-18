using System.Collections;
using System.Collections.Immutable;
using System.Globalization;
using System.Numerics;
using System.Xml;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class NonnegativeValues(CompilationStart host) {
    private readonly TestSymbols _tests = host.Table(static start => new TestSymbols(start));
    private readonly RuntimeSymbols _runtime = host.Table(static start => new RuntimeSymbols(start));
    private readonly INamedTypeSymbol? _enumerable = host.Type(typeof(Enumerable));
    private readonly INamedTypeSymbol? _prelude = host.Table(static start => new LanguageExtSymbols(start)).Prelude;
    private readonly ImmutableArray<ISymbol> _maximums = host.Members(
        $"O:{typeof(Math).FullName}.{nameof(Math.Max)}", "O:System.Int32.Max", "O:System.Int64.Max", "O:System.IntPtr.Max", "O:System.Int128.Max");
    private readonly ImmutableArray<ISymbol> _clamps = host.Members(
        "O:System.Math.Clamp", "O:System.Int32.Clamp", "O:System.Int64.Clamp", "O:System.IntPtr.Clamp", "O:System.Int128.Clamp");
    private readonly ImmutableArray<ISymbol> _counts = host.Members(
        $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Count)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.LongCount)}",
        $"P:{typeof(Array).FullName}.{nameof(Array.Rank)}", $"O:{typeof(Array).FullName}.{nameof(Array.GetLength)}", $"O:{typeof(Array).FullName}.{nameof(Array.GetLongLength)}",
        $"O:{typeof(Math).FullName}.{nameof(Math.Abs)}", "M:System.Numerics.INumberBase`1.Abs(`0)", "O:System.Int32.Abs", "O:System.Int64.Abs", "O:System.IntPtr.Abs", "O:System.Int128.Abs",
        "O:System.Numerics.BitOperations.PopCount", "O:System.Numerics.BitOperations.LeadingZeroCount", "O:System.Numerics.BitOperations.TrailingZeroCount",
        "O:System.Numerics.BitOperations.Log2");

    internal bool IsNonnegative(DataFlow flow, IOperation value, ImmutableHashSet<IOperation>? seen = null)
        => SkipConversions(value) switch {
            var operand when seen?.Contains(operand) is true => false,
            { Type: var type } when Numeric.IsUnsigned(type) || IsSame(type, _runtime.UInt128) => true,
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Multiply or BinaryOperatorKind.Divide or BinaryOperatorKind.Or or BinaryOperatorKind.ExclusiveOr,
                OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
            } => IsNonnegative(flow, left, seen) && IsNonnegative(flow, right, seen),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.And, OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
                => IsNonnegative(flow, left, seen) || IsNonnegative(flow, right, seen),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Remainder or BinaryOperatorKind.RightShift, OperatorMethod: null, LeftOperand: var left }
                => IsNonnegative(flow, left, seen),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.UnsignedRightShift, OperatorMethod: null, LeftOperand: var left, RightOperand: var right, Type: var type }
                => IsNonnegative(flow, left, seen)
                    || (right.ConstantValue is { HasValue: true, Value: int shift } && (shift & (type?.SpecialType is SpecialType.System_Int32 ? 31 : 63)) > 0),
            IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: { } whenFalse } => IsNonnegative(flow, whenTrue, seen) && IsNonnegative(flow, whenFalse, seen),
            ISwitchExpressionOperation { Arms: var arms } => arms.All(arm => IsNonnegative(flow, arm.Value, seen)),
            IInvocationOperation { TargetMethod: var method, Arguments: var arguments } when IsOneOf(method, _maximums) => arguments.Any(argument => IsNonnegative(flow, argument.Value, seen)),
            IInvocationOperation { TargetMethod: var method } call when IsOneOf(method, _clamps) && Argument(call, ordinal: 1) is { } min => IsNonnegative(flow, min, seen),
            var operand => (Variable(operand) is { } variable
                    && flow.Guarded(
                        operand,
                        (condition, outcome) => Numeric.Condition(condition, variable, -1d) == !outcome && Numeric.Condition(condition, variable, long.MinValue) == !outcome,
                        step => step is IInvocationOperation { TargetMethod: var guard } call
                            && (IsOneOf(guard, _tests.NegativeGuards) || IsOneOf(guard, _tests.PositiveGuards))
                            && Argument(call, 0) is { } tested && IsSame(Variable(SkipConversions(tested)), variable)))
                || (flow.ReachingDefinitions(operand, static definition => definition switch {
                    IIncrementOrDecrementOperation { Kind: OperationKind.Increment, OperatorMethod: null, Target: var target } => target,
                    ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Target: var target, Value: var addend }
                        when Numeric.Constant(addend) >= 0d => target,
                    _ => null,
                }) is { IsEmpty: false } origins && origins.All(origin
                    => Numeric.Constant(origin) >= 0d || IsElementIndex(origin) || IsLength(TargetSymbol(origin))
                    || Numeric.IsUnsigned(origin.Type) || IsSame(origin.Type, _runtime.UInt128)
                    || (TargetSymbol(origin) is { } measure && OverriddenOrImplementedMembers(measure).Any(member => IsOneOf(member, _counts)))
                    || (origin != operand && IsNonnegative(flow, origin, (seen ?? []).Add(operand))))),
        };

    private bool IsElementIndex(IOperation origin)
        => origin is IParameterReferenceOperation { Parameter: { Ordinal: var ordinal, ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } function } }
        && FirstAncestor<IArgumentOperation>(origin, argument => IsSame(Lambda(argument.Value)?.Symbol, function)) is {
            Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [_, _] parameters }, Parent: IInvocationOperation { TargetMethod: var method },
        }
        && parameters[ordinal].Type.SpecialType is SpecialType.System_Int32 && parameters[1 - ordinal].Type is ITypeParameterSymbol
        && (IsSame(method.ContainingType, _enumerable) || InAssemblyOf(method, _prelude));

    private static bool IsLength(ISymbol? member)
        => member is IPropertySymbol { Name: nameof(Array.Length) or nameof(Array.LongLength) or nameof(ICollection.Count), ContainingType: { } owner }
        && (!IsInSource(member) || owner.AllInterfaces.Any(static type => type.SpecialType is SpecialType.System_Collections_IEnumerable)
            || owner.GetMembers().Any(static item => item is IPropertySymbol { IsIndexer: true, Parameters: [{ Type.SpecialType: SpecialType.System_Int32 }] }));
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

    internal static bool? Condition(IOperation condition, ISymbol variable, double value) {
        double? Bound(IOperation operand) => Constant(operand) ?? (double.IsNaN(value) ? 0d : null);
        return SkipConversions(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => !Condition(operand, variable, value),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.And or BinaryOperatorKind.Or) and var kind,
                Type.SpecialType: SpecialType.System_Boolean, LeftOperand: var left, RightOperand: var right,
            } => kind is BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And
                ? Condition(left, variable, value) & Condition(right, variable, value)
                : Condition(left, variable, value) | Condition(right, variable, value),
            IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsSame(Variable(SkipConversions(left)), variable)
                => Compare(kind, value, Bound(right)),
            IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsSame(Variable(SkipConversions(right)), variable)
                => Compare(kind, Bound(left), value),
            IIsPatternOperation { Value: var operand, Pattern: var pattern } when IsSame(Variable(SkipConversions(operand)), variable)
                => Pattern(pattern, value, Bound),
            _ => null,
        };
    }

    internal static double? Constant(IOperation value)
        => SkipConversions(value) switch {
            { ConstantValue: { HasValue: true, Value: IConvertible number and not (string or char or bool) } } => number.ToDouble(CultureInfo.InvariantCulture),
            IConversionOperation { IsImplicit: true, Operand: var operand } => Constant(operand),
            _ => null,
        };

    internal static bool IsNaN(IOperation value) => value.ConstantValue is { HasValue: true, Value: double.NaN or float.NaN };

    internal static bool IsRelational(IOperation operation)
        => operation is IRelationalPatternOperation or IBinaryOperation {
            OperatorKind: BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual,
        };

    internal static bool IsUnsigned(ITypeSymbol? type)
        => type?.SpecialType is SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_Char
            or SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr;

    internal static bool IsValidated(IOperation site, ISymbol variable, INamedTypeSymbol? exception)
        => References(site, variable).Any(read => ExplicitParent(read) switch {
            IArgumentOperation { Parameter.RefKind: not RefKind.Out, Parent: IInvocationOperation { TargetMethod: var method } call }
                => method.ReturnType.SpecialType is SpecialType.System_Boolean || (method.ReturnsVoid
                    && (call.Syntax.SpanStart < site.Syntax.SpanStart || (exception is not null && InheritsFrom(method.ContainingType, exception)))),
            IInvocationOperation { TargetMethod.ReturnType.SpecialType: SpecialType.System_Boolean } => true,
            _ => false,
        });

    internal static IOperation? ScaledOperand(IOperation operation)
        => operation switch {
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
        INamedTypeSymbol? wide = host.Table(static start => new RuntimeSymbols(start)).Int128;
        NonnegativeValues values = host.Table(static start => new NonnegativeValues(start));
        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis)
                => operation is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Remainder, IsLifted: false, ConstantValue.HasValue: false, SemanticModel: { } model, Type: { } type,
                    LeftOperand: var dividend, RightOperand: var divisor,
                } remainder
                    && (remainder.OperatorMethod is null
                        ? type.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_IntPtr
                        : IsSame(type, wide))
                    && Numeric.Constant(divisor) is 2d or -2d
                    && Usages(remainder) is [var usage] && ExplicitParent(usage) is { Syntax: ExpressionSyntax { ContainsDirectives: false } syntax } test
                    && Evaluate(test, usage, 1d) is { } odd && Evaluate(test, usage, 0d) is { } even && even != odd
                    && Evaluate(test, usage, -1d) is { } negative && negative != odd
                    && !IsTestedAgain(test, remainder) && !IsCapturedAsSyntax(test, host)
                    && !values.IsNonnegative(host.Flow(remainder, analysis.GetControlFlowGraph(), analysis.CancellationToken), dividend)
                        ? [
                            Descriptors.IntegralParity.With(
                                syntax.GetLocation(), model,
                                [odd ? Edits.Replace(syntax, $"{usage.Syntax} != 0") : Edits.Replace(syntax, $"{usage.Syntax} == 0")],
                                analysis.CancellationToken, syntax, dividend.Syntax, FormattableString.Invariant($"{usage.Syntax} {(odd ? "!=" : "==")} 0")),
                        ]
                        : []),
        ];
    }

    private static bool IsTestedAgain(IOperation test, IOperation remainder)
        => Iterate(test, static operation => ExplicitParent(operation) is IConditionalOperation { Type: not null } or IUnaryOperation { OperatorKind: UnaryOperatorKind.Not }
                or IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr } ? ExplicitParent(operation) : null)
            .Last().Descendants().OfType<IBinaryOperation>().Any(other => other != remainder && OperationShape.Equivalent(other, remainder));

    private static bool? Evaluate(IOperation test, IOperation remainder, double value)
        => test switch {
            IIsPatternOperation { Pattern: var pattern } => Numeric.Pattern(pattern, value, Numeric.Constant),
            IBinaryOperation { IsLifted: false, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } comparison
                when comparison.OperatorMethod is null || IsSame(left.Type, remainder.Type)
                => left.Syntax.Span.Contains(remainder.Syntax.Span)
                    ? Numeric.Compare(kind, value, Numeric.Constant(right))
                    : Numeric.Compare(kind, Numeric.Constant(left), value),
            _ => null,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WidenedProductRule() : CompilationStartAnalyzer(Descriptors.WidenedProduct) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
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
                _ when IsSame(type, runtime.Int128) => 127,
                _ when IsSame(type, runtime.UInt128) => 128,
                _ => 0,
            };
        bool IsSize(IOperation operand) => operand is ISizeOfOperation || (operand is IInvocationOperation call && IsOneOf(call.TargetMethod, sizes));
        bool IsProductPast(int bits, IOperation operand, IOperation factor)
            => !IsSize(operand) && !IsSize(factor) && factor.ConstantValue switch {
                { HasValue: false } => Bits(operand.Type) + Bits(factor.Type) > bits,
                { Value: IConvertible number and not char } when new BigInteger(number.ToDecimal(CultureInfo.InvariantCulture)) is var scale
                    => ((BigInteger.One << Bits(operand.Type)) - (Numeric.IsUnsigned(operand.Type) ? 1 : 0)) * BigInteger.Abs(scale)
                        > (BigInteger.One << bits) - (Numeric.IsUnsigned(operand.Type) == (scale.Sign < 0) ? 0 : 1),
                _ => false,
            };
        bool Overflows(IBinaryOperation result, int bits)
            => (SkipConversions(result.LeftOperand), SkipConversions(result.RightOperand)) is var (left, right) && Bits(left.Type) is var operandBits
            && result.OperatorKind switch {
                BinaryOperatorKind.Multiply => left.ConstantValue.HasValue ? IsProductPast(bits, right, left) : IsProductPast(bits, left, right),
                BinaryOperatorKind.LeftShift => right.ConstantValue is { HasValue: true, Value: int count } ? operandBits + (count & ((bits - 1) | 31)) > bits : operandBits > 0,
                _ => false,
            };
        return [
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis)
                => operation is IConversionOperation {
                    Type: { } target, SemanticModel: { } model,
                    Operand: IBinaryOperation { OperatorMethod: null, IsLifted: false, ConstantValue.HasValue: false, Type: { } narrow } result,
                }
                    && Bits(narrow) is > 0 and var bits
                    && (target.SpecialType is SpecialType.System_Double or SpecialType.System_Decimal
                        ? result is { OperatorKind: BinaryOperatorKind.Multiply, LeftOperand.ConstantValue.HasValue: false, RightOperand.ConstantValue.HasValue: false }
                        : Bits(target) > bits + 1)
                    && Overflows(result, bits) && !IsCapturedAsSyntax(operation, host)
                        ? [
                            Descriptors.WidenedProduct.With(
                                result.Syntax.GetLocation(), model,
                                operation.Syntax is CastExpressionSyntax { Type: var castType, Expression: ParenthesizedExpressionSyntax { Expression: BinaryExpressionSyntax binary } }
                                    && binary == result.Syntax
                                        ? [Edits.Replace(operation.Syntax, $"({castType}){binary.Left} {binary.OperatorToken} {binary.Right}")]
                                        : [],
                                analysis.CancellationToken, result.Syntax, narrow.ToDisplayString(s_displayFormat), target.ToDisplayString(s_displayFormat)),
                        ]
                        : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnorderedComparisonRule() : CompilationStartAnalyzer(Descriptors.UnorderedComparison) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? contract = host.Type("T:System.Numerics.IFloatingPointIeee754`1");
        if (contract is null) return [];

        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        ImmutableArray<ISymbol> sources = host.Members(
            $"O:{typeof(double).FullName}.{nameof(double.Parse)}", $"O:{typeof(double).FullName}.{nameof(double.TryParse)}",
            $"O:{typeof(float).FullName}.{nameof(float.Parse)}", $"O:{typeof(float).FullName}.{nameof(float.TryParse)}", "O:System.Half.Parse", "O:System.Half.TryParse",
            $"M:{typeof(Convert).FullName}.{nameof(Convert.ToDouble)}({typeof(string).FullName})",
            $"M:{typeof(Convert).FullName}.{nameof(Convert.ToDouble)}({typeof(string).FullName},{typeof(IFormatProvider).FullName})",
            $"M:{typeof(Convert).FullName}.{nameof(Convert.ToSingle)}({typeof(string).FullName})",
            $"M:{typeof(Convert).FullName}.{nameof(Convert.ToSingle)}({typeof(string).FullName},{typeof(IFormatProvider).FullName})",
            $"O:{typeof(XmlConvert).FullName}.{nameof(XmlConvert.ToDouble)}", $"O:{typeof(XmlConvert).FullName}.{nameof(XmlConvert.ToSingle)}",
            $"O:{typeof(BitConverter).FullName}.{nameof(BitConverter.ToDouble)}", $"O:{typeof(BitConverter).FullName}.{nameof(BitConverter.ToSingle)}",
            $"O:{typeof(BitConverter).FullName}.{nameof(BitConverter.Int64BitsToDouble)}", "O:System.BitConverter.ToHalf", "O:System.BitConverter.UInt64BitsToDouble",
            "O:System.BitConverter.Int32BitsToSingle", "O:System.BitConverter.UInt32BitsToSingle", "O:System.BitConverter.Int16BitsToHalf", "O:System.BitConverter.UInt16BitsToHalf",
            $"O:{typeof(BinaryReader).FullName}.{nameof(BinaryReader.ReadDouble)}", $"O:{typeof(BinaryReader).FullName}.{nameof(BinaryReader.ReadSingle)}",
            "O:System.IO.BinaryReader.ReadHalf",
            "O:System.Buffers.Binary.BinaryPrimitives.ReadDoubleBigEndian", "O:System.Buffers.Binary.BinaryPrimitives.ReadDoubleLittleEndian",
            "O:System.Buffers.Binary.BinaryPrimitives.ReadSingleBigEndian", "O:System.Buffers.Binary.BinaryPrimitives.ReadSingleLittleEndian",
            "O:System.Buffers.Binary.BinaryPrimitives.ReadHalfBigEndian", "O:System.Buffers.Binary.BinaryPrimitives.ReadHalfLittleEndian",
            "P:System.Half.NaN");

        bool IsFloatingPoint(ISymbol? variable) => MemberType(variable) is { } type && type.AllInterfaces.Any(implemented => IsSame(implemented, contract));

        ISymbol? NaNSource(IOperation origin)
            => (origin is IArgumentOperation { Parameter.RefKind: RefKind.Out, Parent: IInvocationOperation call } ? call.TargetMethod : TargetSymbol(origin)) is { } member
                && (Numeric.IsNaN(origin) || IsOneOf(member, sources)) ? member : null;

        IEnumerable<(ISymbol Variable, IOperation Test, IOperation? NaNBranch, IOperation? Refusal)> Comparisons(IOperation choice)
            => choice switch {
                IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: var whenFalse }
                    => from variable in ComparedVariables(condition).Where(IsFloatingPoint).Distinct(SymbolEqualityComparer.Default).OfType<ISymbol>()
                       let outcome = Numeric.Condition(condition, variable, double.NaN)
                       where outcome is not null
                       select (variable, condition, outcome is true ? whenTrue : whenFalse, outcome is true ? whenFalse : whenTrue),
                ISwitchExpressionOperation { Value: var value, Arms: var arms } when Variable(SkipConversions(value)) is { } variable && IsFloatingPoint(variable)
                    && arms.FirstOrDefault(static arm => arm.Guard is null && Numeric.Pattern(arm.Pattern, double.NaN, static _ => 0d) is true) is { } matching
                    => from arm in arms.TakeWhile(arm => arm != matching)
                       where arm.Pattern.DescendantsAndSelf().Any(Numeric.IsRelational)
                       select (variable, (IOperation)arm.Pattern, (IOperation?)matching.Value, (IOperation?)arm.Value),
                _ => [],
            };

        bool IsTested(IOperation choice, ISymbol variable)
            => Numeric.IsValidated(choice, variable, exception) || References(choice, variable).Any(read => ExplicitParent(read) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    => IsSame(Variable(SkipConversions(left)), Variable(SkipConversions(right))),
                IIsPatternOperation { Pattern: var pattern } => NamesNaN(pattern),
                ISwitchExpressionOperation { Arms: var arms } => arms.Any(static arm => NamesNaN(arm.Pattern)),
                _ => false,
            });

        return [
            new AnalyzerAction.Operation([OperationKind.Conditional, OperationKind.SwitchExpression], (choice, analysis)
                => from comparison in Comparisons(choice)
                   from refusal in new[] { comparison.Refusal }.OfType<IOperation>()
                   let last = LastOperation(refusal)
                   let exits = last is IThrowOperation or IReturnOperation or IBranchOperation
                   where !IsTested(choice, comparison.Variable) && !IsCapturedAsSyntax(choice, host)
                   let flow = host.Flow(choice, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                   from source in (
                       from read in References(choice, comparison.Variable)
                       where ContainingBody(read) == ContainingBody(choice) && read.Syntax.SpanStart >= comparison.Test.Syntax.Span.End && !IsWrite(read)
                           && !refusal.Syntax.Span.Contains(read.Syntax.Span) && (exits || comparison.NaNBranch?.Syntax.Span.Contains(read.Syntax.Span) is true)
                           && ExplicitParent(read) is var use && use is not (IIsPatternOperation or IBinaryOperation { Type.SpecialType: SpecialType.System_Boolean })
                           && (last is IThrowOperation || use is IConversionOperation { OperatorMethod: null, Type.SpecialType: >= SpecialType.System_SByte and <= SpecialType.System_Decimal })
                           && !flow.Guarded(read, (condition, outcome) => Numeric.Condition(condition, comparison.Variable, double.NaN) == !outcome)
                       from origin in flow.ReachingDefinitions(read, Numeric.ScaledOperand)
                       select NaNSource(origin)).OfType<ISymbol>().Take(1)
                   select Diagnostic.Create(
                       Descriptors.UnorderedComparison, comparison.Test.Syntax.GetLocation(), comparison.Test.Syntax, DisplayName(source), comparison.Variable.Name)),
        ];
    }

    private static IEnumerable<ISymbol?> ComparedVariables(IOperation condition)
        => condition.DescendantsAndSelf().SelectMany(static part => part switch {
            IBinaryOperation { LeftOperand: var left, RightOperand: var right } when Numeric.IsRelational(part) => [Variable(SkipConversions(left)), Variable(SkipConversions(right))],
            IIsPatternOperation { Value: var value, Pattern: var pattern } when pattern.DescendantsAndSelf().Any(Numeric.IsRelational) => [Variable(SkipConversions(value))],
            _ => Enumerable.Empty<ISymbol?>(),
        });

    private static bool NamesNaN(IPatternOperation pattern) => pattern.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static constant => Numeric.IsNaN(constant.Value));

    private static IOperation LastOperation(IOperation branch) => branch is IBlockOperation { Operations: [.., var last] } ? LastOperation(last) : SkipConversions(branch);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CheckedRangeFoldRule() : CompilationStartAnalyzer(Descriptors.CheckedRangeFold) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        NonnegativeValues values = host.Table(static start => new NonnegativeValues(start));
        bool CannotWrap(DataFlow flow, IOperation value)
            => (!Numeric.IsUnsigned(value.Type) && values.IsNonnegative(flow, value))
                || flow.Guarded(value, (condition, outcome) => (SkipConversions(value), SkipConversions(condition)) switch {
                    (IBinaryOperation { OperatorKind: BinaryOperatorKind.Subtract, LeftOperand: var minuend, RightOperand: var subtrahend }, IBinaryOperation { OperatorKind: var kind } comparison)
                        when Numeric.IsRelational(comparison) && IsSameValue(minuend, comparison.LeftOperand) && IsSameValue(subtrahend, comparison.RightOperand)
                        => (kind, outcome) is (BinaryOperatorKind.GreaterThanOrEqual or BinaryOperatorKind.GreaterThan, true)
                            or (BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual, false),
                    (IBinaryOperation { OperatorKind: BinaryOperatorKind.Subtract, LeftOperand: var minuend, RightOperand: var subtrahend }, IBinaryOperation { OperatorKind: var kind } comparison)
                        when Numeric.IsRelational(comparison) && IsSameValue(minuend, comparison.RightOperand) && IsSameValue(subtrahend, comparison.LeftOperand)
                        => (kind, outcome) is (BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.LessThan, true)
                            or (BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual, false),
                    (IBinaryOperation { OperatorKind: BinaryOperatorKind.Subtract, LeftOperand: var minuend, RightOperand: var offset }, _)
                        when Variable(SkipConversions(minuend)) is { } variable && Numeric.Constant(offset) is > 0d and var limit
                        => Numeric.Condition(condition, variable, limit - 1d) == !outcome && Numeric.Condition(condition, variable, 0d) == !outcome,
                    _ => false,
                });

        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis)
                => operation is IBinaryOperation { OperatorMethod: null, IsLifted: false, LeftOperand: var left, RightOperand: var right } && Numeric.IsRelational(operation)
                    && !IsCapturedAsSyntax(operation, host)
                    && new[] { WrappedValue(left, right), WrappedValue(right, left) }.OfType<IOperation>().ToImmutableArray() is { IsEmpty: false } wrapped
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && wrapped.FirstOrDefault(value => !CannotWrap(flow, value)) is { } unproven
                        ? [Diagnostic.Create(Descriptors.CheckedRangeFold, operation.Syntax.GetLocation(), operation.Syntax, unproven.Syntax)]
                        : []),
        ];
    }

    private static IOperation? WrappedValue(IOperation operand, IOperation limit)
        => SkipConversions(operand) switch {
            IConversionOperation { IsChecked: true } conversion => SignedSource(conversion),
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Subtract, OperatorMethod: null, IsChecked: true, IsLifted: false, RightOperand.ConstantValue.HasValue: true,
                Type.SpecialType: SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr,
            } difference when limit.ConstantValue.HasValue => difference,
            _ => null,
        };

    private static IOperation? SignedSource(IOperation operation)
        => operation is IConversionOperation {
            IsImplicit: false, OperatorMethod: null, ConstantValue.HasValue: false, Operand: { Type.SpecialType: var from } value, Type.SpecialType: var to,
        } && (from, to) is
            (SpecialType.System_SByte or SpecialType.System_Int16 or SpecialType.System_Int32, SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UIntPtr)
            or (SpecialType.System_Int64 or SpecialType.System_IntPtr, SpecialType.System_UInt64 or SpecialType.System_UIntPtr)
            ? value : null;
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LateRangeTestRule() : CompilationStartAnalyzer(Descriptors.LateRangeTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        ImmutableArray<ISymbol> roundings = [
            .. new[] { typeof(Math).FullName, "System.MathF", typeof(double).FullName, typeof(float).FullName, "System.Half", typeof(decimal).FullName }.SelectMany(owner => host.Members(
                $"O:{owner}.{nameof(Math.Round)}", $"O:{owner}.{nameof(Math.Floor)}", $"O:{owner}.{nameof(Math.Ceiling)}", $"O:{owner}.{nameof(Math.Truncate)}")),
        ];
        IOperation? RoundedOperand(IOperation definition) => definition is IInvocationOperation call && IsOneOf(call.TargetMethod, roundings) ? Receiver(call) : Numeric.ScaledOperand(definition);

        return [
            new AnalyzerAction.Operation([OperationKind.Conversion], (operation, analysis)
                => operation is IConversionOperation {
                    IsImplicit: false, ConstantValue.HasValue: false, Operand: { Type: { } sourceType } source, Type: { } targetType,
                } conversion
                    && (targetType.SpecialType is (>= SpecialType.System_SByte and <= SpecialType.System_UInt64) or SpecialType.System_IntPtr or SpecialType.System_UIntPtr
                        || IsSame(targetType, runtime.Int128) || IsSame(targetType, runtime.UInt128))
                    && (conversion.OperatorMethod is null
                        ? conversion.IsChecked && sourceType.SpecialType is SpecialType.System_Double or SpecialType.System_Single
                        : sourceType.SpecialType is SpecialType.System_Decimal || (conversion.IsChecked && IsSame(sourceType, runtime.Half)))
                    && Usages(conversion) is { IsEmpty: false } reads && !reads.Any(IsWrite)
                    && reads.Select(RangeTest).FirstOrDefault(static test => test is not null) is { } test
                    && !IsCapturedAsSyntax(conversion, host) && FirstAncestor<ITryOperation>(conversion, static attempt => !attempt.Catches.IsEmpty) is null
                    && host.Flow(conversion, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(source, RoundedOperand).OfType<IParameterReferenceOperation>().FirstOrDefault() is { Parameter: var parameter }
                    && source.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().Append(parameter).ToImmutableArray() is var variables
                    && !variables.Any(variable => Numeric.IsValidated(conversion, variable, exception))
                    && !flow.Guarded(conversion, (condition, _) => condition.DescendantsAndSelf().Any(part => IsOneOf(Variable(part), variables)))
                        ? [Diagnostic.Create(Descriptors.LateRangeTest, conversion.Syntax.GetLocation(), conversion.Syntax, test.Syntax, parameter.Name)]
                        : []),
        ];
    }

    private static IOperation? RangeTest(IOperation read)
        => ExplicitParent(read) switch {
            IIsPatternOperation { Pattern: var pattern } test when pattern.DescendantsAndSelf().Where(Numeric.IsRelational).Skip(1).Any() => test,
            IBinaryOperation comparison when Numeric.IsRelational(comparison)
                && Iterate<IOperation>(comparison, static part => ExplicitParent(part) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not }
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr } ? ExplicitParent(part) : null).Last() is var test
                && test.DescendantsAndSelf().OfType<IBinaryOperation>().Any(other => other != comparison && Numeric.IsRelational(other)
                    && (OperationShape.Equivalent(SkipConversions(other.LeftOperand), read) || OperationShape.Equivalent(SkipConversions(other.RightOperand), read))) => test,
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
               from method in host.Members(
                   $"M:{typeof(Convert).FullName}.{row.Name}({typeof(object).FullName})",
                   $"M:{typeof(Convert).FullName}.{row.Name}({typeof(object).FullName},{typeof(IFormatProvider).FullName})")
               select (method, row.Least, row.Greatest),
        ];
        ImmutableArray<ISymbol> widths = host.Members(
            $"O:{typeof(Enum).FullName}.{nameof(Enum.GetUnderlyingType)}", $"M:{typeof(Enum).FullName}.{nameof(Enum.GetTypeCode)}",
            $"M:{typeof(Type).FullName}.{nameof(Type.GetEnumUnderlyingType)}", $"O:{typeof(Type).FullName}.{nameof(Type.GetTypeCode)}",
            $"O:{typeof(Convert).FullName}.{nameof(Convert.GetTypeCode)}",
            "O:System.Runtime.CompilerServices.Unsafe.SizeOf");

        return [
            new AnalyzerAction.MemberReference([.. conversions.Select(static row => row.Method)], (operation, analysis)
                => operation is IInvocationOperation { TargetMethod: var method } call
                    && Argument(call, 0) is { } value && SkipConversions(value).Type is { } type
                    && conversions.First(row => IsSame(row.Method, method)) is var (_, least, greatest)
                    && (type switch {
                        INamedTypeSymbol { EnumUnderlyingType: not null } declared => declared.GetMembers().OfType<IFieldSymbol>()
                            .FirstOrDefault(member => member.ConstantValue is IConvertible constant
                                && constant.ToDecimal(CultureInfo.InvariantCulture) is var number && (number < least || number > greatest))?.Name,
                        { SpecialType: SpecialType.System_Enum } or ITypeParameterSymbol when IsAnyEnum(type) && IsExternallyVisible(analysis.ContainingSymbol)
                            && !Root(call).Descendants().OfType<IInvocationOperation>().Any(other => IsOneOf(other.TargetMethod, widths)) => least < 0m ? "ulong.MaxValue" : "-1",
                        _ => null,
                    }) is { } outside
                    && !IsCapturedAsSyntax(call, host) && FirstAncestor<ITryOperation>(call, static attempt => !attempt.Catches.IsEmpty) is null
                        ? [Diagnostic.Create(Descriptors.EnumRange, call.Syntax.GetLocation(), call.Syntax, type.ToDisplayString(s_displayFormat), outside)]
                        : []),
        ];
    }

    private static bool IsAnyEnum(ITypeSymbol type)
        => type is { SpecialType: SpecialType.System_Enum }
        || (type is ITypeParameterSymbol { ConstraintTypes: var constraints } && constraints.Any(static constraint => constraint.SpecialType is SpecialType.System_Enum));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EpsilonDivisorRule() : CompilationStartAnalyzer(Descriptors.EpsilonDivisor) {
    private const double HalfEpsilon = 5.9604644775390625e-8d;

    private const double HalfMaxValue = 65504d;

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? half = host.Table(static start => new RuntimeSymbols(start)).Half;
        ImmutableArray<ISymbol> halfEpsilon = half is null ? [] : host.Members("P:System.Half.Epsilon");
        ImmutableArray<ISymbol> maximums = host.Members(
            $"O:{typeof(Math).FullName}.{nameof(Math.Max)}", "O:System.MathF.Max", "O:System.Double.Max", "O:System.Single.Max", "O:System.Half.Max",
            "O:System.Double.MaxNumber", "O:System.Single.MaxNumber", "O:System.Half.MaxNumber");
        ImmutableArray<ISymbol> clamps = host.Members("O:System.Math.Clamp", "O:System.Double.Clamp", "O:System.Single.Clamp", "O:System.Half.Clamp");

        double? Constant(IOperation operand)
            => SkipConversions(operand) switch {
                IConversionOperation { OperatorMethod.ContainingType: var owner, Operand: var inner } when IsSame(owner, half) => Constant(inner),
                var value => Numeric.Constant(value) ?? (TargetSymbol(value) is { } member && IsOneOf(member, halfEpsilon) ? HalfEpsilon : null),
            };

        double? Least(DataFlow flow, IOperation divisor)
            => flow.ReachingDefinitions(divisor) switch {
                [IInvocationOperation { TargetMethod: var method, Arguments: var arguments }] when IsOneOf(method, maximums) || IsOneOf(method, clamps)
                    => arguments.Where(argument => argument.Parameter?.Ordinal is 1 || IsOneOf(method, maximums)).Select(argument => Constant(argument.Value))
                        .FirstOrDefault(static limit => limit > 0d),
                [IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, LeftOperand: var left, RightOperand: var right }]
                    => Constant(left) is > 0d and var added ? added : Constant(right) is > 0d and var other ? other : null,
                [IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply, LeftOperand: var left, RightOperand: var right }] => (Constant(left), Constant(right)) switch {
                    ( { } factor, _) => Math.Abs(factor) * Least(flow, right),
                    (_, { } scale) => Math.Abs(scale) * Least(flow, left),
                    _ => null,
                },
                _ => null,
            };

        return [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis)
                => operation is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Divide, IsLifted: false, ConstantValue.HasValue: false, Type: { } type,
                    LeftOperand: var dividend, RightOperand: var divisor,
                } division
                    && (division.OperatorMethod is null || IsSame(type, half))
                    && (type.SpecialType switch {
                        SpecialType.System_Double => double.MaxValue,
                        SpecialType.System_Single => float.MaxValue,
                        _ when IsSame(type, half) => HalfMaxValue,
                        _ => 0d,
                    }) is > 0d and var greatest
                    && Constant(dividend) is { } numerator and not 0d && !IsCapturedAsSyntax(operation, host)
                    && Least(host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken), divisor) is > 0d and var least
                    && Math.Abs(numerator) / least > greatest
                        ? [Diagnostic.Create(Descriptors.EpsilonDivisor, divisor.Syntax.GetLocation(), divisor.Syntax, dividend.Syntax)]
                        : []),
        ];
    }
}
