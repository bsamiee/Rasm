using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Rhino.Geometry;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class VectorAngleRule() : CompilationStartAnalyzer(Descriptors.VectorAngle) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Members("M:Rhino.Geometry.Vector3d.VectorAngle(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)", "F:Rhino.RhinoMath.UnsetValue")
            is not [IMethodSymbol angle, IFieldSymbol { ConstantValue: double unset }]) return [];

        ImmutableArray<ISymbol> unitize = host.Members("M:Rhino.Geometry.Vector3d.Unitize");
        ImmutableArray<ISymbol> products = host.Members(
            "M:Rhino.Geometry.Vector3d.op_Multiply(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)",
            "M:Rhino.Geometry.Vector3d.Multiply(Rhino.Geometry.Vector3d,Rhino.Geometry.Vector3d)");
        ImmutableArray<ISymbol> clamps = host.Members(
            "M:System.Math.Clamp(System.Double,System.Double,System.Double)", "M:System.Double.Clamp(System.Double,System.Double,System.Double)");
        ImmutableArray<ISymbol> inverseCosines = host.Members("M:System.Math.Acos(System.Double)", "M:System.Double.Acos(System.Double)");

        ILocalSymbol? Unitized(IOperation value)
            => value is IInvocationOperation { Instance: ILocalReferenceOperation copy } call && IsOneOf(call.TargetMethod, unitize) ? copy.Local : null;

        bool DotProduct(IOperation value, ILocalSymbol first, ILocalSymbol second)
            => IsOneOf(TargetSymbol(value), products) && value switch {
                IBinaryOperation { LeftOperand: var left, RightOperand: var right } => IsSame(Variable(left), first) && IsSame(Variable(right), second),
                IInvocationOperation call when Argument(call, 0) is { } a && Argument(call, 1) is { } b => IsSame(Variable(a), first) && IsSame(Variable(b), second),
                _ => false,
            };

        return [
            new AnalyzerAction.MemberReference(inverseCosines, (operation, analysis)
                => operation is IInvocationOperation {
                    Arguments: [{ Value: IInvocationOperation clamp }],
                    Parent: IConditionalOperation { Condition: IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null } both, WhenFalse: { } failure } choice,
                } && choice.WhenTrue == operation && failure.ConstantValue is { HasValue: true, Value: double value } && value.Equals(unset) && IsOneOf(clamp.TargetMethod, clamps)
                    && Argument(clamp, 1) is { } lower && ConstantNumber(lower) is -1d && Argument(clamp, 2) is { } upper && ConstantNumber(upper) is 1d
                    && Unitized(both.LeftOperand) is { } first && Unitized(both.RightOperand) is { } second && !IsSame(first, second)
                    && Argument(clamp, 0) is { } dot && DotProduct(dot, first, second) && !IsCapturedAsSyntax(choice, host)
                    && Replacement(choice, first, second, angle, analysis.CancellationToken) is { } finding
                    ? [finding] : []),
        ];
    }

    // --- [REPLACEMENT]

    private static Diagnostic? Replacement(IConditionalOperation choice, ILocalSymbol first, ILocalSymbol second, IMethodSymbol angle, CancellationToken token) {
        static IVariableDeclaratorOperation? Declaration(IOperation statement)
            => statement is IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Symbol.RefKind: RefKind.None } declaration] }] } ? declaration : null;

        if (choice.SemanticModel is not { } model || FirstAncestor<IOperation>(choice, static step => step.Parent is IBlockOperation) is not { Parent: IBlockOperation block } statement)
            return null;

        ImmutableArray<IOperation> steps = block.Operations;
        int end = steps.IndexOf(statement);
        int start = end - (statement is IExpressionStatementOperation ? 3 : 2);
        return start >= 0 && Declaration(steps[start]) is { Symbol: var left, Initializer.Value: var a } && IsSame(first, left)
            && Declaration(steps[start + 1]) is { Symbol: var right, Initializer.Value: var b } && IsSame(second, right)
            && !b.DescendantsAndSelf().Any(part => IsSame(Variable(part), first)) ? statement switch {
                IReturnOperation { Kind: OperationKind.Return, ReturnedValue: { } returned } when SkipConversions(returned) == choice => Render(result: null),
                IExpressionStatementOperation { Operation: ISimpleAssignmentOperation { Target: ILocalReferenceOperation destination, Value: var assigned } }
                    when assigned == choice && Declaration(steps[end - 1]) is { Initializer: null } local && IsSame(destination.Local, local.Symbol) => Render(local),
                _ when Declaration(statement) is { Initializer.Value: var initial } local && initial == choice => Render(local),
                _ => null,
            } : null;

        static string SingleLine(string text) => string.Join(" ", text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));

        Diagnostic? Render(IVariableDeclaratorOperation? result) {
            bool nextReturns = result is not null && IsSame(result.Symbol.Type, angle.ReturnType)
                && end + 1 < steps.Length && steps[end + 1] is IReturnOperation { Kind: OperationKind.Return, ReturnedValue: { } read }
                && IsSame(Variable(SkipConversions(read)), result.Symbol);
            ImmutableHashSet<ISymbol> remaining = [
                with(SymbolEqualityComparer.Default),
                .. steps.Where((_, index) => index < start || index > end + (nextReturns ? 1 : 0))
                    .SelectMany(static step => step.DescendantsAndSelf()).Select(Variable).OfType<ISymbol>(),
            ];
            if (remaining.Contains(first) || remaining.Contains(second)) return null;

            bool fold = nextReturns && result is not null && !remaining.Contains(result.Symbol);
            ImmutableArray<IOperation> sites = steps.Slice(start, end - start + (fold ? 2 : 1));
            SyntaxNode target = sites[0].Syntax;
            Edit.Replacement? edit = result is null || fold ? Edits.Replace(target, $"return {angle.ContainingType}.{angle}({a}, {b});")
                : result.Syntax is VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax declaration } local
                    ? Edits.Replace(target, $"{declaration.Type} {local.Identifier} = {angle.ContainingType}.{angle}({a}, {b});") : null;
            if (edit is null) return null;

            string display = TextChanges.Expand(TextChanges.Render(edit, token).NewText ?? "", Edit.Type, [angle.ContainingType.ToMinimalDisplayString(model, target.SpanStart)]);
            return Descriptors.VectorAngle.With(Location.Create(target.SyntaxTree, TextSpan.FromBounds(target.SpanStart, sites[^1].Syntax.Span.End)), model,
                [edit, .. sites.Skip(1).Select(site => Edits.Remove(site.Syntax, token))], token, SingleLine(string.Join(" ", sites.Select(static site => site.Syntax))), SingleLine(display));
        }
    }
}
