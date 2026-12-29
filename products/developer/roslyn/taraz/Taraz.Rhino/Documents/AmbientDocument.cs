using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class CallerDocuments(CompilationStart host, RhinoCommonSymbols sdk) {
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<ISymbol>> _paths = new(SymbolEqualityComparer.Default);

    private readonly INamedTypeSymbol? _eventArguments = host.Type(typeof(EventArgs));

    internal ImmutableArray<ISymbol> DocumentlessOverloads { get; } = [
        .. from active in host.Members(
               "O:Rhino.RhinoApp.RunScript", "O:Rhino.RhinoApp.SetFocusToMainWindow",
               "O:Rhino.UI.StatusBar.ShowProgressMeter", "O:Rhino.UI.StatusBar.UpdateProgressMeter", "O:Rhino.UI.StatusBar.HideProgressMeter",
               "O:Rhino.UI.Panels.ClosePanel", "O:Rhino.UI.DrawingUtilities.CreateMeshPreviewImage",
               "O:Rhino.Input.RhinoGet.GetPointOnMesh", "O:Rhino.Render.RenderContentType.NewContentFromTypeId").OfType<IMethodSymbol>()
           where active.ContainingType.GetMembers(active.Name).OfType<IMethodSymbol>().Any(overload
               => overload.Parameters.Length == active.Parameters.Length + 1 && overload.Arity == active.Arity && overload.IsStatic == active.IsStatic
               && SymbolEqualityComparer.Default.Equals(overload.ReturnType, active.ReturnType)
               && overload.Parameters.Any(document => (document.Type.SpecialType is SpecialType.System_UInt32 || IsSame(document.Type, sdk.Document))
                   && overload.Parameters.Remove(document).Zip(active.Parameters, static (parameter, counterpart)
                       => parameter.RefKind == counterpart.RefKind && SymbolEqualityComparer.Default.Equals(parameter.Type, counterpart.Type)).All(static isSame => isSame)))
           select active,
    ];

    // --- [PATHS]

    internal ImmutableArray<ISymbol> ParameterPath(IOperation operation, ISymbol member)
        => CallGraph.EnclosingFunction(operation) is { } function
            ? _paths.GetOrAdd(function is IAnonymousFunctionOperation lambda ? lambda.Symbol : ((ILocalFunctionOperation)function).Symbol, DeclaredPath) switch {
                { IsDefault: false, IsEmpty: true } when RunsInCaller(function) => ParameterPath(function, member),
                var path => path,
            }
            : _paths.GetOrAdd(member, DeclaredPath);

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
                && (ExplicitParent(creation) switch {
                    IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } => true,
                    IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var method } } => IsOneOf(method, sdk.BlockingDispatchers),
                    _ => false,
                }),
            ILocalFunctionOperation { Symbol: { IsStatic: false } local, Parent: { } parent }
                => Root(parent).Descendants().Where(operation => IsSame(TargetSymbol(operation), local))
                    .All(use => use is IInvocationOperation && (ContainingBody(use) == ContainingBody(parent) || CallGraph.EnclosingFunction(use) == function)),
            _ => false,
        };

    // --- [CREATION]

    internal (ILocalSymbol Local, IOperation Creation)? HeadlessCreation(IOperation operation, DataFlow flow)
        => flow.Before(operation, step => step is IInvocationOperation { TargetMethod: var method } && IsOneOf(method, sdk.Headless)) is ([var creation], false)
            && (FirstAncestor<IVariableDeclaratorOperation>(creation)?.Symbol
                ?? (ExplicitParent(creation) is ISimpleAssignmentOperation { Target: ILocalReferenceOperation reference } ? reference.Local : null)) is { } local
            && IsSame(local.Type, sdk.Document) && operation.SemanticModel?.LookupSymbols(operation.Syntax.SpanStart, name: local.Name).Any(symbol => IsSame(symbol, local)) is true
            && flow.Before(operation, step => step == creation || (step is ISimpleAssignmentOperation write && write.Value != creation && IsSame(Variable(write.Target), local))
                || (step is IInvocationOperation { Instance: { } receiver, TargetMethod: var method } && IsSame(receiver.Type, sdk.Document)
                    && OverridesOrImplements(method, member => IsOneOf(member, sdk.Disposals))
                    && flow.ReachingDefinitions(receiver).Any(owner => owner.Syntax == creation.Syntax))).Nearest is [var nearest] && nearest == creation
            ? (local, creation)
            : null;

    internal ImmutableArray<ISymbol> HeadlessLocal(IOperation operation, DataFlow flow) => HeadlessCreation(operation, flow) is ( { } local, _) ? [local] : [];

    internal IOperation? TableOwner(IOperation value)
        => TargetSymbol(value) is { } member && (sdk.Tables.Contains(member) || sdk.IsTableMember(member))
            ? CallGraph.Instance(value) : RhinoCommonSymbols.SourceCollection(value);

    // --- [CONDITIONS]

    internal bool IsActive(IOperation site, IOperation creation, DataFlow flow) {
        IOperation? Origin(IOperation value)
            => flow.ReachingDefinitions(value, step => step is IPropertyReferenceOperation { Instance: var owner, Property: var serial } && IsOneOf(serial, sdk.Serials) ? owner : null)
                is [var document] ? document : null;
        bool Compared(IOperation left, IOperation right) => Origin(left)?.Syntax == creation.Syntax && Origin(right) is { } read && IsOneOf(TargetSymbol(read), sdk.ActiveDocument);
        return (flow.Before(site, step => step is ISimpleAssignmentOperation write && IsOneOf(TargetSymbol(write.Target), sdk.ActiveDocument)) is ( { IsEmpty: false } writes, false)
                && writes.All(write => write is ISimpleAssignmentOperation set && Origin(set.Value)?.Syntax == creation.Syntax))
            || flow.Guarded(site, (condition, outcome) => DataFlow.Compared(condition, sdk.Equalities) is (var left, var right, var equal)
                && equal == outcome && (Compared(left, right) || Compared(right, left)));
    }

    internal bool ProvesMissing(IOperation condition, bool outcome, ImmutableArray<ISymbol> path, DataFlow flow)
        => (SkipConversions(condition) switch {
            IIsNullOperation { Operand: var tested } when outcome => tested,
            IPatternOperation pattern when RhinoCommonSymbols.NullPatternPolarity(pattern) == outcome => MatchedValue(pattern),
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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveDocumentRule() : CompilationStartAnalyzer(Descriptors.ActiveDocument) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        if (sdk.Document is null) return [];

        CallerDocuments documents = host.Table(start => new CallerDocuments(start, sdk));
        ImmutableArray<IMethodSymbol> windows = [
            .. sdk.DocumentWindow.OfType<IMethodSymbol>().Where(window => window.Parameters is [{ Type: var type }] && IsSame(type, sdk.Document)),
        ];
        ImmutableArray<ISymbol> lofts = host.Members(
            "O:Rhino.Geometry.Brep.CreateFromLoft", "O:Rhino.Geometry.Brep.CreateFromLoftRebuild", "O:Rhino.Geometry.Brep.CreateFromLoftRefit");
        IFieldSymbol? straight = host.Members("F:Rhino.Geometry.LoftType.Straight").OfType<IFieldSymbol>().FirstOrDefault();
        ILookup<ISymbol, ISymbol> sweepTolerances = (
            from type in sdk.Sweeps.Select(static sweep => sweep.ContainingType).Distinct(SymbolEqualityComparer.Default).OfType<INamedTypeSymbol>()
            from tolerance in type.GetMembers("SweepTolerance").Concat(type.GetMembers("AngleToleranceRadians"))
            select (Type: type, Tolerance: tolerance)).ToLookup(static ISymbol (row) => row.Type, static row => row.Tolerance, DeclarationComparer.s_shared);

        static string PathText(ImmutableArray<ISymbol> path) => string.Join(".", path.Select(static part => part.Name));

        ImmutableArray<Edit> Replacements(ISymbol member, IOperation read, ImmutableArray<ISymbol> path)
            => IsCapturedAsSyntax(read, host) ? [] : (IsOneOf(member, sdk.ActiveDocument), read.Syntax) switch {
                (true, var site) => [Edits.Replace(site, $"{path:.}")],
                (_, var site) when IsOneOf(member, sdk.MainWindow) && windows is [var window] && HandlesMissingWindow(read)
                    => [Edits.Replace(site, $"{window.ContainingType}.{window}({path:.})")],
                _ => [],
            };

        static bool HandlesMissingWindow(IOperation read) => ExplicitParent(read) switch {
            IConditionalAccessOperation access => SkipConversions(access.Operation) == read,
            ICoalesceOperation coalesce => SkipConversions(coalesce.Value) == read,
            _ => false,
        };

        bool IsCurved(IArgumentOperation argument, DataFlow flow)
            => straight is not null && IsSame(argument.Parameter?.Type, straight.ContainingType)
            && flow.ReachingDefinitions(argument.Value) is { IsEmpty: false } types
            && types.All(type => type.ConstantValue is { HasValue: true, Value: var constant } && !Equals(constant, straight.ConstantValue));

        return [
            new AnalyzerAction.MemberReference([.. sdk.ActiveDocument, .. sdk.MainWindow, .. documents.DocumentlessOverloads], (read, analysis)
                => read is not IMethodReferenceOperation && TargetSymbol(read) is { } member && read.SemanticModel is { } model
                    && !(IsOneOf(member, sdk.ActiveDocument) && documents.IsIdentityTest(read))
                    && documents.ParameterPath(read, analysis.ContainingSymbol) is { IsDefaultOrEmpty: false } path
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && !flow.Guarded(read, (condition, outcome) => documents.ProvesMissing(condition, outcome, path, flow))
                    ? [Descriptors.ActiveDocument.With(read.Syntax.GetLocation(), model, Replacements(member, read, path), analysis.CancellationToken,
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
            new AnalyzerAction.MemberReference(lofts, (operation, analysis)
                => straight is not null && operation is IInvocationOperation { TargetMethod: var method } call
                    && documents.ParameterPath(call, analysis.ContainingSymbol) is { IsDefault: false, IsEmpty: true }
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && documents.HeadlessLocal(call, flow) is { IsEmpty: false } path && call.Arguments.Any(argument => IsCurved(argument, flow))
                    ? [Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(method), PathText(path),
                        $"loft with `{DisplayName(straight)}` or check the result against `{PathText(path)}.ModelAbsoluteTolerance`")]
                    : []),
            new AnalyzerAction.MemberReference(host.Members("O:Rhino.DocObjects.RhinoObject.CreateSections"), (operation, analysis)
                => operation is IInvocationOperation { Instance: { } section } call
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && documents.HeadlessCreation(call, flow) is ({ } document, var creation)
                    && flow.ReachingDefinitions(section, documents.TableOwner) is { IsEmpty: false } owners
                    && owners.All(owner => owner.Syntax == creation.Syntax)
                    && !documents.IsActive(call, creation, flow)
                    ? [Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), document.Name,
                        $"intersect its geometry with the plane at `{document.Name}.ModelAbsoluteTolerance`")]
                    : []),
            new AnalyzerAction.MemberReference(sdk.Sweeps, (operation, analysis)
                => operation is IInvocationOperation { Instance: { } sweeper } call
                    && documents.ParameterPath(call, analysis.ContainingSymbol) is { IsDefault: false } parameterPath
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (parameterPath.IsEmpty ? documents.HeadlessLocal(call, flow) : parameterPath) is { IsEmpty: false } path
                    && flow.ReachingDefinitions(sweeper) is [IObjectCreationOperation { Type: { } type } creation]
                    && sweepTolerances[type].Where(tolerance => flow.Before(call, step =>
                        step is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property } } assignment
                        && IsSame(property, tolerance) && flow.Sets(assignment, creation)).FromEntry).ToImmutableArray() is { IsEmpty: false } tolerances
                    ? [Diagnostic.Create(Descriptors.ActiveDocument, call.Syntax.GetLocation(), DisplayName(call.TargetMethod), PathText(path),
                        $"set {string.Join(" and ", tolerances.Select(static tolerance => $"`{tolerance.Name}`"))} from the tolerances of `{PathText(path)}`")]
                    : []),
        ];
    }
}
