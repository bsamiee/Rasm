using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Execution;

namespace Taraz.Rhino.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class DocumentEdits(CompilationStart host, RhinoCommonSymbols rhino) {
    private readonly record struct Edit(ISymbol Body, ImmutableArray<object> Document) {
        public bool Equals(Edit other)
            => SymbolEqualityComparer.Default.Equals(Body, other.Body) && (Document.IsEmpty ? other.Document.IsEmpty : DataFlow.SameIdentity(Document, other.Document));

        public override int GetHashCode() => SymbolEqualityComparer.Default.GetHashCode(Body);
    }

    private static readonly ImmutableArray<(string Control, string Event)> s_inputs = [
        ("Slider", "ValueChanged"), ("CheckBox", "CheckedChanged"), ("RadioButton", "CheckedChanged"), ("DropDown", "SelectedIndexChanged"),
        ("TextBox", "TextChanged"), ("TextBox", "TextCommitted"),
    ];

    private readonly ImmutableArray<ISymbol> _recordEnds = host.Members("M:Rhino.RhinoDoc.EndUndoRecord(System.UInt32)");
    private readonly ImmutableArray<ISymbol> _recordConstructors = host.Members("O:Rhino.RhinoDocUndoRecord.#ctor");
    private readonly ImmutableArray<ISymbol> _recordDisposals = host.Members("M:Rhino.RhinoDocUndoRecord.Dispose", "M:System.IDisposable.Dispose");
    private readonly ImmutableArray<ISymbol> _recordingTests = host.Members("P:Rhino.RhinoDoc.UndoRecordingIsActive");
    private readonly ImmutableArray<ISymbol> _recordSerials = host.Members("P:Rhino.RhinoDoc.CurrentUndoRecordSerialNumber");

    internal bool IsUndoStart(ISymbol? member)
        => IsOneOf(member, rhino.UndoRecords) || IsOneOf(member, _recordConstructors) || IsOneOf(member, _recordingTests) || IsOneOf(member, _recordSerials);

    internal IEnumerable<Observation> Facts(IOperation operation, ImmutableArray<CallGraph.Edge> edges, ImmutableArray<IOperation> records, Func<DataFlow> flow) {
        ISymbol? member = TargetSymbol(operation);
        bool edits = member is not null && rhino.Edits.Objects.Contains(member);
        return [
            .. from argument in CallGraph.Arguments(operation)
               where argument.Parameter is not null && IsSame(argument.Parameter.Type, rhino.Document) && IsInSource(argument.Parameter)
               select Document(argument.Value, argument.Parameter),
            .. member is not null && (rhino.Edits.Document.Contains(member) || InheritsFrom(member.ContainingType, rhino.Document)) && CallGraph.Instance(operation) is { } receiver
                ? new[] { Document(receiver, parameter: null) }
                : [],
            .. from scope in (edits || edges.Any(static edge => !edge.Bodies.IsEmpty) ? records : [])
                   .Select(record => new Edit(edges[0].Caller, Identity(RecordedDocument(record), flow()))).Distinct()
               where IsRecorded(operation, scope.Document, flow())
               from site in edges.Where(edge => edge.Taker is null || IsOneOf(edge.Taker, rhino.BlockingDispatchers)).Select(static edge => edge.Site).Distinct()
               select new Observation.Record(site, scope.Document),
        ];

        Observation.Document Document(IOperation value, IParameterSymbol? parameter) {
            ImmutableArray<IOperation> origins = flow().ReachingDefinitions(value, step => IsSame(step.Type, rhino.Document) ? null : CallGraph.Instance(step));
            ImmutableArray<ISymbol> sources = [.. origins.Select(static origin => Variable(origin) ?? TargetSymbol(origin)).OfType<ISymbol>().Select(OriginalDeclaration)];
            return new(operation.Syntax.GetLocation(), parameter?.OriginalDefinition, origins is [var owner] ? Identity(owner, flow()) : [], sources.Length == origins.Length ? sources : []);
        }
    }

