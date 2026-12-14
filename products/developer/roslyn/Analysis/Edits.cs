using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Edit(TextSpan Target, string Text, ImmutableArray<TextSpan> Spans) {
    internal const char First = '\uE000';

    internal const char Next = '\uF8FF';

    internal static Diagnostic Report(DiagnosticDescriptor rule, Location site, Location target, FormattableString replacement, params object?[] arguments)
        => Report(rule, site, [(target, replacement)], arguments);

    internal static Diagnostic Report(DiagnosticDescriptor rule, Location site, ImmutableArray<(Location Target, FormattableString Replacement)> edits, params object?[] arguments) {
        ImmutableArray<Location> held = [
            .. edits.SelectMany(static edit => edit.Replacement.GetArguments().Select(Node).OfType<SyntaxNode>().Select(static operand => operand.GetLocation()).Prepend(edit.Target)).Distinct(),
        ];
        return Diagnostic.Create(
            rule, site, held,
            ImmutableDictionary<string, string?>.Empty.Add(nameof(Edit), string.Join(Next.ToString(), edits.Select(edit =>
                Marked(held, edit.Target) + string.Format(CultureInfo.InvariantCulture, edit.Replacement.Format, [
                    .. edit.Replacement.GetArguments().Select(argument => argument switch {
                        _ when Node(argument) is { } operand => Marked(held, operand.GetLocation()),
                        ITypeSymbol type => type.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat),
                        _ => argument,
                    }),
                ])))), arguments);
    }

    internal static ImmutableArray<Edit> Read(Diagnostic diagnostic) {
        ImmutableArray<TextSpan> spans = [.. diagnostic.AdditionalLocations.Select(static location => location.SourceSpan)];
        return diagnostic.Properties.TryGetValue(nameof(Edit), out string? text) && text is not null
            ? [.. text.Split(Next).Select(edit => new Edit(spans[edit[0] - First], edit[1..], spans))]
            : [];
    }

    private static string Marked(ImmutableArray<Location> held, Location location) => ((char)(First + held.IndexOf(location))).ToString();

    private static SyntaxNode? Node(object? argument) => argument as SyntaxNode ?? (argument as IOperation)?.Syntax;
}
