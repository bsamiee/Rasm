using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp)]
public sealed class EscapeCharacterCodeFix() : RasmCodeFix((
    "RASM3116",
    static (_, _) => @"Write `\e`",
    static async (document, diagnostics, cancellation) => {
        SourceText text = await document.GetTextAsync(cancellation).ConfigureAwait(false);
        SyntaxNode root = (await document.GetSyntaxRootAsync(cancellation).ConfigureAwait(false))!;
        SemanticModel model = (await document.GetSemanticModelAsync(cancellation).ConfigureAwait(false))!;
        return document.WithText(text.WithChanges(diagnostics.Select(diagnostic => diagnostic.Location.SourceSpan switch {
            var escape when text[escape.Start] is '\\' => new TextChange(escape, @"\e"),
            var value => new TextChange(value, model.GetTypeInfo(Site(root, diagnostic.Location), cancellation).Type?.SpecialType is SpecialType.System_String ? "\"\\e\"" : @"'\e'"),
        })));
    }));

[ExportCodeFixProvider(LanguageNames.CSharp)]
public sealed class TrailingCommaCodeFix() : RasmCodeFix((
    "RASM3117",
    static (_, _) => "Place the trailing comma the list's lines call for",
    static async (document, diagnostics, cancellation) =>
        document.WithText((await document.GetTextAsync(cancellation).ConfigureAwait(false))
            .WithChanges(diagnostics.Select(static diagnostic => new TextChange(diagnostic.Location.SourceSpan, diagnostic.Location.SourceSpan.IsEmpty ? "," : ""))))));
