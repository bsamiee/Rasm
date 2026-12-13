using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadReadAnalyzer() : RuleAnalyzer(Descriptors.UiThreadRead) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        HostTypes host = HostTypes.For(compilation);
        bool Control(ITypeSymbol? type) => host.Widget is { } widget && Derives(type, widget);
        bool Hosted(ITypeSymbol? type) => type?.ContainingNamespace is { } space && Containers(compilation.GetCompilationNamespace(space)).Any(held => Same(held, host.Interface));
        string? Read(ISymbol member) =>
            (member.ContainingType, member switch { IMethodSymbol method => method.ReturnType, IPropertySymbol property => property.Type, IFieldSymbol field => field.Type, _ => null }) switch {
                ( { } owner, _) when host.RhinoDoc is { } document && Derives(owner, document) => "the Rhino document",
                ( { } owner, _) when Control(owner) => "an Eto control",
                ( { } owner, _) when Hosted(owner) => "a Rhino UI member",
                ( { } owner, var type) when Same(owner, host.RhinoApp) && (Control(type) || Hosted(type)) => "a `RhinoApp` UI member",
                _ => null,
            };
        return host.Component is not null
            && Declared(compilation, "M:Grasshopper2.Components.Component.Process(Grasshopper2.Components.IDataAccess)") is [var process, ..]
            && Declared(compilation, "P:Grasshopper2.Components.Component.Threading") is [var threading, ..]
            && Declared(compilation, "F:Grasshopper2.Components.ThreadingState.UiSingleThreaded") is [var single, ..]
            ? [new Rule.Census<IOperation>(
                [OperationKind.SimpleAssignment, OperationKind.Invocation, OperationKind.PropertyReference, OperationKind.FieldReference, OperationKind.EventReference],
                (operation, analysis) => (operation, analysis.ContainingSymbol) switch {
                    (ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var written }, Value: var value }, IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner })
                        when Same(written, threading) && Stripped(value) is IFieldReferenceOperation { Field: var state } && Same(state, single) => [(owner, operation)],
                    (_, IMethodSymbol { IsOverride: true, ContainingType: var owner } method) when Overridden(method).Any(held => Same(held, process)) && Target(operation) is { } member && Read(member) is not null =>
                        [(owner, operation)],
                    _ => [],
                },
                static _ => [],
                (ledger, _) => (
                    from component in ledger.Seen
                    where !Bases(component.Key as ITypeSymbol).Any(held => ledger.Cases<ISimpleAssignmentOperation>(held.OriginalDefinition).Any())
                    from read in component.Value
                    select Target(read) is { } member && Read(member) is { } seen ? Diagnostic.Create(Descriptors.UiThreadRead, read.Syntax.GetLocation(), member.Name, seen) : null)
                    .OfType<Diagnostic>())]
            : [];
    }
}
