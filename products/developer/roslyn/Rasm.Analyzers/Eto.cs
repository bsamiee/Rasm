using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedFontAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor Rule = new(
        "RASM2201",
        "Cached system font disposed, read it without a release",
        "`{0}` disposes the font `SystemFonts.{1}` caches for every caller, read it without a release",
        Categories.Eto,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`SystemFonts` fonts reach no `Dispose` call, `using`, or LanguageExt `use`, as Eto returns one cached instance to every caller.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
            if (types.GetOrCreateTypeByMetadataName("Eto.Drawing.SystemFonts") is not { } fonts
                || Declared(start.Compilation, "M:System.IDisposable.Dispose").FirstOrDefault() is not { } dispose) return;
            ImmutableArray<IMethodSymbol> uses = [.. Members(types.GetOrCreateTypeByMetadataName("LanguageExt.Prelude"), "use").Where(static method => method.Parameters.Length is 1)];
            ImmutableArray<IMethodSymbol> lifts = Members(types.GetOrCreateTypeByMetadataName("LanguageExt.IO"), "lift", "pure");
            ControlFlow flow = ControlFlow.For(start.Compilation);
            IEnumerable<IOperation> Disposed(IOperation operation) =>
                operation switch {
                    IInvocationOperation { Instance: { } receiver } call when Implements(call.TargetMethod, dispose) => [receiver],
                    IMethodReferenceOperation { Instance: { } receiver } group when Implements(group.Method, dispose) => [receiver],
                    IInvocationOperation call when Among(call.TargetMethod, uses) => [call.Arguments[0].Value],
                    IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => group.Descendants().OfType<IVariableInitializerOperation>().Select(static initializer => initializer.Value),
                    IUsingOperation scope => [scope.Resources],
                    IUsingDeclarationOperation declared => declared.Descendants().OfType<IVariableInitializerOperation>().Select(static initializer => initializer.Value),
                    _ => [],
                };
            IEnumerable<IInvocationOperation> Cached(IOperation disposed, CancellationToken token) =>
                ControlFlow.Trace<ControlFlow.Value, IInvocationOperation>([ControlFlow.At(disposed)], current => current.Operation switch {
                    IInvocationOperation call when Same(call.TargetMethod.ContainingType, fonts) => ([], [call]),
                    IInvocationOperation call when Among(call.TargetMethod, lifts) => ([current.With(call.Arguments[0].Value)], []),
                    IAnonymousFunctionOperation function when Sole(function.Body) is { } made => ([ControlFlow.At(made)], []),
                    _ => (flow.Sources(current, token).Where(static source => source.HasValue).Select(static source => source.Value), []),
                }, depthFirst: false, token);
            Report<IOperation>(start, [OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Using, OperationKind.UsingDeclaration], (operation, analysis) =>
                from disposed in Disposed(operation)
                from cached in Cached(disposed, analysis.CancellationToken).Take(1)
                select Diagnostic.Create(Rule, disposed.Syntax.GetLocation(), disposed.Syntax, cached.TargetMethod.Name));
        });
    }
}
