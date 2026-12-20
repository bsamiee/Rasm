using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TemplateReplacement(IMethodSymbol owner, IAnonymousFunctionOperation lambda, CancellationToken token) {
    private readonly record struct Slot(TextSpan Span, int Parameter, int DotLength, ITypeSymbol? Type);

    internal IMethodSymbol Owner { get; } = owner;

    private readonly (SourceText Text, ImmutableArray<Slot> Slots, ImmutableDictionary<int, int?> Positions) _body = Compile(lambda, token);

    private readonly bool _isExpression = lambda.Syntax is LambdaExpressionSyntax { ExpressionBody: not null };

    private readonly ImmutableArray<ISymbol> _referencedMembers = [
        .. lambda.Body.Descendants().Select(TargetSymbol).OfType<ISymbol>().Where(static member => member is not IMethodSymbol { MethodKind: MethodKind.DelegateInvoke })
            .Select(OriginalDeclaration).Distinct(SymbolEqualityComparer.Default),
    ];

    internal (bool Complete, ImmutableDictionary<int, int> Eager) Evaluation(IAnonymousFunctionOperation pattern) {
        ImmutableDictionary<int, int?> inputs = Positions(Uses(pattern));
        return (_body.Positions.Keys.All(inputs.ContainsKey),
            _body.Positions.Where(pair => pair.Value is not null && inputs.TryGetValue(pair.Key, out int? position) && position is not null)
                .ToImmutableDictionary(static pair => pair.Key, static pair => pair.Value.GetValueOrDefault()));
    }

    internal bool HasOperands(Bindings match) => _body.Positions.Keys.All(match.Operands.ContainsKey);

    private static IEnumerable<IParameterReferenceOperation> Uses(IAnonymousFunctionOperation function)
        => function.Body.Descendants().OfType<IParameterReferenceOperation>().Where(reference => IsSame(reference.Parameter.ContainingSymbol, function.Symbol));

    private static ImmutableDictionary<int, int?> Positions(IEnumerable<IParameterReferenceOperation> uses)
        => uses.GroupBy(static use => use.Parameter.Ordinal).ToImmutableDictionary(static group => group.Key, static int? (group)
            => group.Count() is 1 && group.First() is var use && !Iterate<IOperation>(use, static part => part.Parent)
                .TakeWhile(part => part is not IAnonymousFunctionOperation function || !IsSame(function.Symbol, use.Parameter.ContainingSymbol))
                .Any(static part => part is IAnonymousFunctionOperation or ILocalFunctionOperation or (ILoopOperation and not IForEachLoopOperation) || IsConditionallyEvaluated(part))
                ? use.Syntax.SpanStart : null);

    private static (SourceText Text, ImmutableArray<Slot> Slots, ImmutableDictionary<int, int?> Positions) Compile(IAnonymousFunctionOperation lambda, CancellationToken token) {
        SyntaxNode body = ((LambdaExpressionSyntax)lambda.Syntax).Body;
        SemanticModel? model = lambda.SemanticModel;
        TextSpan Relative(SyntaxNode node) => new(node.SpanStart - body.SpanStart, node.Span.Length);
        ImmutableArray<IParameterReferenceOperation> uses = [.. Uses(lambda)];
        IEnumerable<Slot> operands =
            from reference in uses
            let use = reference.Syntax
            let dot = use.Parent is MemberAccessExpressionSyntax member && member.Expression == use
                && model?.GetSymbolInfo(member, token).Symbol is not null and not (IMethodSymbol { IsExtensionMethod: true } or { ContainingType.IsExtension: true })
                ? member.Name.SpanStart - use.Span.End : 0
            select new Slot(Relative(use), reference.Parameter.Ordinal, dot, Type: null);
        IEnumerable<Slot> types =
            from name in body.DescendantNodesAndSelf(node => node is not SimpleNameSyntax || model?.GetSymbolInfo(node, token).Symbol is not ITypeSymbol).OfType<SimpleNameSyntax>()
            where !name.IsVar && !(name.Parent is MemberAccessExpressionSyntax access && access.Name == name)
            let type = model?.GetSymbolInfo(name, token).Symbol as ITypeSymbol
            where type is not null
            select new Slot(Relative(name), -1, 0, type);
        return (body.SyntaxTree.GetText(token).GetSubText(body.Span), [.. operands.Concat(types).OrderBy(static slot => slot.Span)], Positions(uses));
    }

    // --- [RENDERING]

    internal (Edit.Replacement Edit, string Display) Render(
        SyntaxNode site, SemanticModel model, Bindings match, string prefix = "", SyntaxNode? declaredType = null, string suffix = "") {
        (TextSpan Span, string Text, string Display, Location? Operand, ITypeSymbol? Type) Part(Slot slot) {
            if (slot.Type is { } type) {
                ITypeSymbol resolved = match.Substitute(type, Owner, model.Compilation);
                return (slot.Span, Edit.Type.ToString(), resolved.ToMinimalDisplayString(model, site.SpanStart), null, resolved);
            }

            Operand operand = match.Operands[slot.Parameter];
            return operand.IsImplicitThis
                ? slot.DotLength is 0 ? (slot.Span, "this", "this", null, null) : (new TextSpan(slot.Span.Start, slot.Span.Length + slot.DotLength), "", "", null, null)
                : (slot.Span, $"{operand.LambdaHead}{Edit.Operand}", $"{operand.LambdaHead}{operand.Value.Syntax}", operand.Value.Syntax.GetLocation(), null);
        }

        ImmutableArray<(TextSpan Span, string Text, string Display, Location? Operand, ITypeSymbol? Type)> parts = [.. _body.Slots.Select(Part)];
        string Write(bool display, ImmutableArray<TextSpan> grouped)
            => _body.Text.WithChanges(parts.Select(part => {
                string text = display ? part.Display : part.Text;
                return new TextChange(part.Span, grouped.Contains(part.Span) ? $"({text})" : text);
            })).ToString();

        string body = Write(display: true, []);
        SyntaxNode parsed = _isExpression ? SyntaxFactory.ParseExpression(body) : SyntaxFactory.ParseStatement(body);
        ImmutableArray<TextSpan> parentheses = [
            .. from placement in TextChanges.Place(parts.Select(static part => (part, part.Span, part.Display.Length)))
               where placement.Item.Operand is not null && !parsed.DescendantNodesAndSelf(placement.Span).Any(node => node.Span == placement.Span)
               select placement.Item.Span,
        ];
        return (
            new(site.GetLocation(), (declaredType is null ? prefix : $"{Edit.Operand}{prefix}") + Write(display: false, parentheses) + suffix,
                [.. declaredType is null ? [] : new[] { declaredType.GetLocation() }, .. parts.Select(static part => part.Operand).OfType<Location>()]) {
                Members = _referencedMembers,
                Types = [.. parts.Select(static part => part.Type).OfType<ITypeSymbol>()],
            },
            $"{declaredType}{prefix}{(parentheses.IsEmpty ? body : Write(display: true, parentheses))}{suffix}");
    }
}
