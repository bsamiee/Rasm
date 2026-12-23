using System.Collections.Immutable;
using System.Xml;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Numerics;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
                    && arms.FirstOrDefault(static arm => arm.Guard is null && Numeric.Pattern(arm.Pattern, double.NaN, Numeric.Constant) is true) is { } matching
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
public sealed class EpsilonDivisorRule() : CompilationStartAnalyzer(Descriptors.EpsilonDivisor) {
    private const double HalfEpsilon = 5.9604644775390625e-8d;

    private const double HalfMaxValue = 65504d;

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? half = host.Table(static start => new NumericTypes(start)).Half;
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
