using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Taraz.Analyzers.CodeFixes.Code;

namespace Taraz.Analyzers.CodeFixes;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(TarazCodeFix))]
public sealed class TarazCodeFix() : RuleCodeFix(
    typeof(Descriptors),
    new Fix(Descriptors.s_singleReader, SingleReader.FoldedAsync),
    new Fix(Descriptors.s_coveredCatchAll, CatchAllArm.RemovedAsync));
