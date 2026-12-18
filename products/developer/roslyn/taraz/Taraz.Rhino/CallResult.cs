using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncheckedCaptureRule() : CompilationStartAnalyzer(Descriptors.UncheckedCapture) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> ignores = host.Members("O:LanguageExt.Prelude.ignore");
        return [
            new AnalyzerAction.MemberReference(host.Members("M:Eto.Forms.Control.CaptureMouse"), (operation, _)
                => operation is IInvocationOperation capture
                    && (IsResultDiscarded(capture) || (ExplicitParent(capture) is IArgumentOperation { Parent: IInvocationOperation wrapper } && IsOneOf(wrapper.TargetMethod, ignores)))
                    && FirstAncestor<IExpressionStatementOperation>(capture, static _ => true) is { Parent: IBlockOperation block } statement
                    && block.Operations.IndexOf(statement) is > 0 and var index
                    && block.Operations.Skip(index + 1).All(static next => next.IsImplicit)
                    && block.Operations[index - 1] is IExpressionStatementOperation {
                        Operation: ISimpleAssignmentOperation { Target: IFieldReferenceOperation state, Value: var value },
                    } && value.DescendantsAndSelf().Any(static part => part is IParameterReferenceOperation)
                    ? [Diagnostic.Create(Descriptors.UncheckedCapture, NameLocation(capture), capture.TargetMethod.Name, state.Field.Name)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UntestedResultRule() : UntestedResultAnalyzer(Descriptors.UntestedResult) {
    internal override IEnumerable<ResultFamily> Families(CompilationStart host) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        return [
            new([.. sdk.NullResults.Where(static member => Annotation(member) is not NullableAnnotation.NotAnnotated)], [null], []),
            new(sdk.EmptyResults, [Array.Empty<object>()], []),
            new(sdk.MissingIndexes, [-1d], []),
            new(sdk.FailedCollapses, [-1d, -2d], []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedTreeEditRule() : CompilationStartAnalyzer(Descriptors.DroppedTreeEdit) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Table(static start => new GrasshopperSymbols(start)).TreeEdits, (operation, analysis)
                => operation is IInvocationOperation edit && IsResultDiscarded(edit) && !edit.Arguments.Any(argument => argument.Parameter?.RefKind is RefKind.Out
                    && argument.Value is not (IDiscardOperation or IDeclarationExpressionOperation { Expression: IDiscardOperation })
                    && (!AssignedVariables(argument).Any() || host.Flow(edit, analysis.GetControlFlowGraph(), analysis.CancellationToken).Reads(argument).Any()))
                    ? [Diagnostic.Create(Descriptors.DroppedTreeEdit, NameLocation(edit), edit.TargetMethod.Name, edit.TargetMethod.ReturnType.ToDisplayString(s_displayFormat))]
                    : []),
        ];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnitScalingResultRule() : CompilationStartAnalyzer(Descriptors.UnitScalingResult) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.MemberReference(host.Table(static start => new GrasshopperSymbols(start)).UnitScales, (operation, analysis)
                => operation is IInvocationOperation call && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.RefKind is RefKind.Out) is { } output
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.Copies(output).Any(read => Variable(read) is not null
                        && flow.ReachingDefinitions(read) is { IsEmpty: false } factors && factors.All(origin => origin.Syntax == output.Syntax) && IsFactor(read)
                        && flow.Guarded(read, (condition, outcome) => outcome && flow.ReachingDefinitions(condition) is { IsEmpty: false } tests
                            && tests.All(origin => origin.Syntax == call.Syntax)))
                    ? [Diagnostic.Create(Descriptors.UnitScalingResult, NameLocation(call), call.TargetMethod.Name)]
                    : []),
        ];

    private static bool IsFactor(IOperation read)
        => ExplicitParent(read) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null }
        || (ExplicitParent(read) is ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Multiply, OperatorMethod: null, Value: var value } && SkipConversions(value) == read);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LoadedPlugInIdRule() : CompilationStartAnalyzer(Descriptors.LoadedPlugInId) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        INamedTypeSymbol? result = host.Type("T:LanguageExt.Fin`1");
        INamedTypeSymbol? guid = host.Type(typeof(Guid));
        ImmutableArray<ISymbol> emptyIds = guid?.GetMembers(nameof(Guid.Empty)) ?? [];
        ImmutableArray<ISymbol> equalities = guid?.GetMembers(nameof(Guid.Equals)) ?? [];

        bool IsSuccess(IOperation value) => IsOneOf(TargetSymbol(SkipConversions(value)), sdk.PlugInSuccesses);

        bool IsEmptyId(IOperation value)
            => SkipConversions(value) is var id && IsSame(id.Type, guid)
            && (id is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true } || IsOneOf(TargetSymbol(id), emptyIds));

        bool IsReturned(IOperation read)
            => ExplicitParent(Iterate(read, value => ExplicitParent(value) switch {
                IConversionOperation { IsImplicit: true, OperatorMethod.ContainingType: { } declaring } conversion when IsSame(declaring, result) => conversion,
                IConditionalOperation { Type: not null } choice when SkipConversions(choice.Condition) != value => choice,
                ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation expression } arm when SkipConversions(arm.Value) == value => expression,
                _ => null,
            }).Last()) is IReturnOperation;

        bool Compares(IOperation condition, IOperation source, Func<IOperation, bool> isExpected, bool equal, DataFlow flow) {
            bool IsSource(IOperation value) => flow.ReachingDefinitions(value) is [var origin] && origin.Syntax == source.Syntax;
            return DataFlow.Compared(condition, equalities) is (var left, var right, var comparesEqual)
                ? comparesEqual == equal && ((isExpected(left) && IsSource(right)) || (isExpected(right) && IsSource(left)))
                : SkipConversions(condition) is IIsPatternOperation { Value: var tested, Pattern: var pattern } && IsSource(tested) && Matches(pattern, isExpected, equal);
        }

        return sdk.PlugInSuccesses.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.PlugInLoads, (operation, analysis)
                => operation is IInvocationOperation load && host.Flow(load, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    ? from output in load.Arguments
                      where output.Parameter?.RefKind is RefKind.Out
                      from read in flow.Copies(output)
                      where Variable(read) is not null && IsReturned(read) && flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == output.Syntax
                          && flow.Guarded(read, (condition, outcome) => Compares(condition, load, IsSuccess, outcome, flow))
                          && !flow.Guarded(read, (condition, outcome) => Compares(condition, output, IsEmptyId, !outcome, flow))
                      select Diagnostic.Create(Descriptors.LoadedPlugInId, read.Syntax.GetLocation(), read.Syntax)
                    : []),
        ];
    }

    private static bool Matches(IPatternOperation pattern, Func<IOperation, bool> isExpected, bool equal)
        => pattern switch {
            IConstantPatternOperation constant => equal && isExpected(constant.Value),
            INegatedPatternOperation negated => Matches(negated.Pattern, isExpected, !equal),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either when equal
                => Matches(either.LeftPattern, isExpected, equal) && Matches(either.RightPattern, isExpected, equal),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ActiveCountBoundRule() : CompilationStartAnalyzer(Descriptors.ActiveCountBound) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> ranges = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Range)}");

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
                IArgumentOperation { Parent: IInvocationOperation range } when IsOneOf(range.TargetMethod, ranges) => ExplicitParent(range) switch {
                    IForEachLoopOperation { LoopControlVariable: IVariableDeclaratorOperation { Symbol: var index }, Body: var body } => [(index, body)],
                    IArgumentOperation { Parent: IInvocationOperation query }
                        => from argument in query.Arguments
                           from projection in new[] { Lambda(argument.Value) }.OfType<IAnonymousFunctionOperation>()
                           from index in projection.Symbol.Parameters.Take(1)
                           select ((ISymbol?)index, (IOperation)projection.Body),
                    _ => [],
                },
                _ => [],
            };

        return [
            new AnalyzerAction.MemberReference(
                host.Members(
                    "P:Rhino.DocObjects.Tables.InstanceDefinitionTable.ActiveCount", "P:Rhino.DocObjects.Tables.LayerTable.ActiveCount",
                    "P:Rhino.DocObjects.Tables.LinetypeTable.ActiveCount", "P:Rhino.DocObjects.Tables.MarkupTable.ActiveCount",
                    "P:Rhino.DocObjects.Tables.PageViewGroupTable.ActiveCount", "P:Rhino.DocObjects.Tables.SectionStyleTable.ActiveCount"),
                (count, analysis) => count is IPropertyReferenceOperation { Instance: { } table, Property: var property }
                    && host.Flow(count, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                        ? (from bound in flow.Copies(count)
                           from iteration in Iterations(bound)
                           from read in iteration.Body.DescendantsAndSelf().OfType<IPropertyReferenceOperation>()
                           where read is { Property.IsIndexer: true, Arguments: [{ Value: var position }], Instance: { } indexed }
                               && IsSame(Variable(SkipConversions(position)), iteration.Index)
                               && (flow.SameOrigin(indexed, table, static _ => true) || OperationShape.Equivalent(SkipConversions(indexed), SkipConversions(table)))
                           select Diagnostic.Create(Descriptors.ActiveCountBound, count.Syntax.GetLocation(), DisplayName(property), read.Syntax)).Take(1)
                        : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnpassedOptionsRule() : CompilationStartAnalyzer(Descriptors.UnpassedOptions) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? dictionary = host.Type("T:Rhino.Collections.ArchivableDictionary");

        bool IsOptionsType(ITypeSymbol type)
            => InAssemblyOf(type, dictionary) && type.GetMembers().OfType<IMethodSymbol>().Any(method
                => method is { MethodKind: MethodKind.Ordinary, IsStatic: false, Parameters.IsEmpty: true } && IsSame(method.ReturnType, dictionary));

        return dictionary is null ? [] : [
            new AnalyzerAction.Operation([OperationKind.VariableDeclarator], (declaration, _)
                => declaration is IVariableDeclaratorOperation { Symbol: var options, Initializer.Value: var value }
                    && SkipConversions(value) is IObjectCreationOperation { Type: { } type } && IsOptionsType(type)
                    && References(declaration, options).ToImmutableArray() is { IsEmpty: false } uses
                    && uses.All(static use => use.Parent is IMemberReferenceOperation member && member.Instance == use && IsWrite(member))
                    ? [Diagnostic.Create(Descriptors.UnpassedOptions, declaration.Syntax.GetLocation(), options.Name)]
                    : []),
        ];
    }
}
