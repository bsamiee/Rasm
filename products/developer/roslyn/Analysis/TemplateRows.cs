using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class TemplateRows {
    private static readonly CSharpParseOptions s_options = new(LanguageVersion.Preview);

    private readonly SyntaxTree _imports = CSharpSyntaxTree.ParseText(
        """
        global using System; global using System.Collections.Generic; global using System.Collections.Immutable; global using System.IO;
        global using System.Linq; global using System.Threading; global using System.Threading.Tasks;
        """,
        s_options, cancellationToken: CancellationToken.None);

    private readonly ImmutableArray<SyntaxTree> _trees = [
        .. typeof(TemplateRows).Assembly.GetManifestResourceNames().Where(static name => name.EndsWith(".cs", StringComparison.Ordinal)).Select(Parsed),
    ];

    internal IEnumerable<Template> Bound(Host host, ImmutableArray<DiagnosticDescriptor> rules) {
        ImmutableArray<SyntaxTree> trees = [
            .. _trees.Where(tree => tree.GetCompilationUnitRoot(CancellationToken.None).Usings.All(import => !host.Members($"N:{import.Name?.ToString()}").IsEmpty)),
        ];
        Compilation compilation = host.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees(trees.Add(_imports));
        return (
            from tree in trees
            let model = compilation.GetSemanticModel(tree)
            from method in tree.GetRoot(CancellationToken.None).DescendantNodes().OfType<MethodDeclarationSyntax>()
            from id in method.AttributeLists.SelectMany(static list => list.Attributes).Select(static attribute => attribute.ArgumentList?.Arguments[0].Expression)
                .OfType<LiteralExpressionSyntax>()
            let rule = rules.First(held => string.Equals(held.Id, id.Token.ValueText, StringComparison.Ordinal))
            where host.Reports(rule)
            from element in ((CollectionExpressionSyntax)method.ExpressionBody!.Expression).Elements.OfType<ExpressionElementSyntax>()
            let forms = ((BaseObjectCreationExpressionSyntax)element.Expression).ArgumentList!.Arguments.Select(static argument => argument.Expression)
                .OfType<LambdaExpressionSyntax>().ToImmutableArray()
            from written in forms.Skip(1)
            select model.GetDeclaredSymbol(method, CancellationToken.None) is { } owner
                && model.GetOperation(written, CancellationToken.None) is IAnonymousFunctionOperation function ? new Template(rule, owner, function, forms[0], model) : null)
            .OfType<Template>().Where(static template => template.Complete);
    }

    private static SyntaxTree Parsed(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return CSharpSyntaxTree.ParseText(SourceText.From(stream), s_options, name, CancellationToken.None);
    }
}
