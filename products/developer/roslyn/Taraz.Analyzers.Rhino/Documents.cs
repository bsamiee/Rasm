using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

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

    internal static bool SameIdentity(ImmutableArray<object> left, ImmutableArray<object> right)
        => !left.IsEmpty && left.Length == right.Length && left.Zip(right, static (one, other) => (one, other) switch {
            (ISymbol symbol, ISymbol held) => SymbolEqualityComparer.Default.Equals(symbol, held),
            _ => Equals(one, other),
        }).All(static same => same);

    internal static (IOperation Left, IOperation Right)? Compared(IOperation operation, ISymbol? referenceEquals)
        => Stripped(operation) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                => (left, right),
            IInvocationOperation call when Same(call.TargetMethod, referenceEquals) && Argument(call, 0) is { } left && Argument(call, 1) is { } right
                => (left, right),
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ActiveDocumentRule() : RuleSource(Descriptors.s_activeDocument) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<IMethodSymbol> windows = [
            .. sdk.DocumentWindow.OfType<IMethodSymbol>().Where(window => window.Parameters is [{ Type: var type }] && Same(type, sdk.Document)),
        ];
        return sdk.Document is not { } document ? [] : [
            new Rule.Call([.. sdk.ActiveDocument, .. sdk.MainWindow, .. sdk.DocumentOverloads.Keys], (found, analysis) => {
                if (found is not IMethodReferenceOperation && Target(found) is { } member && found.SemanticModel is { } model && !Compared(sdk, found)
                    && Holder(document, host.Compilation, CallGraph.Caller(found, analysis)) is ({ } holder, var carrier)) {
                    ImmutableArray<ISymbol> path = carrier is null ? [holder] : [holder, carrier];
                    ImmutableArray<Edit> edits = (Among(member, sdk.ActiveDocument), Among(member, sdk.MainWindow), found.Syntax, windows) switch {
                        (true, _, var read, _) => [Edits.Replace(read, $"{path:.}")],
                        (_, true, MemberAccessExpressionSyntax { Expression: var receiver } read, [var window])
                            => [Edits.Replace(read, $"{receiver}.{window}({path:.})")],
                        (_, true, var read, [var window]) => [Edits.Replace(read, $"{window}({path:.})")],
                        _ => [],
                    };
                    analysis.ReportDiagnostic(Descriptors.s_activeDocument.With(
                        found.Syntax.GetLocation(), model, edits, analysis.CancellationToken, Label(member), carrier is null ? holder.Name : $"{holder.Name}.{carrier.Name}"));
                }
            }),
            new Rule.Call(sdk.Sweeps, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } sweeper } call
                    && Holder(document, host.Compilation, CallGraph.Caller(found, analysis)) is ({ } holder, var carrier)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Origins(sweeper) is [IObjectCreationOperation { Type: var made } creation]
                    && sdk.SweepTolerances.Any(tolerance => Same(tolerance.ContainingType, made)
                        && flow.Before(call, step => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property } } assignment
                            && Same(property, tolerance) && flow.Sets(assignment, creation)).FromEntry))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_activeDocument, call.Syntax.GetLocation(), Label(call.TargetMethod),
                        carrier is null ? holder.Name : $"{holder.Name}.{carrier.Name}"));
            }),
        ];
    }

    private static (IParameterSymbol? Holder, IPropertySymbol? Carrier) Holder(INamedTypeSymbol document, Compilation compilation, ISymbol owner)
        => owner is IMethodSymbol { Parameters: var parameters, ContainingType: { } within }
            ? parameters.Where(parameter => Same(parameter.Type, document)).Take(2).ToImmutableArray() switch {
                [var direct] => (direct, null),
                [] => (from parameter in parameters
                       from carrier in Bases(parameter.Type).SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>()
                       where carrier is { IsStatic: false, IsIndexer: false, GetMethod: { } getter }
                           && Same(carrier.Type, document) && compilation.IsSymbolAccessibleWithin(getter, within, parameter.Type)
                       select (parameter, carrier)).Take(2).ToImmutableArray() is [var only] ? only : default,
                _ => default,
            }
            : default;

    private static bool Compared(RhinoSdk sdk, IOperation read)
        => Chain(read, held => held.Parent switch {
            IConversionOperation conversion => conversion,
            IConditionalAccessOperation { Operation: var source, WhenNotNull: IPropertyReferenceOperation { Property: var serial } } access
                when source == held && Among(serial, sdk.Serials) => access,
            IPropertyReferenceOperation { Instance: var source, Property: var serial } access when source == held && Among(serial, sdk.Serials) => access,
            _ => null,
        }).Last().Parent switch {
            IArgumentOperation { Parent: IInvocationOperation call } => Documents.Compared(call, sdk.ReferenceComparison) is not null,
            IBinaryOperation comparison => Documents.Compared(comparison, sdk.ReferenceComparison) is not null,
            IIsPatternOperation { Pattern: var pattern } => Chain(pattern, static held => held is INegatedPatternOperation negated ? negated.Pattern : null).Last()
                is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } },
            IAssignmentOperation assignment when assignment.Target == read => true,
            _ => false,
        };
}

