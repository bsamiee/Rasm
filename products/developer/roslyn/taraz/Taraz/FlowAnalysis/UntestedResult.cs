using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ResultFamily(
    ImmutableArray<ISymbol> Members, ImmutableArray<object?> Values, ImmutableArray<ISymbol> Refusing, ImmutableArray<ISymbol> Guards = default,
    ImmutableArray<ISymbol> CachedProperties = default) {
    internal string ValueText
        => string.Join(" or ", Values.Select(static value => value switch {
            null => "null",
            Array => "an empty array",
            _ => Convert.ToString(value, CultureInfo.InvariantCulture),
        }));
}

internal sealed class TestSymbols(CompilationStart host) {
    internal INamedTypeSymbol? AllowNull { get; } = host.Type(typeof(AllowNullAttribute));

    internal INamedTypeSymbol? NotNull { get; } = host.Type(typeof(NotNullAttribute));

    internal INamedTypeSymbol? NotNullWhen { get; } = host.Type(typeof(NotNullWhenAttribute));

    internal INamedTypeSymbol? DoesNotReturnIf { get; } = host.Type(typeof(DoesNotReturnIfAttribute));

    internal ImmutableArray<ISymbol> Lengths { get; } = host.Members(
        "P:System.Array.Length", "P:System.Array.LongLength", "P:System.Collections.ICollection.Count",
        "P:System.Collections.Generic.ICollection`1.Count", "P:System.Collections.Generic.IReadOnlyCollection`1.Count");

    internal ImmutableArray<ISymbol> Counts { get; } = host.Members("O:System.Linq.Enumerable.Count", "O:System.Linq.Enumerable.LongCount");

    internal ImmutableArray<ISymbol> Existence { get; } = host.Members("O:System.Linq.Enumerable.Any");

    internal ImmutableArray<ISymbol> Presence { get; } = host.Members("P:System.Nullable`1.HasValue");

    internal ImmutableArray<ISymbol> Equalities { get; } = host.Members(
        "M:System.Object.ReferenceEquals(System.Object,System.Object)", "M:System.Object.Equals(System.Object,System.Object)");

    internal ImmutableArray<ISymbol> Defaults { get; } = host.Members(
        "F:System.Guid.Empty", "F:System.IntPtr.Zero", "F:System.UIntPtr.Zero", "F:System.TimeSpan.Zero", "F:System.DateTime.MinValue", "F:System.DateTimeOffset.MinValue");

    internal ImmutableArray<ISymbol> NegativeGuards { get; } = host.Members("O:System.ArgumentOutOfRangeException.ThrowIfNegative");

    internal ImmutableArray<ISymbol> PositiveGuards { get; } = host.Members("O:System.ArgumentOutOfRangeException.ThrowIfNegativeOrZero");

    internal ImmutableArray<IMethodSymbol> Elements { get; } = GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.First), nameof(Enumerable.Last), nameof(Enumerable.Single))
        .RemoveAll(static method => method.Parameters.Length is not 1);

    internal ImmutableArray<IMethodSymbol> PositionalElements { get; } = GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.ElementAt));

    internal INamedTypeSymbol? EmptyException { get; } = host.Type(typeof(InvalidOperationException));

    internal INamedTypeSymbol? PositionException { get; } = host.Type(typeof(ArgumentOutOfRangeException));

    internal INamedTypeSymbol? ArrayIndexException { get; } = host.Type(typeof(IndexOutOfRangeException));

    internal ImmutableArray<ISymbol> Positions { get; } = host.Members(
        "O:System.String.Substring", "O:System.String.Remove", "O:System.String.Insert", "O:System.MemoryExtensions.AsSpan", "O:System.MemoryExtensions.AsMemory",
        "O:System.Span`1.Slice", "O:System.ReadOnlySpan`1.Slice", "O:System.Memory`1.Slice", "O:System.ReadOnlyMemory`1.Slice", "O:System.Linq.Enumerable.ElementAt",
        "O:System.Collections.Generic.List`1.RemoveAt", "O:System.Collections.Generic.List`1.Insert", "M:System.Index.op_Implicit(System.Int32)~System.Index");

    private ImmutableArray<ISymbol> Lists { get; } = host.Members(
        "T:System.Collections.IList", "T:System.Collections.Generic.IList`1", "T:System.Collections.Generic.IReadOnlyList`1", "T:System.String", "T:System.Span`1",
        "T:System.ReadOnlySpan`1");

    internal bool TakesPosition(ISymbol? member)
        => IsOneOf(member, Positions) || (member is IPropertySymbol { IsIndexer: true, ContainingType: { } owner } && owner.AllInterfaces.Prepend(owner).Any(type => IsOneOf(type, Lists)));
}

