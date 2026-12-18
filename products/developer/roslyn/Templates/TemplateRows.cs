using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TemplateRows {
    private static readonly CSharpParseOptions s_options = new(LanguageVersion.Preview);

    private static readonly SourceText s_imports = SourceText.From(
        """
        global using System; global using System.Collections.Generic; global using System.Collections.Immutable; global using System.IO;
        global using System.Linq; global using System.Threading; global using System.Threading.Tasks;
        """);

    private static readonly ImmutableArray<(string Name, SourceText Text)> s_sources = [
        .. typeof(TemplateRows).Assembly.GetManifestResourceNames().Where(static name => name.EndsWith(".cs", StringComparison.Ordinal)).Select(static name => (name, Read(name))),
    ];

    internal static Compilation Compiled(CompilationStart host, CancellationToken token) {
        Compilation rows = host.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees([
            CSharpSyntaxTree.ParseText(s_imports, s_options, cancellationToken: token),
            .. s_sources.Select(source => CSharpSyntaxTree.ParseText(source.Text, s_options, source.Name, token)),
        ]);
        return rows.RemoveSyntaxTrees(rows.SyntaxTrees.Skip(1).Where(tree => {
            SemanticModel model = rows.GetSemanticModel(tree);
            return tree.GetCompilationUnitRoot(token).Usings.Any(import =>
                import.Name is not { } name || model.GetSymbolInfo(name, token).Symbol is null or IErrorTypeSymbol);
        }));
    }

    internal static IEnumerable<BoundTemplate> Bound(CompilationStart host, CancellationToken token) {
        Compilation compiled = Compiled(host, token);
        return from tree in compiled.SyntaxTrees
               let model = compiled.GetSemanticModel(tree)
               from method in tree.GetRoot(token).DescendantNodes().OfType<MethodDeclarationSyntax>()
               let owner = model.GetDeclaredSymbol(method, token)
               where owner is not null
               from attribute in owner.GetAttributes()
               where attribute.AttributeClass is { } marker && IsInSource(marker)
               from argument in attribute.ConstructorArguments
               let rule = argument.Value is string id ? host.Descriptor(id) : null
               where rule is not null
               from element in (method.ExpressionBody?.Expression as CollectionExpressionSyntax)?.Elements.OfType<ExpressionElementSyntax>() ?? []
               let forms = (element.Expression as BaseObjectCreationExpressionSyntax)?.ArgumentList?.Arguments
                   .Select(item => model.GetOperation(item.Expression, token) as IAnonymousFunctionOperation).ToImmutableArray() ?? []
               let wanted = forms.FirstOrDefault()
               where wanted is not null && BoundTemplate.Resolved(wanted)
               from written in forms.Skip(1).OfType<IAnonymousFunctionOperation>()
               where BoundTemplate.Resolved(written)
               let template = new BoundTemplate(rule, owner, written, wanted)
               where template.Complete
               select template;
    }

    private static SourceText Read(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return SourceText.From(stream);
    }
}