public sealed class ForeignTableIndexRule() : RuleSource(Descriptors.s_foreignTableIndex) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<ISymbol> tables = sdk.TableProperties;
        ImmutableArray<ISymbol> indexes = [
            .. sdk.Indexes, .. sdk.AttributeIndexes,
            .. host.Members(
                "P:Rhino.DocObjects.Tables.LayerTable.CurrentLayerIndex", "P:Rhino.DocObjects.Tables.MaterialTable.CurrentMaterialIndex",
                "P:Rhino.DocObjects.Tables.LinetypeTable.CurrentLinetypeIndex", "P:Rhino.DocObjects.Tables.DimStyleTable.CurrentIndex",
                "O:Rhino.DocObjects.Tables.LayerTable.Find", "O:Rhino.DocObjects.Tables.LayerTable.FindByFullPath", "O:Rhino.DocObjects.Tables.LayerTable.Add",
                "O:Rhino.DocObjects.Tables.LayerTable.AddPath", "O:Rhino.DocObjects.Tables.LayerTable.CreateLayer", "O:Rhino.DocObjects.Tables.LayerTable.AddReferenceLayer",
                "O:Rhino.DocObjects.Tables.MaterialTable.Find", "O:Rhino.DocObjects.Tables.MaterialTable.Add",
                "O:Rhino.DocObjects.Tables.LinetypeTable.Find", "O:Rhino.DocObjects.Tables.LinetypeTable.Add",
                "O:Rhino.DocObjects.Tables.LinetypeTable.AddReferenceLinetype", "O:Rhino.DocObjects.Tables.LinetypeTable.LinetypeIndexForObject",
                "O:Rhino.DocObjects.Tables.DimStyleTable.Add", "O:Rhino.DocObjects.Tables.InstanceDefinitionTable.InstanceDefinitionIndex",
                "O:Rhino.DocObjects.Tables.InstanceDefinitionTable.Add", "O:Rhino.DocObjects.Tables.InstanceDefinitionTable.CreateFromFile")
                .Where(static member => Typed(member)?.SpecialType is SpecialType.System_Int32),
        ];
        ImmutableArray<ISymbol> owners = [
            .. tables.Select(Typed).OfType<INamedTypeSymbol>().SelectMany(static type => Bases(type)).Distinct<ITypeSymbol>(SymbolEqualityComparer.Default),
        ];
        ImmutableArray<object> Owner(Flow flow, IOperation value)
            => flow.Origins(value, held => held switch {
                IMemberReferenceOperation { Member: var member } when Among(member, tables) => null,
                IPropertyReferenceOperation { Property: var member, Instance: var receiver }
                    when Among(member, indexes) || Among(member, sdk.ObjectStates) || Among(member.ContainingType, owners) => receiver,
                IInvocationOperation { TargetMethod: var member, Instance: var receiver }
                    when Among(member, indexes) || Among(member.ContainingType, owners) => receiver,
                IArrayElementReferenceOperation array => array.ArrayReference,
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
                IConditionalAccessInstanceOperation receiver => Ancestor<IConditionalAccessOperation>(receiver, access => access.Operation.Syntax == receiver.Syntax)?.Operation,
                _ => null,
            }) is [IPropertyReferenceOperation { Property: var table, Instance: { } document }] && Among(table, tables)
                ? Documents.Identity(flow, document) : [];

        bool Joined(Flow flow, IOperation condition, bool holds, ImmutableArray<object> source, ImmutableArray<object> target) {
            ImmutableArray<object> Document(IOperation operand)
                => Documents.Identity(flow, operand) is var identity && identity is [.., IPropertySymbol serial] && Among(serial, sdk.Serials)
                    ? identity.RemoveAt(identity.Length - 1) : identity;
            return (Stripped(condition) is IBinaryOperation { OperatorKind: BinaryOperatorKind.NotEquals } ? !holds : holds)
                && Documents.Compared(condition, sdk.ReferenceComparison) is (var left, var right)
                && (Document(left), Document(right)) is var (one, other)
                && ((Documents.SameIdentity(one, source) && Documents.SameIdentity(other, target))
                    || (Documents.SameIdentity(other, source) && Documents.SameIdentity(one, target)));
        }

        return sdk.IndexSinks.IsEmpty || indexes.IsEmpty ? [] : [
            new Rule.Call(sdk.IndexSinks, (found, analysis) => {
                (IOperation? Holder, ImmutableArray<IArgumentOperation> Arguments, IOperation? Assigned) sink = found switch {
                    IInvocationOperation call => (call.Instance, call.Arguments, null),
                    IPropertyReferenceOperation { Property.IsIndexer: true } indexer => (indexer.Instance, indexer.Arguments, null),
                    IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation assignment } property when assignment.Target == found
                        => (property.Instance, [], assignment.Value),
                    _ => (null, [], null),
                };
                ImmutableArray<IOperation> values = sink.Assigned is { } assigned ? [assigned]
                    : [.. sink.Arguments.Where(argument => argument is { IsImplicit: false, Parameter: { } parameter } && sdk.TableIndex(parameter))
                        .Select(static argument => argument.Value)];
                if (sink.Holder is { } holder && !values.IsEmpty && Target(found) is { } member
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Owner(flow, holder) is { IsEmpty: false } target
                    && (from value in values
                        let origins = flow.Origins(value)
                        where origins.Length is 1
                        let producer = Target(origins[0])
                        where Among(producer, indexes)
                        let source = Owner(flow, origins[0])
                        where !source.IsEmpty && !Documents.SameIdentity(source, target)
                            && !flow.Guarded(found, (condition, holds) => Joined(flow, condition, holds, source, target))
                        select producer).FirstOrDefault() is { } giver)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_foreignTableIndex, found.Syntax.GetLocation(), Label(member), Label(giver)));
            }),
        ];
    }
}

