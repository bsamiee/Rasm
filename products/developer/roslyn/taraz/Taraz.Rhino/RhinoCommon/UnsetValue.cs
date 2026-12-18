using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsetSentinelRule() : CompilationStartAnalyzer(Descriptors.UnsetSentinel) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ImmutableHashSet<ISymbol> sentinels = [with(SymbolEqualityComparer.Default), .. sdk.UnsetValues, .. sdk.UnsetResults];
        ImmutableArray<ISymbol> tests = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Double), nameof(double.IsNaN), nameof(double.IsInfinity), "IsFinite")
                .Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_Double }]),
        ];
        ImmutableArray<ISymbol> validityTests = host.Members("M:Rhino.RhinoMath.IsValidDouble(System.Double)", "M:Rhino.RhinoMath.IsValidSingle(System.Single)");
        ImmutableArray<ISymbol> unsetPoints = [.. sdk.UnsetValues, .. sdk.UnsetPoints];
        ImmutableArray<ISymbol> projections = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}");

        static bool IsSameRead(DataFlow flow, IOperation value, IOperation read)
            => (IsSameValue(SkipConversions(read), SkipConversions(value)) && flow.Definitions(SkipConversions(read)).SequenceEqual(flow.Definitions(SkipConversions(value))))
            || (flow.ReachingDefinitions(value) is [var source] && flow.ReachingDefinitions(read) is [var tested] && source.Syntax == tested.Syntax);

        bool IsUnset(DataFlow flow, IOperation operand, IOperation value)
            => flow.ReachingDefinitions(operand) is [var origin] && IsOneOf(TargetSymbol(origin), sdk.UnsetValues) && IsSame(origin.Type, SkipConversions(value).Type);

        bool DiffersFromUnset(DataFlow flow, IOperation condition, bool outcome, IOperation value)
            => DataFlow.Compared(condition, []) is (var left, var right, var equal) && outcome != equal
            && ((IsSameRead(flow, value, left) && IsUnset(flow, right, value)) || (IsSameRead(flow, value, right) && IsUnset(flow, left, value)));

        ISymbol? UnsetMember(DataFlow flow, IOperation value) {
            ImmutableArray<IOperation> sources = flow.ReachingDefinitions(value);

            bool ProvesValid(IOperation condition, bool outcome)
                => SkipConversions(condition) switch {
                    IInvocationOperation { Arguments: [var input] } call when IsOneOf(call.TargetMethod, validityTests)
                        => outcome && IsSameRead(flow, value, input.Value) && IsSame(input.Parameter?.Type, SkipConversions(value).Type),
                    IPropertyReferenceOperation { Property: var validity, Instance: { } tested } when IsOneOf(validity, sdk.ValidityProperties)
                        => outcome && sources is [IPropertyReferenceOperation { Instance: { } measured }] && flow.SameOrigin(tested, measured, static _ => false),
                    IIsPatternOperation { Value: var tested, Pattern: var pattern } => IsSameRead(flow, value, tested) && outcome == (pattern is INegatedPatternOperation)
                        && ((pattern as INegatedPatternOperation)?.Pattern ?? pattern) is IConstantPatternOperation { Value: var constant } && IsUnset(flow, constant, value),
                    _ => DiffersFromUnset(flow, condition, outcome, value),
                };

            bool IsBuiltFromSetValues(IOperation source)
                => source is IPropertyReferenceOperation { Instance: { } owner }
                && flow.ReachingDefinitions(owner) is [IObjectCreationOperation { Arguments: { IsEmpty: false } arguments }]
                && arguments.All(argument => UnsetMember(flow, argument.Value) is null);

            return sources.Where(source => !IsBuiltFromSetValues(source)).Select(TargetSymbol).OfType<ISymbol>()
                .FirstOrDefault(member => sentinels.Contains(OriginalDeclaration(member))) is { } unset && !flow.Guarded(value, ProvesValid) ? unset : null;
        }

        ISymbol? UnsetPoint(DataFlow flow, IOperation distance, IOperation compared, IOperation point) {
            bool ProvesPlaced(IOperation condition, bool outcome)
                => SkipConversions(condition) is IPropertyReferenceOperation { Property: var validity, Instance: { } tested }
                    ? outcome && IsOneOf(validity, sdk.ValidityProperties) && IsSameRead(flow, point, tested)
                    : DiffersFromUnset(flow, condition, outcome, point);
            return flow.ReachingDefinitions(point) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), unsetPoints))
                && !flow.Guarded(distance, ProvesPlaced) && !flow.Guarded(compared, ProvesPlaced) ? TargetSymbol(origins[0]) : null;
        }

        IEnumerable<IOperation> SequenceElements(DataFlow flow, IOperation predicate)
            => ExplicitParent(predicate) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation call }
                && Receiver(call) is { } sequence
                ? flow.ReachingDefinitions(sequence).SelectMany(IEnumerable<IOperation> (origin) => origin switch {
                    ICollectionExpressionOperation { Elements: var items } => items,
                    IArrayCreationOperation { Initializer.ElementValues: var items } => items,
                    IInvocationOperation map when IsOneOf(map.TargetMethod, projections) && Argument(map, 1) is { } selector && Lambda(selector) is { } projection
                        && SingleOperation(projection.Body) is { } item => [item],
                    _ => [],
                })
                : [];

        IEnumerable<IOperation> TestedValues(DataFlow flow, IOperation test)
            => test switch {
                IInvocationOperation { Arguments: [{ Value: var tested }] }
                    when FirstAncestor<IAnonymousFunctionOperation>(test, static _ => true) is { Symbol.Parameters: [var element] } predicate
                        && IsSame(Variable(SkipConversions(tested)), element) => SequenceElements(flow, predicate),
                IInvocationOperation { Arguments: [{ Value: var tested }] } => [tested],
                IMethodReferenceOperation => SequenceElements(flow, test),
                _ => [],
            };

        static ImmutableArray<IOperation> Operands(IOperation operation)
            => operation switch {
                { Type.SpecialType: SpecialType.System_String } => [],
                IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsOrdering(kind) || IsArithmetic(kind)
                    => [left, right],
                ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: var kind, Target: var target, Value: var value } when IsArithmetic(kind) => [target, value],
                IUnaryOperation { OperatorMethod: null, OperatorKind: UnaryOperatorKind.Plus or UnaryOperatorKind.Minus, Operand: var operand } => [operand],
                _ => [],
            };

        IEnumerable<(ISymbol Member, IOperation Distance)> UnsetDistances(DataFlow flow, IOperation comparison, IOperation value)
            => from distance in comparison is IBinaryOperation { OperatorKind: var kind } && IsOrdering(kind)
                   ? flow.ReachingDefinitions(value).OfType<IInvocationOperation>() : []
               where IsOneOf(distance.TargetMethod, sdk.PointDistances)
               from point in new[] { distance.Instance, Argument(distance, 0) }.OfType<IOperation>()
               from member in new[] { UnsetPoint(flow, distance, value, point) }.OfType<ISymbol>()
               select (member, (IOperation)distance);

        return sentinels.IsEmpty ? [] : [
            new AnalyzerAction.Operation([OperationKind.Binary, OperationKind.CompoundAssignment, OperationKind.Unary], (operation, analysis)
                => from value in Operands(operation)
                   where SkipConversions(value) is not (ILiteralOperation or IBinaryOperation or IUnaryOperation)
                   let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                   from unset in (
                       from member in new[] { UnsetMember(flow, value) }.OfType<ISymbol>()
                       select (Member: member, Read: operation, Meaning: "an ordinary number")).Concat(
                       from row in UnsetDistances(flow, operation, value)
                       select (row.Member, Read: row.Distance, Meaning: "a point at distance zero"))
                   select Diagnostic.Create(Descriptors.UnsetSentinel, value.Syntax.GetLocation(), unset.Read.Syntax, DisplayName(unset.Member), unset.Meaning)),
            new AnalyzerAction.MemberReference(tests, (test, analysis)
                => host.Flow(test, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && TestedValues(flow, test).Select(value => UnsetMember(flow, value)).OfType<ISymbol>().FirstOrDefault() is { } unset
                    ? [Diagnostic.Create(Descriptors.UnsetSentinel, test.Syntax.GetLocation(), test.Syntax, DisplayName(unset), "an ordinary number")]
                    : []),
        ];
    }

    private static bool IsOrdering(BinaryOperatorKind kind)
        => kind is BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual;

    private static bool IsArithmetic(BinaryOperatorKind kind)
        => kind is BinaryOperatorKind.Add or BinaryOperatorKind.Subtract or BinaryOperatorKind.Multiply or BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder;
}
