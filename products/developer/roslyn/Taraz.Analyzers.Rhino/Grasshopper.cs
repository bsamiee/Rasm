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
        (bool Found, bool? Value) ThreadingAt(ControlFlow.Scope scope, int state, int before, IPropertySymbol threading, object? single, CancellationToken token)
            => scope.Events[scope.States[state].Block].Take(before).Reverse().OfType<ISimpleAssignmentOperation>().FirstOrDefault(assignment =>
                assignment.Target is IPropertyReferenceOperation { Property: var property, Instance: { } receiver }
                && Same(property, threading) && flow.Origins(new ControlFlow.Value(receiver, (scope, state)), token)
                    is [{ Operation: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }]) is { } latest
                ? (true, flow.Origins(new ControlFlow.Value(latest.Value, (scope, state)), token) is { IsEmpty: false } origins
                    && origins.All(origin => origin.Operation.ConstantValue is { HasValue: true, Value: var constant } && Equals(single, constant)))
                : (!scope.Predecessors.Contains(state), null);

        IEnumerable<Diagnostic> ReadsOffUiThread(Ledger<IMethodSymbol> ledger, CancellationToken token, INamedTypeSymbol component,
            IMethodSymbol process, IPropertySymbol threading, object? single) {
            ImmutableArray<IMethodSymbol> hooks = Members(component, "BeforeProcess", "PreProcess");
            ImmutableArray<IMethodSymbol> implementations = [.. ledger.Cases<IMethodSymbol>(process)];
            CallGraph graph = new(flow, ledger.Bodies, token);
            ConcurrentDictionary<IMethodSymbol, ImmutableArray<bool?>> summaries = new(SymbolEqualityComparer.Default);
            ImmutableArray<bool?> Threading(IMethodSymbol method)
                => ledger.Bodies(method).FirstOrDefault() is { } body && flow.Find(body, token) is { } scope
                    ? [.. scope.Reaches(scope.ExitPoints(includeExceptional: method.MethodKind is not MethodKind.Constructor),
                        (state, before) => ThreadingAt(scope, state, before, threading, single, token), token).Distinct()]
                    : [null];
            ImmutableArray<bool?> Modes(IMethodSymbol method) => summaries.GetOrAdd(method.OriginalDefinition, Threading);

            bool Inherited(IMethodSymbol constructor, ImmutableHashSet<ISymbol> visited)
                => ((ledger.Bodies(constructor).FirstOrDefault() is { } body
                    ? Ancestor<IConstructorBodyOperation>(body, static _ => true)?.Initializer?.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault()?.TargetMethod
                    : null) ?? constructor.ContainingType.BaseType?.InstanceConstructors.FirstOrDefault(static candidate => candidate.Parameters.IsEmpty)) is { } chained
                    && Constructed(chained, visited);
            bool Constructed(IMethodSymbol constructor, ImmutableHashSet<ISymbol> visited)
                => constructor.OriginalDefinition is var declared && !visited.Contains(declared)
                && Modes(constructor).All(mode => mode ?? Inherited(constructor, visited.Add(declared)));
            bool OnUi(INamedTypeSymbol type) => hooks
                .Select(hook => Bases(type).OfType<INamedTypeSymbol>().SelectMany(owner => owner.GetMembers(hook.Name).OfType<IMethodSymbol>())
                    .FirstOrDefault(method => Overridden(method).Any(candidate => Same(candidate, hook))))
                .OfType<IMethodSymbol>()
                .Aggregate(type.InstanceConstructors.All(constructor => Constructed(constructor, ImmutableHashSet<ISymbol>.Empty.WithComparer(SymbolEqualityComparer.Default))),
                    (mode, hook) => Modes(hook).All(written => written ?? mode));
            IEnumerable<(IMethodSymbol Method, bool Ui)> Entered(IInvocationOperation call, bool onUi) {
                bool? scheduled = Among(call.TargetMethod, ui) ? true : Among(call.TargetMethod, background) ? false : null;
                return (scheduled is not null ? call.Arguments.SelectMany(argument => graph.Delegates(argument.Value)) : graph.Invoked(call))
                    .Select(target => (target, scheduled ?? onUi));
            }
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
                .Select(static read => Diagnostic.Create(Descriptors.s_uiThreadRead, read.Operation.Syntax.GetLocation(), read.Member.Name, read.What));
        }

        return host.Component is { } component
            && Declared(compilation, "M:Grasshopper2.Components.Component.Process(Grasshopper2.Components.IDataAccess)") is [IMethodSymbol process, ..]
            && Declared(compilation, "P:Grasshopper2.Components.Component.Threading") is [IPropertySymbol threading, ..]
            && Declared(compilation, "F:Grasshopper2.Components.ThreadingState.UiSingleThreaded") is [IFieldSymbol { ConstantValue: var single }, ..]
            ? [new Rule.Census<IMethodSymbol>([], static (_, _) => [],
                block => block.OwningSymbol is IMethodSymbol { IsOverride: true } method && Overridden(method).Any(held => Same(held, process))
                    ? [(process, method.OriginalDefinition)]
                    : [],
                (ledger, analysis) => ReadsOffUiThread(ledger, analysis.CancellationToken, component, process, threading, single))]
            : [];
    }
}
