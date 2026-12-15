using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TableRows(RhinoSdk Sdk) {
    internal ImmutableArray<ISymbol> Properties { get; } = Tabled(Sdk);

    internal ImmutableArray<ISymbol> Sinks { get; } = [
        .. Tabled(Sdk).OfType<IPropertySymbol>().SelectMany(static table => Bases(table.Type)).SelectMany(static type => type.GetMembers())
            .Where(static member => Slots(member).Any(Slot)).Concat(Sdk.Placements).Concat(Sdk.AttributeIndexes).Distinct(SymbolEqualityComparer.Default),
    ];

    // --- [SINKS]

    internal static (IOperation? Holder, ImmutableArray<IOperation> Values) Sunk(IOperation found)
        => found switch {
            IInvocationOperation { Instance: var table, Arguments: var arguments } => (table, Slotted(arguments)),
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance: var table, Arguments: var arguments } => (table, Slotted(arguments)),
            IPropertyReferenceOperation { Instance: var attributes, Parent: ISimpleAssignmentOperation { Target: var target, Value: var value } } when target == found
                => (attributes, [value]),
            _ => (null, []),
        };

    private static ImmutableArray<IOperation> Slotted(ImmutableArray<IArgumentOperation> arguments)
        => [.. arguments.Where(static argument => argument.Parameter is { } parameter && Slot(parameter)).Select(static argument => argument.Value)];

    private static ImmutableArray<IParameterSymbol> Slots(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false, Parameters: var parameters } => parameters,
            IPropertySymbol { IsIndexer: true, Parameters: var parameters } => parameters,
            _ => [],
        };

    private static bool Slot(IParameterSymbol parameter)
        => parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.Name.EndsWith("index", StringComparison.OrdinalIgnoreCase)
        && !parameter.Name.StartsWith("start", StringComparison.OrdinalIgnoreCase);

    private static ImmutableArray<ISymbol> Tabled(RhinoSdk sdk) => [.. sdk.Tables.Values.SelectMany(static held => held), .. sdk.Objects];

    // --- [OWNERS]

    internal ImmutableArray<object> Owner(Flow flow, IOperation held)
        => flow.Origins(held) is [var origin]
            ? origin switch {
                IPropertyReferenceOperation { Property: var property, Instance: { } document } when Among(property, Properties) => Documents.Identity(flow, document),
                IInvocationOperation { Instance: { } source } => Owner(flow, source),
                IPropertyReferenceOperation { Instance: { } source } => Owner(flow, source),
                IArrayElementReferenceOperation { ArrayReference: var source } => Owner(flow, source),
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var source } } => Owner(flow, source),
                _ => [],
            }
            : [];

    internal ISymbol? Foreign(Flow flow, IOperation site, IOperation value, ImmutableArray<object> target)
        => flow.Origins(value) is [var origin] && Target(origin) is { } giver && Owner(flow, origin) is { IsEmpty: false } source && !Documents.Alike(source, target)
        && !flow.Guarded(site, (condition, holds) => Joined(flow, condition, holds, source, target))
            ? giver
            : null;

    private bool Joined(Flow flow, IOperation condition, bool holds, ImmutableArray<object> first, ImmutableArray<object> second)
        => Stripped(condition) is IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
        && (kind, holds) is (BinaryOperatorKind.Equals, true) or (BinaryOperatorKind.NotEquals, false)
        && (Document(Documents.Identity(flow, left)), Document(Documents.Identity(flow, right))) is var (one, other)
        && ((Documents.Alike(one, first) && Documents.Alike(other, second)) || (Documents.Alike(one, second) && Documents.Alike(other, first)));

    private ImmutableArray<object> Document(ImmutableArray<object> identity)
        => identity is [.., IPropertySymbol serial] && Among(serial, Sdk.Serials) ? identity.RemoveAt(identity.Length - 1) : identity;
}

internal sealed record ObjectRows(RhinoSdk Sdk) {
    private static readonly ImmutableArray<string> s_writes = ["Add", "Clear", "Delete", "Remove", "Set", "Transform"];

