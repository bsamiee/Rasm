using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedInstanceAnalyzer : DiagnosticAnalyzer {

    private static readonly ImmutableArray<string> s_caches = ["Eto.Drawing.SystemFonts", "Eto.Drawing.Fonts", "Eto.Drawing.Brushes", "Eto.Drawing.Pens", "Eto.Drawing.SystemIcons", "Eto.Forms.Cursors"];

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM2201",
        "Cached Eto instance disposed, read it without a release",
        "`{0}` disposes the instance `{1}` caches for every caller, read it without a release",
        Categories.Eto,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Fonts, brushes, pens, cursors, and icons from `SystemFonts`, `Fonts`, `Brushes`, `Pens`, `Cursors`, and `SystemIcons` reach no `Dispose` call, `using`, or LanguageExt `use`, as Eto returns one cached instance to every caller.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
            ImmutableArray<INamedTypeSymbol> caches = [.. s_caches.Select(types.GetOrCreateTypeByMetadataName).OfType<INamedTypeSymbol>()];
            if (caches.IsEmpty || Declared(start.Compilation, "M:System.IDisposable.Dispose").FirstOrDefault() is not { } dispose) return;
            LanguageExtTypes languageExt = LanguageExtTypes.For(start.Compilation);
            ImmutableArray<IMethodSymbol> uses = [.. Members(languageExt.Prelude, "use").Where(static method => method.Parameters.Length is 1)];
            ImmutableArray<IMethodSymbol> lifts = Members(languageExt.IOModule, "lift", "pure");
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
            IEnumerable<ISymbol> Cached(IOperation disposed, CancellationToken token) =>
                ControlFlow.Trace<ControlFlow.Value, ISymbol>([ControlFlow.At(disposed)], current => current.Operation switch {
                    var read when Target(read) is { } member && Among(member.ContainingType, caches) && read.Type?.FindImplementationForInterfaceMember(dispose) is not null => ([], [member]),
                    IInvocationOperation call when Among(call.TargetMethod, lifts) => ([current.With(call.Arguments[0].Value)], []),
                    IAnonymousFunctionOperation function when Sole(function.Body) is { } made => ([ControlFlow.At(made)], []),
                    _ => (flow.Sources(current, token).Where(static source => source.HasValue).Select(static source => source.Value), []),
                }, depthFirst: false, token);
            Report<IOperation>(start, [OperationKind.Invocation, OperationKind.MethodReference, OperationKind.Using, OperationKind.UsingDeclaration], (operation, analysis) =>
                from disposed in Disposed(operation)
                from cached in Cached(disposed, analysis.CancellationToken).Take(1)
                select Diagnostic.Create(s_rule, disposed.Syntax.GetLocation(), disposed.Syntax, Label(cached)));
        });
    }
}