    internal ImmutableHashSet<Location> HeadlessSites(ImmutableArray<Observation.Document> documents) {
        ImmutableArray<Observation.Document> arguments = [.. documents.Where(static document => document.Parameter is not null)];
        ILookup<ISymbol, ISymbol> parameters = (from argument in arguments from origin in argument.Origins select (Source: origin, argument.Parameter))
            .ToLookup(static row => row.Source, static row => row.Parameter, DeclarationComparer.s_shared);
        ImmutableHashSet<ISymbol> Descendants(IEnumerable<ISymbol> roots)
            => TraverseBreadthFirst(roots, source => parameters[source], DeclarationComparer.s_shared).ToImmutableHashSet(DeclarationComparer.s_shared);
        ImmutableHashSet<ISymbol> possible = Descendants(rhino.Headless);
        ImmutableHashSet<ISymbol> mixed = Descendants(arguments.Where(argument => argument.Origins.IsEmpty || !argument.Origins.All(possible.Contains))
            .Select(static argument => argument.Parameter).OfType<ISymbol>());
        return [
            .. from receiver in documents
               where receiver.Parameter is null && !receiver.Origins.IsEmpty && receiver.Origins.All(origin => possible.Contains(origin) && !mixed.Contains(origin))
               select receiver.Site,
        ];
    }

    internal IEnumerable<Diagnostic> Unrecorded(
        CallGraph graph, ImmutableArray<Observation.Document> documents, IEnumerable<Observation.Record> undo, ImmutableHashSet<Location> headless, CancellationToken token) {
        ILookup<Location, Observation.Document> uses = documents.ToLookup(static document => document.Site);
        ILookup<Location, Observation.Record> records = undo.ToLookup(static record => record.Site);
        ImmutableArray<ISymbol> inputs = host.Members([
            "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDown", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseUp", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseMove",
            "O:Rhino.UI.UserInterfaceObjectBase.OnMouseClick", "O:Rhino.UI.UserInterfaceObjectBase.OnMouseDoubleClick", "O:Rhino.UI.RotationGripUserInterfaceObject.OnRotationDrag",
            "O:Rhino.UI.GripUserInterfaceObject.OnDrag", .. s_inputs.Select(static row => $"O:Rhino.UI.UserInterface{row.Control}.On{row.Event}"),
        ]);
        ImmutableArray<ISymbol> events = host.Members(["E:Rhino.UI.UserInterfaceButton.Click", .. s_inputs.Select(static row => $"E:Rhino.UI.UserInterface{row.Control}.{row.Event}")]);
        ImmutableArray<ISymbol> recorded = host.Members("O:Rhino.UI.UserInterfaceObjectBase.OnRunCommand");
        ILookup<ISymbol, string> roots = graph.Implementations(inputs).Select(static input => (Body: CallGraph.Node(input.Method), Name: DisplayName(input.Method)))
            .Concat(from raised in events from handler in graph.HandlersOf(taker => IsSame(taker, raised)) select (Body: CallGraph.Node(handler), Name: DisplayName(raised)))
            .ToLookup(static root => root.Body, static root => root.Name, SymbolEqualityComparer.Default);
        bool RecordedInput(ISymbol body) => OverriddenMembersAndSelf(body).Any(member => IsOneOf(member, recorded));
        ImmutableHashSet<ISymbol> reachable = [with(SymbolEqualityComparer.Default), .. Reachability.Bodies(graph, roots.Select(static root => root.Key), RecordedInput)];

        bool Covered(Location site, ImmutableArray<object> document)
            => records[site].Any(record => DataFlow.SameIdentity(record.Identity, document));

        IEnumerable<ImmutableArray<object>> CallerDocuments(CallGraph.Edge edge, ImmutableArray<object> document)
            => document is [IParameterSymbol parameter, .. var path] && edge.Bodies.Any(body => IsSame(body, parameter.ContainingSymbol))
                ? uses[edge.Site].Where(use => IsSame(use.Parameter, parameter))
                    .Select(use => use.Identity switch {
                        [_] => use.Identity.AddRange(path),
                        var source when path.IsEmpty => source,
                        _ => [],
                    }).DefaultIfEmpty([])
                : [document];

        return from finding in (
                   from body in reachable
                   from edge in graph.EdgesFrom(body, RecordedInput)
                   where rhino.Edits.Objects.Contains(edge.Member) && !headless.Contains(edge.Site)
                   from edit in uses[edge.Site]
                   where edit.Parameter is null && !Covered(edit.Site, edit.Identity)
                   from state in TraverseBreadthFirst([new Edit(body, edit.Identity)],
                       state => from outer in graph.CallersOf(state.Body, RecordedInput)
                                where reachable.Contains(outer.Caller)
                                from document in CallerDocuments(outer.Edge, state.Document)
                                where !Covered(outer.Edge.Site, document)
                                select new Edit(outer.Caller, document))
                   from root in roots[state.Body]
                   select (edit.Site, Root: root)).Distinct()
               select Diagnostic.Create(Descriptors.UnrecordedEdit, finding.Site, Reachability.Source(finding.Site, token), finding.Root);
    }