    internal ImmutableArray<ISymbol> Edits { get; } = [
        .. Sdk.GeometryEdits,
        .. Sdk.Host.Type("T:Rhino.DocObjects.ObjectAttributes")?.GetMembers().Where(static member =>
            member is IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false } && s_writes.Any(write => member.Name.StartsWith(write, StringComparison.Ordinal))) ?? [],
    ];

    internal ImmutableArray<INamedTypeSymbol> Holders { get; } = [.. Sdk.ObjectStates.OfType<IPropertySymbol>().Select(static state => state.Type).OfType<INamedTypeSymbol>()];

    private ImmutableArray<ISymbol> Givers { get; } = Sdk.Host.Members("M:Rhino.DocObjects.ObjRef.Object", "M:Rhino.DocObjects.RhinoObject.FromRuntimeSerialNumber(System.UInt32)");

    private ImmutableArray<ISymbol> Ids { get; } = Sdk.Host.Members("P:Rhino.DocObjects.RhinoObject.Id");

    private INamedTypeSymbol? Table { get; } = Sdk.Objects.OfType<IPropertySymbol>().Select(static objects => objects.Type).OfType<INamedTypeSymbol>().FirstOrDefault();

    // --- [WRITES]

    internal static (IOperation? Edited, ISymbol? Member) Written(IOperation found)
        => found switch {
            IInvocationOperation { Instance: { } edited, TargetMethod: var method } => (edited, method),
            IAssignmentOperation { Target: IMemberReferenceOperation { Instance: { } edited, Member: var member } } => (edited, member),
            _ => default,
        };

    internal IOperation? Changed(Flow flow, IOperation edited, ISymbol member)
        => Among(member, Sdk.ObjectStates) ? edited
            : flow.Origins(edited) is [IPropertyReferenceOperation { Property: var state, Instance: { } changed }] && Among(state, Sdk.ObjectStates) ? changed
            : null;

    internal bool Given(Flow flow, IOperation held)
        => flow.Origins(held) is { IsEmpty: false } origins && origins.All(origin => origin switch {
            IInvocationOperation { TargetMethod: var method } => Among(method, Givers) || Same(method.ContainingType, Table),
            IPropertyReferenceOperation { Property: var property } => Same(property.ContainingType, Table) || Among(property, Sdk.Objects),
            IArrayElementReferenceOperation { ArrayReference: var source } => Given(flow, source),
            IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var source } } => Given(flow, source),
            _ => false,
        });

    // --- [COMMITS]

    internal bool Commits(Flow flow, IOperation held, ImmutableArray<object> changed)
        => held is IInvocationOperation { TargetMethod: var method } call && Among(method, Sdk.Commits)
        && (method.Parameters.IsEmpty ? call.Instance : Argument(call, 0)) is { } committed
        && Documents.Alike(Documents.Identity(flow, Unwrapped(committed)), changed);

    private IOperation Unwrapped(IOperation committed)
        => Stripped(committed) switch {
            IPropertyReferenceOperation { Property: var property, Instance: { } owner } when Among(property, Ids) => owner,
            IObjectCreationOperation { Arguments: [.., var last] } => Unwrapped(last.Value),
            var held => held,
        };
}

internal sealed record HandlerRows(RhinoSdk Sdk, GrasshopperSdk Grasshopper) {
    internal ImmutableArray<IAssemblySymbol> Hosts { get; } = [.. new[] { Sdk.Document?.ContainingAssembly, Grasshopper.Component?.ContainingAssembly }.OfType<IAssemblySymbol>()];

    private ImmutableArray<INamedTypeSymbol> Ending { get; } = [.. new[] { Sdk.Widget, Sdk.Conduit }.OfType<INamedTypeSymbol>()];

    private ImmutableArray<INamedTypeSymbol> Faces { get; } = [.. new[] { Sdk.Panel, Grasshopper.DocumentObject }.OfType<INamedTypeSymbol>()];