internal sealed class AssumedValue(DataFlow flow, TestSymbols tests, object? assumed, Func<IOperation, bool> isAssumed) {

    // --- [QUERIES]

    internal static object? Default(ITypeSymbol? type)
        => type switch {
            IPointerTypeSymbol or ITypeParameterSymbol { IsValueType: false } or { IsReferenceType: true } or { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } => null,
            { SpecialType: SpecialType.System_Boolean } => false,
            { SpecialType: SpecialType.System_Decimal } => 0m,
            ITypeSymbol { TypeKind: TypeKind.Enum }
                or { SpecialType: (>= SpecialType.System_Char and <= SpecialType.System_Double) or SpecialType.System_IntPtr or SpecialType.System_UIntPtr } => 0d,
            _ => type,
        };

    internal bool Refutes(IOperation condition, bool outcome) => Truth(condition) is { } truth && truth != outcome;

    internal bool? Truth(IOperation? condition) => Value(condition) is { HasValue: true, Value: bool truth } ? truth : null;

    internal bool Stops(IOperation operation)
        => operation is IInvocationOperation { TargetMethod: var guard, Arguments: var arguments } && arguments.Any(argument => argument.Parameter is { } parameter
            && ((parameter.RefKind is RefKind.None && FindAttribute(parameter, tests.NotNull) is not null && Value(argument.Value) is { HasValue: true, Value: null })
                || (FindAttribute(parameter, tests.DoesNotReturnIf)?.ConstructorArguments is [{ Value: bool condition }] && Truth(argument.Value) == condition)
                || (parameter.Ordinal is 0 && Value(argument.Value) is { HasValue: true, Value: double number }
                    && ((number < 0d && IsOneOf(guard, tests.NegativeGuards)) || (number <= 0d && IsOneOf(guard, tests.PositiveGuards))))));

    // --- [EVALUATION]

