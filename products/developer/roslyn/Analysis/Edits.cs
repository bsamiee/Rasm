using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Edit(TextSpan Target, string Text, ImmutableArray<TextSpan> Operands) {
    internal const char First = '';

    internal static Diagnostic Report(DiagnosticDescriptor rule, Location site, Location target, FormattableString replacement, params object?[] arguments) {
        ImmutableArray<SyntaxNode> operands = [.. replacement.GetArguments().Select(Node).OfType<SyntaxNode>().Distinct()];
        return Diagnostic.Create(
            rule, site, [target, .. operands.Select(static operand => operand.GetLocation())],
            ImmutableDictionary<string, string?>.Empty.Add(nameof(Edit), string.Format(CultureInfo.InvariantCulture, replacement.Format, [
                .. replacement.GetArguments().Select(argument => argument switch {
                    _ when Node(argument) is { } operand => (char)(First + operands.IndexOf(operand)),
                    ITypeSymbol type => type.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat),
                    _ => argument,
                }),
            ])), arguments);
    }

    internal static Edit? Read(Diagnostic diagnostic)
        => diagnostic.Properties.TryGetValue(nameof(Edit), out string? text) && text is not null && diagnostic.AdditionalLocations is [var target, ..]
            ? new(target.SourceSpan, text, [.. diagnostic.AdditionalLocations.Skip(1).Select(static operand => operand.SourceSpan)])
            : null;

    private static SyntaxNode? Node(object? argument) => argument as SyntaxNode ?? (argument as IOperation)?.Syntax;
}
