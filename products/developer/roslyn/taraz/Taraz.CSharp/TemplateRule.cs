using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.CSharp;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TemplateRule() : TemplateAnalyzer(
    Descriptors.IndexedIter, Descriptors.WrappedAction, Descriptors.ClockProjection, Descriptors.DegreesToRadians, Descriptors.RadiansToDegrees, Descriptors.Fill);
