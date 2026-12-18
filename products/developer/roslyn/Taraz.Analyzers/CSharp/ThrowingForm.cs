using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Collections.ObjectModel;
using System.Text;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BypassedFactoryRule() : CompilationStartAnalyzer(Descriptors.BypassedFactory) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ConcurrentDictionary<IMethodSymbol, bool> throwing = new(SymbolEqualityComparer.Default);
        ImmutableArray<INamedTypeSymbol> outcomes = [.. new[] { package.Fin, package.Validation, package.Either, package.Option }.OfType<INamedTypeSymbol>()];
        return outcomes.IsEmpty ? [] : [new AnalyzerAction.Operation([OperationKind.ObjectCreation], (found, analysis) => {
            if (found is IObjectCreationOperation { Constructor: { } constructor, Arguments: { IsEmpty: false } arguments } made
                && analysis.ContainingSymbol is IMethodSymbol { IsStatic: true, MethodKind: MethodKind.Ordinary,
                    ReturnType: INamedTypeSymbol { TypeArguments: [.., var produced] } outcome } factory
                && Same(factory.ContainingType, constructor.ContainingType) && Among(outcome, outcomes)
                    && SymbolEqualityComparer.Default.Equals(produced, constructor.ContainingType)
                && constructor.DeclaredAccessibility >= factory.DeclaredAccessibility && constructor.DeclaredAccessibility is not Accessibility.Private
                && Forwards(factory, [.. arguments.Select(static argument => Variable(Stripped(argument.Value)))], made)
                && !throwing.GetOrAdd(constructor.OriginalDefinition, held => Throws(held, analysis.CancellationToken)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.BypassedFactory, made.Syntax.GetLocation(), Label(factory), constructor.ContainingType.Name));
        })];
    }

    private static bool Forwards(IMethodSymbol factory, ImmutableArray<ISymbol?> passed, IOperation made)
        => factory.Parameters.Length == passed.Length && factory.Parameters.All(input => passed.Contains(input, SymbolEqualityComparer.Default))
        && factory.Parameters.Any(input => References(made, input).Skip(1).Any());

    private static bool Throws(IMethodSymbol constructor, CancellationToken token)
        => constructor.DeclaringSyntaxReferences.Select(reference => reference.GetSyntax(token))
            .SelectMany(static declaration => declaration is TypeDeclarationSyntax type
                ? type.Members.SelectMany(static member => member switch {
                    PropertyDeclarationSyntax { Initializer: { } initializer } property when !property.Modifiers.Any(SyntaxKind.StaticKeyword)
                        => [initializer.Value],
                    FieldDeclarationSyntax field when !field.Modifiers.Any(SyntaxKind.StaticKeyword)
                        => field.Declaration.Variables.Select(static variable => variable.Initializer?.Value).OfType<ExpressionSyntax>(),
                    _ => [],
                }).Cast<SyntaxNode>().Concat(type.BaseList?.Types.OfType<PrimaryConstructorBaseTypeSyntax>() ?? [])
                : [declaration])
            .Any(static root => root.DescendantNodesAndSelf(static node => node is not (AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax))
                .Any(static node => node is ThrowStatementSyntax or ThrowExpressionSyntax));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrySiblingRule() : CompilationStartAnalyzer(Descriptors.TrySibling, Descriptors.TrySiblingAcross) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Across across = new(host);
        INamedTypeSymbol? binary = host.Type("T:System.Buffers.Binary.BinaryPrimitives");
        INamedTypeSymbol? enumeration = host.Type(typeof(Enum));
        INamedTypeSymbol? parsable = host.Type("T:System.IParsable`1");
        INamedTypeSymbol? half = host.Type("T:System.Half");
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        ImmutableArray<ISymbol> selecting = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}");
        ImmutableArray<INamedTypeSymbol> indexed = [
            .. new[] {
                typeof(Dictionary<,>), typeof(IDictionary<,>), typeof(IReadOnlyDictionary<,>), typeof(SortedDictionary<,>), typeof(SortedList<,>),
                typeof(ReadOnlyDictionary<,>), typeof(ConcurrentDictionary<,>), typeof(ImmutableDictionary<,>), typeof(IImmutableDictionary<,>),
                typeof(ImmutableSortedDictionary<,>),
            }.Select(host.Type).OfType<INamedTypeSymbol>(),
            .. host.Members("T:System.Collections.Frozen.FrozenDictionary`2").OfType<INamedTypeSymbol>(),
            .. host.Table(static held => new LanguageExtSymbols(held)).Maps,
        ];
        ImmutableArray<IMethodSymbol> membership = [.. indexed.SelectMany(static type => Members(type, nameof(IDictionary<,>.ContainsKey)))];
        ImmutableArray<IMethodSymbol> removals = [
            .. indexed.SelectMany(static type => Members(type, nameof(IDictionary<,>.Remove), nameof(ConcurrentDictionary<,>.TryRemove), nameof(Dictionary<,>.Clear)))
                .Where(static method => method.ReturnsVoid || method.ReturnType.SpecialType is SpecialType.System_Boolean),
            .. Members(host.Type(typeof(ICollection<>)), nameof(ICollection<>.Clear)),
        ];
        ImmutableArray<IPropertySymbol> keys = [.. indexed.SelectMany(static type => type.GetMembers(nameof(IDictionary<,>.Keys))).OfType<IPropertySymbol>()];
        ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> siblings = new(SymbolEqualityComparer.Default);
        ConcurrentDictionary<IMethodSymbol, IMethodSymbol?> refusals = new(SymbolEqualityComparer.Default);
        IMethodSymbol? Throwing(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: { ReturnsVoid: false, MethodKind: MethodKind.Ordinary } called } => called.ReducedFrom ?? called,
                IPropertyReferenceOperation { Property: { IsIndexer: true, GetMethod: { } getter }, Instance: not null } read
                    when !Written(read) && Among(getter.ContainingType, indexed) => getter,
                _ => null,
            };
        bool Parsed(IMethodSymbol method)
            => method.Name is nameof(int.Parse) && (Same(method.ContainingType, enumeration) || method.ContainingType.AllInterfaces.Any(face => Same(face, parsable)));
        int Width(ITypeSymbol result)
            => result.SpecialType switch {
                SpecialType.System_Byte or SpecialType.System_SByte => sizeof(byte),
                SpecialType.System_Int16 or SpecialType.System_UInt16 or SpecialType.System_Char => sizeof(short),
                SpecialType.System_Int32 or SpecialType.System_UInt32 or SpecialType.System_Single => sizeof(int),
                SpecialType.System_Int64 or SpecialType.System_UInt64 or SpecialType.System_Double => sizeof(long),
                _ when Same(result, half) => sizeof(short),
                _ when Among(result, runtime.Wide) => 2 * sizeof(long),
                _ => 0,
            };
        bool Short(IInvocationOperation read, IMethodSymbol method, DataFlow flow)
            => read.Arguments is [var source] && Width(method.ReturnType) is > 0 and var width && Stripped(source.Value) switch {
                IUtf8StringOperation literal => Encoding.UTF8.GetByteCount(literal.Value) < width,
                IArrayCreationOperation { DimensionSizes: [{ ConstantValue: { HasValue: true, Value: int length } }] } => length < width,
                ICollectionExpressionOperation literal when literal.Elements.All(static item => item is not ISpreadOperation) => literal.Elements.Length < width,
                var supplied => Incoming(supplied, flow) && !(Stable(supplied) && flow.Guarded(read, (condition, holds)
                    => condition is IBinaryOperation { LeftOperand: var left, RightOperand: var right, OperatorKind: var test }
                    && (AtLeast(left, right, supplied, test, holds, width) || AtLeast(right, left, supplied, Reversed(test), holds, width)))),
            };
        bool Checked(IPropertyReferenceOperation read, IOperation receiver, IOperation key, IMethodSymbol sibling, DataFlow flow) {
            bool Tests(IOperation held)
                => Stripped(held) is IInvocationOperation { Instance: { } map, TargetMethod: var test } call
                && Same(test.ContainingType, read.Property.ContainingType) && (Same(test, sibling) || Among(test, membership))
                && Argument(call, ordinal: 0) is { } tested && SameOperand(receiver, map) && SameOperand(key, tested);
            bool Removes(IOperation held)
                => held is IInvocationOperation { Instance: { } map, TargetMethod: var method } call
                && Fulfills(method, candidate => Among(candidate, removals)) && SameOperand(receiver, map)
                && (call.Arguments.IsEmpty || (Argument(call, 0) is { } removed && SameOperand(key, removed)));
            return Stable(receiver) && (Stripped(key).ConstantValue.HasValue || Stable(key))
                && flow.Guarded(read, (condition, holds) => holds && Tests(condition))
                && !flow.Before(read, held => Tests(held) || Removes(held)).Nearest.Any(held => Removes(held) && flow.Reaches(held, read, Tests));
        }

        bool Selected(IPropertyReferenceOperation read, IOperation receiver, IOperation key)
            => Variable(Stripped(key)) is IParameterSymbol { Ordinal: 0, ContainingSymbol: var owner }
            && Ancestor<IAnonymousFunctionOperation>(read, static _ => true) is {
                Symbol: var selector, Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation selected } }, Body: var body,
            }
            && Same(owner, selector) && Sole(body) == read && Among(selected.TargetMethod, selecting)
            && Receiver(selected) is { } source && Stripped(source) is IPropertyReferenceOperation { Instance: { } map, Property: var property }
            && Among(property, keys) && Same(property.ContainingType, read.Property.ContainingType) && SameOperand(receiver, map);
        bool Local(IMethodSymbol method, IOperation operation) => method.DeclaringSyntaxReferences.All(reference => reference.SyntaxTree == operation.Syntax.SyntaxTree);
        bool Refused(IOperation operation, IMethodSymbol method, IMethodSymbol sibling, DataFlow flow)
            => operation switch {
                IPropertyReferenceOperation { Instance: { } receiver, Arguments: [var key] } read
                    => Incoming(receiver, flow) && !Checked(read, receiver, key.Value, sibling, flow) && !Selected(read, receiver, key.Value),
                IInvocationOperation read when Same(method.ContainingType, binary) => Short(read, method, flow),
                IInvocationOperation parse when Parsed(method) => Receiver(parse) is { } input && Incoming(input, flow),
                _ => false,
            };
        return [
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.PropertyReference], (operation, analysis) => {
                if (Throwing(operation) is not { } method) return;

                IMethodSymbol? candidate = siblings.GetOrAdd(method, Sibling);
                if (candidate is null && !IsInSource(method)) return;

                ISymbol within = analysis.ContainingSymbol.ContainingType ?? (ISymbol)host.Compilation.Assembly;
                ISymbol caller = Enclosing(analysis.ContainingSymbol);
                DataFlow flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                void Report(IMethodSymbol sibling) {
                    if (!Same(caller, sibling) && host.Compilation.IsSymbolAccessibleWithin(sibling, within))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.TrySibling, operation.Syntax.GetLocation(), operation.Syntax, sibling.Name));
                }

                if (operation is IInvocationOperation { SemanticModel: { } model } called && IsInSource(method) && FixedDispatch(method)
                    && called.Arguments.Any(argument => Incoming(argument.Value, flow))) {
                    if (!Local(method, called))
                        across.Held.Enqueue((called.Syntax.GetReference(), method.OriginalDefinition, within, caller));
                    else if (refusals.GetOrAdd(method.OriginalDefinition, held =>
                        Forwarding(held, tree => tree == model.SyntaxTree ? model : null, analysis.CancellationToken).FirstOrDefault()) is { } tried)
                        Report(tried);
                }
                else if (candidate is { } sibling && Refused(operation, method, sibling, flow))
                    Report(sibling);
            }),
            new AnalyzerAction.CompilationEnd(() => across),
        ];
    }

    private static IEnumerable<IMethodSymbol> Forwarding(IMethodSymbol method, Func<SyntaxTree, SemanticModel?> model, CancellationToken token)
        => (from reference in method.DeclaringSyntaxReferences
            let declaration = model(reference.SyntaxTree)?.GetOperation(reference.GetSyntax(token), token) as IMethodBodyOperation
            select declaration?.BlockBody ?? declaration?.ExpressionBody)
            .OfType<IBlockOperation>().Select(body => RefusesWith(body, method)).OfType<IMethodSymbol>();

    private sealed class Across(CompilationStart host) : CompilationAnalyzer {
        internal ConcurrentQueue<(SyntaxReference Site, IMethodSymbol Method, ISymbol Within, ISymbol Caller)> Held { get; } = new();

        internal override ImmutableArray<OperationKind> Kinds => [];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) { }

        internal override void End(CompilationAnalysisContext end) {
            foreach (Diagnostic finding in
                from groupRows in Held.GroupBy(static row => row.Method, SymbolEqualityComparer.Default)
                let method = groupRows.First().Method
                from sibling in Forwarding(method, host.Model, end.CancellationToken).Take(1)
                from row in groupRows
                where !Same(row.Caller, sibling) && end.Compilation.IsSymbolAccessibleWithin(sibling, row.Within)
                let site = row.Site.GetSyntax(end.CancellationToken)
                select Diagnostic.Create(Descriptors.TrySiblingAcross, site.GetLocation(), site, sibling.Name))
                end.ReportDiagnostic(finding);
        }
    }

    private static IMethodSymbol? Sibling(IMethodSymbol method)
        => (from candidate in method.ContainingType.GetMembers(method.MethodKind is MethodKind.PropertyGet
            ? nameof(IDictionary<,>.TryGetValue) : $"Try{method.Name}").OfType<IMethodSymbol>()
            where candidate.Arity == method.Arity && candidate.IsStatic == method.IsStatic && candidate.Parameters.Length == method.Parameters.Length + 1
            let tried = candidate.IsGenericMethod ? candidate.Construct([.. method.TypeArguments]) : candidate
            where Compatible(method, tried)
            select tried).FirstOrDefault();

    private static bool Compatible(IMethodSymbol method, IMethodSymbol tried)
        => tried is { ReturnType.SpecialType: SpecialType.System_Boolean, Parameters: [.., { RefKind: RefKind.Out, Type: var result }] }
        && tried.Parameters.Length == method.Parameters.Length + 1 && SymbolEqualityComparer.Default.Equals(result, method.ReturnType)
        && method.Parameters.Zip(tried.Parameters, static (held, other) => held.RefKind == other.RefKind && SymbolEqualityComparer.Default.Equals(held.Type, other.Type))
            .All(static same => same);

    private static bool Incoming(IOperation value, DataFlow flow)
        => flow.ReachingDefinitions(Stripped(value)).Any(static origin => origin is IParameterReferenceOperation {
            Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Ordinary }
                or IMethodSymbol { MethodKind: MethodKind.Constructor, DeclaredAccessibility: not Accessibility.Private },
        });

    private static bool SameOperand(IOperation first, IOperation second)
        => (Stripped(first), Stripped(second)) switch {
            ( { ConstantValue: { HasValue: true, Value: var a }, Type: var firstType }, { ConstantValue: { HasValue: true, Value: var b }, Type: var secondType })
                => SymbolEqualityComparer.Default.Equals(firstType, secondType) && Equals(a, b),
            (var a, var b) => Same(Variable(a), Variable(b)),
        };

    private static bool Stable(IOperation value)
        => Variable(Stripped(value)) is { } variable
        && variable is not (ILocalSymbol { RefKind: not RefKind.None } or IParameterSymbol { RefKind: not RefKind.None })
        && !References(value, variable).Any(Written);

    private static bool AtLeast(IOperation length, IOperation threshold, IOperation supplied, BinaryOperatorKind test, bool holds, int width)
        => length is IPropertyReferenceOperation { Instance: { } measured, Property.Name: nameof(ReadOnlySpan<>.Length) }
        && threshold.ConstantValue is { HasValue: true, Value: int limit }
        && SameOperand(supplied, measured) && (test, holds) switch {
            (BinaryOperatorKind.GreaterThanOrEqual, true) or (BinaryOperatorKind.LessThan, false) => limit >= width,
            (BinaryOperatorKind.GreaterThan, true) or (BinaryOperatorKind.LessThanOrEqual, false) => limit >= width - 1,
            (BinaryOperatorKind.Equals, true) or (BinaryOperatorKind.NotEquals, false) => limit >= width,
            _ => false,
        };

    private static BinaryOperatorKind Reversed(BinaryOperatorKind test)
        => test switch {
            BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
            BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
            BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
            BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
            _ => test,
        };

    private static IMethodSymbol? RefusesWith(IBlockOperation body, IMethodSymbol method)
        => body.Operations switch {
            [IReturnOperation { ReturnedValue: { } value }] when Stripped(value) is IConditionalOperation choice => (choice, choice.WhenFalse),
            [IConditionalOperation branch, var next] when branch.WhenFalse is null => (branch, next),
            [IConditionalOperation branch] => (branch, branch.WhenFalse),
            _ => default,
        } is ( { Condition: var test, WhenTrue: var yes }, { } no)
        && (Stripped(test) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var negated }
            ? (negated, no, yes) : (test, yes, no)) is (IInvocationOperation {
                Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, TargetMethod: var tried,
            } condition, var result, var refusal)
        && (Same(tried.ContainingType, method.ContainingType) ? Same(tried, Sibling(method)) : method.IsStatic && tried.IsStatic && Compatible(method, tried))
        && Branch(refusal) is IThrowOperation
        && condition.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == method.Parameters.Length) is { Value: var output }
        && Same(Variable(Branch(result)), Variable(output is IDeclarationExpressionOperation declared ? declared.Expression : output))
        && condition.Arguments.All(argument => argument.Parameter?.Ordinal == method.Parameters.Length
            || (Stripped(argument.Value) is IParameterReferenceOperation held
                && held.Parameter.Ordinal == argument.Parameter?.Ordinal && Same(held.Parameter.ContainingSymbol, method)))
            ? tried
            : null;

    private static IOperation Branch(IOperation operation)
        => operation switch {
            IBlockOperation { Operations: [var only] } => Branch(only),
            IReturnOperation { ReturnedValue: { } value } => Stripped(value),
            _ => Stripped(operation),
        };
}
