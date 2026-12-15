using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CodeFixes;
using Taraz.Analyzers.Rhino.CodeFixes;

namespace Taraz.Analyzers.Tests.Verifiers;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class CSharpCodeFixTest<TRule> : CSharpAnalyzerTest<TRule>
    where TRule : AnalyzerReference, new() {
    private static readonly bool s_compilationEnd = new TRule().GetAnalyzersForAllLanguages().SelectMany(static analyzer => analyzer.SupportedDiagnostics)
        .Any(static rule => rule.CustomTags.Contains(WellKnownDiagnosticTags.CompilationEnd, StringComparer.Ordinal));

    public CSharpCodeFixTest() {
        CodeActionValidationMode = CodeActionValidationMode.Full;
        CodeFixTestBehaviors = s_compilationEnd ? CodeFixTestBehaviors.SkipLocalDiagnosticCheck : CodeFixTestBehaviors.None;
    }

    protected override IEnumerable<CodeFixProvider> GetCodeFixProviders() => [new TarazCodeFix(), new RhinoCodeFix()];
}

public abstract class CSharpCodeFixVerifier<TRule> : RuleVerifier<TRule, CSharpCodeFixTest<TRule>>
    where TRule : AnalyzerReference, new() {
    protected static Task VerifyCodeFixAsync(string source, string fixedSource)
        => VerifyCodeFixAsync(source, [], fixedSource);

    protected static Task VerifyCodeFixAsync(string source, DiagnosticResult[] expected, string fixedSource)
        => VerifyAsync(new() { TestCode = source, FixedCode = fixedSource }, expected);

    protected static Task VerifyUnfixedAsync(string source, params DiagnosticResult[] expected) {
        CSharpCodeFixTest<TRule> test = new() { TestCode = source, FixedCode = source };
        test.CodeFixTestBehaviors |= CodeFixTestBehaviors.SkipFixAllCheck;
        return VerifyAsync(test, expected);
    }
}
