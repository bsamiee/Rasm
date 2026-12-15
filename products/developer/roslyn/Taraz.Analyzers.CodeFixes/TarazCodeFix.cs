using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;

namespace Taraz.Analyzers.CodeFixes;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(TarazCodeFix))]
public sealed class TarazCodeFix() : RuleCodeFix(typeof(Descriptors));
