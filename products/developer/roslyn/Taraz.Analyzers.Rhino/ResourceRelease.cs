using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Rhino.Grasshopper;
using Taraz.Analyzers.Rhino.RhinoCommon;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnremovedHandlerRule() : CompilationStartAnalyzer(Descriptors.UnremovedHandler) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        GrasshopperSymbols grasshopper = host.Table(static held => new GrasshopperSymbols(held));
        ImmutableArray<IAssemblySymbol> assemblies = [.. new[] { sdk.Document?.ContainingAssembly, grasshopper.Component?.ContainingAssembly }.OfType<IAssemblySymbol>()];
        ImmutableArray<INamedTypeSymbol> ending = [.. new[] { sdk.Widget, sdk.Conduit }.OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> faces = [.. new[] { sdk.Panel, grasshopper.DocumentObject }.OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> lasting = [.. new[] { sdk.PlugIn, sdk.Command }.OfType<INamedTypeSymbol>()];

        return assemblies.IsEmpty ? [] : [
            new AnalyzerAction.SymbolStart(scope => {
                if (scope.Symbol is not INamedTypeSymbol { IsStatic: false } owner || Bases(owner).Any(type => Among(type, lasting))
                    || (!Bases(owner).Any(type => Among(type, ending))
                        && !owner.AllInterfaces.Any(face => face.SpecialType is SpecialType.System_IDisposable || Among(face, faces)))) return;

                ConcurrentBag<(IEventSymbol Event, Location Site, ImmutableArray<ISymbol> Delegates)> added = [];
                ConcurrentBag<(IEventSymbol Event, ISymbol Delegate)> removed = [];
                ConcurrentBag<(IFieldSymbol Field, ISymbol Delegate)> retained = [];

                static ISymbol? Handler(IOperation origin)
                    => origin switch {
                        IMethodReferenceOperation {
                            Method.IsStatic: false, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                        } method
                            => method.Method,
                        IFieldReferenceOperation {
                            Field.IsStatic: false, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                        } field
                            => field.Field,
                        IAnonymousFunctionOperation { Symbol.IsStatic: false } lambda
                            when lambda.Body.Descendants().Any(static held => held is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance })
                            => lambda.Symbol,
                        _ => null,
                    };

                scope.RegisterOperationAction(analysis => {
                    if (analysis.Operation is not IEventAssignmentOperation { EventReference: IEventReferenceOperation { Event: { IsStatic: true } subscribed } } assignment
                        || !Same(analysis.ContainingSymbol.ContainingType, owner) || !Among(subscribed.ContainingAssembly, assemblies)) return;

                    DataFlow flow = host.Flow(assignment, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                    ImmutableArray<ISymbol?> Stored(IFieldSymbol field, IOperation site)
                        => flow.Before(site, held => held is ISimpleAssignmentOperation write && Same(Handler(write.Target), field)) switch {
                            ({ IsEmpty: false } writes, false) => [.. writes.OfType<ISimpleAssignmentOperation>()
                                .SelectMany(write => flow.ReachingDefinitions(write.Value)).Select(Handler).Distinct(SymbolEqualityComparer.Default)],
                            _ => [field],
                        };
                    ImmutableArray<IOperation> origins = flow.ReachingDefinitions(assignment.HandlerValue);
                    ImmutableArray<ISymbol?> callbacks = [
                        .. origins.SelectMany(origin => Handler(origin) is IFieldSymbol field ? Stored(field, origin) : ImmutableArray.Create(Handler(origin))),
                    ];
                    if (callbacks.IsEmpty || callbacks.Any(static callback => callback is null)) return;

                    if (assignment.Adds) {
                        foreach (IFieldSymbol field in origins.Select(Handler).OfType<IFieldSymbol>())
                            if (Stored(field, Root(assignment)) is [{ } last] && !Same(last, field)) retained.Add((field, last));
                        added.Add((subscribed, assignment.Syntax.GetLocation(), [.. callbacks.OfType<ISymbol>()]));
                    }
                    else if (callbacks is [{ } callback])
                        removed.Add((subscribed, callback));
                }, OperationKind.EventAssignment);
                scope.RegisterSymbolEndAction(end => {
                    ILookup<ISymbol, ISymbol> saved = retained.ToLookup(static ISymbol (row) => row.Field, static row => row.Delegate, SymbolEqualityComparer.Default);
                    ILookup<ISymbol, ISymbol> detached = (
                        from row in removed
                        from callback in saved[row.Delegate].Prepend(row.Delegate)
                        select (row.Event, callback)).ToLookup(static ISymbol (row) => row.Event, static row => row.callback, SymbolEqualityComparer.Default);
                    foreach ((IEventSymbol subscribed, Location site, ImmutableArray<ISymbol> callbacks) in added)
                        if (callbacks.Any(callback => !detached[subscribed].Contains(callback, SymbolEqualityComparer.Default)))
                            end.ReportDiagnostic(Diagnostic.Create(Descriptors.UnremovedHandler, site, Label(subscribed), owner.Name));
                });
            }),
        ];
    }
}
