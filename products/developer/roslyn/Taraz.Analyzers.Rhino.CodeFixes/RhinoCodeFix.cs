using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Taraz.Analyzers.CodeFixes;

namespace Taraz.Analyzers.Rhino.CodeFixes;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(RhinoCodeFix))]
public sealed class RhinoCodeFix() : RuleCodeFix(typeof(Descriptors));
