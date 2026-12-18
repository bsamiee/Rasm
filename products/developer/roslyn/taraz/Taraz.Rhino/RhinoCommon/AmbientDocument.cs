using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class CallerDocuments(CompilationStart host, RhinoCommonSymbols sdk) {
    private readonly INamedTypeSymbol? _eventArguments = host.Type(typeof(EventArgs));

    private readonly ImmutableArray<ITypeSymbol> _tables = [.. sdk.Objects.Select(MemberType).SelectMany(BaseTypesAndSelf)];

    // --- [PATHS]

    internal ImmutableArray<ISymbol> ParameterPath(IOperation operation, ISymbol member) {
        ImmutableArray<IOperation> functions = [.. Iterate(CallGraph.EnclosingFunction(operation), CallGraph.EnclosingFunction)];
        return functions.Select(static ISymbol (function) => function is IAnonymousFunctionOperation lambda ? lambda.Symbol : ((ILocalFunctionOperation)function).Symbol).Append(member)
            .Take(functions.TakeWhile(RunsInCaller).Count() + 1).Select(DeclaredPath)
            .Where(static path => path.IsDefault || !path.IsEmpty).DefaultIfEmpty([]).First();
    }

    private ImmutableArray<ISymbol> DeclaredPath(ISymbol owner) {
        if (owner is not IMethodSymbol { Parameters: { IsEmpty: false } parameters, ContainingType: { } containingType }) return [];

        ImmutableArray<ImmutableArray<ISymbol>> properties = [
            .. from parameter in parameters
               from property in BaseTypesAndSelf(parameter.Type).SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>()
               where property is { IsStatic: false, IsIndexer: false, GetMethod: { } getter }
                   && IsSame(property.Type, sdk.Document) && host.Compilation.IsSymbolAccessibleWithin(getter, containingType, parameter.Type)
               select ImmutableArray.Create<ISymbol>(parameter, property),
        ];
        return (parameters.RemoveAll(parameter => !IsSame(parameter.Type, sdk.Document)), properties) switch {
            ([], []) => [],
            ([], [var path]) => path,
            ([var document], _) when _eventArguments is null || !properties.Any(path => InheritsFrom(MemberType(path[0]), _eventArguments)) => [document],
            _ => default,
        };
    }

    private bool RunsInCaller(IOperation function)
        => function switch {
            IAnonymousFunctionOperation { Symbol.IsStatic: false } => ExplicitParent(function) is IDelegateCreationOperation creation
                && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } }
                && (IsOneOf(method, sdk.BlockingDispatchers) || !(method.ReturnsVoid || method.ReturnType.SpecialType is SpecialType.System_IDisposable
                    || method.ReturnType.AllInterfaces.Any(static contract => contract.SpecialType is SpecialType.System_IDisposable))),
            ILocalFunctionOperation { Symbol: { IsStatic: false } local }
                => !Root(function).Descendants().Any(operation => operation is IMethodReferenceOperation { Method: var method } && IsSame(method, local)),
            _ => false,
        };

    // --- [VALUES]

    internal (ILocalSymbol Local, IOperation Creation)? HeadlessCreation(IOperation operation, DataFlow flow)
        => flow.Before(operation, step => step is IInvocationOperation { TargetMethod: var method } && IsOneOf(method, sdk.Headless)) is ([var creation], false)
            && (FirstAncestor<IVariableDeclaratorOperation>(creation)?.Symbol
                ?? (ExplicitParent(creation) is ISimpleAssignmentOperation { Target: ILocalReferenceOperation reference } ? reference.Local : null)) is { } local
            && IsSame(local.Type, sdk.Document)
            ? (local, creation)
            : null;

    internal ImmutableArray<ISymbol> HeadlessLocal(IOperation operation, DataFlow flow) => HeadlessCreation(operation, flow) is ( { } local, _) ? [local] : [];

    internal IOperation? TableOwner(IOperation value)
        => value switch {
            IPropertyReferenceOperation { Property: var member, Instance: var owner } when IsOneOf(member, sdk.Objects) || IsOneOf(member.ContainingType, _tables) => owner,
            IInvocationOperation { TargetMethod.ContainingType: var table, Instance: var owner } when IsOneOf(table, _tables) => owner,
            _ => RhinoCommonSymbols.SourceCollection(value),
        };

    // --- [CONDITIONS]

    internal bool ProvesActive(IOperation condition, bool outcome, DataFlow flow)
        => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && equal == outcome && !IsNullConstant(left) && !IsNullConstant(right)
        && flow.Identity(left).Concat(flow.Identity(right)).OfType<ISymbol>().Any(part => IsOneOf(part, sdk.ActiveDocument));

    internal bool ProvesMissing(IOperation condition, bool outcome, ImmutableArray<ISymbol> path, DataFlow flow)
        => (SkipConversions(condition) switch {
            IIsNullOperation { Operand: var tested } when outcome => tested,
            IConstantPatternOperation { Value: var constant } pattern when outcome && IsNullConstant(constant) => MatchedValue(pattern),
            IPatternOperation { InputType: var input, NarrowedType: var narrowed } pattern when !outcome && IsSame(narrowed, input)
                && pattern is IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation {
                    PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true,
                } => MatchedValue(pattern),
            var test when DataFlow.Compared(test, sdk.Equalities) is (var left, var right, var equal) && equal == outcome && IsNullConstant(left) != IsNullConstant(right)
                => IsNullConstant(left) ? right : left,
            _ => null,
        }) is { } missing
        && flow.Identity(missing) is { IsEmpty: false } identity && DataFlow.SameIdentity(identity, [.. path.Take(identity.Length)]);

    internal bool IsIdentityTest(IOperation document)
        => Iterate(document, value => value.Parent switch {
            IConversionOperation conversion => conversion,
            IConditionalAccessOperation { Operation: var owner, WhenNotNull: IPropertyReferenceOperation { Property: var serial } } access
                when owner == value && IsOneOf(serial, sdk.Serials) => access,
            IPropertyReferenceOperation { Instance: var owner, Property: var serial } access when owner == value && IsOneOf(serial, sdk.Serials) => access,
            _ => null,
        }).Last().Parent switch {
            IArgumentOperation { Parent: IInvocationOperation call } => DataFlow.Compared(call, sdk.Equalities) is not null,
            IConditionalAccessOperation { WhenNotNull: IInvocationOperation call } => DataFlow.Compared(call, sdk.Equalities) is not null,
            (IInvocationOperation or IBinaryOperation) and var comparison => DataFlow.Compared(comparison, sdk.Equalities) is not null,
            IIsPatternOperation { Pattern: var pattern } => Iterate(pattern, static outer => (outer as INegatedPatternOperation)?.Pattern).Last() switch {
                IConstantPatternOperation { Value: var constant } => IsNullConstant(constant),
                IRecursivePatternOperation { DeclaredSymbol: null, PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true } => true,
                _ => false,
            },
            IAssignmentOperation assignment => assignment.Target == document,
            _ => false,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentRule() : CompilationStartAnalyzer(Descriptors.ActiveDocument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Document is null) return [];

        CallerDocuments documents = new(host, sdk);
        ImmutableArray<IMethodSymbol> windows = [
            .. sdk.DocumentWindow.OfType<IMethodSymbol>().Where(window => window.Parameters is [{ Type: var type }] && IsSame(type, sdk.Document)),
        ];
        ImmutableArray<ISymbol> lofts = host.Members(
            "O:Rhino.Geometry.Brep.CreateFromLoft", "O:Rhino.Geometry.Brep.CreateFromLoftRebuild", "O:Rhino.Geometry.Brep.CreateFromLoftRefit");
        IFieldSymbol? straight = host.Members("F:Rhino.Geometry.LoftType.Straight").OfType<IFieldSymbol>().FirstOrDefault();

        static string PathText(ImmutableArray<ISymbol> path) => string.Join(".", path.Select(static part => part.Name));

        ImmutableArray<Edit> Replacements(ISymbol member, SyntaxNode read, ImmutableArray<ISymbol> path)
            => (IsOneOf(member, sdk.ActiveDocument), IsOneOf(member, sdk.MainWindow), read, windows) switch {
                (true, _, _, _) => [Edits.Replace(read, $"{path:.}")],
                (_, true, MemberAccessExpressionSyntax { Expression: var owner }, [var window]) => [Edits.Replace(read, $"{owner}.{window}({path:.})")],
                (_, true, _, [var window]) => [Edits.Replace(read, $"{window}({path:.})")],
                _ => [],
            };

        bool IsCurved(IArgumentOperation argument, DataFlow flow)
            => straight is not null && IsSame(argument.Parameter?.Type, straight.ContainingType)
            && flow.ReachingDefinitions(argument.Value) is { IsEmpty: false } types
            && types.All(type => type.ConstantValue is { HasValue: true, Value: var constant } && !Equals(constant, straight.ConstantValue));

        return [
            new AnalyzerAction.MemberReference([.. sdk.ActiveDocument, .. sdk.MainWindow, .. sdk.DocumentlessOverloads], (read, analysis)
                => read is not IMethodReferenceOperation && TargetSymbol(read) is { } member && read.SemanticModel is { } model
                    && !(IsOneOf(member, sdk.ActiveDocument) && documents.IsIdentityTest(read))
                    && documents.ParameterPath(read, analysis.ContainingSymbol) is { IsDefaultOrEmpty: false } path
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && !flow.Guarded(read, (condition, outcome) => documents.ProvesMissing(condition, outcome, path, flow))
                    ? [Descriptors.ActiveDocument.With(read.Syntax.GetLocation(), model, Replacements(member, read.Syntax, path), analysis.CancellationToken,
                        DisplayName(member), PathText(path), $"use `{PathText(path)}`")]
                    : []),
            .. from row in new[] {
                   (Members: host.Members(
                           "M:Rhino.Geometry.Brep.CreateContourCurves(Rhino.Geometry.Brep,Rhino.Geometry.Point3d,Rhino.Geometry.Point3d,System.Double)",
                           "M:Rhino.Geometry.Brep.CreateContourCurves(Rhino.Geometry.Brep,Rhino.Geometry.Plane)"),
                       Replacements: host.Members("O:Rhino.Geometry.Intersect.Intersection.BrepPlane")),
                   (Members: host.Members("M:Rhino.Geometry.Curve.DivideAsContour(Rhino.Geometry.Point3d,Rhino.Geometry.Point3d,System.Double)"),
                       Replacements: host.Members("O:Rhino.Geometry.Intersect.Intersection.CurvePlane")),
               }
               where !row.Members.IsEmpty
               from replacement in row.Replacements.Take(1)
               select new AnalyzerAction.MemberReference(row.Members, (operation, analysis)
                   => operation is IInvocationOperation { TargetMethod: var method } call
                       && (documents.ParameterPath(call, analysis.ContainingSymbol) switch {
                           { IsDefault: true } => [],
                           { IsEmpty: true } => documents.HeadlessLocal(call, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)),
                           var declared => declared,
                       }) is { IsEmpty: false } path
                       ? [Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(method), PathText(path),
                           $"call `{DisplayName(replacement)}` with `{PathText(path)}.ModelAbsoluteTolerance`")]
                       : []),
            .. straight is not null && !lofts.IsEmpty
                ? [new AnalyzerAction.MemberReference(lofts, (operation, analysis)
                    => operation is IInvocationOperation { TargetMethod: var method } call
                        && documents.ParameterPath(call, analysis.ContainingSymbol) is { IsDefault: false, IsEmpty: true }
                        && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                        && documents.HeadlessLocal(call, flow) is { IsEmpty: false } path && call.Arguments.Any(argument => IsCurved(argument, flow))
                        ? [Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(method), PathText(path),
                            $"loft with `{DisplayName(straight)}` or check the result against `{PathText(path)}.ModelAbsoluteTolerance`")]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.DocObjects.RhinoObject.CreateSections"), (operation, analysis)
                => operation is IInvocationOperation { Instance: { } section } call
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && documents.HeadlessCreation(call, flow) is ({ } document, var creation)
                    && flow.ReachingDefinitions(section, documents.TableOwner) is { IsEmpty: false } owners
                    && owners.All(owner => owner.Syntax == creation.Syntax)
                    && flow.Before(call, step => step is ISimpleAssignmentOperation { Target: var target } && IsOneOf(TargetSymbol(target), sdk.ActiveDocument)).FromEntry
                    && !flow.Guarded(call, (condition, outcome) => documents.ProvesActive(condition, outcome, flow))
                    ? [Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), document.Name,
                        $"intersect its geometry with the plane at `{document.Name}.ModelAbsoluteTolerance`")]
                    : []),
            new AnalyzerAction.MemberReference(sdk.Sweeps, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } sweeper } call
                    && documents.ParameterPath(call, analysis.ContainingSymbol) is { IsDefault: false } parameterPath
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (parameterPath.IsEmpty ? documents.HeadlessLocal(call, flow) : parameterPath) is { IsEmpty: false } path
                    && flow.ReachingDefinitions(sweeper) is [IObjectCreationOperation { Type: var type } creation]
                    && sdk.SweepTolerances.Where(tolerance => IsSame(tolerance.ContainingType, type)
                        && flow.Before(call, step => step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property } } assignment
                            && IsSame(property, tolerance) && flow.Sets(assignment, creation)).FromEntry).ToImmutableArray() is { IsEmpty: false } tolerances
                    ? [Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), PathText(path),
                        $"set {string.Join(" and ", tolerances.Select(static tolerance => $"`{tolerance.Name}`"))} from the tolerances of `{PathText(path)}`")]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ForeignTableIndexRule() : CompilationStartAnalyzer(Descriptors.ForeignTableIndex) {
    private static readonly ImmutableArray<(string Owner, ImmutableArray<string> Consumers, ImmutableArray<string> Sources)> s_members = [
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
        ("Tables.LightTable", ["FindIndex", "Modify", "Delete", "Undelete"], ["Find", "Add"]),
        ("Tables.NamedViewTable",
            ["Delete", "Rename", "Restore", "RestoreWithAspectRatio", "RestoreAnimated", "RestoreAnimatedConstantSpeed", "RestoreAnimatedConstantTime"],
            ["FindByName", "Add"]),
        ("Tables.NamedConstructionPlaneTable", ["Delete"], ["Find", "Add"]),
        ("Tables.BitmapTable", ["FindIndex", "ExportToFile"], ["AddBitmap"]),
        ("Tables.MarkupTable", ["FindIndex", "Modify", "Duplicate", "Delete", "GetObjectIds", "View", "Edit"], ["Find", "Add", "AddReferenceMarkup", "Create", "Duplicate"]),
        ("Tables.PageViewGroupTable", ["FindIndex", "Modify", "UndoModify", "Delete", "Undelete"], ["Add"]),
        ("Tables.ObjectTable", ["FindByGroup", "AddInstanceObject", "ReplaceInstanceObject"], []),
        ("ObjectAttributes",
            ["LayerIndex", "LinetypeIndex", "MaterialIndex", "SectionStyleIndex", "IsInGroup", "AddToGroup", "RemoveFromGroup"],
            ["LayerIndex", "LinetypeIndex", "MaterialIndex", "SectionStyleIndex"]),
        ("Layer", ["LinetypeIndex", "RenderMaterialIndex", "SectionStyleIndex", "IsChildOf", "IsParentOf"], ["LayerIndex", "LinetypeIndex", "RenderMaterialIndex", "SectionStyleIndex"]),
        ("SectionStyle", ["HatchIndex", "BoundaryLinetypeIndex"], ["HatchIndex", "BoundaryLinetypeIndex"]),
        ("InstanceDefinition", ["UsesLayer", "UsesLinetype"], []),
        ("ModelComponent", [], ["Index"]),
    ];

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Document is null) return [];

        ImmutableArray<ISymbol> tables = host.Members(
            "P:Rhino.RhinoDoc.Layers", "P:Rhino.RhinoDoc.Materials", "P:Rhino.RhinoDoc.Linetypes", "P:Rhino.RhinoDoc.DimStyles", "P:Rhino.RhinoDoc.InstanceDefinitions",
            "P:Rhino.RhinoDoc.Groups", "P:Rhino.RhinoDoc.HatchPatterns", "P:Rhino.RhinoDoc.SectionStyles", "P:Rhino.RhinoDoc.Lights", "P:Rhino.RhinoDoc.NamedViews",
            "P:Rhino.RhinoDoc.NamedConstructionPlanes", "P:Rhino.RhinoDoc.Bitmaps", "P:Rhino.RhinoDoc.Markups", "P:Rhino.RhinoDoc.PageViewGroups", "P:Rhino.RhinoDoc.Objects");
        ImmutableArray<ITypeSymbol> tableTypes = [.. tables.Select(MemberType).SelectMany(BaseTypesAndSelf).Distinct<ITypeSymbol>(SymbolEqualityComparer.Default)];
        ImmutableArray<ISymbol> consumers = [
            .. tables.Select(MemberType).OfType<INamedTypeSymbol>().SelectMany(static table => table.GetMembers()).OfType<IPropertySymbol>()
                .Where(static property => property is { IsIndexer: true, Parameters: [{ Type.SpecialType: SpecialType.System_Int32 }] }),
            .. host.Members([.. from row in s_members from name in row.Consumers select $"O:Rhino.DocObjects.{row.Owner}.{name}"]),
        ];
        ImmutableArray<ISymbol> indexes = [
            .. host.Members([.. from row in s_members from name in row.Sources select $"O:Rhino.DocObjects.{row.Owner}.{name}"])
                .Where(static member => MemberType(member)?.SpecialType is SpecialType.System_Int32),
        ];

        bool IsIndex(ISymbol? member) => OverriddenMembersAndSelf(member).Any(overridden => IsOneOf(overridden, indexes));

        IOperation? TableOwner(IOperation value)
            => value switch {
                IMemberReferenceOperation { Member: var member } when IsOneOf(member, tables) => null,
                IPropertyReferenceOperation { Property: var member, Instance: var owner }
                    when IsIndex(member) || IsOneOf(member, sdk.ObjectStates) || IsOneOf(member.ContainingType, tableTypes) => owner,
                IInvocationOperation { TargetMethod: var member, Instance: var owner } when IsIndex(member) || IsOneOf(member.ContainingType, tableTypes) => owner,
                _ => RhinoCommonSymbols.SourceCollection(value),
            };

        ImmutableArray<object> TableDocument(IOperation value, DataFlow flow)
            => flow.ReachingDefinitions(value, TableOwner) is [IPropertyReferenceOperation { Property: var table, Instance: { } document }] && IsOneOf(table, tables)
                ? flow.Identity(document) : [];

        ImmutableArray<object> ComparedDocument(IOperation operand, DataFlow flow)
            => flow.Identity(operand) switch {
                [.. var owner, IPropertySymbol serial] when IsOneOf(serial, sdk.Serials) => owner,
                var identity => identity,
            };

        bool ProvesSameDocument(IOperation condition, bool outcome, ImmutableArray<object> source, ImmutableArray<object> target, DataFlow flow)
            => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal) && equal == outcome
            && (ComparedDocument(left, flow), ComparedDocument(right, flow)) is var (first, second)
            && ((DataFlow.SameIdentity(first, source) && DataFlow.SameIdentity(second, target))
                || (DataFlow.SameIdentity(second, source) && DataFlow.SameIdentity(first, target)));

        static (IOperation? Table, ImmutableArray<IOperation> Indexes) IndexedTable(IOperation operation)
            => operation switch {
                IInvocationOperation call => (call.Instance, IndexArguments(call.Arguments)),
                IPropertyReferenceOperation { Property.IsIndexer: true } indexer => (indexer.Instance, IndexArguments(indexer.Arguments)),
                IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation assignment } property when assignment.Target == operation => (property.Instance, [assignment.Value]),
                _ => (null, []),
            };

        return consumers.IsEmpty || indexes.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(consumers, (operation, analysis)
                => TargetSymbol(operation) is { } member && IndexedTable(operation) is ({ } table, { IsEmpty: false } values)
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && TableDocument(table, flow) is { IsEmpty: false } target
                    ? values.Select(value => flow.ReachingDefinitions(value) is [var origin]
                        && TargetSymbol(origin) is { } source && IsIndex(source)
                        && TableDocument(origin, flow) is { IsEmpty: false } document
                        && !DataFlow.SameIdentity(document, target)
                        && !flow.Guarded(operation, (condition, outcome) => ProvesSameDocument(condition, outcome, document, target, flow))
                        ? Diagnostic.Create(Descriptors.ForeignTableIndex, operation.Syntax.GetLocation(), DisplayName(member), DisplayName(source))
                        : null).OfType<Diagnostic>().Take(1)
                    : []),
        ];
    }

    private static ImmutableArray<IOperation> IndexArguments(ImmutableArray<IArgumentOperation> arguments)
        => [
            .. arguments.Where(static argument => argument is { IsImplicit: false, Parameter: { RefKind: RefKind.None, Type.SpecialType: SpecialType.System_Int32 } })
                .Select(static argument => argument.Value),
        ];
}
