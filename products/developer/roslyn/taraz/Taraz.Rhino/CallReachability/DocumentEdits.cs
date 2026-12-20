using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.CallReachability;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DocumentEdits(CompilationStart host, RhinoCommonSymbols rhino) {
    private readonly ImmutableArray<ISymbol> _recordEnds = host.Members("M:Rhino.RhinoDoc.EndUndoRecord(System.UInt32)");

    private readonly ImmutableArray<ISymbol> _recordConstructors = host.Members("O:Rhino.RhinoDocUndoRecord.#ctor");

    private readonly ImmutableArray<ISymbol> _recordDisposals = host.Members("M:Rhino.RhinoDocUndoRecord.Dispose", "M:System.IDisposable.Dispose");

    private readonly ImmutableArray<ISymbol> _recordingTests = host.Members("P:Rhino.RhinoDoc.UndoRecordingIsActive");

    private readonly ImmutableArray<ISymbol> _recordSerials = host.Members("P:Rhino.RhinoDoc.CurrentUndoRecordSerialNumber");

    private readonly record struct Edit(ISymbol Body, ImmutableArray<object> Document) {
        public bool Equals(Edit other) => SymbolEqualityComparer.Default.Equals(Body, other.Body) && SameDocument(Document, other.Document);

        public override int GetHashCode() => SymbolEqualityComparer.Default.GetHashCode(Body);
    }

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
               from site in edges.Select(static edge => edge.Site).Distinct()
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

    // --- [INPUTS]

    internal IEnumerable<Diagnostic> Unrecorded(
        CallGraph graph, ImmutableArray<Observation.Document> documents, IEnumerable<Observation.Record> undo, ImmutableHashSet<Location> headless, CancellationToken token) {
        ILookup<Location, Observation.Document> uses = documents.ToLookup(static document => document.Site);
        ILookup<Location, Observation.Record> records = undo.ToLookup(static record => record.Site);
        ILookup<ISymbol, string> roots = graph.Implementations(rhino.Inputs).Select(static input => (Body: CallGraph.Node(input.Method), Name: DisplayName(input.Method)))
            .Concat(from raised in rhino.InputEvents from handler in graph.HandlersOf(taker => IsSame(taker, raised)) select (Body: CallGraph.Node(handler), Name: DisplayName(raised)))
            .ToLookup(static root => root.Body, static root => root.Name, SymbolEqualityComparer.Default);
        bool RecordedInput(ISymbol body) => OverriddenMembersAndSelf(body).Any(member => IsOneOf(member, rhino.RecordedInputs));
        ImmutableArray<(ISymbol Caller, CallGraph.Edge Edge)> calls = [
            .. from body in Reachability.Bodies(graph, roots.Select(static root => root.Key), RecordedInput)
               from edge in graph.EdgesFrom(body, RecordedInput)
               select (body, edge),
        ];
        ILookup<ISymbol, (ISymbol Caller, CallGraph.Edge Edge)> callers = (from call in calls from body in call.Edge.Bodies select (Body: body, Call: call))
            .ToLookup(static row => row.Body, static row => row.Call, SymbolEqualityComparer.Default);

        bool Covered(Location site, ImmutableArray<object> document)
            => records[site].Any(record => document.IsEmpty || record.Identity.IsEmpty || DataFlow.SameIdentity(record.Identity, document));

        ImmutableArray<object> CallerDocument(CallGraph.Edge edge, ImmutableArray<object> document)
            => document is not [IParameterSymbol parameter, ..] || !edge.Bodies.Any(body => IsSame(body, parameter.ContainingSymbol)) ? document
                : uses[edge.Site].FirstOrDefault(use => IsSame(use.Parameter, parameter)) is { Identity: { IsEmpty: false } source } && (source.Length is 1 || document.Length is 1)
                    ? source.AddRange(document.Skip(1))
                    : [];

        return from finding in (
                   from call in calls
                   where rhino.Edits.Objects.Contains(call.Edge.Member) && !headless.Contains(call.Edge.Site)
                   from edit in uses[call.Edge.Site]
                   where edit.Parameter is null && !Covered(edit.Site, edit.Identity)
                   from state in TraverseBreadthFirst([new Edit(call.Caller, edit.Identity)],
                       state => from outer in callers[state.Body]
                                let document = CallerDocument(outer.Edge, state.Document)
                                where !Covered(outer.Edge.Site, document)
                                select new Edit(outer.Caller, document))
                   from root in roots[state.Body]
                   select (edit.Site, Root: root)).Distinct()
               select Diagnostic.Create(Descriptors.UnrecordedEdit, finding.Site, Reachability.Source(finding.Site, token), finding.Root);
    }

    // --- [RECORDS]

    private static IOperation? RecordedDocument(IOperation undo)
        => undo is IObjectCreationOperation creation ? creation.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value : CallGraph.Instance(undo);

    private ImmutableArray<object> Identity(IOperation? value, DataFlow flow)
        => value switch {
            null => [],
            _ when IsSame(SkipConversions(value).Type, rhino.Document) => flow.Identity(value),
            _ when flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: { } owner }] && IsOneOf(serial, rhino.Serials) => flow.Identity(owner),
            _ => [],
        };

    private static bool SameDocument(ImmutableArray<object> left, ImmutableArray<object> right) => left.IsEmpty ? right.IsEmpty : DataFlow.SameIdentity(left, right);

    private bool IsRecorded(IOperation operation, ImmutableArray<object> document, DataFlow flow) {
        bool Matches(IOperation? value) => SameDocument(Identity(value, flow), document);
        bool Opens(IOperation step)
            => step switch {
                IInvocationOperation call => IsOneOf(call.TargetMethod, rhino.UndoRecords) && Matches(call.Instance),
                IObjectCreationOperation creation => IsOneOf(creation.Constructor, _recordConstructors) && IsInScope(creation, operation) && Matches(RecordedDocument(creation)),
                _ => false,
            };

        bool Closes(IOperation step)
            => step is IInvocationOperation { TargetMethod: var method, Instance: var instance } call
            && ((IsOneOf(method, _recordEnds) && Matches(instance) && Argument(call, 0)?.ConstantValue is not { HasValue: true, Value: 0u })
                || (IsOneOf(method, _recordDisposals) && instance is not null && flow.ReachingDefinitions(instance).Any(Opens)));

        bool Unopened(IOperation condition, bool outcome)
            => DataFlow.NonzeroTest(condition, outcome) is (var serial, false) && flow.ReachingDefinitions(serial) is { IsEmpty: false } origins && origins.All(Opens);

        bool Active(IOperation condition, bool outcome)
            => (outcome && condition is IPropertyReferenceOperation test && IsOneOf(test.Property, _recordingTests) && Matches(test.Instance))
            || (DataFlow.NonzeroTest(condition, outcome) is (var value, true)
                && flow.ReachingDefinitions(value) is [IPropertyReferenceOperation { Property: var serial, Instance: var owner }] && IsOneOf(serial, _recordSerials) && Matches(owner));

        (ImmutableArray<IOperation> nearest, bool entered) = flow.Before(operation, step => Opens(step) || Closes(step));
        return (!entered && !nearest.IsEmpty && nearest.All(Opens) && !flow.Guarded(operation, Unopened)) || (!nearest.Any(Closes) && flow.Guarded(operation, Active));
    }

    private static bool IsInScope(IObjectCreationOperation record, IOperation operation)
        => (FirstAncestor<IUsingOperation>(record, region => region.Resources.Syntax.Span.Contains(record.Syntax.Span)) is not { } scope
                || scope.Body.Syntax.Span.Contains(operation.Syntax.Span))
            && (FirstAncestor<IUsingDeclarationOperation>(record, static _ => true)?.Parent is not { } block || block.Syntax.Span.Contains(operation.Syntax.Span));
}
