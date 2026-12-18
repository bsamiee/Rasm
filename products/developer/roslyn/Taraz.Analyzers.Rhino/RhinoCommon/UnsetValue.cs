using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsetSentinelRule() : CompilationStartAnalyzer(Descriptors.UnsetSentinel) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableHashSet<ISymbol> sentinels = [with(SymbolEqualityComparer.Default), .. sdk.Unsets, .. sdk.UnsetResults];
        ImmutableArray<ISymbol> tests = [
            .. Members(host.Compilation.GetSpecialType(SpecialType.System_Double), nameof(double.IsNaN), nameof(double.IsInfinity), "IsFinite")
                .Where(static method => method.Parameters is [{ Type.SpecialType: SpecialType.System_Double }]),
        ];
        ImmutableArray<ISymbol> validity = host.Members("M:Rhino.RhinoMath.IsValidDouble(System.Double)", "M:Rhino.RhinoMath.IsValidSingle(System.Single)");
        ISymbol? Unset(DataFlow flow, IOperation value) {
            ImmutableArray<IOperation> sources = flow.ReachingDefinitions(value);
            bool Subject(IOperation read)
                => (SameValue(Stripped(read), Stripped(value)) && flow.Definitions(Stripped(read)).SequenceEqual(flow.Definitions(Stripped(value))))
                    || (sources is [var source] && flow.ReachingDefinitions(read) is [var tested] && source.Syntax == tested.Syntax);
            bool Sentinel(IOperation other)
                => flow.ReachingDefinitions(other) is [var origin] && Among(Target(origin), sdk.Unsets) && Same(origin.Type, Stripped(value).Type);
            bool Valid(IOperation condition, bool outcome)
                => Stripped(condition) switch {
                    IInvocationOperation { Arguments: [var input] } call when outcome && Among(call.TargetMethod, validity)
                        => Subject(input.Value) && Same(input.Parameter?.Type, Stripped(value).Type),
                    IBinaryOperation { OperatorMethod: null, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                        when kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals && outcome == (kind is BinaryOperatorKind.NotEquals)
                        => (Subject(left) && Sentinel(right)) || (Subject(right) && Sentinel(left)),
                    IIsPatternOperation { Value: var read, Pattern: var pattern } when Subject(read)
                        => outcome == (pattern is INegatedPatternOperation)
                            && (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern)
                                is IConstantPatternOperation { Value: var literal } && Sentinel(literal),
                    _ => false,
                };
            return sources.Select(Target).OfType<ISymbol>().FirstOrDefault(member => sentinels.Contains(Declaration(member))) is { } unset
                && !flow.Guarded(value, Valid) ? unset : null;
        }

        return sentinels.IsEmpty ? [] : [
            new AnalyzerAction.Operation([OperationKind.Binary, OperationKind.Unary], (operation, analysis) => {
                ImmutableArray<IOperation> operands = operation switch {
                    IBinaryOperation {
                        OperatorMethod: null,
                        OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Subtract or BinaryOperatorKind.Multiply or BinaryOperatorKind.Divide
                            or BinaryOperatorKind.Remainder or BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual
                            or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual, LeftOperand: var left, RightOperand: var right,
                    } => [left, right],
                    IUnaryOperation { OperatorMethod: null, OperatorKind: UnaryOperatorKind.Plus or UnaryOperatorKind.Minus, Operand: var operand } => [operand],
                    _ => [],
                };
                foreach (Diagnostic finding in from value in operands
                    let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    from unset in Unset(flow, value) is { } member ? new[] { member } : []
                    select Diagnostic.Create(Descriptors.UnsetSentinel, value.Syntax.GetLocation(), operation.Syntax, Label(unset), "an ordinary number"))
                    analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.MemberReference(tests, (found, analysis) => {
                if (found is IInvocationOperation { Arguments: [{ Value: var tested }] } call
                    && Unset(host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), tested) is { } unset)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnsetSentinel, call.Syntax.GetLocation(), call.Syntax, Label(unset), "an ordinary number"));
            }),
        ];
    }
}