public sealed class UncommittedChangeRule() : RuleSource(Descriptors.s_uncommittedChange) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<ISymbol> immediate = host.Members(
            "O:Rhino.Geometry.GeometryBase.SetUserString", "O:Rhino.Geometry.GeometryBase.DeleteUserString", "O:Rhino.Geometry.GeometryBase.DeleteAllUserStrings",
            "O:Rhino.DocObjects.ObjectAttributes.SetUserString", "O:Rhino.DocObjects.ObjectAttributes.DeleteUserString",
            "O:Rhino.DocObjects.ObjectAttributes.DeleteAllUserStrings");
        ImmutableArray<ITypeSymbol> holders = [.. sdk.ObjectStates.Select(Typed).OfType<ITypeSymbol>()];
        INamedTypeSymbol? table = sdk.Objects.Select(Typed).OfType<INamedTypeSymbol>().FirstOrDefault();
        INamedTypeSymbol? reference = host.Type("T:Rhino.DocObjects.ObjRef");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ISymbol? documentOf = host.Members("P:Rhino.DocObjects.RhinoObject.Document").FirstOrDefault();
        ISymbol? privateCopy = host.Members("M:Rhino.Runtime.CommonObject.EnsurePrivateCopy").FirstOrDefault();
        ImmutableArray<ISymbol> effects = [
            .. sdk.GeometryEdits.Concat(sdk.AttributeEdits).Where(member => !Overridden(member).Any(held => Among(held, immediate))),
        ];

        void Find(IOperation found, OperationAnalysisContext analysis) {
            (IOperation? edited, ISymbol? member, IOperation? assigned) = found switch {
                IInvocationOperation call => (call.Instance, call.TargetMethod, null),
                IAssignmentOperation { Target: IMemberReferenceOperation write } assignment => (write.Instance, write.Member, assignment.Value),
                IIncrementOrDecrementOperation { Target: IMemberReferenceOperation write } => (write.Instance, write.Member, null),
                _ => (null, null, null),
            };
            if (edited is null || member is null || (!Among(member, sdk.ObjectStates) && !Bases(edited.Type).Any(type => Among(type, holders)))) return;

            Flow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
            (IOperation? changed, ISymbol? state, IOperation? payload) = Among(member, sdk.ObjectStates) ? (edited, member, assigned)
                : flow.Origins(edited) is [IPropertyReferenceOperation { Property: var stateProperty, Instance: { } objectOwner } stateRead]
                    && Among(stateProperty, sdk.ObjectStates)
                    ? (objectOwner, stateProperty, stateRead) : default;
            if (changed is null || state is null
                || (!Among(member, sdk.ObjectStates) && payload is not null && privateCopy is not null
                    && !flow.Before(found, step => step is IInvocationOperation { TargetMethod: var method, Instance: { } receiver }
                        && Overridden(method).Any(held => Same(held, privateCopy))
                        && flow.Origins(receiver) is [var copy] && copy.Syntax == payload.Syntax).FromEntry)
                || flow.Origins(changed, static held => held switch {
                    IArrayElementReferenceOperation array => array.ArrayReference,
                    IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
                    _ => null,
                }) is not { IsEmpty: false } origins
                || !origins.All(origin => Target(origin) is { } giver && (Among(giver, sdk.ObjectGivers) || Same(giver.ContainingType, table)))) return;

            ImmutableArray<object> identity = Documents.Identity(flow, changed);
            ImmutableArray<object> value = payload is null ? [] : Documents.Identity(flow, payload);
            bool Owns(IOperation document)
                => (flow.Origins(document) is [IPropertyReferenceOperation { Property: var property, Instance: { } owner }] && Same(property, documentOf) && Object(owner))
                || (Documents.Identity(flow, document) is { IsEmpty: false } documentIdentity
                && origins.All(origin => (origin switch {
                    IMemberReferenceOperation access => access.Instance,
                    IInvocationOperation call => call.Instance,
                    _ => null,
                }) is { } tableReceiver && flow.Origins(tableReceiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } source }]
                    && Among(objects, sdk.Objects) && Documents.SameIdentity(Documents.Identity(flow, source), documentIdentity)));
            bool Object(IOperation candidate)
                => flow.Origins(candidate) is [var origin] && origin switch {
                    IPropertyReferenceOperation { Property: var id, Instance: { } owner } when Among(id, sdk.ObjectIds) => Object(owner),
                    IObjectCreationOperation { Type: var made, Arguments: var arguments } when Same(made, reference)
                        => arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.RhinoObject) || Same(argument.Parameter?.Type, reference)) is { Value: var next }
                            ? Object(next)
                            : arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, sdk.Document)) is { Value: var document } && Owns(document)
                                && arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, guid)) is { Value: var key } && Object(key),
                    _ => Documents.SameIdentity(Documents.Identity(flow, origin), identity),
                };
            bool Persists(IOperation held)
                => held is IInvocationOperation { TargetMethod: var method, Instance: { } receiver } call && Overridden(method).Any(commit => Among(commit, sdk.Commits))
                && (method.Parameters.IsEmpty ? Object(receiver)
                    : flow.Origins(receiver) is [IPropertyReferenceOperation { Property: var objects, Instance: { } document }] && Among(objects, sdk.Objects)
                        && Owns(document) && Argument(call, 0) is { } key && Object(key)
                        && Argument(call, 1) is { } replacement && Typed(state) is INamedTypeSymbol type && Derives(method.Parameters[1].Type, type) && !value.IsEmpty
                        && Documents.SameIdentity(Documents.Identity(flow, replacement), value));
            if (!identity.IsEmpty && flow.Escapes(found, Persists))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_uncommittedChange, found.Syntax.GetLocation(), Label(member), changed.Syntax));
        }

        return sdk.ObjectStates.IsEmpty || sdk.Commits.IsEmpty ? [] : [
            new Rule.Call(effects, Find),
            new Rule.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment, OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement], Find),
        ];
    }
}

