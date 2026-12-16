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

    internal static Compilation Compiled(Host host, CancellationToken token)
        => host.Compilation.RemoveAllSyntaxTrees().AddSyntaxTrees([
            CSharpSyntaxTree.ParseText(s_imports, s_options, cancellationToken: token),
            .. s_sources.Select(source => CSharpSyntaxTree.ParseText(source.Text, s_options, source.Name, token))
                .Where(tree => tree.GetCompilationUnitRoot(token).Usings.All(import => !host.Members($"N:{import.Name?.ToString()}").IsEmpty)),
        ]);

    internal static IEnumerable<Template> Bound(Host host, CancellationToken token) {
        Compilation compiled = Compiled(host, token);
        return from tree in compiled.SyntaxTrees
               from method in tree.GetRoot(token).DescendantNodes().OfType<MethodDeclarationSyntax>()
               from id in method.AttributeLists.SelectMany(static list => list.Attributes).Select(static attribute => attribute.ArgumentList?.Arguments[0].Expression)
                   .OfType<LiteralExpressionSyntax>()
               let rule = host.Descriptor(id.Token.ValueText)
               where rule is not null && host.Reports(rule, token)
               let model = compiled.GetSemanticModel(tree)
               from element in ((CollectionExpressionSyntax)method.ExpressionBody!.Expression).Elements.OfType<ExpressionElementSyntax>()
               let forms = ((BaseObjectCreationExpressionSyntax)element.Expression).ArgumentList!.Arguments.Select(static argument => argument.Expression)
                   .OfType<LambdaExpressionSyntax>().ToImmutableArray()
               from written in forms.Skip(1)
               let owner = model.GetDeclaredSymbol(method, token)
               let function = model.GetOperation(written, token) as IAnonymousFunctionOperation
               where owner is not null && function is not null
               let template = new Template(rule, owner, function, forms[0], model, token)
               where template.Complete
               select template;
    }

    private static SourceText Read(string name) {
        using Stream stream = typeof(TemplateRows).Assembly.GetManifestResourceStream(name);
        return SourceText.From(stream);
    }
}