    private Optional<object?> Value(IOperation? operation)
        => operation switch {
            null => default,
            { ConstantValue: { HasValue: true, Value: var constant } } => new(ConstantNumber(operation) is { } number ? number : constant),
            IDefaultValueOperation { Type: var type } => new(Default(type)),
            IFlowCaptureReferenceOperation when ResolveCapture(operation) is var captured && captured != operation => Value(captured),
            IConversionOperation { OperatorMethod: null } conversion => Converted(Value(conversion.Operand), conversion),
            ICoalesceOperation { Value: var preferred, WhenNull: var fallback }
                => Value(preferred) is { HasValue: true } result ? result.Value is null ? Value(fallback) : result : default,
            IConditionalAccessOperation { Operation: var receiver, WhenNotNull: var rest }
                => Value(receiver) is { HasValue: true } receiverValue ? receiverValue.Value is null ? new(value: null) : Value(rest) : default,
            IPatternOperation pattern => ToOptional(Matches(pattern, MatchedValue(pattern))),
            _ when isAssumed(operation) => new(assumed),
            ISimpleAssignmentOperation { Value: var written } => Value(written),
            IConditionalOperation { Condition: var test, WhenTrue: var yes, WhenFalse: { } no } when Truth(test) is { } result => Value(result ? yes : no),
            IInstanceReferenceOperation when SkipConversions(operation) is var matched && matched != operation => Value(matched),
            IConditionalAccessInstanceOperation instance => Value(ConditionalReceiver(instance)),
            IFieldReferenceOperation { Field: var field } => IsOneOf(field, tests.Defaults) ? new(Default(field.Type)) : default,
            IPropertyReferenceOperation { Instance: { } owner, Property: var property }
                => Value(owner) switch {
                    { HasValue: true, Value: Array } when IsOneOf(property, tests.Lengths) => new(0d),
                    { HasValue: true, Value: null } when IsOneOf(property, tests.Presence) => new(value: false),
                    _ => default,
                },
            IIsNullOperation { Operand: var operand } => Value(operand) is { HasValue: true, Value: var value } ? new(value is null) : default,
            IIsTypeOperation { ValueOperand: var operand, IsNegated: var negated } => Value(operand) is { HasValue: true, Value: null } ? new(negated) : default,
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => ToOptional(!Truth(operand)),
            IBinaryOperation { OperatorMethod: not null } => default,
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, LeftOperand: var left, RightOperand: var right }
                => ToOptional(Truth(left) & Truth(right)),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.Or, LeftOperand: var left, RightOperand: var right }
                => ToOptional(Truth(left) | Truth(right)),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals or BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual
                    or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual) and var comparison,
                LeftOperand: var left, RightOperand: var right,
            } => ToOptional(Compare(comparison, Value(left), Value(right))),
            IIsPatternOperation { Value: var tested, Pattern: var pattern } => ToOptional(Matches(pattern, tested)),
            IInvocationOperation call => Result(call),
            _ => default,
        };

    private Optional<object?> Result(IInvocationOperation call)
        => call switch {
            { TargetMethod: var method, Arguments: [{ Value: var left }, { Value: var right }] } when IsOneOf(method, tests.Equalities)
                => ToOptional(Compare(BinaryOperatorKind.Equals, Value(left), Value(right))),
            { TargetMethod: var method } when IsOneOf(method, tests.Existence) && Value(Receiver(call)) is { HasValue: true, Value: Array } => new(value: false),
            { TargetMethod: var method } when IsOneOf(method, tests.Counts) && Value(Receiver(call)) is { HasValue: true, Value: Array } => new(0d),
            _ => ToOptional(call.Arguments.Select(argument => argument.Parameter is { } parameter
                && FindAttribute(parameter, tests.NotNullWhen)?.ConstructorArguments is [{ Value: bool returnValue }] && Value(argument.Value) is { HasValue: true, Value: null }
                    ? !returnValue : (bool?)null).FirstOrDefault(static result => result is not null)),
        };

    private IOperation ResolveCapture(IOperation operation)
        => TraverseBreadthFirst([SkipConversions(operation)], value => value is IFlowCaptureReferenceOperation && flow.Definitions(value) is [IFlowCaptureOperation { Value: var captured }]
                ? [SkipConversions(captured)] : [])
            .FirstOrDefault(static value => value is not IFlowCaptureReferenceOperation) ?? operation;

    private static Optional<object?> ToOptional(bool? truth) => truth is { } value ? new(value) : default;

    private static Optional<object?> Converted(Optional<object?> value, IConversionOperation conversion)
        => (value, conversion) switch {
            ( { HasValue: true, Value: not null }, { IsTryCast: true }) => default,
            ( { HasValue: true, Value: < 0d }, { IsChecked: true, Type.SpecialType: SpecialType.System_Byte or SpecialType.System_UInt16 or SpecialType.System_UInt32 or SpecialType.System_UInt64 })
                => default,
            ( { HasValue: true, Value: double and < 0d and >= int.MinValue and var number }, { IsChecked: false, Type: { } type }) => type.SpecialType switch {
                SpecialType.System_Byte => new((double)unchecked((byte)(int)number)),
                SpecialType.System_UInt16 => new((double)unchecked((ushort)(int)number)),
                SpecialType.System_UInt32 => new((double)unchecked((uint)(int)number)),
                SpecialType.System_UInt64 => new((double)unchecked((ulong)(int)number)),
                SpecialType.System_UIntPtr => default,
                _ => value,
            },
            _ => value,
        };

    // --- [COMPARISONS]

    private bool? Matches(IPatternOperation pattern, IOperation? tested)
        => pattern switch {
            INegatedPatternOperation { Pattern: var negated } => !Matches(negated, tested),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And, LeftPattern: var left, RightPattern: var right } => Matches(left, tested) & Matches(right, tested),
            IBinaryPatternOperation { LeftPattern: var left, RightPattern: var right } => Matches(left, tested) | Matches(right, tested),
            IDiscardPatternOperation or IDeclarationPatternOperation { MatchesNull: true } => true,
            IConstantPatternOperation { Value: var constant } => Compare(BinaryOperatorKind.Equals, Value(tested), Value(constant)),
            IRelationalPatternOperation { OperatorKind: var comparison, Value: var bound } => Compare(comparison, Value(tested), Value(bound)),
            _ when Value(tested) is { HasValue: true, Value: null } => false,
            IRecursivePatternOperation { PropertySubpatterns: var properties, DeconstructionSubpatterns: var positions } recursive
                => properties.Aggregate(
                    !positions.IsEmpty && tested is not null && ResolveCapture(tested) is ITupleOperation { Elements: var elements } && positions.Length == elements.Length
                        ? positions.Zip(elements, Matches).Aggregate((bool?)true, static (all, one) => all & one)
                        : positions.IsEmpty && Value(tested).HasValue && CoversInputType(recursive.MatchedType, recursive) ? true : null,
                    (all, property) => all & Matches(property.Pattern, property.Member)),
            IListPatternOperation { Patterns: var elements } when Value(tested) is { HasValue: true, Value: Array }
                => elements.IsEmpty ? true : elements.Any(static element => element is not ISlicePatternOperation) ? false : null,
            _ => null,
        };

    private static bool? Compare(BinaryOperatorKind comparison, Optional<object?> left, Optional<object?> right)
        => !left.HasValue || !right.HasValue ? null
            : comparison is BinaryOperatorKind.NotEquals ? !Compare(BinaryOperatorKind.Equals, left, right)
            : (left.Value, right.Value) switch {
                (double first, double second) => comparison switch {
                    BinaryOperatorKind.Equals => first == second,
                    BinaryOperatorKind.GreaterThan => first > second,
                    BinaryOperatorKind.GreaterThanOrEqual => first >= second,
                    BinaryOperatorKind.LessThan => first < second,
                    BinaryOperatorKind.LessThanOrEqual => first <= second,
                    _ => null,
                },
                (null, _) or (_, null) => comparison is BinaryOperatorKind.Equals && left.Value is null && right.Value is null,
                (ISymbol first, ISymbol second) when comparison is BinaryOperatorKind.Equals => SymbolEqualityComparer.Default.Equals(first, second),
                (not Array and { } first, { } second) when comparison is BinaryOperatorKind.Equals && first.GetType() == second.GetType() => Equals(first, second),
                _ => null,
            };
}

