using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class TemplateRows {
    private const string Imports = """
        global using System; global using System.Collections.Generic; global using System.Collections.Immutable; global using System.IO;
        global using System.Linq; global using System.Threading; global using System.Threading.Tasks;
        """;

    internal static readonly ImmutableArray<SyntaxTree> s_trees = [
        CSharpSyntaxTree.ParseText(Imports, new CSharpParseOptions(LanguageVersion.Preview), cancellationToken: CancellationToken.None),
        .. typeof(TemplateRows).Assembly.GetManifestResourceNames().Where(static name => name.EndsWith(".cs", StringComparison.Ordinal)).OrderBy(static name => name, StringComparer.Ordinal).Select(Parsed),
    ];

    internal static readonly ImmutableArray<(MethodDeclarationSyntax Method, DiagnosticDescriptor Rule)> s_rows = [
        .. from tree in s_trees
           from method in tree.GetRoot(CancellationToken.None).DescendantNodes().OfType<MethodDeclarationSyntax>()
           where method.AttributeLists.Any()
           select (method, Described(method)),
    ];

    private static SyntaxTree Parsed(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return CSharpSyntaxTree.ParseText(SourceText.From(stream), new CSharpParseOptions(LanguageVersion.Preview), name, CancellationToken.None);
    }

    private static DiagnosticDescriptor Described(MethodDeclarationSyntax method)
        => method.AttributeLists[0].Attributes[0].ArgumentList!.Arguments is [{ Expression: LiteralExpressionSyntax id }, { Expression: LiteralExpressionSyntax reason }]
            ? RulePages.Template(id.Token.ValueText, reason.Token.ValueText, method.SyntaxTree.FilePath, method.GetLocation().GetLineSpan().StartLinePosition.Line + 1)
            : throw new InvalidOperationException(method.Identifier.ValueText);
}
