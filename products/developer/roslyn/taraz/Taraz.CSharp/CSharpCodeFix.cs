using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;

namespace Taraz.CSharp;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(CSharpCodeFix))]
public sealed class CSharpCodeFix() : TextChangeCodeFixProvider();
