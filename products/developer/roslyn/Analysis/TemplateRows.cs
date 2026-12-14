using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

/// <summary>Templates embedded in the assembly, parsed once per process.</summary>
internal static class TemplateRows {
    private const string Imports = """
        global using System; global using System.Collections.Generic; global using System.Collections.Immutable; global using System.IO;
        global using System.Linq; global using System.Threading; global using System.Threading.Tasks;
        """;

    internal static readonly ImmutableArray<SyntaxTree> s_trees = [
        CSharpSyntaxTree.ParseText(Imports, new CSharpParseOptions(LanguageVersion.Preview)),
        .. typeof(TemplateRows).Assembly.GetManifestResourceNames().Where(static name => name.EndsWith(".cs", StringComparison.Ordinal)).OrderBy(static name => name, StringComparer.Ordinal).Select(Parsed),
    ];

    internal static readonly ImmutableArray<(MethodDeclarationSyntax Method, DiagnosticDescriptor Rule)> s_rows = [
        .. from tree in s_trees
           from method in tree.GetRoot().DescendantNodes().OfType<MethodDeclarationSyntax>()
           where method.AttributeLists.Count > 0
           select (method, Described(method)),
    ];

    private static SyntaxTree Parsed(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return CSharpSyntaxTree.ParseText(SourceText.From(stream), new CSharpParseOptions(LanguageVersion.Preview), name);
    }

    private static DiagnosticDescriptor Described(MethodDeclarationSyntax method)
        => RulePages.Template(
            ((LiteralExpressionSyntax)method.AttributeLists[0].Attributes[0].ArgumentList!.Arguments[0].Expression).Token.ValueText,
            string.Join(" ", method.GetLeadingTrivia().Select(static trivia => trivia.GetStructure()).OfType<DocumentationCommentTriviaSyntax>().SelectMany(static comment => comment.Content).OfType<XmlElementSyntax>()
                .SelectMany(static element => element.Content).OfType<XmlTextSyntax>().SelectMany(static text => text.TextTokens).Select(static token => token.ValueText.Trim()).Where(static line => line.Length > 0)),
            method.SyntaxTree.FilePath, method.GetLocation().GetLineSpan().StartLinePosition.Line + 1);
}
