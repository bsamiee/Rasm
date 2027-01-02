using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.Numerics;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class NonnegativeValues(CompilationStart host, NumericTypes runtime, TestSymbols tests) {
    private readonly INamedTypeSymbol? _enumerable = host.Type(typeof(Enumerable));
    private readonly INamedTypeSymbol? _prelude = LanguageExtSymbols.For(host).Prelude;
    private readonly ImmutableArray<IMethodSymbol> _maximums = runtime.IntegerMethods(nameof(Math.Max));
    private readonly ImmutableArray<IMethodSymbol> _clamps = runtime.IntegerMethods("Clamp");

    private readonly ImmutableArray<ISymbol> _counts = [
        .. runtime.IntegerMethods(nameof(Math.Abs)), .. tests.Counts, .. tests.Lengths,
        .. GetMethods(host.Type(typeof(Array)), nameof(Array.GetLength), nameof(Array.GetLongLength)),
        .. host.Compilation.GetSpecialType(SpecialType.System_Array).GetMembers("MaxLength"),
        .. GetMethods(host.Type("T:System.Numerics.BitOperations"), "PopCount", "LeadingZeroCount", "TrailingZeroCount", "Log2"),
        .. host.Members($"P:{typeof(Array).FullName}.{nameof(Array.Rank)}", "M:System.Numerics.INumberBase`1.Abs(`0)"),
    ];

    internal static NonnegativeValues For(CompilationStart host)
        => host.Table(static start => new NonnegativeValues(start, NumericTypes.For(start), start.Table(static compilation => new TestSymbols(compilation))));

    internal BigInteger? Minimum(IOperation condition, IParameterSymbol input)
        => runtime.Integer(input.Type) is not null && LowerBound(condition) is (var operand, BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual, var minimum)
            && IntegralOperand(operand) is IParameterReferenceOperation read && IsSame(read.Parameter, input) ? minimum : null;

    internal bool IsAtLeast(DataFlow flow, IOperation value, BigInteger minimum)
        => (IntegralOperand(value) is IInvocationOperation { TargetMethod: var method, Arguments: var arguments } && IsOneOf(method, _maximums)
            && runtime.Integer(method.ReturnType) is not null && arguments.Any(argument => runtime.IntegerConstant(argument.Value) >= minimum))
        || flow.Guarded(value, (condition, outcome) => LowerBound(condition) is (var candidate, var kind, var bound) && bound >= minimum
            && (kind, outcome) is (BinaryOperatorKind.GreaterThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.Equals, true)
                or (BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.NotEquals, false)
            && SameValue(flow, value, candidate));

    internal bool IsNonnegative(DataFlow flow, IOperation value, CancellationToken token)
        => Nonnegative(flow, value, [], token);

    private (IOperation Operand, BinaryOperatorKind Comparison, BigInteger Minimum)? LowerBound(IOperation condition)
        => Bound(condition, runtime.IntegerConstant) is (var operand, var kind, var limit)
            ? (operand, kind, kind is BinaryOperatorKind.GreaterThan or BinaryOperatorKind.LessThanOrEqual ? limit + BigInteger.One : limit)
            : null;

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
        => runtime.Integer(source) is { } input && runtime.Integer(target) is { } output && output.Contains(input);

    private bool Nonnegative(DataFlow flow, IOperation value, ImmutableHashSet<IOperation> seen, CancellationToken token) {
        IOperation operand = IntegralOperand(value);
        bool Proves(IOperation next) => Nonnegative(flow, next, seen.Add(operand), token);
        return !seen.Contains(operand) && operand switch {
            ISizeOfOperation => true,
            _ when runtime.Integer(operand.Type) is { Signed: false } || runtime.IntegerConstant(operand) >= BigInteger.Zero => true,
            IConversionOperation => false,
            IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right } binary
                when binary is { OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Multiply, IsChecked: true }
                    or { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Or or BinaryOperatorKind.ExclusiveOr } => Proves(left) && Proves(right),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.And, OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
                => Proves(left) || Proves(right),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Remainder or BinaryOperatorKind.RightShift, OperatorMethod: null, LeftOperand: var left } => Proves(left),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.UnsignedRightShift, OperatorMethod: null, LeftOperand: var left, RightOperand: var right, Type: var type }
                => Proves(left) || (right.ConstantValue is { Value: int shift } && runtime.Integer(type) is { } range && range.Shift(shift) > 0),
            IConditionalOperation { WhenTrue: var whenTrue, WhenFalse: { } whenFalse } => Proves(whenTrue) && Proves(whenFalse),
            ISwitchExpressionOperation { Arms: var arms } => arms.All(arm => Proves(arm.Value)),
            IInvocationOperation { TargetMethod: var method, Arguments: var arguments } when IsOneOf(method, _maximums) => arguments.Any(argument => Proves(argument.Value)),
            IInvocationOperation { TargetMethod: var method } call when IsOneOf(method, _clamps) && Argument(call, ordinal: 1) is { } min => Proves(min),
            _ when IsOneOf(TargetSymbol(operand), _counts) || IsElementIndex(operand) => true,
            IPropertyReferenceOperation { Property: { IsVirtual: false, IsOverride: false } member } when member.DeclaringSyntaxReferences is [var declaration]
                => declaration.GetSyntax(token) is PropertyDeclarationSyntax { ExpressionBody.Expression: var expression }
                    && host.Operation(expression, token) is { } returned && IsOneOf(TargetSymbol(IntegralOperand(returned)), _counts),
            ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                => IsAtLeast(flow, operand, BigInteger.Zero)
                    || flow.Guarded(operand, static (_, _) => false, step => step is IInvocationOperation { TargetMethod: var guard } call
                        && (IsOneOf(guard, tests.NegativeGuards) || IsOneOf(guard, tests.PositiveGuards))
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

    private bool IsElementIndex(IOperation origin)
        => origin is IParameterReferenceOperation { Parameter: { Ordinal: var ordinal, ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } function } }
        && FirstAncestor<IArgumentOperation>(origin, argument => IsSame(Lambda(argument.Value)?.Symbol, function)) is {
            Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [_, _] parameters }, Parent: IInvocationOperation { TargetMethod: var method },
        }
        && parameters[ordinal].Type.SpecialType is SpecialType.System_Int32 && parameters[1 - ordinal].Type is ITypeParameterSymbol
        && (IsSame(method.ContainingType, _enumerable) || InAssemblyOf(method, _prelude));
}