    private ImmutableArray<INamedTypeSymbol> Lasting { get; } = [.. Sdk.Host.Members("T:Rhino.PlugIns.PlugIn", "T:Rhino.Commands.Command").OfType<INamedTypeSymbol>()];

    internal bool Rhino(IEventSymbol notification) => notification.IsStatic && Hosts.Any(held => Same(notification.ContainingAssembly, held));

    internal bool Ends(INamedTypeSymbol type)
        => !Lasting.Any(root => Derives(type, root))
        && (Ending.Any(root => Derives(type, root))
            || type.AllInterfaces.Any(face => face.SpecialType is SpecialType.System_IDisposable || Faces.Any(held => Same(face, held))));

    internal static bool Owned(Flow flow, IOperation handler)
        => flow.Origins(handler) is { IsEmpty: false } origins && origins.All(static origin => origin switch {
            IMethodReferenceOperation { Method.IsStatic: false, Instance: IInstanceReferenceOperation } => true,
            IFieldReferenceOperation { Field.IsStatic: false, Instance: IInstanceReferenceOperation } => true,
            IAnonymousFunctionOperation { Symbol.IsStatic: false, Body: var body }
                => body.Descendants().Any(static held => held is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }),
            _ => false,
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Documents {
    internal static ImmutableArray<object> Identity(Flow flow, IOperation value)
        => flow.Origins(value) is [var origin]
            ? origin switch {
                IMemberReferenceOperation { Instance: null or IInstanceReferenceOperation, Member: var member } => [member],
                IMemberReferenceOperation { Instance: { } owner, Member: var member } => Identity(flow, owner) is { IsEmpty: false } held ? held.Add(member) : [],
                _ => Variable(origin) is { } variable ? [variable] : [origin.Syntax],
            }
            : [];

    internal static bool Alike(ImmutableArray<object> left, ImmutableArray<object> right)
        => left.Length == right.Length && left.Zip(right, static (one, other) => (one, other) switch {
            (ISymbol symbol, ISymbol held) => SymbolEqualityComparer.Default.Equals(symbol, held),
            _ => Equals(one, other),
        }).All(static same => same);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ActiveDocumentRule() : RuleSource(Descriptors.s_activeDocument) {
    internal override IEnumerable<Rule> Rules(Host host) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        return sdk.Document is null ? [] : [
            new Rule.Call([.. sdk.ActiveDocument, .. sdk.MainWindow, .. sdk.DocumentOverloads.Keys], (found, analysis) => {
                if (Target(found) is { } member && found.SemanticModel is { } model && !Compared(sdk, found)
                    && Holders(sdk, host.Compilation, Scope(found, analysis.ContainingSymbol)).FirstOrDefault() is ({ } holder, var carrier))
                    analysis.ReportDiagnostic(Descriptors.s_activeDocument.With(
                        found.Syntax.GetLocation(), model, Passed(sdk, found, member, holder, carrier), analysis.CancellationToken, Label(member), Shown(holder, carrier)));
            }),
        ];
    }

    private static ImmutableArray<IParameterSymbol> Scope(IOperation found, ISymbol containing)
        => (Ancestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation), containing) switch {
            (IAnonymousFunctionOperation { Symbol.Parameters: var parameters }, _) => parameters,
            (ILocalFunctionOperation { Symbol.Parameters: var parameters }, _) => parameters,
            (_, IMethodSymbol { Parameters: var parameters }) => parameters,
            _ => [],
        };

    private static IEnumerable<(IParameterSymbol Holder, IPropertySymbol? Carrier)> Holders(RhinoSdk sdk, Compilation compilation, ImmutableArray<IParameterSymbol> parameters)
        => parameters.Where(parameter => Same(parameter.Type, sdk.Document)).Select(static parameter => (parameter, (IPropertySymbol?)null)).Concat(
            from parameter in parameters
            from carrier in Bases(parameter.Type).SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>()
            where carrier is { IsStatic: false, IsIndexer: false, GetMethod: not null } && Same(carrier.Type, sdk.Document)
                && compilation.IsSymbolAccessibleWithin(carrier, compilation.Assembly)
            select (parameter, carrier));

    private static bool Compared(RhinoSdk sdk, IOperation read)
        => Chain(read, held => held.Parent switch {
            IConversionOperation conversion => conversion,
            IConditionalAccessOperation { Operation: var source, WhenNotNull: IPropertyReferenceOperation { Property: var serial } } access
                when source == held && Among(serial, sdk.Serials) => access,
            IPropertyReferenceOperation { Instance: var source, Property: var serial } access when source == held && Among(serial, sdk.Serials) => access,
            _ => null,
        }).Last().Parent switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } => true,
            IIsPatternOperation { Pattern: var pattern } => Absent(pattern),
            _ => false,
        };

    private static bool Absent(IPatternOperation pattern)
        => pattern switch {
            IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } } => true,
            INegatedPatternOperation { Pattern: var negated } => Absent(negated),
            _ => false,
        };

    private static ImmutableArray<Edit> Passed(RhinoSdk sdk, IOperation found, ISymbol member, IParameterSymbol holder, IPropertySymbol? carrier)
        => (Among(member, sdk.ActiveDocument), Window(sdk, member), found.Syntax, carrier) switch {
            (true, _, var read, null) => [Edits.Replace(read, $"{holder}")],
            (true, _, var read, { } held) => [Edits.Replace(read, $"{holder}.{held}")],
            (false, { } window, MemberAccessExpressionSyntax { Expression: var owner } read, null) => [Edits.Replace(read, $"{owner}.{window}({holder})")],
            (false, { } window, MemberAccessExpressionSyntax { Expression: var owner } read, { } held) => [Edits.Replace(read, $"{owner}.{window}({holder}.{held})")],
            (false, { } window, var read, null) => [Edits.Replace(read, $"{window}({holder})")],
            (false, { } window, var read, { } held) => [Edits.Replace(read, $"{window}({holder}.{held})")],
            _ => [],
        };

    private static IMethodSymbol? Window(RhinoSdk sdk, ISymbol member)
        => sdk.DocumentWindow.OfType<IMethodSymbol>().Where(_ => Among(member, sdk.MainWindow))
            .FirstOrDefault(window => window.Parameters is [{ Type: var type }] && Same(type, sdk.Document));

    private static string Shown(IParameterSymbol holder, IPropertySymbol? carrier)
        => carrier switch {
            { } held => $"{holder.Name}.{held.Name}",
            null => holder.Name,
        };
}