public abstract class UntestedResultAnalyzer(DiagnosticDescriptor rule) : CompilationStartAnalyzer(rule) {
    internal abstract IEnumerable<ResultFamily> Families(CompilationStart host);

    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        TestSymbols tests = host.Table(static start => new TestSymbols(start));
        INamedTypeSymbol? expression = host.Type("T:System.Linq.Expressions.Expression`1");
        return from family in Families(host)
               where !family.Members.IsEmpty
               select new AnalyzerAction.MemberReference(family.Members, (operation, analysis)
                   => operation is (IInvocationOperation or IPropertyReferenceOperation) and { Type: { } } && TargetSymbol(operation) is { } member && !IsWrite(operation)
                       && !IsAnnotated(operation, member, family)
                       && FirstAncestor<IAnonymousFunctionOperation>(operation, function => IsSame(function.Parent?.Type, expression)) is null
                       && (Converted(operation).Parent is IVariableInitializerOperation or ISimpleAssignmentOperation
                           || family.Values.Any(value => FindUse(operation, value, family, tests) is not null))
                       ? from use in UntestedUses(operation, family, tests, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                         select Diagnostic.Create(SupportedDiagnostics[0], use.Syntax.GetLocation(), DisplayName(member), use.Syntax, family.ValueText)
                       : []);
    }

    private protected static NullableAnnotation Annotation(ISymbol member)
        => member switch {
            IMethodSymbol method => method.ReturnNullableAnnotation,
            IPropertySymbol property => property.NullableAnnotation,
            _ => NullableAnnotation.None,
        };

    private static bool IsAnnotated(IOperation operation, ISymbol member, ResultFamily family)
        => family.Values.Contains(null) && Annotation(member) is var annotation && (annotation is NullableAnnotation.Annotated
            ? operation.SemanticModel?.GetNullableContext(operation.Syntax.SpanStart).WarningsEnabled() is true
            : annotation is NullableAnnotation.NotAnnotated
                && !OverriddenOrImplementedMembers(member).Any(contract => Annotation(contract) is NullableAnnotation.NotAnnotated && IsOneOf(contract, family.Members)));

    private static IEnumerable<IOperation> UntestedUses(IOperation operation, ResultFamily family, TestSymbols tests, DataFlow flow)
        => from read in flow.Copies(operation)
           where read == operation || Variable(read) is not null
           from use in family.Values.Select(value => FindUse(read, value, family, tests) is { } candidate && IsUntested(operation, read, value, family, tests, flow) ? candidate : null)
               .OfType<IOperation>().Take(1)
           select use;

