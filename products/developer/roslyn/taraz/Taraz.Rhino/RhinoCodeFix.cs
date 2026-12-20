using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RhinoTemplateRule() : TemplateAnalyzer(Descriptors.DefinitionInUse);

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(RhinoCodeFix))]
public sealed class RhinoCodeFix() : TextChangeCodeFixProvider();
