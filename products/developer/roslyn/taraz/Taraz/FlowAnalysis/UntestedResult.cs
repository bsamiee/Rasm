using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ResultFamily(ImmutableArray<ISymbol> Members, ImmutableArray<object?> Values, ImmutableArray<ISymbol> Refusing) {
    internal string Shown
        => string.Join(" or ", Values.Select(static value => value switch {
            null => "null",
            Array => "an empty array",
            _ => Convert.ToString(value, CultureInfo.InvariantCulture),
        }));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TestSymbols(CompilationStart host) {
    internal INamedTypeSymbol? AllowNull { get; } = host.Type("T:System.Diagnostics.CodeAnalysis.AllowNullAttribute");

    internal INamedTypeSymbol? NotNull { get; } = host.Type("T:System.Diagnostics.CodeAnalysis.NotNullAttribute");

    internal INamedTypeSymbol? NotNullWhen { get; } = host.Type("T:System.Diagnostics.CodeAnalysis.NotNullWhenAttribute");

    internal INamedTypeSymbol? DoesNotReturnIf { get; } = host.Type("T:System.Diagnostics.CodeAnalysis.DoesNotReturnIfAttribute");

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

    internal ImmutableArray<ISymbol> Elements { get; } = host.Members(
        "O:System.Linq.Enumerable.First", "O:System.Linq.Enumerable.Last", "O:System.Linq.Enumerable.Single", "O:System.Linq.Enumerable.ElementAt");

    internal ImmutableArray<ISymbol> Positions { get; } = host.Members(
        "O:System.String.Substring", "O:System.String.Remove", "O:System.String.Insert", "O:System.MemoryExtensions.AsSpan", "O:System.MemoryExtensions.AsMemory",
        "O:System.Span`1.Slice", "O:System.ReadOnlySpan`1.Slice", "O:System.Memory`1.Slice", "O:System.ReadOnlyMemory`1.Slice", "O:System.Linq.Enumerable.ElementAt",
        "O:System.Collections.Generic.List`1.RemoveAt", "O:System.Collections.Generic.List`1.Insert", "M:System.Index.op_Implicit(System.Int32)~System.Index");

    private ImmutableArray<ISymbol> Lists { get; } = host.Members(
        "T:System.Collections.IList", "T:System.Collections.Generic.IList`1", "T:System.Collections.Generic.IReadOnlyList`1", "T:System.String", "T:System.Span`1",
        "T:System.ReadOnlySpan`1");

    internal bool Positional(ISymbol? member)
        => IsOneOf(member, Positions) || (member is IPropertySymbol { IsIndexer: true, ContainingType: { } owner } && owner.AllInterfaces.Prepend(owner).Any(held => IsOneOf(held, Lists)));
}

internal sealed class AssumedValue(DataFlow flow, TestSymbols tests, object? assumed, Func<IOperation, bool> holds) {

    // --- [QUERIES]

    internal static object? Default(ITypeSymbol? type)
        => type switch {
            IPointerTypeSymbol or ITypeParameterSymbol { IsValueType: false } or { IsReferenceType: true } or { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } => null,
            ITypeSymbol { SpecialType: SpecialType.System_Boolean } => false,
            ITypeSymbol { TypeKind: TypeKind.Enum }
                or { SpecialType: (>= SpecialType.System_Char and <= SpecialType.System_Double) or SpecialType.System_IntPtr or SpecialType.System_UIntPtr } => 0d,
            _ => type,
        };

    internal bool Refutes(IOperation condition, bool outcome) => Truth(condition) is { } truth && truth != outcome;

    internal bool? Truth(IOperation? condition) => Value(condition) is { HasValue: true, Value: bool truth } ? truth : null;

    internal bool Stopped(IOperation held)
        => held is IInvocationOperation { TargetMethod: var guard, Arguments: var arguments } && arguments.Any(argument => argument.Parameter is { } parameter
            && ((parameter.RefKind is RefKind.None && FindAttribute(parameter, tests.NotNull) is not null && Value(argument.Value) is { HasValue: true, Value: null })
                || (FindAttribute(parameter, tests.DoesNotReturnIf)?.ConstructorArguments is [{ Value: bool stopping }] && Truth(argument.Value) == stopping)
                || (parameter.Ordinal is 0 && Value(argument.Value) is { HasValue: true, Value: double number }
                    && ((number < 0d && IsOneOf(guard, tests.NegativeGuards)) || (number <= 0d && IsOneOf(guard, tests.PositiveGuards))))));

    // --- [VALUES]

    private Optional<object?> Value(IOperation? operation)
        => operation switch {
            null => default,
            { ConstantValue: { HasValue: true, Value: var constant } } => new(Normal(constant)),
            IDefaultValueOperation { Type: var type } => new(Default(type)),
            IFlowCaptureReferenceOperation when Resolved(operation) is var captured && captured != operation => Value(captured),
            IConversionOperation { OperatorMethod: null, Operand: var operand, Type: var type } => Converted(Value(operand), type),
            ICoalesceOperation { Value: var value, WhenNull: var otherwise }
                => Value(value) is { HasValue: true, Value: var held } ? held is null ? Value(otherwise) : new(held) : default,
            IConditionalAccessOperation { Operation: var receiver, WhenNotNull: var rest } => Value(receiver) is { HasValue: true, Value: null } ? new(value: null) : Value(rest),
            IPatternOperation pattern => Known(Matched(pattern, MatchedValue(pattern))),
            _ when holds(operation) => new(assumed),
            ISimpleAssignmentOperation { Value: var value } => Value(value),
            IInstanceReferenceOperation when SkipConversions(operation) is var tested && tested != operation => Value(tested),
            IConditionalAccessInstanceOperation
                => Value(FirstAncestor<IConditionalAccessOperation>(operation, access => access.WhenNotNull.DescendantsAndSelf().Contains(operation))?.Operation),
            IFieldReferenceOperation { Field: var field } => IsOneOf(field, tests.Defaults) ? new(Default(field.Type)) : default,
            IPropertyReferenceOperation { Instance: { } owner, Property: var property }
                => Value(owner) switch {
                    { HasValue: true, Value: Array } when IsOneOf(property, tests.Lengths) => new(0d),
                    { HasValue: true, Value: null } when IsOneOf(property, tests.Presence) => new(value: false),
                    _ => default,
                },
            IIsNullOperation { Operand: var operand } => Value(operand) is { HasValue: true, Value: var held } ? new(held is null) : default,
            IIsTypeOperation { ValueOperand: var operand, IsNegated: var negated } => Value(operand) is { HasValue: true, Value: null } ? new(negated) : default,
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => Known(!Truth(operand)),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And, LeftOperand: var left, RightOperand: var right }
                => Known(Truth(left) & Truth(right)),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.Or, LeftOperand: var left, RightOperand: var right }
                => Known(Truth(left) | Truth(right)),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals or BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual
                    or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual) and var comparison,
                LeftOperand: var left, RightOperand: var right,
            } => Known(Compared(comparison, Value(left), Value(right))),
            IIsPatternOperation { Value: var tested, Pattern: var pattern } => Known(Matched(pattern, tested)),
            IInvocationOperation call => Answered(call),
            _ => default,
        };

    private Optional<object?> Answered(IInvocationOperation call)
        => call switch {
            { TargetMethod: var method, Arguments: [{ Value: var left }, { Value: var right }] } when IsOneOf(method, tests.Equalities)
                => Known(Compared(BinaryOperatorKind.Equals, Value(left), Value(right))),
            { TargetMethod: var method } when IsOneOf(method, tests.Existence) && Value(Receiver(call)) is { HasValue: true, Value: Array } => new(value: false),
            { TargetMethod: var method } when IsOneOf(method, tests.Counts) && Value(Receiver(call)) is { HasValue: true, Value: Array } => new(0d),
            _ => Known(call.Arguments.Select(argument => argument.Parameter is { } parameter
                && FindAttribute(parameter, tests.NotNullWhen)?.ConstructorArguments is [{ Value: bool present }] && Value(argument.Value) is { HasValue: true, Value: null }
                    ? !present : (bool?)null).FirstOrDefault(static answer => answer is not null)),
        };

    private IOperation Resolved(IOperation operation)
        => SkipConversions(operation) is var held && held is IFlowCaptureReferenceOperation && flow.Definitions(held) is [IFlowCaptureOperation { Value: var captured }] ? Resolved(captured) : held;

    private static Optional<object?> Known(bool? truth) => truth is { } known ? new(known) : default;

    private static object? Normal(object? constant)
        => constant switch {
            char letter => (double)letter,
            null or bool or string => constant,
            IConvertible number => number.ToDouble(CultureInfo.InvariantCulture),
            _ => constant,
        };

    private static Optional<object?> Converted(Optional<object?> value, ITypeSymbol? target)
        => value is { HasValue: true, Value: double and < 0d and var number }
            ? new(target?.SpecialType switch {
                SpecialType.System_Byte => number + byte.MaxValue + 1d,
                SpecialType.System_UInt16 => number + ushort.MaxValue + 1d,
                SpecialType.System_UInt32 => number + uint.MaxValue + 1d,
                SpecialType.System_UInt64 or SpecialType.System_UIntPtr => number + ulong.MaxValue + 1d,
                _ => number,
            })
            : value;

    // --- [COMPARISONS]

    private bool? Matched(IPatternOperation pattern, IOperation? tested)
        => pattern switch {
            INegatedPatternOperation { Pattern: var negated } => !Matched(negated, tested),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And, LeftPattern: var left, RightPattern: var right } => Matched(left, tested) & Matched(right, tested),
            IBinaryPatternOperation { LeftPattern: var left, RightPattern: var right } => Matched(left, tested) | Matched(right, tested),
            IDiscardPatternOperation or IDeclarationPatternOperation { MatchesNull: true } => true,
            IConstantPatternOperation { Value: var constant } => Compared(BinaryOperatorKind.Equals, Value(tested), Value(constant)),
            IRelationalPatternOperation { OperatorKind: var comparison, Value: var bound } => Compared(comparison, Value(tested), Value(bound)),
            IRecursivePatternOperation { DeconstructionSubpatterns: { IsEmpty: false } positions }
                when tested is not null && Resolved(tested) is ITupleOperation { Elements: var elements } && elements.Length == positions.Length
                => positions.Zip(elements, Matched).Aggregate((bool?)true, static (all, one) => all & one),
            _ when Value(tested) is { HasValue: true, Value: null } => false,
            IRecursivePatternOperation { PropertySubpatterns: var parts, DeconstructionSubpatterns: var positions } recursive
                => parts.Aggregate(
                    Value(tested).HasValue && positions.IsEmpty && SymbolEqualityComparer.Default.Equals(recursive.MatchedType, recursive.InputType) ? true : (bool?)null,
                    (all, part) => all & Matched(part.Pattern, part.Member)),
            IListPatternOperation { Patterns: var elements } when Value(tested) is { HasValue: true, Value: Array }
                => elements.IsEmpty ? true : elements.Any(static element => element is not ISlicePatternOperation) ? false : null,
            _ => null,
        };

    private static bool? Compared(BinaryOperatorKind comparison, Optional<object?> left, Optional<object?> right)
        => (comparison, left.HasValue, right.HasValue) switch {
            (_, false, false) => null,
            (BinaryOperatorKind.NotEquals, _, _) => !Compared(BinaryOperatorKind.Equals, left, right),
            (_, false, true) => Compared(comparison switch {
                BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
                BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
                BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
                BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
                _ => comparison,
            }, right, left),
            (BinaryOperatorKind.Equals, true, false) => left.Value is Array ? null : false,
            (BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual, true, false) => left.Value is null or < 0d ? false : null,
            (_, true, false) => left.Value is null or > (double)int.MaxValue ? false : null,
            (BinaryOperatorKind.Equals, _, _) => Equals(left.Value, right.Value),
            _ => (left.Value, right.Value) switch {
                (double first, double second) => comparison switch {
                    BinaryOperatorKind.GreaterThan => first > second,
                    BinaryOperatorKind.GreaterThanOrEqual => first >= second,
                    BinaryOperatorKind.LessThan => first < second,
                    _ => first <= second,
                },
                (null, _) or (_, null) => false,
                _ => null,
            },
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class UntestedResultAnalyzer(DiagnosticDescriptor rule) : CompilationStartAnalyzer(rule) {
    internal abstract IEnumerable<ResultFamily> Families(CompilationStart host);

    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        TestSymbols tests = host.Table(static held => new TestSymbols(held));
        return from family in Families(host)
               where !family.Members.IsEmpty
               select new AnalyzerAction.MemberReference(family.Members, (found, analysis) => {
                   if (found is (IInvocationOperation or IPropertyReferenceOperation) and { Type: { } } && TargetSymbol(found) is { } member && !IsWrite(found) && !Annotated(found, member, family))
                       foreach (IOperation use in Uses(found, family, tests, () => host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken)))
                           analysis.ReportDiagnostic(Diagnostic.Create(SupportedDiagnostics[0], use.Syntax.GetLocation(), DisplayName(member), use.Syntax, family.Shown));
               });
    }

    private protected static NullableAnnotation Annotation(ISymbol member)
        => member switch {
            IMethodSymbol method => method.ReturnNullableAnnotation,
            IPropertySymbol property => property.NullableAnnotation,
            _ => NullableAnnotation.None,
        };

    private static bool Annotated(IOperation found, ISymbol member, ResultFamily family)
        => family.Values.Contains(null) && Annotation(member) switch {
            NullableAnnotation.Annotated => found.SemanticModel?.GetNullableContext(found.Syntax.SpanStart).WarningsEnabled() is true,
            NullableAnnotation.NotAnnotated => !OverriddenOrImplementedMembers(member).Any(held => Annotation(held) is NullableAnnotation.NotAnnotated && IsOneOf(held, family.Members)),
            _ => false,
        };

    // --- [USES]

    private static IEnumerable<IOperation> Uses(IOperation found, ResultFamily family, TestSymbols tests, Func<DataFlow> open)
        => Unwrapped(found).Parent is IVariableInitializerOperation or ISimpleAssignmentOperation || family.Values.Any(value => Refusal(found, value, family, tests) is not null)
            ? Uses(found, family, tests, open())
            : [];

    private static IEnumerable<IOperation> Uses(IOperation found, ResultFamily family, TestSymbols tests, DataFlow flow)
        => from read in flow.Copies(found)
           where read == found || Variable(read) is not null
           from use in family.Values.Select(value => Refusal(read, value, family, tests) is { } refusal && Arrives(found, read, value, tests, flow) ? refusal : null)
               .OfType<IOperation>().Take(1)
           select use;

    private static IOperation Unwrapped(IOperation value)
        => Iterate(value, static held => held.Parent is IConversionOperation {
            OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } or { IsNumeric: true },
        } ? held.Parent : null).Last();

    private static IOperation? Refusal(IOperation read, object? value, ResultFamily family, TestSymbols tests) {
        IOperation held = Unwrapped(read);
        bool Refused(IParameterSymbol parameter, ISymbol? target)
            => IsOneOf(target, family.Refusing) || value switch {
                null => parameter is { NullableAnnotation: NullableAnnotation.NotAnnotated, Type.IsReferenceType: true }
                    && FindAttribute(parameter, tests.AllowNull) is null && FindAttribute(parameter, tests.NotNull) is null,
                Array => parameter.Ordinal is 0 && IsOneOf(target, tests.Elements),
                < 0d => parameter.Type.SpecialType is SpecialType.System_Int32 && tests.Positional(target),
                _ => false,
            };
        return held.Parent switch {
            IMemberReferenceOperation { Instance: var instance, Member.ContainingType.IsExtension: false } member when value is null && instance == held => member,
            IInvocationOperation { Instance: var instance, TargetMethod.ContainingType.IsExtension: false } call when value is null && instance == held => call,
            IForEachLoopOperation { Collection: var collection } when value is null && collection == held => held,
            IArrayElementReferenceOperation element when element.ArrayReference == held && value is null or Array => element,
            IArrayElementReferenceOperation element when element.ArrayReference != held && value is < 0d => element,
            IArrayCreationOperation { DimensionSizes: var sizes } array when value is < 0d && sizes.Contains(held) => array,
            IConversionOperation { OperatorMethod: { Parameters: [var operand] } lift } conversion when Refused(operand, lift) => conversion,
            IArgumentOperation { Parameter: { RefKind: RefKind.None or RefKind.In } parameter, Parent: { } call } when Refused(parameter, TargetSymbol(call)) => call,
            _ => null,
        };
    }

    private static bool Arrives(IOperation found, IOperation read, object? value, TestSymbols tests, DataFlow flow) {
        bool Returned(IOperation tested)
            => (IsSameValue(SkipConversions(tested), read) && flow.Definitions(SkipConversions(tested)).SequenceEqual(flow.Definitions(read)))
            || (flow.ReachingDefinitions(tested) is [var source] && source.Syntax == found.Syntax && flow.ReachingDefinitions(read) is [var result] && result.Syntax == found.Syntax)
            || (found is IPropertyReferenceOperation && (flow.SameOrigin(tested, found, static _ => true) || OperationShape.Equivalent(SkipConversions(tested), found)));
        bool Asked(IOperation condition)
            => Operands(found) is [var searched, var sought, ..] && condition.DescendantsAndSelf().Any(test => test.Syntax != found.Syntax
                && Operands(test) is [var held, var wanted, ..] && OperationShape.Equivalent(held, searched) && OperationShape.Equivalent(wanted, sought));

        AssumedValue result = new(flow, tests, value, Returned);
        if (flow.Guarded(read, (condition, outcome) => result.Refutes(condition, outcome) || Asked(condition), result.Stopped)) return false;
        if (Variable(read) is not { } variable || flow.Definitions(read) is not { Length: > 1 } writes) return true;

        AssumedValue stored = new(flow, tests, value, tested => IsSame(Variable(SkipConversions(tested)), variable) || Returned(tested));
        return writes.Any(write => flow.ReachingDefinitions(write).Any(origin => origin.Syntax == found.Syntax)
            && flow.Reaches(write, read, held => AssignedVariables(held).Contains(variable, SymbolEqualityComparer.Default) || stored.Stopped(held),
                (condition, outcome) => stored.Refutes(condition, outcome) || Asked(condition)));
    }

    private static ImmutableArray<IOperation> Operands(IOperation operation)
        => operation is IInvocationOperation { Instance: var instance, Arguments: var arguments }
            ? [.. arguments.Select(static argument => argument.Value).Prepend(instance).OfType<IOperation>().Select(SkipConversions)]
            : [];
}