public sealed class EmptyStringDeleteRule() : RuleSource(Descriptors.s_emptyStringDelete) {
    internal override IEnumerable<Rule> Rules(Host host) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<ISymbol> empty = host.Members("F:System.String.Empty");
        return [
            new Rule.Call([.. sdk.Erasures.Keys], (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } table, TargetMethod: var write, SemanticModel: { } model } call
                    && sdk.Erasures.TryGetValue(Declaration(write), out ImmutableArray<ISymbol> deletes)
                    && call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == write.Parameters.Length - 1) is { Value: var value }
                    && host.Flow(call, analysis.GetControlFlowGraph()).Origins(value) is { IsEmpty: false } origins
                    && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: null or "" } || (origin is IFieldReferenceOperation { Field: var field } && Among(field, empty))))
                    analysis.ReportDiagnostic(Descriptors.s_emptyStringDelete.With(
                        call.Syntax.GetLocation(), model, Erased(call, table, value, deletes), analysis.CancellationToken, table.Syntax, value.Syntax));
            }),
        ];
    }

    private static ImmutableArray<Edit> Erased(IInvocationOperation call, IOperation table, IOperation value, ImmutableArray<ISymbol> deletes)
        => (Consumer(call), deletes.OfType<IMethodSymbol>().FirstOrDefault(),
            call.Arguments.Where(argument => argument.Value != value).OrderBy(static argument => argument.Syntax.SpanStart).ToImmutableArray()) switch {
                (IExpressionStatementOperation, { } delete, [var key]) => [Edits.Replace(call.Syntax, $"{table}.{delete}({key})")],
                (IExpressionStatementOperation, { } delete, [var section, var entry]) => [Edits.Replace(call.Syntax, $"{table}.{delete}({section}, {entry})")],
                _ => [],
            };
}

