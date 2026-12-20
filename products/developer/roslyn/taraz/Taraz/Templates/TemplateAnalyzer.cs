using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class TemplateAnalyzer(params DiagnosticDescriptor[] rules) : CompilationStartAnalyzer(rules) {
    internal sealed override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ILookup<bool, BoundTemplate> templates = TemplateRows.Bind(host, token).ToLookup(static template => TargetSymbol(template.Root) is not null);
        ILookup<ISymbol, BoundTemplate> members = templates[true].ToLookup(static template => TargetSymbol(template.Root)!, DeclarationComparer.s_shared);
        bool typeConversions = !templates[false].Any(static template => template.Root is IConversionOperation { Type: ITypeParameterSymbol });
        ILookup<(OperationKind, BinaryOperatorKind, SpecialType, int), BoundTemplate> shapes = templates[false].ToLookup(template => KeyOf(template.Root, typeConversions));
        bool needsConstant = templates[false].All(static template => HasConstantOperand(template.Root) && Combination.Of(template.Root) is null or { Terms.Length: 1 });
        IEnumerable<BoundTemplate> TemplatesFor(IOperation operation)
            => TargetSymbol(operation) is { } target ? members[target] : shapes[KeyOf(operation, typeConversions)];
        IEnumerable<Diagnostic> Find(IEnumerable<BoundTemplate> candidates, IOperation operation, CancellationToken cancellation)
            => operation is { ConstantValue.HasValue: false, IsImplicit: false } && operation.Type is not IErrorTypeSymbol
                && candidates.Select(template => template.Find(operation, host, cancellation)).FirstOrDefault(static finding => finding is not null) is { } finding
                && !(ExplicitParent(operation) is IUnaryOperation { IsImplicit: false, ConstantValue.HasValue: false } parent
                    && TemplatesFor(parent).Any(template => template.Covers(parent, finding.Descriptor)))
                    ? [finding]
                    : [];

        return [
            .. members.Select(rows => new AnalyzerAction.MemberReference([rows.Key], (operation, analysis) => Find(rows, operation, analysis.CancellationToken))),
            new AnalyzerAction.Operation([.. templates[false].SelectMany(static template => KindsOf(template.Root)).Distinct()], (operation, analysis)
                => TargetSymbol(operation) is null && (!needsConstant || HasConstantOperand(operation)) && !IsCombinationOperand(operation)
                    ? Find(shapes[KeyOf(operation, typeConversions)], operation, analysis.CancellationToken)
                    : []),
        ];
    }

    private static IEnumerable<OperationKind> KindsOf(IOperation root) => Combination.OperatorOf(root) is BinaryOperatorKind.Add ? [OperationKind.Binary, OperationKind.Unary] : [root.Kind];

    private static bool HasConstantOperand(IOperation operation)
        => operation switch {
            IBinaryOperation { LeftOperand.ConstantValue.HasValue: true } or IBinaryOperation { RightOperand.ConstantValue.HasValue: true } => true,
            IBinaryOperation => false,
            IUnaryOperation { Operand: var operand } => HasConstantOperand(SkipConversions(operand)),
            _ => true,
        };

    private static bool IsCombinationOperand(IOperation operation)
        => Combination.OperatorOf(operation) is { } combining && operation.Parent is { ConstantValue.HasValue: false } parent
            && Combination.OperatorOf(parent) == combining && SymbolEqualityComparer.Default.Equals(parent.Type, operation.Type);

    private static (OperationKind Kind, BinaryOperatorKind Operator, SpecialType Type, int Width) KeyOf(IOperation operation, bool typeConversions)
        => Combination.OperatorOf(operation) is { } combining
            ? (OperationKind.Binary, combining, operation.Type?.SpecialType ?? SpecialType.None, 0)
            : operation is IBinaryOperation binary && BoundTemplate.NormalizeComparison(binary) is { Kind: var comparison }
                ? (OperationKind.Binary, comparison, SpecialType.None, 2)
            : typeConversions && operation is IConversionOperation
                ? (OperationKind.Conversion, BinaryOperatorKind.None, operation.Type?.SpecialType ?? SpecialType.None, 1)
            : (operation.Kind, BinaryOperatorKind.None, SpecialType.None, operation.ChildOperations.Count);
}
