using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;

namespace Taraz.Rhino.Results;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : UntestedResultAnalyzer(Descriptors.UntestedResult) {
    internal override IEnumerable<ResultFamily> Families(CompilationStart host)
        => [
            new(
                [.. host.Members([.. host.Rows("NullResults").Select(static row => row[0])]).Where(static member => Annotation(member) is not NullableAnnotation.NotAnnotated)],
                [null], [], CachedProperties: host.Members("P:Rhino.Display.DrawEventArgs.Viewport", "P:Rhino.Display.DisplayPipeline.Viewport")),
            new(host.Members("O:Rhino.Geometry.Curve.JoinCurves", "M:Rhino.Geometry.Brep.GetConnectedComponents",
                "M:Rhino.Geometry.Brep.GetTangentConnectedComponents(System.Double,System.Boolean)", "M:Rhino.Geometry.Brep.GetRegions",
                "M:Rhino.Geometry.Brep.Split(Rhino.Geometry.Brep,System.Double)", "M:Rhino.Geometry.Brep.Split(Rhino.Geometry.Brep,System.Double,System.Boolean@)",
                "M:Rhino.Geometry.Brep.Split(System.Collections.Generic.IEnumerable{Rhino.Geometry.Brep},System.Double)",
                "M:Rhino.Geometry.Brep.Split(System.Collections.Generic.IEnumerable{Rhino.Geometry.Curve},System.Double)",
                "M:Rhino.Geometry.Brep.Split(System.Collections.Generic.IEnumerable{Rhino.Geometry.GeometryBase},Rhino.Geometry.Vector3d,System.Boolean,System.Double)",
                "M:Rhino.Geometry.Brep.CreateBooleanSplit(Rhino.Geometry.Brep,Rhino.Geometry.Brep,System.Double)",
                "M:Rhino.Geometry.Brep.CreateBooleanSplit(System.Collections.Generic.IEnumerable{Rhino.Geometry.Brep},System.Collections.Generic.IEnumerable{Rhino.Geometry.Brep},System.Double)"),
                [Array.Empty<object>()], []),
            new(host.Members("O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.NearestItem", "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.FurthestItem"), [-1d], []),
            new(host.Members("O:Rhino.Geometry.Mesh.CollapseFacesByEdgeLength"), [-1d, -2d], []),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CallResultRule() : CompilationStartAnalyzer(
    Descriptors.UncheckedCapture, Descriptors.DroppedTreeEdit, Descriptors.UnitScalingResult, Descriptors.LoadedPlugInId, Descriptors.ActiveCountBound) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static start => new GrasshopperSymbols(start));
        ImmutableArray<ISymbol> ignores = host.Members("O:LanguageExt.Prelude.ignore");
        ImmutableArray<ISymbol> successes = host.Members("F:Rhino.PlugIns.LoadPlugInResult.Success", "F:Rhino.PlugIns.LoadPlugInResult.SuccessAlreadyLoaded");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ImmutableArray<ISymbol> emptyIds = host.Members($"F:{typeof(Guid).FullName}.{nameof(Guid.Empty)}");
        ImmutableArray<ISymbol> equalities = host.Members(
            "M:System.Object.Equals(System.Object,System.Object)", "M:System.Object.Equals(System.Object)", "M:System.IEquatable`1.Equals(`0)");

