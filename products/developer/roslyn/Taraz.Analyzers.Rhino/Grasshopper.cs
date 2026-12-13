using System.Collections.Concurrent;
using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UiThreadReadAnalyzer() : RuleAnalyzer(Descriptors.s_uiThreadRead) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        HostTypes host = HostTypes.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        ImmutableArray<IMethodSymbol> ui = [.. Members(host.RhinoApp, "InvokeOnUiThread", "InvokeOnUiThreadAsync", "InvokeAndWait"),
            .. Members(types.GetOrCreateTypeByMetadataName("Eto.Forms.Application"), "Invoke", "AsyncInvoke", "InvokeAsync")];
        ImmutableArray<IMethodSymbol> background = [.. Members(types.Resolved(typeof(Task)), nameof(Task.Run)),
            .. Members(types.Resolved(typeof(ThreadPool)), nameof(ThreadPool.QueueUserWorkItem), nameof(ThreadPool.UnsafeQueueUserWorkItem))];
        bool Control(ITypeSymbol? type) => host.Widget is { } widget && Derives(type, widget);
        bool Hosted(ITypeSymbol? type) => type?.ContainingNamespace is { } space && Containers(compilation.GetCompilationNamespace(space)).Any(held => Same(held, host.Interface));
        string? Read(ISymbol member)
            => (member.ContainingType, member switch { IMethodSymbol method => method.ReturnType, IPropertySymbol property => property.Type, IFieldSymbol field => field.Type, _ => null }) switch {
                ( { } owner, _) when host.RhinoDoc is { } document && Derives(owner, document) => "the Rhino document",
                ( { } owner, _) when Control(owner) => "an Eto control",
                ( { } owner, _) when Hosted(owner) => "a Rhino UI member",
                ( { } owner, var type) when Same(owner, host.RhinoApp) && (Control(type) || Hosted(type)) => "a `RhinoApp` UI member",
                _ => null,
            };
        return host.Component is { } component
            && Declared(compilation, "M:Grasshopper2.Components.Component.Process(Grasshopper2.Components.IDataAccess)") is [IMethodSymbol process, ..]
            && Declared(compilation, "P:Grasshopper2.Components.Component.Threading") is [IPropertySymbol threading, ..]
            && Declared(compilation, "F:Grasshopper2.Components.ThreadingState.UiSingleThreaded") is [IFieldSymbol { ConstantValue: var single }, ..]
            ? [new Rule.Census<IMethodSymbol>([], static (_, _) => [],
                block => block.OwningSymbol is IMethodSymbol { IsOverride: true } method && Overridden(method).Any(held => Same(held, process))
                    ? [(process, method.OriginalDefinition)]
                    : [],
                (ledger, analysis) => {
                    CancellationToken token = analysis.CancellationToken;
                    ImmutableArray<IMethodSymbol> hooks = Members(component, "BeforeProcess", "PreProcess");
                    ImmutableArray<IMethodSymbol> implementations = [.. ledger.Cases<IMethodSymbol>(process)];
                    CallGraph graph = new(flow, ledger.Bodies, token);
                    ConcurrentDictionary<IMethodSymbol, ImmutableArray<bool?>> summaries = new(SymbolEqualityComparer.Default);
                    ImmutableArray<bool?> Modes(IMethodSymbol method)
                        => summaries.GetOrAdd(method.OriginalDefinition, held => ledger.Bodies(held).FirstOrDefault() is { } body && flow.Find(body, token) is { } scope
                            ? [.. scope.Reaches<bool?>(scope.ExitPoints(includeExceptional: held.MethodKind is not MethodKind.Constructor), (state, before) => {
                                IOperation? latest = scope.Events[scope.States[state].Block].Take(before).Reverse().FirstOrDefault(operation =>
                                    operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property, Instance: { } receiver } }
                                    && Same(property, threading) && flow.Origins(new ControlFlow.Value(receiver, (scope, state)), token)
                                        is [{ Operation: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }]);
                                return latest is ISimpleAssignmentOperation assignment
                                    ? (true, flow.Origins(new ControlFlow.Value(assignment.Value, (scope, state)), token) is { IsEmpty: false } origins
                                        && origins.All(origin => origin.Operation.ConstantValue is { HasValue: true, Value: var constant } && Equals(single, constant)))
                                    : (!scope.Predecessors.Contains(state), null);
                            }, token).Distinct()]
                            : [null]);
                    bool Constructed(IMethodSymbol constructor, ImmutableHashSet<ISymbol> visited)
                        => constructor.OriginalDefinition is var declared && !visited.Contains(declared) && Modes(constructor).All(mode => mode ?? (
                            ledger.Bodies(constructor).FirstOrDefault() is { } body
                            && Ancestor<IConstructorBodyOperation>(body, static _ => true)?.Initializer is { } initializer
                            && initializer.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault() is { TargetMethod: var chained }
                                ? Constructed(chained, visited.Add(declared))
                                : constructor.ContainingType.BaseType?.InstanceConstructors.FirstOrDefault(static candidate => candidate.Parameters.IsEmpty) is { } inherited
                                    && Constructed(inherited, visited.Add(declared))));

                    bool OnUi(INamedTypeSymbol type) => hooks
                        .Select(hook => Bases(type).OfType<INamedTypeSymbol>().SelectMany(owner => owner.GetMembers(hook.Name).OfType<IMethodSymbol>())
                            .FirstOrDefault(method => Overridden(method).Any(candidate => Same(candidate, hook))))
                        .OfType<IMethodSymbol>()
                        .Aggregate(type.InstanceConstructors.All(constructor => Constructed(constructor, ImmutableHashSet<ISymbol>.Empty.WithComparer(SymbolEqualityComparer.Default))),
                            (mode, hook) => Modes(hook).All(written => written ?? mode));
                    IEnumerable<(IMethodSymbol Method, bool Ui)> Entered(IInvocationOperation call, bool onUi)
                        => (Among(call.TargetMethod, ui), Among(call.TargetMethod, background)) switch {
                            (true, _) => call.Arguments.SelectMany(argument => graph.Delegates(argument.Value)).Select(static target => (target, true)),
                            (_, true) => call.Arguments.SelectMany(argument => graph.Delegates(argument.Value)).Select(static target => (target, false)),
                            _ => graph.Invoked(call).Select(target => (target, onUi)),
                        };
                    IEnumerable<(IOperation Operation, ISymbol Member, string What)> Reads(IMethodSymbol method)
                        => from operation in graph.Operations(method)
                           from member in Target(operation) is { } called && (Consumer(operation) is not { } parent || Target(parent) is not { } outer || Read(outer) is null)
                               ? [called]
                               : Enumerable.Empty<ISymbol>()
                           from what in Read(member) is { } found ? [found] : Enumerable.Empty<string>()
                           select (operation, member, what);
                    IEnumerable<(IMethodSymbol Method, bool Ui)> roots = CallGraph.Implementations(compilation.Assembly.GlobalNamespace, process, implementations, token)
                        .Select(implementation => (implementation.Method, OnUi(implementation.Type)));
                    return ControlFlow.Trace<(IMethodSymbol Method, bool Ui), (IOperation Operation, ISymbol Member, string What)>(
                            roots, current => (graph.Operations(current.Method).OfType<IInvocationOperation>().SelectMany(call => Entered(call, current.Ui)),
                                current.Ui ? [] : Reads(current.Method)), depthFirst: false, token)
                        .GroupBy(static read => read.Operation.Syntax)
                        .Select(static group => group.First())
                        .Select(static read => Diagnostic.Create(Descriptors.s_uiThreadRead, read.Operation.Syntax.GetLocation(), read.Member.Name, read.What)); })]
            : [];
    }
}
