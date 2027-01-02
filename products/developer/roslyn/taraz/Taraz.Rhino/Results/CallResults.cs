using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;

namespace Taraz.Rhino.Results;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : UntestedResultAnalyzer(Descriptors.UntestedResult) {
    internal override IEnumerable<ResultFamily> Families(CompilationStart host) {
        ImmutableArray<ISymbol> render = host.Members("M:Rhino.DocObjects.RhinoObject.GetCustomRenderMeshParameter(System.Guid,System.String)",
            "M:Rhino.Render.RenderContent.GetParameter(System.String)");
        ImmutableArray<ISymbol> nullable = [.. host.Members([.. host.Rows("NullResults").Select(static row => row[0])])
            .Where(static member => Annotation(member) is not NullableAnnotation.NotAnnotated)];
        return [
            new(nullable.RemoveAll(member => IsOneOf(member, render)), [null], [],
                CachedProperties: host.Members("P:Rhino.Display.DrawEventArgs.Viewport", "P:Rhino.Display.DisplayPipeline.Viewport")),
            new([.. render.Where(member => IsOneOf(member, nullable))], [null], [],
                Applies: (operation, flow) => operation is IInvocationOperation { TargetMethod: var target } call
                    && IsOneOf(target, render) && MemberDispatch.UsesImplementation(call, flow, target)),
            new(host.Members("O:Rhino.Render.Fields.Field.GetValue"), [null], [],
                Applies: static (operation, _) => operation is IInvocationOperation { TargetMethod.TypeArguments: [{ SpecialType: SpecialType.System_String }] }),
            new(host.Members("O:Rhino.Geometry.Curve.JoinCurves", "O:Rhino.Geometry.Brep.GetConnectedComponents",
                "O:Rhino.Geometry.Brep.GetTangentConnectedComponents", "O:Rhino.Geometry.Brep.GetRegions", "O:Rhino.Geometry.Brep.Split", "O:Rhino.Geometry.Brep.CreateBooleanSplit"),
                [Array.Empty<object>()], []),
            new(host.Members("O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.NearestItem", "O:Grasshopper2.Geometry.SpatialTree.SpatialTree`1.FurthestItem"), [-1d], []),
            new(host.Members("O:Rhino.Geometry.Mesh.CollapseFacesByEdgeLength"), [-1d, -2d], []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CallResultRule() : CompilationStartAnalyzer(
    Descriptors.UncheckedCapture, Descriptors.DroppedTreeEdit, Descriptors.UnitScalingResult, Descriptors.LoadedPlugInId, Descriptors.ActiveCountBound) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        GrasshopperSymbols grasshopper = host.Table(static start => new GrasshopperSymbols(start));
        ImmutableArray<ISymbol> ignores = host.Members("O:LanguageExt.Prelude.ignore");
        ImmutableArray<ISymbol> successes = host.Members("F:Rhino.PlugIns.LoadPlugInResult.Success", "F:Rhino.PlugIns.LoadPlugInResult.SuccessAlreadyLoaded");
        ImmutableArray<ISymbol> preconditions = host.Members(MemberRole.Precondition);
        ImmutableArray<ISymbol> lookups = host.Members("M:Rhino.PlugIns.PlugIn.Find(System.Guid)");
        ImmutableArray<ISymbol> identities = host.Members("M:Rhino.PlugIns.PlugIn.IdFromFileName(System.String)", "M:Rhino.PlugIns.PlugIn.IdFromPath(System.String)",
            "P:Rhino.PlugIns.PlugIn.Id");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ImmutableArray<ISymbol> emptyIds = host.Members($"F:{typeof(Guid).FullName}.{nameof(Guid.Empty)}");
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));

        ImmutableArray<ISymbol> counts = [
            .. sdk.TableTypes.SelectMany(static table => table.GetMembers("ActiveCount")).OfType<IPropertySymbol>(),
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
                    && (!AssignedVariables(argument).Any() || host.Flow(analysis).Reads(argument).Any()))
                    ? [Diagnostic.Create(Descriptors.DroppedTreeEdit, NameLocation(edit), edit.TargetMethod.Name, edit.TargetMethod.ReturnType.ToDisplayString(s_displayFormat))]
                    : []),
            new AnalyzerAction.MemberReference(host.Members("O:Grasshopper2.Components.IDataAccess.GetUnitScaling"), (operation, analysis)
                => operation is IInvocationOperation call && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is { } output
                    && host.Flow(analysis) is var flow
                    && flow.Copies(output).Any(read => Variable(read) is not null
                        && flow.ReachingDefinitions(read) is { IsEmpty: false } factors && factors.All(origin => origin.Syntax == output.Syntax) && IsFactor(read)
                        && flow.Guarded(read, (condition, outcome) => outcome && flow.ReachingDefinitions(condition) is { IsEmpty: false } tests
                            && tests.All(origin => origin.Syntax == call.Syntax)))
                    ? [Diagnostic.Create(Descriptors.UnitScalingResult, NameLocation(call), call.TargetMethod.Name)]
                    : []),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.PlugIns.PlugIn.LoadPlugIn(System.String,System.Guid@)"), (operation, analysis)
                => operation is IInvocationOperation load && host.Flow(analysis) is var flow
                    ? from output in load.Arguments
                      where output.Parameter?.RefKind is RefKind.Out
                      from read in flow.Copies(output)
                      where Variable(read) is not null && UsesIdentity(read, flow, analysis.CancellationToken) && flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == output.Syntax
                          && flow.Guarded(read, (condition, outcome) => Compares(condition, load, IsSuccess, outcome, flow))
                          && !flow.Guarded(read, (condition, outcome) => Compares(condition, output, IsEmptyId, !outcome, flow))
                      select Diagnostic.Create(Descriptors.LoadedPlugInId, read.Syntax.GetLocation(), read.Syntax)
                    : []),
            new AnalyzerAction.MemberReference(counts, (count, analysis)
                => count is IPropertyReferenceOperation { Instance: { } table, Property: var property }
                    && host.Flow(analysis) is var flow
                    ? (from bound in flow.Copies(count)
                       from iteration in Iterations(bound)
                       from read in iteration.Body.DescendantsAndSelf().OfType<IPropertyReferenceOperation>()
                       where read is { Property.IsIndexer: true, Arguments: [{ Value: var position }], Instance: { } indexed }
                           && IsSame(Variable(SkipConversions(position)), iteration.Index)
                           && flow.SameOrigin(indexed, table, candidate => InAssemblyOf(candidate, property.ContainingType))
                       select Diagnostic.Create(Descriptors.ActiveCountBound, count.Syntax.GetLocation(), DisplayName(property), read.Syntax)).Take(1)
                    : []),
        ];

        // --- [PLUG_INS]

        bool UsesIdentity(IOperation read, DataFlow flow, CancellationToken cancellation) {
            bool Expected(IOperation value)
                => IsOneOf(TargetSymbol(value), identities)
                || (value is IObjectCreationOperation { Arguments: [{ Value.ConstantValue.Value: string text }] } && IsSame(value.Type, guid)
                    && Guid.TryParse(text, out Guid expected) && expected != Guid.Empty)
                || (value is IObjectCreationOperation { Arguments.Length: 11 } parts && IsSame(value.Type, guid)
                    && parts.Arguments.All(static argument => argument.Value.ConstantValue.Value is int or uint or short or ushort or byte)
                    && parts.Arguments.Any(static argument => Convert.ToInt64(argument.Value.ConstantValue.Value, CultureInfo.InvariantCulture) != 0))
                || (value is IFieldReferenceOperation { Field: { IsStatic: true, IsReadOnly: true, DeclaringSyntaxReferences: [var source] } field }
                    && field.ContainingType.StaticConstructors.All(static constructor => constructor.IsImplicitlyDeclared)
                    && source.GetSyntax(cancellation) is VariableDeclaratorSyntax { Initializer.Value: var initializer }
                    && host.Operation(initializer, cancellation) is IObjectCreationOperation creation && Expected(creation));

            IOperation? parent = ExplicitParent(read) is IArgumentOperation argument ? argument.Parent : ExplicitParent(read);
            return IsReturned(read) || (parent is IInvocationOperation find && IsOneOf(find.TargetMethod, lookups) && IsReturned(find))
                || (parent is not null && DataFlow.Compared(parent, sdk.ValueEqualities) is (var left, var right, _)
                    && flow.ReachingDefinitions(SkipConversions(left) == read ? right : left) is [var other] && Expected(other)
                    && (IsReturned(parent) || (ExplicitParent(parent) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation precondition }
                            && IsOneOf(precondition.TargetMethod, preconditions) && IsReturned(precondition))
                        || (ExplicitParent(parent) is IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd } both && IsReturned(both))
                        || ExplicitParent(parent) is IConditionalOperation { WhenTrue: IThrowOperation or IBlockOperation { Operations: [IThrowOperation] } }));
        }

        bool IsSuccess(IOperation value) => IsOneOf(TargetSymbol(SkipConversions(value)), successes);

        bool IsEmptyId(IOperation value)
            => SkipConversions(value) is var id && IsSame(id.Type, guid)
            && (id is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true } || IsOneOf(TargetSymbol(id), emptyIds));

        bool Compares(IOperation condition, IOperation source, Func<IOperation, bool> isExpected, bool equal, DataFlow flow) {
            bool IsSource(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == source.Syntax;
            return DataFlow.Compared(condition, sdk.ValueEqualities) is (var left, var right, var comparesEqual)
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
        => ExplicitParent(read) switch {
            IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply } => true,
            ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Multiply, Value: var value } => SkipConversions(value) == read,
            _ => false,
        };

    private static bool IsReturned(IOperation read)
        => ExplicitParent(Iterate(read, static value => ExplicitParent(value) switch {
            IConversionOperation { IsImplicit: true } conversion => conversion,
            IConditionalOperation { Type: not null } choice when SkipConversions(choice.Condition) != value => choice,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when SkipConversions(arm.Value) == value => expression,
            _ => null,
        }).Last()) is IReturnOperation;
}