public sealed class UnremovedHandlerRule() : RuleSource(Descriptors.s_unremovedHandler) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        GrasshopperSdk grasshopper = host.Table(static held => new GrasshopperSdk(held));
        ImmutableArray<IAssemblySymbol> assemblies = [.. new[] { sdk.Document?.ContainingAssembly, grasshopper.Component?.ContainingAssembly }.OfType<IAssemblySymbol>()];
        ImmutableArray<INamedTypeSymbol> ending = [.. new[] { sdk.Widget, sdk.Conduit }.OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> faces = [.. new[] { sdk.Panel, grasshopper.DocumentObject }.OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> lasting = [.. new[] { sdk.PlugIn, sdk.Command }.OfType<INamedTypeSymbol>()];

        return assemblies.IsEmpty ? [] : [
            new Rule.Type(scope => {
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

                    Flow flow = host.Flow(assignment, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                    ImmutableArray<ISymbol?> Stored(IFieldSymbol field, IOperation site)
                        => flow.Before(site, held => held is ISimpleAssignmentOperation write && Same(Handler(write.Target), field)) switch {
                            ({ IsEmpty: false } writes, false) => [.. writes.OfType<ISimpleAssignmentOperation>()
                                .SelectMany(write => flow.Origins(write.Value)).Select(Handler).Distinct(SymbolEqualityComparer.Default)],
                            _ => [field],
                        };
                    ImmutableArray<IOperation> origins = flow.Origins(assignment.HandlerValue);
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
                            end.ReportDiagnostic(Diagnostic.Create(Descriptors.s_unremovedHandler, site, Label(subscribed), owner.Name));
                });
            }),
        ];
    }
}

