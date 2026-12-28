using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.Numerics;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class NonnegativeValues(CompilationStart host) {
    private readonly TestSymbols _tests = host.Table(static start => new TestSymbols(start));
    private readonly NumericTypes _runtime = host.Table(static start => new NumericTypes(start));
    private readonly INamedTypeSymbol? _enumerable = host.Type(typeof(Enumerable));
    private readonly INamedTypeSymbol? _prelude = host.Table(static start => new LanguageExtSymbols(start)).Prelude;
    private readonly ImmutableArray<ISymbol> _maximums = host.Members(
        $"O:{typeof(Math).FullName}.{nameof(Math.Max)}", "O:System.SByte.Max", "O:System.Byte.Max", "O:System.Int16.Max", "O:System.UInt16.Max",
        "O:System.Int32.Max", "O:System.UInt32.Max", "O:System.Int64.Max", "O:System.UInt64.Max", "O:System.IntPtr.Max", "O:System.UIntPtr.Max", "O:System.Int128.Max", "O:System.UInt128.Max");
    private readonly ImmutableArray<ISymbol> _clamps = host.Members(
        "O:System.Math.Clamp", "O:System.Int32.Clamp", "O:System.Int64.Clamp", "O:System.IntPtr.Clamp", "O:System.Int128.Clamp");
    private readonly ImmutableArray<ISymbol> _counts = host.Members(
        $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Count)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.LongCount)}",
        $"P:{typeof(Array).FullName}.{nameof(Array.Rank)}", $"O:{typeof(Array).FullName}.{nameof(Array.GetLength)}", $"O:{typeof(Array).FullName}.{nameof(Array.GetLongLength)}",
        $"P:{typeof(Array).FullName}.{nameof(Array.Length)}", $"P:{typeof(Array).FullName}.{nameof(Array.LongLength)}",
        "P:System.Collections.ICollection.Count", "P:System.Collections.Generic.ICollection`1.Count", "P:System.Collections.Generic.IReadOnlyCollection`1.Count",
        $"O:{typeof(Math).FullName}.{nameof(Math.Abs)}", "M:System.Numerics.INumberBase`1.Abs(`0)", "O:System.Int32.Abs", "O:System.Int64.Abs", "O:System.IntPtr.Abs", "O:System.Int128.Abs",
        "O:System.Numerics.BitOperations.PopCount", "O:System.Numerics.BitOperations.LeadingZeroCount", "O:System.Numerics.BitOperations.TrailingZeroCount",
        "O:System.Numerics.BitOperations.Log2");

    internal BigInteger? Minimum(IOperation condition, IParameterSymbol input)
        => _runtime.Integer(input.Type) is not null && Bound(condition) is (var operand, var comparison, var limit)
            && IntegralOperand(operand) is IParameterReferenceOperation read && IsSame(read.Parameter, input)
            ? comparison switch {
                BinaryOperatorKind.GreaterThan => limit + BigInteger.One,
                BinaryOperatorKind.GreaterThanOrEqual => limit,
                _ => null,
            }
            : null;

    internal bool IsAtLeast(DataFlow flow, IOperation value, BigInteger minimum)
        => (IntegralOperand(value) is IInvocationOperation { TargetMethod: var method, Arguments: var arguments } && IsOneOf(method, _maximums)
            && _runtime.Integer(method.ReturnType) is not null && arguments.Any(argument => _runtime.IntegerConstant(argument.Value) >= minimum))
        || flow.Guarded(value, (condition, outcome) => Bound(condition) is (var candidate, var kind, var limit)
            && SameValue(flow, value, candidate) && (kind, outcome) switch {
                (BinaryOperatorKind.GreaterThanOrEqual, true) or (BinaryOperatorKind.LessThan, false)
                    or (BinaryOperatorKind.Equals, true) or (BinaryOperatorKind.NotEquals, false) => limit >= minimum,
                (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => limit + BigInteger.One >= minimum,
                _ => false,
            });

    private (IOperation Operand, BinaryOperatorKind Comparison, BigInteger Limit)? Bound(IOperation condition)
        => SkipConversions(condition) switch {
            IBinaryOperation { IsLifted: false, OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                => _runtime.IntegerConstant(right) is { } rightLimit ? (left, kind, rightLimit)
                    : _runtime.IntegerConstant(left) is { } leftLimit ? (right, ReversedComparison(kind), leftLimit) : null,
            IRelationalPatternOperation relation when MatchedValue(relation) is { } value && _runtime.IntegerConstant(relation.Value) is { } limit
                => (value, relation.OperatorKind, limit),
            IConstantPatternOperation constant when MatchedValue(constant) is { } value && _runtime.IntegerConstant(constant.Value) is { } limit
                => (value, BinaryOperatorKind.Equals, limit),
            _ => null,
        };

    private bool SameValue(DataFlow flow, IOperation value, IOperation candidate)
        => IntegralOperand(value) is var actual && IntegralOperand(candidate) is var tested
        && actual is ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
        && IsSameValue(actual, tested)
        && flow.Definitions(actual).ToImmutableHashSet().SetEquals(flow.Definitions(tested))
        && !flow.Before(actual, step => AssignedVariables(step).Any(variable => IsSame(variable, Variable(actual)))).Nearest
            .Any(write => flow.Reaches(tested, write, step => step.Syntax == actual.Syntax || step.Syntax == tested.Syntax));

    private IOperation IntegralOperand(IOperation value)
        => Iterate(value, conversion => conversion is IConversionOperation { IsImplicit: true, OperatorMethod: null, Operand: var input } && PreservesRange(input.Type, conversion.Type)
            ? input : null).Last();

    private bool PreservesRange(ITypeSymbol? source, ITypeSymbol? target)
        => _runtime.Integer(source) is { } input && _runtime.Integer(target) is { } output
            && output.Contains(input.Minimum) && output.Contains(input.Maximum);

    internal bool IsNonnegative(DataFlow flow, IOperation value, CancellationToken token)
        => Nonnegative(flow, value, [], token);

    private bool Nonnegative(DataFlow flow, IOperation value, ImmutableHashSet<IOperation> seen, CancellationToken token) {
        IOperation operand = IntegralOperand(value);
        bool Proves(IOperation next) => Nonnegative(flow, next, seen.Add(operand), token);
        return !seen.Contains(operand) && operand switch {
            _ when _runtime.Integer(operand.Type) is { Signed: false } || _runtime.IntegerConstant(operand) >= BigInteger.Zero => true,
            IConversionOperation => false,
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Multiply, IsChecked: true, OperatorMethod: null,
                LeftOperand: var left, RightOperand: var right,
            } => Proves(left) && Proves(right),
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Or or BinaryOperatorKind.ExclusiveOr,
                OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
            } => Proves(left) && Proves(right),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.And, OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
                => Proves(left) || Proves(right),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Remainder or BinaryOperatorKind.RightShift, OperatorMethod: null, LeftOperand: var left } => Proves(left),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.UnsignedRightShift, OperatorMethod: null, LeftOperand: var left, RightOperand: var right, Type: var type }
                => Proves(left) || (right.ConstantValue is { Value: int shift } && _runtime.Integer(type) is { } range && range.Shift(shift) > 0),
            IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: { } whenFalse } => Proves(whenTrue) && Proves(whenFalse),
            ISwitchExpressionOperation { Arms: var arms } => arms.All(arm => Proves(arm.Value)),
            IInvocationOperation { TargetMethod: var method, Arguments: var arguments } when IsOneOf(method, _maximums) => arguments.Any(argument => Proves(argument.Value)),
            IInvocationOperation { TargetMethod: var method } call when IsOneOf(method, _clamps) && Argument(call, ordinal: 1) is { } min => Proves(min),
            _ when IsMeasure(TargetSymbol(operand)) || IsElementIndex(operand) => true,
            IPropertyReferenceOperation { Property: { IsVirtual: false, IsOverride: false } member } when member.DeclaringSyntaxReferences is [var declaration]
                => declaration.GetSyntax(token) is PropertyDeclarationSyntax { ExpressionBody.Expression: var expression }
                    && host.Operation(expression, token) is { } returned && IsMeasure(TargetSymbol(IntegralOperand(returned))),
            ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                => IsAtLeast(flow, operand, BigInteger.Zero)
                    || flow.Guarded(operand, static (_, _) => false, step => step is IInvocationOperation { TargetMethod: var guard } call
                        && (IsOneOf(guard, _tests.NegativeGuards) || IsOneOf(guard, _tests.PositiveGuards))
                        && Argument(call, 0) is { } tested && SameValue(flow, operand, tested))
                    || (flow.Definitions(operand) is { IsEmpty: false } writes && !flow.ReachingDefinitions(operand).Contains(operand)
                        && writes.All(write => write switch {
                            IVariableDeclaratorOperation { Initializer.Value: var initial } => Proves(initial),
                            ISimpleAssignmentOperation { IsRef: false, Value: var updated } => Proves(updated),
                            _ => false,
                        })),
            _ => false,
        };
    }

    private bool IsMeasure(ISymbol? member)
        => member is not null && IsOneOf(member, _counts);

    private bool IsElementIndex(IOperation origin)
        => origin is IParameterReferenceOperation { Parameter: { Ordinal: var ordinal, ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } function } }
        && FirstAncestor<IArgumentOperation>(origin, argument => IsSame(Lambda(argument.Value)?.Symbol, function)) is {
            Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [_, _] parameters }, Parent: IInvocationOperation { TargetMethod: var method },
        }
        && parameters[ordinal].Type.SpecialType is SpecialType.System_Int32 && parameters[1 - ordinal].Type is ITypeParameterSymbol
        && (IsSame(method.ContainingType, _enumerable) || InAssemblyOf(method, _prelude));
}
