using System.Collections.Concurrent;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadReadAnalyzer() : RasmAnalyzer(Descriptors.UiThreadRead) {
    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        if (types.GetOrCreateTypeByMetadataName("Grasshopper2.Components.Component") is not { } component
            || Declared(start.Compilation, "M:Grasshopper2.Components.Component.Process(Grasshopper2.Components.IDataAccess)").FirstOrDefault() is not { } process
            || Declared(start.Compilation, "P:Grasshopper2.Components.Component.Threading").FirstOrDefault() is not { } threading
            || Declared(start.Compilation, "F:Grasshopper2.Components.ThreadingState.UiSingleThreaded").FirstOrDefault() is not { } single) return;
        INamedTypeSymbol? document = types.GetOrCreateTypeByMetadataName("Rhino.RhinoDoc");
        INamedTypeSymbol? application = types.GetOrCreateTypeByMetadataName("Rhino.RhinoApp");
        INamedTypeSymbol? widget = types.GetOrCreateTypeByMetadataName("Eto.Forms.Widget");
        IAssemblySymbol? interfaces = types.GetOrCreateTypeByMetadataName("Rhino.UI.Dialogs")?.ContainingAssembly;
        bool Interface(ITypeSymbol? type) => type is not null && ((widget is not null && Derives(type, widget)) || Same(type.ContainingAssembly, interfaces));
        string? Read(ISymbol member) =>
            member.ContainingType switch {
                { } owner when document is not null && Derives(owner, document) => "the Rhino document",
                { } owner when Interface(owner) => "an Eto control",
                { } owner when Same(owner, application) && Interface(member switch { IMethodSymbol method => method.ReturnType, IPropertySymbol property => property.Type, IFieldSymbol field => field.Type, _ => null }) => "a `RhinoApp` UI member",
                _ => null,
            };
        start.RegisterSymbolStartAction(symbol => {
            if (symbol.Symbol is not INamedTypeSymbol type || !Derives(type, component)) return;
            ConcurrentBag<Diagnostic> reads = [];
            ConcurrentBag<IOperation> pinned = [];
            symbol.RegisterOperationAction(analysis =>
                ((analysis.Operation, analysis.ContainingSymbol) switch {
                    (ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var written }, Value: var value } assignment, IMethodSymbol { MethodKind: MethodKind.Constructor })
                        when Same(written, threading) && Stripped(value) is IFieldReferenceOperation { Field: var state } && Same(state, single) => [assignment],
                    _ => Enumerable.Empty<IOperation>(),
                }).ToList().ForEach(pinned.Add), OperationKind.SimpleAssignment);
            symbol.RegisterOperationAction(analysis =>
                (analysis.ContainingSymbol is IMethodSymbol method && Overridden(method).Any(held => Same(held, process)) && Target(analysis.Operation) is { } member && Read(member) is { } read
                    ? [Diagnostic.Create(Descriptors.UiThreadRead, analysis.Operation.Syntax.GetLocation(), member.Name, read)]
                    : Enumerable.Empty<Diagnostic>()).ToList().ForEach(reads.Add), OperationKind.Invocation, OperationKind.PropertyReference, OperationKind.FieldReference, OperationKind.EventReference);
            symbol.RegisterSymbolEndAction(end => (pinned.IsEmpty ? reads : []).ToList().ForEach(end.ReportDiagnostic));
        }, SymbolKind.NamedType);
    }
}