    private static IOperation Converted(IOperation value)
        => Iterate(value, static operand => operand.Parent is IConversionOperation {
            OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } or { IsNumeric: true },
        } conversion ? conversion : null).Last();

    private static IOperation? FindUse(IOperation read, object? value, ResultFamily family, TestSymbols tests) {
        IOperation operand = Converted(read);
        bool Refuses(IParameterSymbol parameter, ISymbol? target)
            => IsOneOf(target, family.Refusing) || value switch {
                null => parameter is { NullableAnnotation: NullableAnnotation.NotAnnotated, Type.IsReferenceType: true }
                    && FindAttribute(parameter, tests.AllowNull) is null && FindAttribute(parameter, tests.NotNull) is null,
                Array => parameter.Ordinal is 0 && ((IsOneOf(target, tests.Elements) && !HandlesException(operand, tests.EmptyException))
                    || (IsOneOf(target, tests.PositionalElements) && !HandlesException(operand, tests.PositionException))),
                < 0d => parameter.Type.SpecialType is SpecialType.System_Int32 && tests.TakesPosition(target),
                _ => false,
            };
        return operand.Parent switch {
            IMemberReferenceOperation { Instance: var instance, Member.ContainingType.IsExtension: false } member when value is null && instance == operand => member,
            IInvocationOperation { Instance: var instance, TargetMethod.ContainingType.IsExtension: false } call when value is null && instance == operand => call,
            IForEachLoopOperation { Collection: var collection } when value is null && collection == operand => operand,
            IArrayElementReferenceOperation element when element.ArrayReference == operand
                && (value is null || (value is Array && !HandlesException(element, tests.ArrayIndexException))) => element,
            IArrayElementReferenceOperation element when element.ArrayReference != operand && value is < 0d => element,
            IArrayCreationOperation { DimensionSizes: var sizes } array when value is < 0d && sizes.Contains(operand) => array,
            IConversionOperation { OperatorMethod: { Parameters: [var parameter] } method } conversion when Refuses(parameter, method) => conversion,
            IArgumentOperation { Parameter: { RefKind: RefKind.None or RefKind.In } parameter, Parent: { } call } when Refuses(parameter, TargetSymbol(call)) => call,
            _ => null,
        };
    }

    private static bool IsUntested(IOperation operation, IOperation read, object? value, ResultFamily family, TestSymbols tests, DataFlow flow) {
        ImmutableArray<IOperation> readDefinitions = flow.Definitions(read);
        bool singleOrigin = flow.ReachingDefinitions(read) is [var result] && result.Syntax == operation.Syntax;
        ImmutableArray<IOperation> operands = family.Guards.IsDefaultOrEmpty ? [] : CallGraph.Inputs(operation);
        bool RepeatsCachedRead(IOperation tested)
            => value is null && operation is IPropertyReferenceOperation { Instance: { } receiver, Property: var property, Arguments.IsEmpty: true }
            && !family.CachedProperties.IsDefaultOrEmpty && IsOneOf(property, family.CachedProperties)
            && flow.ReachingDefinitions(tested) is [IPropertyReferenceOperation { Instance: { } earlier, Arguments.IsEmpty: true } guard]
            && SymbolEqualityComparer.Default.Equals(guard.Property, property)
            && flow.ReachingDefinitions(earlier) is [var original] && flow.ReachingDefinitions(receiver) is [var current]
            && (original is IParameterReferenceOperation or IInstanceReferenceOperation
                ? IsSameValue(original, current)
                : original.Syntax == current.Syntax && (!flow.Reaches(guard, current, static _ => false)
                    || !flow.Reaches(current, operation, step => step.Syntax == guard.Syntax)));

        bool IsResult(IOperation tested)
            => SkipConversions(tested) is var stripped
            && ((IsSameValue(stripped, read) && flow.Definitions(stripped).SequenceEqual(readDefinitions))
                || (singleOrigin && flow.ReachingDefinitions(tested) is [var source] && source.Syntax == operation.Syntax)
                || RepeatsCachedRead(tested));
        bool Confirms(IOperation condition, bool outcome)
            => outcome && !operands.IsEmpty && SkipConversions(condition) is IInvocationOperation test && IsOneOf(test.TargetMethod, family.Guards)
                && CallGraph.Inputs(test) is var arguments && operands.Length == arguments.Length
                && operands.Select(SkipConversions).Zip(arguments.Select(SkipConversions), (left, right) =>
                    left.ConstantValue.HasValue ? OperationShape.Equivalent(left, right) : flow.SameOrigin(left, right, static _ => false)).All(static same => same);

        AssumedValue assumed = new(flow, tests, value, IsResult);
        if (flow.Guarded(read, (condition, outcome) => assumed.Refutes(condition, outcome) || Confirms(condition, outcome), assumed.Stops)) return false;
        if (Variable(read) is not { } variable || readDefinitions is not { Length: > 1 } writes) return true;

        AssumedValue stored = new(flow, tests, value, tested => IsSame(Variable(SkipConversions(tested)), variable) || IsResult(tested));
        return writes.Any(write => flow.ReachingDefinitions(write).Any(origin => origin.Syntax == operation.Syntax)
            && flow.Reaches(write, read, step => AssignedVariables(step).Contains(variable, SymbolEqualityComparer.Default) || stored.Stops(step),
                (condition, outcome) => stored.Refutes(condition, outcome) || Confirms(condition, outcome)));
    }
}
