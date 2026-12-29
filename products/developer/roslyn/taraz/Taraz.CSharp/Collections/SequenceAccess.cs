using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;
using Taraz.CSharp.State;

namespace Taraz.CSharp.Collections;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EmptySequenceRule() : CompilationStartAnalyzer(Descriptors.EmptySequence) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? seq = host.Table(static start => new LanguageExtSymbols(start)).Seq;
        INamedTypeSymbol? emptyException = host.Type(typeof(InvalidOperationException));
        Mutations mutations = host.Table(static start => new Mutations(start));
        ImmutableArray<IMethodSymbol> elements = GetMethods(enumerable, nameof(Enumerable.First), nameof(Enumerable.Last), nameof(Enumerable.Single));
        ImmutableArray<IMethodSymbol> extremes = GetMethods(enumerable, nameof(Enumerable.Min), nameof(Enumerable.Max), "MinBy", "MaxBy");
        ImmutableArray<IMethodSymbol> any = GetMethods(enumerable, nameof(Enumerable.Any));
        ImmutableArray<IMethodSymbol> count = GetMethods(enumerable, nameof(Enumerable.Count), nameof(Enumerable.LongCount));
        ImmutableArray<IMethodSymbol> empty = [.. GetMethods(enumerable, nameof(Enumerable.Empty)), .. GetMethods(host.Type(typeof(Array)), nameof(Array.Empty))];
        ImmutableArray<ISymbol> sizes = host.Members(
            $"P:{typeof(Array).FullName}.{nameof(Array.Length)}", $"P:{typeof(Array).FullName}.{nameof(Array.LongLength)}",
            "P:System.Collections.ICollection.Count", "P:System.Collections.Generic.ICollection`1.Count", "P:System.Collections.Generic.IReadOnlyCollection`1.Count");
        ImmutableArray<ISymbol> filters = [
            .. GetMethods(enumerable, nameof(Enumerable.Where), nameof(Enumerable.OfType), nameof(Enumerable.SelectMany), nameof(Enumerable.Join),
                nameof(Enumerable.Take), nameof(Enumerable.Skip), nameof(Enumerable.TakeWhile), nameof(Enumerable.SkipWhile), nameof(Enumerable.Except),
                nameof(Enumerable.Intersect), "TakeLast", "SkipLast", "ExceptBy", "IntersectBy"),
            .. host.Members("O:SuperLinq.SuperEnumerable.Choose", $"O:{typeof(Array).FullName}.{nameof(Array.FindAll)}", $"O:{typeof(List<>).FullName}.{nameof(List<>.FindAll)}"),
            .. GetMethods(seq, "Filter", "Where"),
        ];
        ImmutableArray<IMethodSymbol> preserves = [
            .. GetMethods(enumerable, nameof(Enumerable.Select), nameof(Enumerable.Cast), nameof(Enumerable.AsEnumerable), nameof(Enumerable.Reverse),
                nameof(Enumerable.Distinct), nameof(Enumerable.GroupBy), nameof(Enumerable.OrderBy), nameof(Enumerable.OrderByDescending), nameof(Enumerable.ThenBy),
                nameof(Enumerable.ThenByDescending), nameof(Enumerable.ToArray), nameof(Enumerable.ToList), "DistinctBy", "Order", "OrderDescending", "ToHashSet"),
            .. GetMethods(seq, "Map", "Select", "Strict", "AsEnumerable", "AsIterable", "OrderBy", "OrderByDescending", "Rev"),
        ];
        ImmutableArray<ISymbol> lifts = host.Members("O:LanguageExt.Prelude.Optional");
        IOperation? Upstream(IOperation value)
            => value is IInvocationOperation step && IsOneOf(step.TargetMethod, preserves) ? Receiver(step) : null;
        bool MayBeEmpty(IOperation source, DataFlow flow)
            => flow.ReachingDefinitions(source, Upstream).Any(origin => IsOneOf(TargetSymbol(origin), filters) || IsOneOf(TargetSymbol(origin), empty)
                || origin is IArrayCreationOperation { DimensionSizes: [{ ConstantValue.Value: 0 }] }
                    or ICollectionExpressionOperation { Type: IArrayTypeSymbol, Elements.IsEmpty: true });
        static IOperation? Predicate(IInvocationOperation call)
            => call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)?.Value;
        (IOperation? Source, IOperation? Predicate) Evidence(IOperation condition, bool outcome)
            => (condition, outcome) switch {
                (IInvocationOperation anyCall, true) when IsOneOf(anyCall.TargetMethod, any) => (Receiver(anyCall), Predicate(anyCall)),
                (IListPatternOperation { Patterns: [] } emptyPattern, false) => (MatchedValue(emptyPattern), null),
                (IListPatternOperation nonempty, true) when nonempty.Patterns.Any(static part => part is not ISlicePatternOperation)
                    => (MatchedValue(nonempty), null),
                _ when DataFlow.NonzeroTest(condition, outcome) is (var tested, true) => SkipConversions(tested) switch {
                    IInvocationOperation measure when IsOneOf(measure.TargetMethod, count) => (Receiver(measure), Predicate(measure)),
                    IPropertyReferenceOperation { Instance: var receiver, Property: var property }
                        when OverriddenOrImplementedMembers(property).Any(contract => IsOneOf(contract, sizes)) => (receiver, null),
                    _ => default,
                },
                _ => default,
            };
        bool ProvesNonempty(IOperation condition, bool outcome, IInvocationOperation call, IOperation source, IOperation? predicate, DataFlow flow)
            => Evidence(condition, outcome) is { Source: { } testedSource, Predicate: var testedPredicate } && flow.SameOrigin(testedSource, source, static _ => false)
            && (predicate is null || flow.SameOrigin(testedPredicate, predicate, static _ => false))
            && !flow.Before(call, step => step.Syntax == condition.Syntax || (step is IInvocationOperation mutation && mutations.IsMutator(mutation.TargetMethod)
                && flow.SameOrigin(Receiver(mutation), testedSource, static _ => false))).Nearest
                .Any(step => step.Syntax != condition.Syntax && flow.Reaches(condition, step, static _ => false));
        bool ObservesNull(IOperation value)
            => value.Parent switch {
                IIsPatternOperation test => test.Value == value && TestsNull(test.Pattern),
                ISwitchExpressionOperation choice => choice.Value == value && choice.Arms.Any(static arm => TestsNull(arm.Pattern)),
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null or { ContainingType.SpecialType: SpecialType.System_String },
                    LeftOperand: var left, RightOperand: var right,
                } => IsNullConstant(left) || IsNullConstant(right),
                ICoalesceOperation choice => choice.Value == value,
                IConditionalAccessOperation access => access.Operation == value,
                IPropertyReferenceOperation { Property: { Name: nameof(Nullable<>.HasValue), ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } } => true,
                IArgumentOperation { Parent: IInvocationOperation lift } => IsOneOf(lift.TargetMethod, lifts),
                _ => false,
            };
        return [
            new AnalyzerAction.MemberReference([.. elements, .. extremes], (operation, analysis)
                => operation is IInvocationOperation { TargetMethod: var method, SemanticModel: { } model } call
                    && IsOneOf(method, elements) is var element
                    && method.ReturnType.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T
                    && (method.ReturnType.IsValueType || (element && method.ReturnType.IsReferenceType
                        && model.GetTypeInfo(call.Syntax, analysis.CancellationToken).Nullability.FlowState is NullableFlowState.NotNull))
                    && Receiver(call) is { } source && !HandlesException(call, emptyException)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && (element ? Predicate(call) : null) is var predicate
                    && (predicate is not null || MayBeEmpty(source, flow))
                    && ResultReads(call, flow, model.Compilation).Any(read => ObservesNull(read) && (Variable(read) is null
                        || (flow.ReachingDefinitions(read) is [var origin] && origin.Syntax == call.Syntax)))
                    && !flow.Guarded(call, (condition, outcome) => ProvesNonempty(condition, outcome, call, source, predicate, flow))
                        ? [
                            Descriptors.EmptySequence.With(call.Syntax.GetLocation(), model,
                                element && method.ReturnType.IsReferenceType && !IsCapturedAsSyntax(call, host)
                                && method.Alternatives($"{method.Name}OrDefault").FirstOrDefault(candidate => candidate.HasParameters(method.Parameters, SymbolEqualityComparer.Default)
                                    && SymbolEqualityComparer.Default.Equals(candidate.ReturnType, method.ReturnType)) is { } optional
                                    ? [Edits.Replace(call.Syntax, $"{call}"), .. DeclaredOperations.Retarget(call, optional)] : [],
                                analysis.CancellationToken, DisplayName(method), method.ReturnType.IsValueType
                                    ? element ? $"project nullable elements and call `{method.Name}OrDefault`" : "project nullable values before selecting the extreme"
                                    : $"call `{method.Name}OrDefault`"),
                        ]
                        : []),
        ];
    }

    private static IEnumerable<IOperation> ResultReads(IInvocationOperation call, DataFlow flow, Compilation compilation)
        => TraverseBreadthFirst<IOperation>([call], read => read.Parent switch {
            IConversionOperation {
                IsTryCast: false, OperatorMethod: null, Operand.Type: { TypeKind: not TypeKind.Dynamic } source, Type: { TypeKind: not TypeKind.Dynamic } target,
            } converted when converted.Conversion is { IsIdentity: true } or { IsReference: true }
                || (converted.Conversion.IsNullable && target.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T)
                || (compilation is CSharpCompilation csharp && csharp.ClassifyConversion(source, target).IsBoxing) => [converted],
            IParenthesizedOperation grouped => [grouped],
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declaration } => flow.Reads(declaration),
            ISimpleAssignmentOperation { IsRef: false, Target: ILocalReferenceOperation or IParameterReferenceOperation } assignment when assignment.Value == read
                => flow.Reads(assignment),
            _ => [],
        });

    private static bool TestsNull(IPatternOperation pattern)
        => TypePatterns.Components(pattern).Any(static part => part switch {
            IConstantPatternOperation { Value: var value } => IsNullConstant(value),
            IRecursivePatternOperation { Syntax: RecursivePatternSyntax { Type: null, PositionalPatternClause: null }, PropertySubpatterns.IsEmpty: true } => true,
            _ => false,
        });
}