public sealed class ForeignTableIndexRule() : RuleSource(Descriptors.s_foreignTableIndex) {
    internal override IEnumerable<Rule> Rules(Host host) {
        TableRows rows = host.Table(static held => new TableRows(held.Table(static sdk => new RhinoSdk(sdk))));
        return [
            new Rule.Call(rows.Sinks, (found, analysis) => {
                if (TableRows.Sunk(found) is ({ } holder, { IsEmpty: false } values) && Target(found) is { } member
                    && host.Flow(found, analysis.GetControlFlowGraph()) is var flow && rows.Owner(flow, holder) is { IsEmpty: false } target
                    && values.Select(value => rows.Foreign(flow, found, value, target)).OfType<ISymbol>().FirstOrDefault() is { } giver)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_foreignTableIndex, found.Syntax.GetLocation(), Label(member), Label(giver)));
            }),
        ];
    }
}

public sealed class UncommittedChangeRule() : RuleSource(Descriptors.s_uncommittedChange) {
    internal override IEnumerable<Rule> Rules(Host host) {
        ObjectRows rows = host.Table(static held => new ObjectRows(held.Table(static sdk => new RhinoSdk(sdk))));
        void Find(IOperation found, OperationAnalysisContext analysis) {
            if (ObjectRows.Written(found) is ( { } edited, { } member) && (Among(member, rows.Sdk.ObjectStates) || rows.Holders.Any(holder => Derives(edited.Type, holder)))
                && host.Flow(found, analysis.GetControlFlowGraph()) is var flow && rows.Changed(flow, edited, member) is { } changed && rows.Given(flow, changed)
                && Documents.Identity(flow, changed) is { IsEmpty: false } identity && flow.Escapes(found, held => rows.Commits(flow, held, identity)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_uncommittedChange, found.Syntax.GetLocation(), Label(member), changed.Syntax));
        }

        return rows.Sdk.ObjectStates.IsEmpty || rows.Sdk.Commits.IsEmpty ? [] : [
            new Rule.Call(rows.Edits, Find),
            new Rule.Operation([OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment], Find),
        ];
    }
}

public sealed class UnremovedHandlerRule() : RuleSource(Descriptors.s_unremovedHandler) {
    internal override IEnumerable<Rule> Rules(Host host) {
        HandlerRows rows = host.Table(static held => new HandlerRows(held.Table(static sdk => new RhinoSdk(sdk)), held.Table(static sdk => new GrasshopperSdk(sdk))));
        return rows.Hosts.IsEmpty ? [] : [
            new Rule.Type(scope => {
                if (scope.Symbol is INamedTypeSymbol { IsStatic: false } owner && rows.Ends(owner)) {
                    ConcurrentBag<(IEventSymbol Event, Location Site)> added = [];
                    ConcurrentBag<IEventSymbol> removed = [];
                    scope.RegisterOperationAction(analysis => {
                        if (analysis.Operation is IEventAssignmentOperation { EventReference: IEventReferenceOperation { Event: var subscribed }, HandlerValue: var handler } assignment
                            && rows.Rhino(subscribed) && Same(analysis.ContainingSymbol.ContainingType, owner)) {
                            if (!assignment.Adds) removed.Add(subscribed);
                            else if (HandlerRows.Owned(host.Flow(handler, analysis.GetControlFlowGraph()), handler)) added.Add((subscribed, assignment.Syntax.GetLocation()));
                        }
                    }, OperationKind.EventAssignment);
                    scope.RegisterSymbolEndAction(end => {
                        foreach ((IEventSymbol subscribed, Location site) in added.Where(row => !removed.Contains(row.Event, SymbolEqualityComparer.Default)))
                            end.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unremovedHandler, site, Label(subscribed), owner.Name));
                    });
                }
            }),
        ];
    }
}
