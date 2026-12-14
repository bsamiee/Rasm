using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Edit(TextSpan Target, string Text, ImmutableArray<TextSpan> Spans) {
    internal const char First = '\uE000';

    internal const char Next = '\uF8FF';

    internal static Diagnostic Report(DiagnosticDescriptor rule, Location site, FormattableString replacement, params object?[] arguments)
        => Report(rule, site, [(site, replacement)], arguments);

    internal static Diagnostic Report(DiagnosticDescriptor rule, Location site, Location target, FormattableString replacement, params object?[] arguments)
        => Report(rule, site, [(target, replacement)], arguments);

    internal static Diagnostic Report(DiagnosticDescriptor rule, Location site, ImmutableArray<(Location Target, FormattableString Replacement)> edits, params object?[] arguments) {
        ImmutableArray<Location> held = [
            .. edits.SelectMany(static edit => edit.Replacement.GetArguments().Select(Node).OfType<SyntaxNode>().Select(static operand => operand.GetLocation()).Prepend(edit.Target)).Distinct(),
        ];
        return Diagnostic.Create(
            rule, site, held,
            edits.IsEmpty ? ImmutableDictionary<string, string?>.Empty : ImmutableDictionary<string, string?>.Empty.Add(nameof(Edit), string.Join(Next.ToString(), edits.Select(edit =>
                Marked(held, edit.Target) + string.Format(CultureInfo.InvariantCulture, edit.Replacement.Format, [
                    .. edit.Replacement.GetArguments().Select(argument => argument switch {
                        _ when Node(argument) is { } operand => Marked(held, operand.GetLocation()),
                        ITypeSymbol type => type.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat),
                        _ => argument,
                    }),
                ])))), arguments);
    }

    internal static ImmutableArray<(Location Target, FormattableString Replacement)> Bound(IOperation site, FormattableString replacement)
        => site is { SemanticModel: { } model, Syntax: ExpressionSyntax syntax }
            && SyntaxFactory.ParseExpression(string.Format(CultureInfo.InvariantCulture, replacement.Format, [
                .. replacement.GetArguments().Select(static argument => argument switch {
                    _ when Node(argument) is { } operand => $"({operand})",
                    ITypeSymbol type => type.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat),
                    _ => argument,
                }),
            ])) is var written
            && model.GetSpeculativeSymbolInfo(syntax.SpanStart, written, SpeculativeBindingOption.BindAsExpression).Symbol is not null
            && SymbolEqualityComparer.Default.Equals(model.GetSpeculativeTypeInfo(syntax.SpanStart, written, SpeculativeBindingOption.BindAsExpression).Type, site.Type)
            ? [(syntax.GetLocation(), replacement)]
            : [];

    internal static (Location Target, FormattableString Replacement) Removed(AttributeSyntax attribute)
        => (Location.Create(attribute.SyntaxTree, attribute.Parent is AttributeListSyntax { Attributes: var held } list && held.Count > 1
            ? held.IndexOf(attribute) is > 0 and var at ? TextSpan.FromBounds(held[at - 1].Span.End, attribute.Span.End) : TextSpan.FromBounds(attribute.SpanStart, held[1].SpanStart)
            : TextSpan.FromBounds(attribute.Parent!.SpanStart, attribute.Parent.GetLastToken().GetNextToken().SpanStart)), $"");

    internal static (Location Target, FormattableString Replacement) Removed(SyntaxToken first, SyntaxToken kept)
        => (Location.Create(first.SyntaxTree!, TextSpan.FromBounds(first.SpanStart, kept.SpanStart)), $"");

    internal static FormattableString Call(IMethodSymbol extension, IOperation receiver) => $"{extension.ContainingType}.{extension.Name}({receiver})";

    internal static FormattableString Call(IOperation receiver, string name, params ImmutableArray<IOperation> arguments)
        => FormattableStringFactory.Create(
            $"{{0}}.{name}({string.Join(", ", arguments.Select(static (_, index) => $"{{{(index + 1).ToString(CultureInfo.InvariantCulture)}}}"))})", [receiver, .. arguments]);

    internal static ImmutableArray<Edit> Read(Diagnostic diagnostic) {
        ImmutableArray<TextSpan> spans = [.. diagnostic.AdditionalLocations.Select(static location => location.SourceSpan)];
        return diagnostic.Properties.TryGetValue(nameof(Edit), out string? text) && text is not null
            ? [.. text.Split(Next).Select(edit => new Edit(spans[edit[0] - First], edit[1..], spans))]
            : [];
    }

    private static string Marked(ImmutableArray<Location> held, Location location) => ((char)(First + held.IndexOf(location))).ToString();

    private static SyntaxNode? Node(object? argument) => argument as SyntaxNode ?? (argument as IOperation)?.Syntax;
}