    private static IOperation? RecordedDocument(IOperation undo)
        => undo is IObjectCreationOperation creation ? Argument(creation, 0) : CallGraph.Instance(undo);

    private ImmutableArray<object> Identity(IOperation? value, DataFlow flow)
        => value switch {
            null => [],
            _ when IsSame(SkipConversions(value).Type, rhino.Document) => flow.Identity(value),
            _ when flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: { } owner }] && IsOneOf(serial, rhino.Serials) => flow.Identity(owner),
            _ => [],
        };

    private bool IsRecorded(IOperation operation, ImmutableArray<object> document, DataFlow flow) {
        bool Matches(IOperation? value) => DataFlow.SameIdentity(Identity(value, flow), document);
        bool Constructs(IOperation step)
            => step is IObjectCreationOperation creation && IsOneOf(creation.Constructor, _recordConstructors)
            && Matches(RecordedDocument(creation));

        bool Scoped(IOperation step) => Constructs(step) && InUsingScope(step, operation);

        bool Opens(IOperation step)
            => step is IInvocationOperation call && IsOneOf(call.TargetMethod, rhino.UndoRecords) && Matches(call.Instance);

        bool MayClose(IInvocationOperation closing, IOperation serial)
            => flow.ReachingDefinitions(serial).Any(origin => origin switch {
                { ConstantValue.Value: 0u } => false,
                IInvocationOperation acquired when IsOneOf(acquired.TargetMethod, rhino.UndoRecords)
                    => Opens(acquired) && flow.Before(closing, Opens).Nearest.Any(open => open.Syntax == acquired.Syntax),
                IPropertyReferenceOperation { Property: var current, Instance: var owner } when IsOneOf(current, _recordSerials) => Matches(owner),
                _ => true,
            });

        bool Closes(IOperation step)
            => step is IInvocationOperation { TargetMethod: var method, Instance: var instance } call
            && ((IsOneOf(method, _recordEnds) && Matches(instance) && Argument(call, 0) is { } serial && MayClose(call, serial))
                || (IsOneOf(method, _recordDisposals) && instance is not null && flow.ReachingDefinitions(instance).Any(Constructs)));

        bool Active(IOperation condition, bool outcome)
            => (outcome && condition is IPropertyReferenceOperation test && IsOneOf(test.Property, _recordingTests) && Matches(test.Instance))
            || (DataFlow.NonzeroTest(condition, outcome) is (var value, true)
                && flow.ReachingDefinitions(value) is { IsEmpty: false } origins && origins.All(origin => Opens(origin)
                    || (origin is IPropertyReferenceOperation { Property: var serial, Instance: var owner } && IsOneOf(serial, _recordSerials) && Matches(owner))));

        return !document.IsEmpty && flow.Before(operation, step => Scoped(step) || Closes(step)) is var (nearest, entered)
            && !nearest.Any(Closes) && ((!entered && !nearest.IsEmpty) || flow.Guarded(operation, Active));
    }

    private static bool InUsingScope(IOperation record, IOperation operation)
        => FirstAncestor<IOperation>(record, static parent => parent is IUsingOperation or IUsingDeclarationOperation) switch {
            IUsingOperation scope => scope.Resources.Syntax.Span.Contains(record.Syntax.Span) && scope.Body.Syntax.Span.Contains(operation.Syntax.Span),
            IUsingDeclarationOperation { Parent: { } block } => block.Syntax.Span.Contains(operation.Syntax.Span),
            _ => false,
        };
}