        ImmutableArray<ISymbol> counts = [
            .. host.Table(static start => new RhinoCommonSymbols(start)).TableTypes.SelectMany(static table => table.GetMembers("ActiveCount")).OfType<IPropertySymbol>(),
        ];
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        ImmutableArray<ISymbol> ranges = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Range)}");

        return [
            new AnalyzerAction.MemberReference(host.Members("M:Eto.Forms.Control.CaptureMouse"), (operation, _)
                => operation is IInvocationOperation capture
                    && (IsResultDiscarded(capture) || (ExplicitParent(capture) is IArgumentOperation { Parent: IInvocationOperation wrapper } && IsOneOf(wrapper.TargetMethod, ignores)))
                    && FirstAncestor<IExpressionStatementOperation>(capture) is { Parent: IBlockOperation block } statement
                    && block.Operations.IndexOf(statement) is > 0 and var index
                    && block.Operations.Skip(index + 1).All(static next => next.IsImplicit)
                    && block.Operations[index - 1] is IExpressionStatementOperation {
                        Operation: ISimpleAssignmentOperation { Target: IFieldReferenceOperation state, Value: var value },
                    } && value.DescendantsAndSelf().Any(static part => part is IParameterReferenceOperation)
                    ? [Diagnostic.Create(Descriptors.UncheckedCapture, NameLocation(capture), capture.TargetMethod.Name, state.Field.Name)]
                    : []),
            new AnalyzerAction.MemberReference(grasshopper.TreeEdits, (operation, analysis)
                => operation is IInvocationOperation edit && IsResultDiscarded(edit) && !edit.Arguments.Any(argument => argument.Parameter?.RefKind is RefKind.Out
                    && argument.Value is not (IDiscardOperation or IDeclarationExpressionOperation { Expression: IDiscardOperation })
                    && (!AssignedVariables(argument).Any() || host.Flow(edit, analysis.GetControlFlowGraph(), analysis.CancellationToken).Reads(argument).Any()))
                    ? [Diagnostic.Create(Descriptors.DroppedTreeEdit, NameLocation(edit), edit.TargetMethod.Name, edit.TargetMethod.ReturnType.ToDisplayString(s_displayFormat))]
                    : []),
            new AnalyzerAction.MemberReference(host.Members("O:Grasshopper2.Components.IDataAccess.GetUnitScaling"), (operation, analysis)
                => operation is IInvocationOperation call && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is { } output
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Copies(output).Any(read => Variable(read) is not null
                        && flow.ReachingDefinitions(read) is { IsEmpty: false } factors && factors.All(origin => origin.Syntax == output.Syntax) && IsFactor(read)
                        && flow.Guarded(read, (condition, outcome) => outcome && flow.ReachingDefinitions(condition) is { IsEmpty: false } tests
                            && tests.All(origin => origin.Syntax == call.Syntax)))
                    ? [Diagnostic.Create(Descriptors.UnitScalingResult, NameLocation(call), call.TargetMethod.Name)]
                    : []),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.PlugIns.PlugIn.LoadPlugIn(System.String,System.Guid@)"), (operation, analysis)
                => operation is IInvocationOperation load && host.Flow(load, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    ? from output in load.Arguments
                      where output.Parameter?.RefKind is RefKind.Out
                      from read in flow.Copies(output)
                      where Variable(read) is not null && IsReturned(read) && flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == output.Syntax
                          && flow.Guarded(read, (condition, outcome) => Compares(condition, load, IsSuccess, outcome, flow))
                          && !flow.Guarded(read, (condition, outcome) => Compares(condition, output, IsEmptyId, !outcome, flow))
                      select Diagnostic.Create(Descriptors.LoadedPlugInId, read.Syntax.GetLocation(), read.Syntax)
                    : []),
            new AnalyzerAction.MemberReference(counts, (count, analysis)
                => count is IPropertyReferenceOperation { Instance: { } table, Property: var property }
                    && host.Flow(count, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    ? (from bound in flow.Copies(count)
                       from iteration in Iterations(bound)
                       from read in iteration.Body.DescendantsAndSelf().OfType<IPropertyReferenceOperation>()
                       where read is { Property.IsIndexer: true, Arguments: [{ Value: var position }], Instance: { } indexed }
                           && IsSame(Variable(SkipConversions(position)), iteration.Index)
                           && flow.SameOrigin(indexed, table, candidate => InAssemblyOf(candidate, property.ContainingType))
                       select Diagnostic.Create(Descriptors.ActiveCountBound, count.Syntax.GetLocation(), DisplayName(property), read.Syntax)).Take(1)
                    : []),
        ];

        // --- [PLUG-INS]

        bool IsSuccess(IOperation value) => IsOneOf(TargetSymbol(SkipConversions(value)), successes);

        bool IsEmptyId(IOperation value)
            => SkipConversions(value) is var id && IsSame(id.Type, guid)
            && (id is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true } || IsOneOf(TargetSymbol(id), emptyIds));

        bool Compares(IOperation condition, IOperation source, Func<IOperation, bool> isExpected, bool equal, DataFlow flow) {
            bool IsSource(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == source.Syntax;
            return DataFlow.Compared(condition, equalities) is (var left, var right, var comparesEqual)
                ? comparesEqual == equal && ((isExpected(left) && IsSource(right)) || (isExpected(right) && IsSource(left)))
                : SkipConversions(condition) is IConstantPatternOperation constant && equal && MatchedValue(constant) is { } tested && IsSource(tested) && isExpected(constant.Value);
        }

        // --- [TABLES]

        static IOperation? Condition(ILoopOperation loop)
            => loop switch {
                IForLoopOperation { Condition: var condition } => condition,
                IWhileLoopOperation { Condition: var condition } => condition,
                _ => null,
            };

        IEnumerable<(ISymbol? Index, IOperation Body)> Iterations(IOperation bound)
            => ExplicitParent(bound) switch {
                IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right } test
                    when (SkipConversions(right) == bound ? (test.OperatorKind, Index: left) : (ReversedComparison(test.OperatorKind), Index: right))
                        is (BinaryOperatorKind.LessThan, var index)
                    => from loop in Iterate(test.Parent, static child => child.Parent).OfType<ILoopOperation>()
                           .Where(loop => Condition(loop)?.DescendantsAndSelf().Contains(test) is true).Take(1)
                       select (Variable(SkipConversions(index)), loop.Body),
                IArgumentOperation { Parameter.Ordinal: 1, Parent: IInvocationOperation range } when IsOneOf(range.TargetMethod, ranges) => ExplicitParent(range) switch {
                    IForEachLoopOperation { LoopControlVariable: IVariableDeclaratorOperation { Symbol: var index }, Body: var body } => [(index, body)],
                    IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation query } when IsSame(query.TargetMethod.ContainingType, enumerable)
                        => from projection in query.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>()
                           from index in projection.Symbol.Parameters.Take(1)
                           select ((ISymbol?)index, (IOperation)projection.Body),
                    _ => [],
                },
                _ => [],
            };
    }

    private static bool IsFactor(IOperation read)
        => ExplicitParent(read) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply }
        || (ExplicitParent(read) is ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Multiply, Value: var value } && SkipConversions(value) == read);

    private static bool IsReturned(IOperation read)
        => ExplicitParent(Iterate(read, static value => ExplicitParent(value) switch {
            IConversionOperation { IsImplicit: true } conversion => conversion,
            IConditionalOperation { Type: not null } choice when SkipConversions(choice.Condition) != value => choice,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when SkipConversions(arm.Value) == value => expression,
            _ => null,
        }).Last()) is IReturnOperation;
}