public sealed class HeadlessEventRule() : RuleSource(Descriptors.s_headlessEvent) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        RhinoSdk sdk = host.Table(static held => new RhinoSdk(held));
        ImmutableArray<ISymbol> watched = [
            .. from direct in sdk.Document?.GetMembers().OfType<IEventSymbol>() ?? []
               where direct.IsStatic
                   && sdk.Watchers.OfType<IEventSymbol>().Any(watcher => string.Equals(watcher.Name, direct.Name, StringComparison.Ordinal) && Same(watcher.Type, direct.Type))
               select direct,
        ];
        ImmutableArray<ISymbol> eventDocuments = host.Members(
            "P:Rhino.DocumentEventArgs.Document", "P:Rhino.DocumentEventArgs.DocumentSerialNumber",
            "P:Rhino.DocObjects.RhinoReplaceObjectEventArgs.Document", "P:Rhino.DocObjects.RhinoReplaceObjectEventArgs.DocumentSerialNumber");
        ImmutableArray<ISymbol> eventObjects = host.Members(
            "P:Rhino.DocObjects.RhinoObjectEventArgs.TheObject", "P:Rhino.DocObjects.RhinoReplaceObjectEventArgs.OldRhinoObject");
        ISymbol? documentOf = host.Members("P:Rhino.DocObjects.RhinoObject.Document").FirstOrDefault();

        return watched.IsEmpty || sdk.Headless.IsEmpty || (eventDocuments.IsEmpty && documentOf is null) ? [] : [
            new Rule.Operation([OperationKind.EventAssignment], (found, analysis) => {
                if (found is not IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var subscribed }, HandlerValue: var handler }
                    || !Among(subscribed, watched)) return;

                Flow flow = host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                ImmutableArray<IOperation> Sources(IOperation operand)
                    => flow.Origins(operand, held => held switch {
                        IPropertyReferenceOperation { Property: var property, Instance: var across } when Among(property, sdk.Serials) => across,
                        IConditionalAccessInstanceOperation receiver
                            => Ancestor<IConditionalAccessOperation>(receiver, access => access.Operation.Syntax == receiver.Syntax)?.Operation,
                        _ => null,
                    });
                bool EventDocument(ImmutableArray<IOperation> sources, IMethodSymbol callback)
                    => sources is [IPropertyReferenceOperation { Property: var member, Instance: { } receiver }]
                    && (Among(member, eventDocuments) ? receiver
                        : Same(member, documentOf)
                            && flow.Origins(receiver) is [IPropertyReferenceOperation { Property: var moved, Instance: { } argument }] && Among(moved, eventObjects)
                            ? argument : null) is { } carried
                    && flow.Origins(carried) is [IParameterReferenceOperation { Parameter: var parameter }] && Same(parameter.ContainingSymbol, callback);
                IEnumerable<(IMethodSymbol Callback, IBlockOperation Body)> callbacks = flow.Origins(handler).SelectMany(origin => origin switch {
                    IAnonymousFunctionOperation lambda => new[] { (lambda.Symbol, lambda.Body) },
                    IMethodReferenceOperation { Method.MethodKind: MethodKind.LocalFunction, Method: var method }
                        => from local in Root(found).Descendants().OfType<ILocalFunctionOperation>()
                           let body = local.Body
                           where body is not null && Same(method, local.Symbol)
                           select (local.Symbol, body),
                    _ => [],
                });
                static bool Descend(IOperation operation) => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation);
                static bool Work(IOperation? arm)
                    => arm?.DescendantsAndSelf(Descend)
                        .Any(static operation => operation is IInvocationOperation or IAssignmentOperation or IIncrementOrDecrementOperation) is true;
                ISymbol? missed = (
                    from callback in callbacks
                    from choice in callback.Body.Descendants(Descend).OfType<IConditionalOperation>()
                    let check = Stripped(choice.Condition)
                    let equality = check is not (IBinaryOperation { OperatorKind: BinaryOperatorKind.NotEquals } or IUnaryOperation { OperatorKind: UnaryOperatorKind.Not })
                    where Work(equality ? choice.WhenTrue : choice.WhenFalse)
                        || (!equality && choice.WhenFalse is null && choice.WhenTrue is IReturnOperation or IBlockOperation { Operations: [IReturnOperation] }
                            && choice.Parent is IBlockOperation parent
                            && parent.Operations.Skip(parent.Operations.IndexOf(choice) + 1).Any(Work))
                        let operands = Documents.Compared(check is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null } negated
                            ? negated.Operand : check, sdk.ReferenceComparison)
                    where operands is not null let pair = operands.GetValueOrDefault()
                    let one = Sources(pair.Left)
                    let other = Sources(pair.Right)
                    let possible = EventDocument(one, callback.Callback) ? other : EventDocument(other, callback.Callback) ? one : []
                    where possible is [IInvocationOperation]
                    let maker = Target(possible[0])
                    where Among(maker, sdk.Headless)
                    select maker).FirstOrDefault();
                if (missed is not null) analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_headlessEvent, found.Syntax.GetLocation(), Label(subscribed), Label(missed)));
            }),
        ];
    }
}
