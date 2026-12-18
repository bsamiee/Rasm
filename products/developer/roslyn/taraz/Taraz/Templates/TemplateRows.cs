using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TemplateRows {
    private static readonly CSharpParseOptions s_options = new(LanguageVersion.Preview);

    private static readonly ImmutableArray<SyntaxTree> s_trees = [
        CSharpSyntaxTree.ParseText(
            """
            global using System; global using System.Collections.Generic; global using System.Collections.Immutable; global using System.IO;
            global using System.Linq; global using System.Threading; global using System.Threading.Tasks;
            """,
            s_options, cancellationToken: CancellationToken.None),
        .. typeof(TemplateRows).Assembly.GetManifestResourceNames().Where(static name => name.EndsWith(".cs", StringComparison.Ordinal))
            .Select(static name => CSharpSyntaxTree.ParseText(Read(name), s_options, name, cancellationToken: CancellationToken.None)),
    ];

    internal static Compilation Compile(CompilationStart host, CancellationToken token) {
        Compilation rows = host.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees(s_trees);
        return rows.RemoveSyntaxTrees(rows.SyntaxTrees.Skip(1).Where(tree => {
            SemanticModel model = rows.GetSemanticModel(tree);
            return tree.GetCompilationUnitRoot(token).Usings.Any(directive =>
                directive.Name is not { } name || model.GetSymbolInfo(name, token).Symbol is null or IErrorTypeSymbol);
        }));
    }

    internal static IEnumerable<BoundTemplate> Bind(CompilationStart host, CancellationToken token) {
        Compilation compilation = Compile(host, token);
        return from tree in compilation.SyntaxTrees
               let model = compilation.GetSemanticModel(tree)
               from method in tree.GetRoot(token).DescendantNodes().OfType<MethodDeclarationSyntax>()
               let owner = model.GetDeclaredSymbol(method, token)
               where owner is not null
               from attribute in owner.GetAttributes()
               where attribute.AttributeClass is { } type && IsInSource(type)
               from argument in attribute.ConstructorArguments
               let rule = argument.Value is string id ? host.Descriptor(id) : null
               where rule is not null
               from element in (method.ExpressionBody?.Expression as CollectionExpressionSyntax)?.Elements.OfType<ExpressionElementSyntax>() ?? []
               let lambdas = (element.Expression as BaseObjectCreationExpressionSyntax)?.ArgumentList?.Arguments
                   .Select(item => model.GetOperation(item.Expression, token) as IAnonymousFunctionOperation).ToImmutableArray() ?? []
               let replacement = lambdas.FirstOrDefault()
               where replacement is not null && BoundTemplate.IsResolved(replacement)
               from pattern in lambdas.Skip(1).OfType<IAnonymousFunctionOperation>()
               where BoundTemplate.IsResolved(pattern)
               let template = new BoundTemplate(rule, owner, pattern, replacement)
               where template.IsComplete
               select template;
    }

    private static SourceText Read(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return SourceText.From(stream);
    }
}
