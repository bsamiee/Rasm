using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Rhino.Grasshopper;
using Taraz.Analyzers.Rhino.RhinoCommon;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleFailureCodeRule() : CompilationStartAnalyzer(Descriptors.SingleFailureCode) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> collapses = host.Table(static held => new RhinoCommonSymbols(held)).Collapses;
        return collapses.IsEmpty ? [] : [
            new AnalyzerAction.Operation([OperationKind.Binary], (operation, analysis) => {
                if (operation is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.And or BinaryOperatorKind.Or,
                    OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
                } joined
                    && Comparison(left) is ({ } first, var firstCode, var equal)
                    && Comparison(right) is ({ } second, var secondCode, var alsoEqual)
                    && firstCode != secondCode && equal == alsoEqual
                    && equal == (joined.OperatorKind is BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And)
                    && SameValue(first, second) && Variable(first) is not null
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(first) is [IInvocationOperation call, ..] origins && origins.SequenceEqual(flow.ReachingDefinitions(second))
                    && origins.All(origin => origin is IInvocationOperation candidate && Among(candidate.TargetMethod, collapses)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.SingleFailureCode, operation.Syntax.GetLocation(), call.TargetMethod.Name, operation.Syntax, equal ? "false" : "true"));
            }),
        ];
    }

    private static (IOperation? Tested, int Code, bool Equality) Comparison(IOperation operation)
        => Stripped(operation) switch {
            IBinaryOperation {
                OperatorMethod: null, OperatorKind: BinaryOperatorKind.Equals
                or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right
            } comparison
                when (left.ConstantValue.HasValue ? (left, right) : (right, left)) is ( { ConstantValue: { HasValue: true, Value: int code and (-1 or -2) } }, var tested)
                => (Stripped(tested), code, comparison.OperatorKind is BinaryOperatorKind.Equals),
            IIsPatternOperation { Value: var tested, Pattern: var pattern } when (
                pattern is INegatedPatternOperation negated ? negated.Pattern : pattern
            ) is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: int code and (-1 or -2) } }
                => (Stripped(tested), code, pattern is not INegatedPatternOperation),
            _ => default,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : CompilationStartAnalyzer(Descriptors.UntestedResult) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<(ImmutableArray<ISymbol> Members, Failure Failure)> families = [
            ([.. sdk.NullResults.OfType<IMethodSymbol>().Where(static method => method.ReturnNullableAnnotation is not NullableAnnotation.NotAnnotated)], Failure.Null),
            (sdk.EmptyResults, Failure.Empty),
            (sdk.MissingIndexes, Failure.Missing),
            (sdk.Collapses, Failure.Negative),
        ];
        INamedTypeSymbol? notNull = host.Type("T:System.Diagnostics.CodeAnalysis.NotNullAttribute");
        return from family in families
               where !family.Members.IsEmpty
               select new AnalyzerAction.MemberReference(family.Members, (found, analysis) => {
                   if (found is IInvocationOperation call && !Inside<INameOfOperation>(call)
                       && (family.Failure is not Failure.Null || call.TargetMethod.ReturnNullableAnnotation is NullableAnnotation.None
                           || call.SemanticModel?.GetNullableContext(call.Syntax.SpanStart).WarningsEnabled() is not true))
                       foreach (Diagnostic finding in
                           from use in Uses(call, family.Failure, notNull, () => host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                           select Diagnostic.Create(Descriptors.UntestedResult, use.Syntax.GetLocation(), Label(call.TargetMethod), use.Syntax, family.Failure switch {
                               Failure.Null => "null",
                               Failure.Empty => "an empty array",
                               Failure.Missing => "-1",
                               _ => "a negative count",
                           }))
                           analysis.ReportDiagnostic(finding);
               });
    }

    private enum Failure { Null, Empty, Missing, Negative }

    private static IEnumerable<IOperation> Uses(IInvocationOperation call, Failure failure, INamedTypeSymbol? notNull, Func<DataFlow> open)
        => Read(call, failure) is { } direct ? [direct]
            : Consumer(call) is IVariableInitializerOperation or ISimpleAssignmentOperation
                ? Uses(call, failure, notNull, open())
                : [];

    private static IEnumerable<IOperation> Uses(IInvocationOperation call, Failure failure, INamedTypeSymbol? notNull, DataFlow flow) {
        bool Protected(IOperation value) {
            bool SameResult(IOperation subject)
                => (SameValue(Stripped(subject), value) && flow.Definitions(Stripped(subject)).SequenceEqual(flow.Definitions(value)))
                || (flow.ReachingDefinitions(subject) is [var source] && source.Syntax == call.Syntax && flow.ReachingDefinitions(value) is [var result] && result.Syntax == call.Syntax);
            return flow.Guarded(value, (condition, outcome) => Tested(condition, outcome, failure, SameResult),
                failure is Failure.Null && notNull is not null
                    ? held => held is IInvocationOperation guard && guard.Arguments.Any(argument => argument.Parameter is { RefKind: RefKind.None } parameter
                        && Marked(parameter, notNull) is not null && SameResult(argument.Value))
                    : null);
        }

        return from value in flow.Copies(call)
               where Variable(value) is not null
               from use in Read(value, failure) is { } read && !Protected(value) ? new[] { read } : []
               select use;
    }

    private static IOperation? Read(IOperation value, Failure failure)
        => (Consumer(value), failure) switch {
            (IMemberReferenceOperation { Instance: { } instance } member, Failure.Null) when Stripped(instance) == value => member,
            (IInvocationOperation { Instance: { } instance } call, Failure.Null) when Stripped(instance) == value => call,
            (IArrayElementReferenceOperation { ArrayReference: var array } element, Failure.Null or Failure.Empty)
                when Stripped(array) == value => element,
            (IForEachLoopOperation { Collection: var collection }, Failure.Null) when Stripped(collection) == value => collection,
            (IArrayElementReferenceOperation element, Failure.Missing or Failure.Negative)
                when element.Indices.Any(index => Stripped(index) == value) => element,
            (IArgumentOperation { Parent: IPropertyReferenceOperation { Property.IsIndexer: true } indexer }, Failure.Missing or Failure.Negative) => indexer,
            (IArrayCreationOperation array, Failure.Negative) when array.DimensionSizes.Any(size => Stripped(size) == value) => array,
            _ => null,
        };

    private static bool Tested(IOperation condition, bool outcome, Failure failure, Func<IOperation, bool> same) {
        bool Subject(IOperation tested)
            => failure is Failure.Empty
                ? Stripped(tested) is IPropertyReferenceOperation { Instance: { Type: IArrayTypeSymbol } array, Property.Name: nameof(Array.Length) or nameof(Array.LongLength) }
                    && same(array)
                : same(tested);

        return Stripped(condition) switch {
            IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right, OperatorKind: var comparison }
                => (Subject(left) && Holds(failure, comparison, right, outcome))
                    || (Subject(right) && Holds(failure, comparison switch {
                        BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
                        BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
                        BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
                        BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
                        _ => comparison,
                    }, left, outcome)),
            IIsPatternOperation { Value: var tested, Pattern: var pattern }
                => (Subject(tested) && Excludes(pattern, outcome, failure))
                    || (failure is Failure.Empty && same(tested) && Stripped(tested).Type is IArrayTypeSymbol && outcome
                        && pattern is IListPatternOperation { Patterns: var elements } && elements.Any(static element => element is not ISlicePatternOperation)),
            _ => false,
        };
    }

    private static bool Excludes(IPatternOperation pattern, bool outcome, Failure failure)
        => pattern switch {
            IConstantPatternOperation { Value: var value } => Holds(failure, BinaryOperatorKind.Equals, value, outcome),
            IRelationalPatternOperation { OperatorKind: var comparison, Value: var value } => Holds(failure, comparison, value, outcome),
            INegatedPatternOperation { Pattern: var negated } => Excludes(negated, !outcome, failure),
            IBinaryPatternOperation { OperatorKind: var joined, LeftPattern: var left, RightPattern: var right }
                => outcome == (joined is BinaryOperatorKind.And)
                    ? Excludes(left, outcome, failure) || Excludes(right, outcome, failure)
                    : Excludes(left, outcome, failure) && Excludes(right, outcome, failure),
            IDeclarationPatternOperation { MatchesNull: false } or IRecursivePatternOperation or ITypePatternOperation or IListPatternOperation
                => failure is Failure.Null && outcome,
            _ => false,
        };

    private static bool Holds(Failure failure, BinaryOperatorKind comparison, IOperation literal, bool outcome)
        => failure is Failure.Null
            ? Null(literal) && (comparison, outcome) is (BinaryOperatorKind.Equals, false) or (BinaryOperatorKind.NotEquals, true)
            : literal.ConstantValue is { HasValue: true, Value: IConvertible value } && value is int or long
                && (failure is Failure.Empty ? 0L : -1L) is var sentinel && value.ToInt64(CultureInfo.InvariantCulture) is var bound
                && (failure, comparison) switch {
                    (Failure.Negative, BinaryOperatorKind.GreaterThan) => outcome && bound >= -1,
                    (Failure.Negative, BinaryOperatorKind.GreaterThanOrEqual) => outcome && bound >= 0,
                    (Failure.Negative, BinaryOperatorKind.LessThan) => !outcome && bound >= 0,
                    (Failure.Negative, BinaryOperatorKind.LessThanOrEqual) => !outcome && bound >= -1,
                    (Failure.Negative, BinaryOperatorKind.Equals) => outcome && bound >= 0,
                    (Failure.Negative, BinaryOperatorKind.NotEquals) => !outcome && bound >= 0,
                    (_, BinaryOperatorKind.Equals) => outcome != (sentinel == bound),
                    (_, BinaryOperatorKind.NotEquals) => outcome != (sentinel != bound),
                    (_, BinaryOperatorKind.GreaterThan) => outcome != (sentinel > bound),
                    (_, BinaryOperatorKind.GreaterThanOrEqual) => outcome != (sentinel >= bound),
                    (_, BinaryOperatorKind.LessThan) => outcome != (sentinel < bound),
                    (_, BinaryOperatorKind.LessThanOrEqual) => outcome != (sentinel <= bound),
                    _ => false,
                };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedTreeEditRule() : CompilationStartAnalyzer(Descriptors.DroppedTreeEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Table(static held => new GrasshopperSymbols(held)).TreeEdits, static (found, analysis) => {
                if (found is IInvocationOperation call && Discarded(call))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DroppedTreeEdit,
                        Named(call), call.TargetMethod.Name, call.TargetMethod.ReturnType.ToDisplayString(s_shown)));
            }),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnitScalingResultRule() : CompilationStartAnalyzer(Descriptors.UnitScalingResult) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Table(static held => new GrasshopperSymbols(held)).UnitScales, (found, analysis) => {
                if (found is not IInvocationOperation call || call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is not { } output)
                    return;

                DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                if (flow.Reads(output).Any(read =>
                    flow.ReachingDefinitions(read) is { IsEmpty: false } factors && factors.All(origin => origin.Syntax == output.Syntax)
                    && (Consumer(read) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null }
                        || (Consumer(read) is ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null, Value: var value }
                            && Stripped(value) == read))
                    && flow.Guarded(read, (condition, truth) => Identity(condition, truth, call, flow))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnitScalingResult, Named(call), call.TargetMethod.Name));
            }),
        ];

    private static bool Identity(IOperation condition, bool truth, IInvocationOperation call, DataFlow flow)
        => Stripped(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand }
                => Identity(operand, !truth, call, flow),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } comparison
                when comparison.LeftOperand.ConstantValue is { HasValue: true, Value: bool left }
                => Identity(comparison.RightOperand, (comparison.OperatorKind is BinaryOperatorKind.Equals) == (left == truth), call, flow),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } comparison
                when comparison.RightOperand.ConstantValue is { HasValue: true, Value: bool right }
                => Identity(comparison.LeftOperand, (comparison.OperatorKind is BinaryOperatorKind.Equals) == (right == truth), call, flow),
            var value => truth && flow.ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(origin => origin.Syntax == call.Syntax),
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LoadedPlugInIdRule() : CompilationStartAnalyzer(Descriptors.LoadedPlugInId) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        INamedTypeSymbol? fin = host.Type("T:LanguageExt.Fin`1");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ImmutableArray<ISymbol> empty = guid?.GetMembers(nameof(Guid.Empty)) ?? [];
        ImmutableArray<ISymbol> equality = guid?.GetMembers(nameof(Guid.Equals)) ?? [];

        bool Success(IOperation value) => Among(Target(Stripped(value)), sdk.PlugInSuccesses);

        bool Empty(IOperation value)
            => Stripped(value) is var held && Same(held.Type, guid)
            && (held is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true } || Among(Target(held), empty));

        bool Returned(IOperation read)
            => Consumer(Chain(read, value => Consumer(value) switch {
                IConversionOperation { IsImplicit: true, OperatorMethod.ContainingType: { } declaring } wrapped when Same(declaring, fin) => wrapped,
                IConditionalOperation { Type: not null } choice when Stripped(choice.Condition) != value => choice,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when Stripped(arm.Value) == value => expression,
                _ => null,
            }).Last()) is IReturnOperation;

        bool Compared(DataFlow flow, IOperation condition, IOperation source, Func<IOperation, bool> expected, BinaryOperatorKind relation) {
            bool From(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == source.Syntax;
            bool Pair(IOperation left, IOperation right) => (expected(left) && From(right)) || (expected(right) && From(left));
            return Stripped(condition) switch {
                IBinaryOperation comparison when comparison.OperatorKind == relation => Pair(comparison.LeftOperand, comparison.RightOperand),
                IInvocationOperation { Instance: { } instance, Arguments: [var argument] } call when relation is BinaryOperatorKind.Equals
                    && Among(call.TargetMethod, equality) => Pair(instance, argument.Value),
                IIsPatternOperation test => From(test.Value) && Matches(test.Pattern, expected, relation),
                _ => false,
            };
        }

        return sdk.PlugInSuccesses.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.PlugInLoads, (found, analysis) => {
                if (found is IInvocationOperation load && host.Flow(load, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow)
                    foreach (Diagnostic finding in
                        from output in load.Arguments
                        where output.Parameter?.RefKind is RefKind.Out
                        from read in flow.Copies(output)
                        where Variable(read) is not null && Returned(read) && flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == output.Syntax
                            && flow.Guarded(read,
                                (condition, outcome) => Compared(flow, condition, load, Success, outcome ? BinaryOperatorKind.Equals : BinaryOperatorKind.NotEquals))
                            && !flow.Guarded(read,
                                (condition, outcome) => Compared(flow, condition, output, Empty, outcome ? BinaryOperatorKind.NotEquals : BinaryOperatorKind.Equals))
                        select Diagnostic.Create(Descriptors.LoadedPlugInId, read.Syntax.GetLocation(), read.Syntax))
                        analysis.ReportDiagnostic(finding);
            }),
        ];
    }

    private static bool Matches(IPatternOperation pattern, Func<IOperation, bool> expected, BinaryOperatorKind relation)
        => pattern switch {
            IConstantPatternOperation constant => relation is BinaryOperatorKind.Equals && expected(constant.Value),
            INegatedPatternOperation negated
                => Matches(negated.Pattern, expected, relation is BinaryOperatorKind.Equals ? BinaryOperatorKind.NotEquals : BinaryOperatorKind.Equals),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when relation is BinaryOperatorKind.Equals
                => Matches(either.LeftPattern, expected, relation) && Matches(either.RightPattern, expected, relation),
            _ => false,
        };
}
