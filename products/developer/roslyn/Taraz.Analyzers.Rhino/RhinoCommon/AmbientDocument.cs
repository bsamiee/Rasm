using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentRule() : CompilationStartAnalyzer(Descriptors.ActiveDocument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<IMethodSymbol> windows = [
            .. sdk.DocumentWindow.OfType<IMethodSymbol>().Where(window => window.Parameters is [{ Type: var type }] && Same(type, sdk.Document)),
        ];
        return sdk.Document is not { } document ? [] : [
            new AnalyzerAction.MemberReference([.. sdk.ActiveDocument, .. sdk.MainWindow, .. sdk.DocumentOverloads.Keys], (found, analysis) => {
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
                    analysis.ReportDiagnostic(Descriptors.ActiveDocument.With(
                        found.Syntax.GetLocation(), model, edits, analysis.CancellationToken, Label(member), carrier is null ? holder.Name : $"{holder.Name}.{carrier.Name}"));
                }
            }),
            new AnalyzerAction.MemberReference(sdk.Sweeps, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } sweeper } call
                    && Holder(document, host.Compilation, CallGraph.Caller(found, analysis)) is ({ } holder, var carrier)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(sweeper) is [IObjectCreationOperation { Type: var made } creation]
                    && sdk.SweepTolerances.Any(tolerance => Same(tolerance.ContainingType, made)
                        && flow.Before(call, step => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property } } assignment
                            && Same(property, tolerance) && flow.Sets(assignment, creation)).FromEntry))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), Label(call.TargetMethod),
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

    private static bool Compared(RhinoCommonSymbols sdk, IOperation read)
        => Chain(read, held => held.Parent switch {
            IConversionOperation conversion => conversion,
            IConditionalAccessOperation { Operation: var source, WhenNotNull: IPropertyReferenceOperation { Property: var serial } } access
                when source == held && Among(serial, sdk.Serials) => access,
            IPropertyReferenceOperation { Instance: var source, Property: var serial } access when source == held && Among(serial, sdk.Serials) => access,
            _ => null,
        }).Last().Parent switch {
            IArgumentOperation { Parent: IInvocationOperation call } => DataFlow.Compared(call, sdk.ReferenceComparison) is not null,
            IBinaryOperation comparison => DataFlow.Compared(comparison, sdk.ReferenceComparison) is not null,
            IIsPatternOperation { Pattern: var pattern } => Chain(pattern, static held => held is INegatedPatternOperation negated ? negated.Pattern : null).Last()
                is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } },
            IAssignmentOperation assignment when assignment.Target == read => true,
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignTableIndexRule() : CompilationStartAnalyzer(Descriptors.ForeignTableIndex) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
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
        ImmutableArray<object> Owner(DataFlow flow, IOperation value)
            => flow.ReachingDefinitions(value, held => held switch {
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
                ? flow.Identity(document) : [];

        bool Joined(DataFlow flow, IOperation condition, bool holds, ImmutableArray<object> source, ImmutableArray<object> target) {
            ImmutableArray<object> Document(IOperation operand)
                => flow.Identity(operand) is var identity && identity is [.., IPropertySymbol serial] && Among(serial, sdk.Serials)
                    ? identity.RemoveAt(identity.Length - 1) : identity;
            return (Stripped(condition) is IBinaryOperation { OperatorKind: BinaryOperatorKind.NotEquals } ? !holds : holds)
                && DataFlow.Compared(condition, sdk.ReferenceComparison) is (var left, var right)
                && (Document(left), Document(right)) is var (one, other)
                && ((DataFlow.SameIdentity(one, source) && DataFlow.SameIdentity(other, target))
                    || (DataFlow.SameIdentity(other, source) && DataFlow.SameIdentity(one, target)));
        }

        return sdk.IndexSinks.IsEmpty || indexes.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.IndexSinks, (found, analysis) => {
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
                        let origins = flow.ReachingDefinitions(value)
                        where origins.Length is 1
                        let producer = Target(origins[0])
                        where Among(producer, indexes)
                        let source = Owner(flow, origins[0])
                        where !source.IsEmpty && !DataFlow.SameIdentity(source, target)
                            && !flow.Guarded(found, (condition, holds) => Joined(flow, condition, holds, source, target))
                        select producer).FirstOrDefault() is { } giver)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ForeignTableIndex, found.Syntax.GetLocation(), Label(member), Label(giver)));
            }),
        ];
    }
}
