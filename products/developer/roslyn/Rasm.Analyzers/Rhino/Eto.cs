using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Rasm.Analyzers.Code;

namespace Rasm.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedInstanceAnalyzer() : RasmAnalyzer(Descriptors.CachedInstance) {
    private static readonly ImmutableArray<string> s_caches = ["Eto.Drawing.SystemFonts", "Eto.Drawing.Fonts", "Eto.Drawing.Brushes", "Eto.Drawing.Pens", "Eto.Drawing.SystemIcons", "Eto.Forms.Cursors"];

    protected override void Start(CompilationStartAnalysisContext start) {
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
            select Diagnostic.Create(Descriptors.CachedInstance, disposed.Syntax.GetLocation(), disposed.Syntax, Label(cached)));
    }
}
