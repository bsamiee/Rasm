using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsetSentinelRule() : CompilationStartAnalyzer(Descriptors.UnsetSentinel) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableHashSet<ISymbol> sentinels = [with(SymbolEqualityComparer.Default), .. sdk.Unsets, .. sdk.UnsetResults];
        ImmutableArray<ISymbol> tests = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Double), nameof(double.IsNaN), nameof(double.IsInfinity), "IsFinite")
                .Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_Double }]),
        ];
        ImmutableArray<ISymbol> validity = host.Members("M:Rhino.RhinoMath.IsValidDouble(System.Double)", "M:Rhino.RhinoMath.IsValidSingle(System.Single)");
        ImmutableArray<ISymbol> points = [.. sdk.Unsets, .. sdk.UnsetPoints];
        ImmutableArray<ISymbol> selections = host.Members("O:System.Linq.Enumerable.Select");

        static bool Denotes(DataFlow flow, IOperation value, IOperation read)
            => (IsSameValue(SkipConversions(read), SkipConversions(value)) && flow.Definitions(SkipConversions(read)).SequenceEqual(flow.Definitions(SkipConversions(value))))
            || (flow.ReachingDefinitions(value) is [var source] && flow.ReachingDefinitions(read) is [var tested] && source.Syntax == tested.Syntax);

        ISymbol? Unset(DataFlow flow, IOperation value) {
            ImmutableArray<IOperation> sources = flow.ReachingDefinitions(value);
            bool Subject(IOperation read) => Denotes(flow, value, read);
            bool Sentinel(IOperation other) => flow.ReachingDefinitions(other) is [var origin] && IsOneOf(TargetSymbol(origin), sdk.Unsets) && IsSame(origin.Type, SkipConversions(value).Type);
            bool Valid(IOperation condition, bool outcome)
                => SkipConversions(condition) switch {
                    IInvocationOperation { Arguments: [var input] } call when outcome && IsOneOf(call.TargetMethod, validity)
                        => Subject(input.Value) && IsSame(input.Parameter?.Type, SkipConversions(value).Type),
                    IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                        when kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals && outcome == (kind is BinaryOperatorKind.NotEquals)
                        => (Subject(left) && Sentinel(right)) || (Subject(right) && Sentinel(left)),
                    IPropertyReferenceOperation { Property: var stated, Instance: { } tested } when outcome && IsOneOf(stated, sdk.Validities)
                        => sources is [IPropertyReferenceOperation { Instance: { } measured }] && flow.SameOrigin(tested, measured, static _ => false),
                    IIsPatternOperation { Value: var read, Pattern: var pattern } when Subject(read)
                        => outcome == (pattern is INegatedPatternOperation)
                            && (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern)
                                is IConstantPatternOperation { Value: var literal } && Sentinel(literal),
                    _ => false,
                };
            bool Built(IOperation source)
                => source is IPropertyReferenceOperation { Instance: { } owner }
                && flow.ReachingDefinitions(owner) is [IObjectCreationOperation { Arguments: { IsEmpty: false } given }] && given.All(argument => Unset(flow, argument.Value) is null);
            return sources.Where(source => !Built(source)).Select(TargetSymbol).OfType<ISymbol>().FirstOrDefault(member => sentinels.Contains(OriginalDeclaration(member))) is { } unset
                && !flow.Guarded(value, Valid) ? unset : null;
        }

        ISymbol? Unplaced(DataFlow flow, IOperation distance, IOperation compared, IOperation point) {
            bool Sentinel(IOperation other) => flow.ReachingDefinitions(other) is [var origin] && IsOneOf(TargetSymbol(origin), sdk.Unsets);
            bool Valid(IOperation condition, bool outcome)
                => SkipConversions(condition) is IPropertyReferenceOperation { Property: var stated, Instance: { } tested }
                    ? outcome && IsOneOf(stated, sdk.Validities) && Denotes(flow, point, tested)
                    : DataFlow.Compared(condition, []) is (var left, var right, var equal) && outcome != equal
                        && ((Denotes(flow, point, left) && Sentinel(right)) || (Denotes(flow, point, right) && Sentinel(left)));
            return flow.ReachingDefinitions(point) is { IsEmpty: false } origins && origins.All(origin => IsOneOf(TargetSymbol(origin), points))
                && !flow.Guarded(distance, Valid) && !flow.Guarded(compared, Valid) ? TargetSymbol(origins[0]) : null;
        }

        IEnumerable<IOperation> Elements(DataFlow flow, IOperation predicate)
            => ExplicitParent(predicate) is IDelegateCreationOperation made && ExplicitParent(made) is IArgumentOperation { Parent: IInvocationOperation call } && Receiver(call) is { } sequence
                ? flow.ReachingDefinitions(sequence).SelectMany(IEnumerable<IOperation> (origin) => origin switch {
                    ICollectionExpressionOperation { Elements: var items } => items,
                    IArrayCreationOperation { Initializer.ElementValues: var items } => items,
                    IInvocationOperation map when IsOneOf(map.TargetMethod, selections) && Argument(map, 1) is { } selector && Lambda(selector) is { } projection
                        && SingleOperation(projection.Body) is { } item => [item],
                    _ => [],
                })
                : [];

        IEnumerable<IOperation> Tested(DataFlow flow, IOperation found)
            => found switch {
                IInvocationOperation { Arguments: [{ Value: var tested }] }
                    => FirstAncestor<IAnonymousFunctionOperation>(found, static _ => true) is { Symbol.Parameters: [var element] } predicate && IsSame(Variable(SkipConversions(tested)), element)
                        ? Elements(flow, predicate) : [tested],
                IMethodReferenceOperation => Elements(flow, found),
                _ => [],
            };

        static bool Compares(BinaryOperatorKind kind)
            => kind is BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual;

        static bool Measures(BinaryOperatorKind kind)
            => Compares(kind)
            || kind is BinaryOperatorKind.Add or BinaryOperatorKind.Subtract or BinaryOperatorKind.Multiply or BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder;

        return sentinels.IsEmpty ? [] : [
            new AnalyzerAction.Operation([OperationKind.Binary, OperationKind.CompoundAssignment, OperationKind.Unary], (operation, analysis) => {
                ImmutableArray<IOperation> operands = operation switch {
                    { Type.SpecialType: SpecialType.System_String } => [],
                    IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when Measures(kind) => [left, right],
                    ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: var kind, Target: var target, Value: var value } when Measures(kind) => [target, value],
                    IUnaryOperation { OperatorMethod: null, OperatorKind: UnaryOperatorKind.Plus or UnaryOperatorKind.Minus, Operand: var operand } => [operand],
                    _ => [],
                };
                foreach (Diagnostic finding in from value in operands
                    where SkipConversions(value) is not (ILiteralOperation or IBinaryOperation or IUnaryOperation)
                    let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    from unset in (Unset(flow, value) is { } member ? new[] { (Member: member, Read: operation, As: "an ordinary number") } : []).Concat(
                        from distance in operation is IBinaryOperation { OperatorKind: var compared } && Compares(compared)
                            ? flow.ReachingDefinitions(value).OfType<IInvocationOperation>() : []
                        where IsOneOf(distance.TargetMethod, sdk.PointDistances)
                        from point in new[] { distance.Instance, Argument(distance, 0) }.OfType<IOperation>()
                        from missing in Unplaced(flow, distance, value, point) is { } origin ? new[] { origin } : []
                        select (Member: missing, Read: (IOperation)distance, As: "a point at distance zero"))
                    select Diagnostic.Create(Descriptors.UnsetSentinel, value.Syntax.GetLocation(), unset.Read.Syntax, DisplayName(unset.Member), unset.As))
                    analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.MemberReference(tests, (found, analysis) => {
                if (host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Tested(flow, found).Select(tested => Unset(flow, tested)).OfType<ISymbol>().FirstOrDefault() is { } unset)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnsetSentinel, found.Syntax.GetLocation(), found.Syntax, DisplayName(unset), "an ordinary number"));
            }),
        ];
    }
}
