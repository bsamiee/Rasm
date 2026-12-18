using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentRule() : CompilationStartAnalyzer(Descriptors.ActiveDocument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<IMethodSymbol> windows = [
            .. sdk.DocumentWindow.OfType<IMethodSymbol>().Where(window => window.Parameters is [{ Type: var type }] && IsSame(type, sdk.Document)),
        ];
        ImmutableArray<ISymbol> sections = host.Members("O:Rhino.Geometry.Brep.CreateContourCurves");
        ImmutableArray<ISymbol> divisions = host.Members("M:Rhino.Geometry.Curve.DivideAsContour(Rhino.Geometry.Point3d,Rhino.Geometry.Point3d,System.Double)");
        ImmutableArray<ISymbol> lofts = host.Members(
            "O:Rhino.Geometry.Brep.CreateFromLoft", "O:Rhino.Geometry.Brep.CreateFromLoftRebuild", "O:Rhino.Geometry.Brep.CreateFromLoftRefit");
        IFieldSymbol? straight = host.Members("F:Rhino.Geometry.LoftType.Straight").OfType<IFieldSymbol>().FirstOrDefault();
        INamedTypeSymbol? raised = host.Type(typeof(EventArgs));
        ImmutableArray<ISymbol> tables = [.. sdk.Objects.Select(MemberType).OfType<INamedTypeSymbol>().SelectMany(static table => BaseTypesAndSelf(table))];
        ConcurrentDictionary<ISymbol, ImmutableArray<ISymbol>> paths = new(SymbolEqualityComparer.Default);

        ImmutableArray<ISymbol> Stated(ISymbol owner) {
            if (owner is not IMethodSymbol { Parameters: var parameters, ContainingType: { } within }) return [];
            ImmutableArray<ImmutableArray<ISymbol>> carried = [
                .. from parameter in parameters
                   from carrier in BaseTypesAndSelf(parameter.Type).SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>()
                   where carrier is { IsStatic: false, IsIndexer: false, GetMethod: { } getter }
                       && IsSame(carrier.Type, sdk.Document) && host.Compilation.IsSymbolAccessibleWithin(getter, within, parameter.Type)
                   select ImmutableArray.Create<ISymbol>(parameter, carrier),
            ];
            return (parameters.Where(parameter => IsSame(parameter.Type, sdk.Document)).Take(2).ToImmutableArray(), carried) switch {
                ([], []) => [],
                ([], [var only]) => only,
                ([var direct], _) when raised is null || !carried.Any(path => InheritsFrom(MemberType(path[0]), raised)) => [direct],
                _ => default,
            };
        }

        static IOperation? Function(IOperation held) => FirstAncestor<IOperation>(held, static outer => outer is IAnonymousFunctionOperation or ILocalFunctionOperation);

        bool Immediate(IOperation function)
            => function switch {
                IAnonymousFunctionOperation { Symbol.IsStatic: false } => ExplicitParent(function) is IDelegateCreationOperation made
                    && ExplicitParent(made) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var taker } }
                    && (IsOneOf(taker, sdk.Blocking) || !(taker.ReturnsVoid || taker.ReturnType.SpecialType is SpecialType.System_IDisposable
                        || taker.ReturnType.AllInterfaces.Any(static face => face.SpecialType is SpecialType.System_IDisposable))),
                ILocalFunctionOperation { Symbol: { IsStatic: false } local }
                    => !Root(function).Descendants().Any(held => held is IMethodReferenceOperation { Method: var handed } && IsSame(handed, local)),
                _ => false,
            };

        ImmutableArray<ISymbol> Given(IOperation found, ISymbol member) {
            ImmutableArray<IOperation> functions = [.. Iterate(Function(found), Function)];
            return functions.Select(static ISymbol (function) => function is IAnonymousFunctionOperation lambda ? lambda.Symbol : ((ILocalFunctionOperation)function).Symbol).Append(member)
                .Take(functions.TakeWhile(Immediate).Count() + 1).Select(owner => paths.GetOrAdd(owner, Stated))
                .Where(static path => path.IsDefault || !path.IsEmpty).DefaultIfEmpty([]).First();
        }

        ImmutableArray<ISymbol> Detached(DataFlow flow, IOperation found)
            => flow.Before(found, held => held is IInvocationOperation { TargetMethod: var maker } && IsOneOf(maker, sdk.Headless)) is ([var made], false)
                && FirstAncestor<IVariableDeclaratorOperation>(made, static _ => true) is { Symbol: var local } && IsSame(local.Type, sdk.Document) ? [local] : [];

        IOperation? ReferencedSymbol(IOperation held)
            => held switch {
                IPropertyReferenceOperation { Property: var member, Instance: var receiver } when IsOneOf(member, sdk.Objects) || IsOneOf(member.ContainingType, tables) => receiver,
                IInvocationOperation { TargetMethod.ContainingType: var owner, Instance: var receiver } when IsOneOf(owner, tables) => receiver,
                IArrayElementReferenceOperation array => array.ArrayReference,
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
                _ => null,
            };

        bool Activated(DataFlow flow, IOperation condition, bool outcome)
            => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && equal == outcome && !IsNullConstant(left) && !IsNullConstant(right)
            && flow.Identity(left).Concat(flow.Identity(right)).OfType<ISymbol>().Any(held => IsOneOf(held, sdk.ActiveDocument));

        bool Absent(DataFlow flow, IOperation condition, bool outcome, ImmutableArray<ISymbol> path)
            => (SkipConversions(condition) switch {
                IIsNullOperation { Operand: var tested } when outcome => tested,
                IIsPatternOperation { Value: var tested, Pattern: var pattern }
                    when Iterate(pattern, static held => (held as INegatedPatternOperation)?.Pattern).ToImmutableArray() is var patterns
                        && (patterns[^1] switch {
                            IConstantPatternOperation { Value: var constant } when IsNullConstant(constant) => outcome,
                            IRecursivePatternOperation { PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true } => !outcome,
                            _ => patterns.Length % 2 is 0,
                        }) == (patterns.Length % 2 is 1) => tested,
                var test when DataFlow.Compared(test, sdk.Equalities) is (var left, var right, var equal) && equal == outcome && IsNullConstant(left) != IsNullConstant(right)
                    => IsNullConstant(left) ? right : left,
                _ => null,
            }) is { } missing
            && flow.Identity(missing) is { IsEmpty: false } identity && DataFlow.SameIdentity(identity, [.. path.Take(identity.Length)]);

        static string Shown(ImmutableArray<ISymbol> path) => string.Join(".", path.Select(static held => held.Name));

        return sdk.Document is null ? [] : [
            new AnalyzerAction.MemberReference([.. sdk.ActiveDocument, .. sdk.MainWindow, .. sdk.DocumentOverloads.Keys], (found, analysis) => {
                if (found is not IMethodReferenceOperation && TargetSymbol(found) is { } member && found.SemanticModel is { } model && !Compared(sdk, found)
                    && Given(found, analysis.ContainingSymbol) is { IsDefaultOrEmpty: false } path
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && !flow.Guarded(found, (condition, outcome) => Absent(flow, condition, outcome, path))) {
                    ImmutableArray<Edit> edits = (IsOneOf(member, sdk.ActiveDocument), IsOneOf(member, sdk.MainWindow), found.Syntax, windows) switch {
                        (true, _, var read, _) => [Edits.Replace(read, $"{path:.}")],
                        (_, true, MemberAccessExpressionSyntax { Expression: var receiver } read, [var window])
                            => [Edits.Replace(read, $"{receiver}.{window}({path:.})")],
                        (_, true, var read, [var window]) => [Edits.Replace(read, $"{window}({path:.})")],
                        _ => [],
                    };
                    analysis.ReportDiagnostic(Descriptors.ActiveDocument.With(
                        found.Syntax.GetLocation(), model, edits, analysis.CancellationToken, DisplayName(member), Shown(path), $"use `{Shown(path)}`"));
                }
            }),
            new AnalyzerAction.MemberReference([.. sections, .. divisions, .. lofts], (found, analysis) => {
                if (found is not IInvocationOperation { TargetMethod: var member } call) return;
                DataFlow flow = host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                bool loft = IsOneOf(member, lofts);
                if (Given(call, analysis.ContainingSymbol) is { IsDefault: false } given && (given.IsEmpty ? Detached(flow, call) : loft ? [] : given) is { IsEmpty: false } path
                    && (!loft || call.Arguments.Any(argument => straight is not null && IsSame(argument.Parameter?.Type, straight.ContainingType)
                        && flow.ReachingDefinitions(argument.Value) is { IsEmpty: false } kinds
                        && kinds.All(kind => kind.ConstantValue is { HasValue: true, Value: var chosen } && !Equals(chosen, straight.ConstantValue)))))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(member), Shown(path), loft && straight is not null
                        ? $"loft with `{DisplayName(straight)}` or check the result against `{Shown(path)}.ModelAbsoluteTolerance`"
                        : $"call `{(IsOneOf(member, sections) ? "Intersection.BrepPlane" : "Intersection.CurvePlane")}` with `{Shown(path)}.ModelAbsoluteTolerance`"));
            }),
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.DocObjects.RhinoObject.CreateSections"), (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } cut } call
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Detached(flow, call) is [var document]
                    && flow.ReachingDefinitions(cut, ReferencedSymbol) is { IsEmpty: false } owners
                    && owners.All(owner => IsOneOf(TargetSymbol(owner), sdk.Headless)
                        && document.DeclaringSyntaxReferences.Any(declared => declared.SyntaxTree == owner.Syntax.SyntaxTree && declared.Span.Contains(owner.Syntax.Span)))
                    && flow.Before(call, held => held is ISimpleAssignmentOperation { Target: var target } && IsOneOf(TargetSymbol(target), sdk.ActiveDocument)).FromEntry
                    && !flow.Guarded(call, (condition, outcome) => Activated(flow, condition, outcome)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), document.Name,
                        $"intersect its geometry with the plane at `{document.Name}.ModelAbsoluteTolerance`"));
            }),
            new AnalyzerAction.MemberReference(sdk.Sweeps, (found, analysis) => {
                if (found is IInvocationOperation { Instance: { } sweeper } call
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Given(call, analysis.ContainingSymbol) is { IsDefault: false } given && (given.IsEmpty ? Detached(flow, call) : given) is { IsEmpty: false } path
                    && flow.ReachingDefinitions(sweeper) is [IObjectCreationOperation { Type: var made } creation]
                    && sdk.SweepTolerances.Where(tolerance => IsSame(tolerance.ContainingType, made)
                        && flow.Before(call, step => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property } } assignment
                            && IsSame(property, tolerance) && flow.Sets(assignment, creation)).FromEntry).ToImmutableArray() is { IsEmpty: false } unset)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), Shown(path),
                        $"set {string.Join(" and ", unset.Select(static tolerance => $"`{tolerance.Name}`"))} from the tolerances of `{Shown(path)}`"));
            }),
        ];
    }

    private static bool Compared(RhinoCommonSymbols sdk, IOperation read)
        => Iterate(read, held => held.Parent switch {
            IConversionOperation conversion => conversion,
            IConditionalAccessOperation { Operation: var source, WhenNotNull: IPropertyReferenceOperation { Property: var serial } } access
                when source == held && IsOneOf(serial, sdk.Serials) => access,
            IPropertyReferenceOperation { Instance: var source, Property: var serial } access when source == held && IsOneOf(serial, sdk.Serials) => access,
            _ => null,
        }).Last().Parent switch {
            IArgumentOperation { Parent: IInvocationOperation call } => DataFlow.Compared(call, sdk.Equalities) is not null,
            IConditionalAccessOperation { WhenNotNull: IInvocationOperation call } => DataFlow.Compared(call, sdk.Equalities) is not null,
            (IInvocationOperation or IBinaryOperation) and var comparison => DataFlow.Compared(comparison, sdk.Equalities) is not null,
            IIsPatternOperation { Pattern: var pattern } => Iterate(pattern, static held => held is INegatedPatternOperation negated ? negated.Pattern : null).Last()
                is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } },
            IAssignmentOperation assignment when assignment.Target == read => true,
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignTableIndexRule() : CompilationStartAnalyzer(Descriptors.ForeignTableIndex) {
    private static readonly ImmutableArray<(string Owner, ImmutableArray<string> Takes, ImmutableArray<string> Gives)> s_rows = [
        ("Tables.LayerTable",
            ["SetCurrentLayerIndex", "FindNext", "FindIndex", "Modify", "ForceLayerVisible", "UndoModify", "Delete", "Purge", "Undelete", "Duplicate"],
            ["CurrentLayerIndex", "Find", "FindNext", "FindByFullPath", "Add", "AddPath", "CreateLayer", "AddReferenceLayer"]),
        ("Tables.MaterialTable", ["CurrentMaterialIndex", "FindIndex", "Modify", "ResetMaterial", "DeleteAt"], ["CurrentMaterialIndex", "Find", "Add"]),
        ("Tables.LinetypeTable",
            ["SetCurrentLinetypeIndex", "FindIndex", "Modify", "UndoModify", "Delete", "Undelete"],
            ["CurrentLinetypeIndex", "Find", "Add", "AddReferenceLinetype", "LinetypeIndexForObject"]),
        ("Tables.DimStyleTable", ["SetCurrent", "SetCurrentDimensionStyleIndex", "FindIndex", "Modify", "Delete"], ["CurrentIndex", "Add"]),
        ("Tables.InstanceDefinitionTable",
            ["Modify", "UndoModify", "ModifyGeometry", "ModifyInsertionPoint", "ModifyInsertionPlane", "ModifySourceArchive", "Delete", "Purge", "Undelete",
                "UpdateLinkedInstanceDefinition", "Export"],
            ["InstanceDefinitionIndex", "Add", "CreateFromFile"]),
        ("Tables.GroupTable",
            ["FindIndex", "AddToGroup", "Delete", "Undelete", "IsDeleted", "GroupName", "ChangeGroupName", "Hide", "Show", "Lock", "Unlock", "GroupObjectCount", "GroupMembers"],
            ["Find", "Add"]),
        ("Tables.HatchPatternTable", ["CurrentHatchPatternIndex", "FindIndex", "Modify", "Delete", "Rename"], ["CurrentHatchPatternIndex", "Find", "Add"]),
        ("Tables.SectionStyleTable", ["FindIndex", "Modify", "Delete", "InUse"], ["Find", "Add", "AddReferenceSectionStyle"]),
        ("Tables.ObjectTable", ["FindByGroup", "AddInstanceObject", "ReplaceInstanceObject"], []),
        ("ObjectAttributes",
            ["LayerIndex", "LinetypeIndex", "MaterialIndex", "SectionStyleIndex", "AddToGroup", "RemoveFromGroup"],
            ["LayerIndex", "LinetypeIndex", "MaterialIndex", "SectionStyleIndex"]),
        ("Layer", ["LinetypeIndex", "RenderMaterialIndex", "SectionStyleIndex"], ["LinetypeIndex", "RenderMaterialIndex", "SectionStyleIndex"]),
        ("SectionStyle", ["HatchIndex", "BoundaryLinetypeIndex"], ["HatchIndex", "BoundaryLinetypeIndex"]),
        ("ModelComponent", [], ["Index"]),
        ("InstanceDefinition", [], ["Index"]),
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<ISymbol> tables = host.Members(
            "P:Rhino.RhinoDoc.Layers", "P:Rhino.RhinoDoc.Materials", "P:Rhino.RhinoDoc.Linetypes", "P:Rhino.RhinoDoc.DimStyles", "P:Rhino.RhinoDoc.InstanceDefinitions",
            "P:Rhino.RhinoDoc.Groups", "P:Rhino.RhinoDoc.HatchPatterns", "P:Rhino.RhinoDoc.SectionStyles", "P:Rhino.RhinoDoc.Objects");
        ImmutableArray<ISymbol> sinks = [
            .. tables.Select(MemberType).OfType<INamedTypeSymbol>().SelectMany(static table => table.GetMembers()).OfType<IPropertySymbol>()
                .Where(static indexer => indexer is { IsIndexer: true, Parameters: [{ Type.SpecialType: SpecialType.System_Int32 }] }),
            .. host.Members([.. from row in s_rows from name in row.Takes select $"O:Rhino.DocObjects.{row.Owner}.{name}"]),
        ];
        ImmutableArray<ISymbol> indexes = [
            .. host.Members([.. from row in s_rows from name in row.Gives select $"O:Rhino.DocObjects.{row.Owner}.{name}"])
                .Where(static member => MemberType(member)?.SpecialType is SpecialType.System_Int32),
        ];
        ImmutableArray<ISymbol> owners = [
            .. tables.Select(MemberType).OfType<INamedTypeSymbol>().SelectMany(static type => BaseTypesAndSelf(type)).Distinct<ITypeSymbol>(SymbolEqualityComparer.Default),
        ];
        ImmutableArray<object> Owner(DataFlow flow, IOperation value)
            => flow.ReachingDefinitions(value, held => held switch {
                IMemberReferenceOperation { Member: var member } when IsOneOf(member, tables) => null,
                IPropertyReferenceOperation { Property: var member, Instance: var receiver }
                    when IsOneOf(member, indexes) || IsOneOf(member, sdk.ObjectStates) || IsOneOf(member.ContainingType, owners) => receiver,
                IInvocationOperation { TargetMethod: var member, Instance: var receiver }
                    when IsOneOf(member, indexes) || IsOneOf(member.ContainingType, owners) => receiver,
                IArrayElementReferenceOperation array => array.ArrayReference,
                IVariableDeclaratorOperation { Parent: IForEachLoopOperation loop } => loop.Collection,
                _ => null,
            }) is [IPropertyReferenceOperation { Property: var table, Instance: { } document }] && IsOneOf(table, tables)
                ? flow.Identity(document) : [];

        bool Joined(DataFlow flow, IOperation condition, bool holds, ImmutableArray<object> source, ImmutableArray<object> target) {
            ImmutableArray<object> Document(IOperation operand)
                => flow.Identity(operand) is var identity && identity is [.., IPropertySymbol serial] && IsOneOf(serial, sdk.Serials)
                    ? identity.RemoveAt(identity.Length - 1) : identity;
            return DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && equal == holds
                && (Document(left), Document(right)) is var (one, other)
                && ((DataFlow.SameIdentity(one, source) && DataFlow.SameIdentity(other, target))
                    || (DataFlow.SameIdentity(other, source) && DataFlow.SameIdentity(one, target)));
        }

        return sinks.IsEmpty || indexes.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sinks, (found, analysis) => {
                (IOperation? Holder, ImmutableArray<IArgumentOperation> Arguments, IOperation? Assigned) sink = found switch {
                    IInvocationOperation call => (call.Instance, call.Arguments, null),
                    IPropertyReferenceOperation { Property.IsIndexer: true } indexer => (indexer.Instance, indexer.Arguments, null),
                    IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation assignment } property when assignment.Target == found
                        => (property.Instance, [], assignment.Value),
                    _ => (null, [], null),
                };
                ImmutableArray<IOperation> values = sink.Assigned is { } assigned ? [assigned]
                    : [.. sink.Arguments.Where(static argument => argument is { IsImplicit: false, Parameter: { RefKind: RefKind.None, Type.SpecialType: SpecialType.System_Int32 } })
                        .Select(static argument => argument.Value)];
                if (sink.Holder is { } holder && !values.IsEmpty && TargetSymbol(found) is { } member
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && Owner(flow, holder) is { IsEmpty: false } target
                    && (from value in values
                        let origins = flow.ReachingDefinitions(value)
                        where origins.Length is 1
                        let producer = TargetSymbol(origins[0])
                        where IsOneOf(producer, indexes)
                        let source = Owner(flow, origins[0])
                        where !source.IsEmpty && !DataFlow.SameIdentity(source, target)
                            && !flow.Guarded(found, (condition, holds) => Joined(flow, condition, holds, source, target))
                        select producer).FirstOrDefault() is { } giver)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ForeignTableIndex, found.Syntax.GetLocation(), DisplayName(member), DisplayName(giver)));
            }),
        ];
    }
}
