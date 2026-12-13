using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.Analyzers.Code;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class LanguageExtTypes {
    private static readonly ConditionalWeakTable<Compilation, LanguageExtTypes> s_compilations = new();
    private static readonly ImmutableArray<string> s_transitions = ["Swap", "SwapIO", "SwapMaybe", "SwapMaybeIO", "SwapKey", "AddOrUpdate", "MapInPlace", "FilterInPlace", "BindInPlace", "Commute"];
    private static readonly ImmutableArray<string> s_writes = [
        "Add", "AddOrUpdateRange", "AddRange", "Clear", "FindOrAdd", "FindOrMaybeAdd", "Remove", "RemoveRange", "SetItem", "SetItems", "TryAdd", "TryAddRange", "TrySetItem", "TrySetItems",
        "Enqueue", "Dequeue", "DequeueUnsafe", "Update",
    ];
    private readonly ImmutableArray<IMethodSymbol> _narrowings;
    private readonly ImmutableArray<IMethodSymbol> _transitions;
    private readonly ImmutableArray<IMethodSymbol> _mutations;

    private LanguageExtTypes(WellKnownTypeProvider types) {
        Prelude = types.GetOrCreateTypeByMetadataName("LanguageExt.Prelude");
        Fin = types.GetOrCreateTypeByMetadataName("LanguageExt.Fin`1");
        Validation = types.GetOrCreateTypeByMetadataName("LanguageExt.Validation`2");
        Either = types.GetOrCreateTypeByMetadataName("LanguageExt.Either`2");
        Try = types.GetOrCreateTypeByMetadataName("LanguageExt.Try`1");
        Option = types.GetOrCreateTypeByMetadataName("LanguageExt.Option`1");
        Seq = types.GetOrCreateTypeByMetadataName("LanguageExt.Seq`1");
        IOModule = types.GetOrCreateTypeByMetadataName("LanguageExt.IO");
        IO = types.GetOrCreateTypeByMetadataName("LanguageExt.IO`1");
        Kind = types.GetOrCreateTypeByMetadataName("LanguageExt.Traits.K`2");
        Error = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.Error");
        ManyErrors = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.ManyErrors");
        ApplicativeExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.ApplicativeExtensions");
        OptionExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.OptionExtensions");
        UnsafeValueAccessExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions");
        Atoms = [
            .. new[] { "LanguageExt.Atom`1", "LanguageExt.Atom`2", "LanguageExt.AtomHashMap`2", "LanguageExt.AtomHashMap`3", "LanguageExt.AtomSeq`1", "LanguageExt.AtomQue`1", "LanguageExt.Ref`1",
                "LanguageExt.VersionHashMap`2", "LanguageExt.VersionHashMap`3", "LanguageExt.VersionHashMap`6" }.Select(types.GetOrCreateTypeByMetadataName).OfType<INamedTypeSymbol>(),
        ];
        _transitions = [.. Atoms.SelectMany(static atom => Members(atom, [.. s_transitions])), .. Members(Prelude, "swap", "commute")];
        _mutations = [.. _transitions, .. Atoms.SelectMany(static atom => Members(atom, [.. s_writes]))];
        INamedTypeSymbol? lower = types.GetOrCreateTypeByMetadataName("LanguageExt.Lower");
        _narrowings = [.. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
            .Where(method => method.Parameters.Skip(1).All(parameter => Same(parameter.Type, lower)))];
    }

    internal INamespaceSymbol? Root => Prelude?.ContainingNamespace;

    internal INamedTypeSymbol? Prelude { get; }

    internal INamedTypeSymbol? Fin { get; }

    internal INamedTypeSymbol? Validation { get; }

    internal INamedTypeSymbol? Either { get; }

    internal INamedTypeSymbol? Try { get; }

    internal INamedTypeSymbol? Option { get; }

    internal INamedTypeSymbol? Seq { get; }

    internal INamedTypeSymbol? IOModule { get; }

    internal INamedTypeSymbol? IO { get; }

    internal INamedTypeSymbol? Kind { get; }

    internal INamedTypeSymbol? Error { get; }

    internal INamedTypeSymbol? ManyErrors { get; }

    internal INamedTypeSymbol? ApplicativeExtensions { get; }

    internal INamedTypeSymbol? OptionExtensions { get; }

    internal INamedTypeSymbol? UnsafeValueAccessExtensions { get; }

    internal ImmutableArray<INamedTypeSymbol> Atoms { get; }

    internal static LanguageExtTypes For(Compilation compilation) => s_compilations.GetValue(compilation, static held => new(WellKnownTypeProvider.GetOrCreate(held)));

    internal ImmutableArray<IMethodSymbol> Methods(params string[] names) => Root is null ? [] : [.. Root.GetTypeMembers().SelectMany(type => Members(type, names))];

    internal IOperation? Transitioned(IInvocationOperation call) => Among(call.TargetMethod, _transitions) ? Receiver(call) : null;

    internal IOperation? Mutated(IInvocationOperation call) => Among(call.TargetMethod, _mutations) ? Receiver(call) : null;

    internal IOperation? Narrowed(IOperation operation) =>
        operation switch {
            IInvocationOperation call when Parameterless(call) && Among(call.TargetMethod, _narrowings) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Among(method, _narrowings) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Among(method, _narrowings) => binary.LeftOperand,
            _ => null,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ResultLiftAnalyzer() : RasmAnalyzer(Descriptors.ResultLift) {
    private readonly record struct Lift(IOperation Operation, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope);

    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation) is not { Fin: { } fin, Validation: { } validation, Either: { } either, Try: { } attempt }) return;
        ImmutableArray<ISymbol> factories = Declared(
            start.Compilation,
            "M:LanguageExt.Fin.Succ``1(``0)",
            "M:LanguageExt.Fin.Fail``1(LanguageExt.Common.Error)",
            "M:LanguageExt.Either.Right``2(``1)",
            "M:LanguageExt.Either.Left``2(``0)",
            "M:LanguageExt.Validation.Success``2(``1)",
            "M:LanguageExt.Validation.Fail``2(``0)",
            "M:LanguageExt.Try.Fail``1(LanguageExt.Common.Error)",
            "M:LanguageExt.Prelude.FinSucc``1(``0)",
            "M:LanguageExt.Prelude.FinFail``1(LanguageExt.Common.Error)",
            "M:LanguageExt.Prelude.Right``1(``0)",
            "M:LanguageExt.Prelude.Left``1(``0)",
            "M:LanguageExt.Prelude.Pure``1(``0)",
            "M:LanguageExt.Prelude.Fail``1(``0)",
            "M:LanguageExt.Prelude.Success``2(``1)",
            "M:LanguageExt.Prelude.Fail``2(``0)");
        ImmutableArray<INamedTypeSymbol> targets = [fin, either, validation, attempt];
        ImmutableArray<INamedTypeSymbol> cases = [.. targets.SelectMany(static target => target.GetTypeMembers().Where(nested => Derives(nested, target)))];
        Lift? Candidate(IOperation operation) {
            IParameterSymbol? parameter = operation switch {
                IInvocationOperation { Arguments: { Length: 1 } arguments } call when Among(call.TargetMethod, factories) => arguments[0].Parameter,
                IObjectCreationOperation { Arguments: { Length: 1 } arguments, Initializer: null, Constructor: { } made } when Among(made.ContainingType, cases) => arguments[0].Parameter,
                IConversionOperation { IsImplicit: false, Syntax: CastExpressionSyntax, OperatorMethod.Parameters: { Length: 1 } operands, Parent: IConditionalOperation or ISwitchExpressionArmOperation } => operands[0],
                _ => null,
            };
            return parameter is not null
                && (operation.Parent is IConversionOperation { IsImplicit: true } converted ? converted.Type : operation.Type) is INamedTypeSymbol target
                && Among(target, targets)
                && Unlifted(operation.Syntax) is { } value
                && operation.SemanticModel?.ClassifyConversion(value, target) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: { Parameters: { Length: 1 } sources } conversion }
                && SymbolEqualityComparer.Default.Equals(sources[0].Type, parameter.Type)
                && !Inferred(operation)
                && Scope(operation.Syntax) is { } scope
                ? new Lift(operation, target, conversion, value, scope)
                : null;
        }
        start.RegisterOperationBlockAction(block => (
                from scope in block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())
                    .Where(static operation => operation.Kind is OperationKind.Invocation or OperationKind.ObjectCreation or OperationKind.Conversion)
                    .Select(Candidate).OfType<Lift>()
                    .GroupBy(static candidate => candidate.Scope)
                let lifts = scope.OrderByDescending(static lift => lift.Operation.Syntax.SpanStart).ThenBy(static lift => lift.Operation.Syntax.Span.Length).ToImmutableArray()
                let calls = Calls(lifts[0].Operation.SemanticModel!.GetOperation(scope.Key, block.CancellationToken))
                from lift in Removable(scope.Key, calls, lifts, block.CancellationToken) ?? (lifts.Length is 1 ? [] : lifts.Aggregate(ImmutableArray<Lift>.Empty,
                    (held, next) => Removable(scope.Key, calls, held.Add(next), block.CancellationToken) ?? held))
                select Diagnostic.Create(Descriptors.ResultLift, lift.Operation.Syntax.GetLocation(), lift.Operation.Syntax, lift.Value, lift.Target.ToDisplayString(s_shown))
            ).ToList().ForEach(block.ReportDiagnostic));
    }

    // --- [LIFTS]

    private static ExpressionSyntax? Unlifted(SyntaxNode lift) =>
        lift switch {
            InvocationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments } => arguments[0].Expression,
            BaseObjectCreationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments, Initializer: null } => arguments[0].Expression,
            CastExpressionSyntax cast => cast.Expression,
            _ => null,
        };

    private static bool Inferred(IOperation lift) =>
        Consumer(lift) switch {
            IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation function } } when Sole(function.Body) == lift =>
                Consumer(function) is IDelegateCreationOperation creation ? Consumer(creation) : null,
            var consumer => consumer,
        } switch {
            IVariableInitializerOperation { Parent.Syntax: VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Type.IsVar: true } } } => true,
            IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { IsGenericMethod: true } method } call, Parameter: { } parameter }
                when call.Syntax is InvocationExpressionSyntax { Expression: not (GenericNameSyntax or MemberAccessExpressionSyntax { Name: GenericNameSyntax }) }
                && (method.ReducedFrom ?? method).OriginalDefinition is { } definition
                && definition.Parameters[parameter.Ordinal + (method.ReducedFrom is null ? 0 : 1)] is var held =>
                definition.TypeParameters.Any(type => Mentions(held.Type, type) && !definition.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && Mentions(other.Type, type))),
            _ => false,
        };

    private static SyntaxNode? Scope(SyntaxNode node) =>
        Chain(node, static held => held.Ancestors().FirstOrDefault(static above => above is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or MemberDeclarationSyntax or AttributeSyntax) as AnonymousFunctionExpressionSyntax)
            .Last().Ancestors().FirstOrDefault(static held => held is (StatementSyntax and not BlockSyntax)
                or ArrowExpressionClauseSyntax { Parent: not LocalFunctionStatementSyntax }
                or EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or ParameterSyntax or VariableDeclaratorSyntax { Parent.Parent: FieldDeclarationSyntax } }
                or MemberDeclarationSyntax or AttributeSyntax) is { } scope and (StatementSyntax or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax)
                ? scope
                : null;

    private static ImmutableArray<Lift>? Removable(SyntaxNode scope, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, ImmutableArray<Lift> removed, CancellationToken token) {
        token.ThrowIfCancellationRequested();
        SemanticModel model = removed[0].Operation.SemanticModel!;
        ImmutableDictionary<SyntaxNode, SyntaxAnnotation> marked = removed.ToImmutableDictionary(static lift => lift.Operation.Syntax, static _ => new SyntaxAnnotation());
        SyntaxAnnotation outer = new();
        SyntaxNode unlifted = scope.ReplaceNodes(marked.Keys, (site, rewritten) => SyntaxFactory.ParenthesizedExpression(Unlifted(rewritten)!.WithoutTrivia()).WithTriviaFrom(rewritten).WithAdditionalAnnotations(marked[site]))
            .WithAdditionalAnnotations(outer);
        SemanticModel? speculative = unlifted switch {
            StatementSyntax statement when model.TryGetSpeculativeSemanticModel(scope.SpanStart, statement, out SemanticModel? held) => held,
            ArrowExpressionClauseSyntax arrow when model.TryGetSpeculativeSemanticModel(scope.SpanStart, arrow, out SemanticModel? held) => held,
            EqualsValueClauseSyntax initializer when model.TryGetSpeculativeSemanticModel(scope.SpanStart, initializer, out SemanticModel? held) => held,
            _ => null,
        };
        return speculative?.SyntaxTree.GetRoot(token).GetAnnotatedNodes(outer).First() is { } rebound
            && removed.Select(lift => (Lift: lift, Site: (ExpressionSyntax)rebound.GetAnnotatedNodes(marked[lift.Operation.Syntax]).First()))
            .All(held => speculative.GetConversion(held.Site, token) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: var conversion }
                && SymbolEqualityComparer.Default.Equals(conversion, held.Lift.Conversion)
                && SymbolEqualityComparer.Default.Equals(speculative.GetTypeInfo(held.Site, token).ConvertedType, held.Lift.Target))
            && calls.Where(call => !marked.ContainsKey(call.Site)).Select(static call => call.Symbol).SequenceEqual(
                Calls(speculative.GetOperation(rebound, token)).Select(static call => call.Symbol), SymbolEqualityComparer.Default)
            ? removed
            : null;
    }

    private static ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> Calls(IOperation? scope) =>
        scope is null ? [] : [.. scope.DescendantsAndSelf().Select(static (SyntaxNode? Site, ISymbol? Symbol) (operation) => operation switch {
            IInvocationOperation { Syntax: InvocationExpressionSyntax site } call => (site, call.TargetMethod),
            IObjectCreationOperation { Syntax: BaseObjectCreationExpressionSyntax site } made => (site, made.Constructor),
            _ => (null, null),
        }).Where(static call => call.Site is not null).Select(static call => (call.Site!, call.Symbol))];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorTypeTestAnalyzer() : RasmAnalyzer(Descriptors.ErrorTypeNarrowing, Descriptors.ErrorTypeReflection) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation) is not { Error: { } error, ManyErrors: { } many }) return;
        ImmutableArray<ISymbol> leaves = Declared(
            start.Compilation,
            "P:LanguageExt.Common.Error.Head",
            "M:LanguageExt.Common.Error.AsIterable",
            "M:LanguageExt.Common.Error.FoldM``2(System.Func{LanguageExt.Common.Error,LanguageExt.Traits.K{``0,``1}})",
            "M:LanguageExt.Common.Error.ForAllM``2(System.Func{LanguageExt.Common.Error,LanguageExt.Traits.K{``0,``1}})",
            "P:LanguageExt.Common.ManyErrors.Errors");
        ISymbol? runtime = start.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(GetType)).FirstOrDefault();
        bool Typed(IOperation value) => Same(value.Type, error);
        bool Case(ITypeSymbol? type) => !Same(type, error) && !Derives(type, many) && Derives(type, error);
        bool Narrows(IOperation pattern, Func<ITypeSymbol?, bool> wanted) =>
            pattern.DescendantsAndSelf().OfType<IPatternOperation>().Any(nested => Same(nested.InputType, error) && wanted(nested.NarrowedType));
        ITypeSymbol? Narrowed(IOperation pattern) =>
            pattern.DescendantsAndSelf().OfType<IPatternOperation>().Where(nested => Same(nested.InputType, error)).Select(static nested => nested.NarrowedType).FirstOrDefault(Case);
        bool Visits(ISymbol member) => Overridden(member).Any(held => Among(held, leaves));
        bool Iterated(IOperation? source) =>
            source is not null && Stripped(source) switch {
                IInvocationOperation call => Visits(call.TargetMethod) || Iterated(Receiver(call)),
                IPropertyReferenceOperation reference => Visits(reference.Property),
                _ => false,
            };
        bool Leaf(IOperation tested) =>
            Stripped(tested) switch {
                IPropertyReferenceOperation reference => Visits(reference.Property),
                IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } callback } reference =>
                    Ancestor<IAnonymousFunctionOperation>(reference, held => Same(held.Symbol, callback)) is { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } } }
                    && (Visits(call.TargetMethod) || Iterated(Receiver(call))),
                ILocalReferenceOperation reference => Ancestor<IForEachLoopOperation>(reference, loop => loop.Locals.Any(local => Same(local, reference.Local))) is { } loop && Iterated(loop.Collection),
                _ => false,
            };
        IEnumerable<(IOperation Site, IOperation Tested, ITypeSymbol? Type)> Tests(IOperation operation) =>
            operation switch {
                IIsTypeOperation test when Typed(test.ValueOperand) && Case(test.TypeOperand) => [(test, test.ValueOperand, test.TypeOperand)],
                IIsPatternOperation test when Typed(test.Value) && Narrowed(test.Pattern) is { } type && !Narrows(test.Pattern, held => Derives(held, many)) => [(test, test.Value, type)],
                IConversionOperation { IsImplicit: false } cast when Typed(cast.Operand) && Case(cast.Type) => [(cast, cast.Operand, cast.Type)],
                IInvocationOperation { Instance: { } instance } call when Typed(instance) && Same(call.TargetMethod, runtime) => [(call, instance, null)],
                _ when Dispatch(operation) is ( { } subject, var arms) && Typed(subject) =>
                    arms.Select(static arm => arm.Test).OfType<IPatternOperation>().TakeWhile(pattern => !Narrows(pattern, held => Derives(held, many)))
                        .Select(pattern => (Site: (IOperation)pattern, Tested: subject, Type: Narrowed(pattern))).Where(static test => test.Type is not null),
                _ => [],
            };
        Report<IOperation>(
            start,
            [OperationKind.IsType, OperationKind.IsPattern, OperationKind.Conversion, OperationKind.Invocation, OperationKind.SwitchExpression, OperationKind.Switch],
            (operation, _) => Tests(operation).Where(test => !Leaf(test.Tested)).Select(static test => test.Type is { } type
                ? Diagnostic.Create(Descriptors.ErrorTypeNarrowing, test.Site.Syntax.GetLocation(), test.Tested.Syntax, type.ToDisplayString(s_shown))
                : Diagnostic.Create(Descriptors.ErrorTypeReflection, test.Site.Syntax.GetLocation(), test.Tested.Syntax)));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValidationRoundTripAnalyzer() : RasmAnalyzer(Descriptors.ValidationRoundTrip) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation) is not { Fin: { } fin, Validation: { } validation, Kind: { } kind } package) return;
        ImmutableArray<IMethodSymbol> applies = Members(package.ApplicativeExtensions, "Apply");
        ImmutableArray<IMethodSymbol> traversals = package.Methods("Traverse", "TraverseM");
        IOperation? Source(IOperation operation, INamedTypeSymbol from, INamedTypeSymbol to) =>
            operation is IInvocationOperation call && Same(call.TargetMethod.ContainingAssembly, fin.ContainingAssembly) && Parameterless(call)
            && Receiver(call) is { } held && Same(held.Type, from) && Same(call.Type, to) ? Stripped(held) : null;
        ImmutableArray<IOperation>? Hops(IOperation operand, ImmutableArray<IOperation>? walked, CancellationToken token) {
            token.ThrowIfCancellationRequested();
            IOperation held = Stripped(operand);
            return walked is not { } hops ? null
                : Source(held, fin, validation) is not null ? hops.Add(held)
                : Source(held, kind, validation) is not IInvocationOperation lifted ? null
                : Among(lifted.TargetMethod, applies) && Receiver(lifted) is { } tupled && Stripped(tupled) is ITupleOperation tuple
                    ? tuple.Elements.Aggregate(walked, (prior, element) => Hops(element, prior, token))
                : Among(lifted.TargetMethod, traversals)
                    && lifted.Arguments.FirstOrDefault(static argument => argument.Parameter!.Type.TypeKind is TypeKind.Delegate)?.Value is { } mapped
                    && Lambda(mapped) is { } function && Sole(function.Body) is { } returned
                    ? Hops(returned, hops, token)
                : null;
        }
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (exit, analysis) =>
            Source(exit, validation, fin) is { } inner && Hops(inner, ImmutableArray<IOperation>.Empty, analysis.CancellationToken) is { IsEmpty: false } hops
            && (Source(inner, kind, validation) ?? inner) is IInvocationOperation named
                ? [Diagnostic.Create(
                    Descriptors.ValidationRoundTrip,
                    Named(exit),
                    [.. hops.Select(static hop => hop.Syntax.GetLocation()), exit.Syntax.GetLocation()],
                    named.TargetMethod.Name,
                    ((IInvocationOperation)hops[0]).TargetMethod.Name,
                    exit.TargetMethod.Name)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SeqSpreadAnalyzer() : RasmAnalyzer(Descriptors.SeqSpread) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation).Seq is not { } seq) return;
        static bool Stepped(IOperation operation, ISymbol held) =>
            Ancestor<IOperation>(operation, static step => step is IAnonymousFunctionOperation { Symbol.Parameters.Length: > 1 } or ILoopOperation) switch {
                IAnonymousFunctionOperation { Symbol: { Parameters: var parameters } folder } => Same(parameters[0], held) && SymbolEqualityComparer.Default.Equals(parameters[0].Type, folder.ReturnType),
                ILoopOperation => held is ILocalSymbol,
                _ => false,
            };
        Report<ICollectionExpressionOperation>(start, [OperationKind.CollectionExpression], (collection, _) =>
            Same(collection.Type, seq) && collection.Elements is { Length: 2 } elements && elements[0] is ISpreadOperation { Operand: var spread } && elements[1] is not ISpreadOperation
            && SymbolEqualityComparer.Default.Equals(spread.Type, collection.Type) && Variable(Stripped(spread)) is { } held && Stepped(collection, held)
            && (held is IParameterSymbol || (Consumer(collection) is ISimpleAssignmentOperation { Target: ILocalReferenceOperation target } && Same(target.Local, held)))
                ? [Diagnostic.Create(Descriptors.SeqSpread, collection.Syntax.GetLocation(), collection.Syntax, held.Name, elements[1].Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RedundantNarrowingAnalyzer() : RasmAnalyzer(Descriptors.RedundantNarrowing) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation) is not { Kind: { } kind } package) return;
        Report<IOperation>(start, [OperationKind.Invocation, OperationKind.Unary, OperationKind.Binary], (operation, _) =>
            package.Narrowed(operation) is IConversionOperation { IsImplicit: true, Type: var trait, Operand: { Type: { } held } narrowed }
            && Same(trait, kind) && SymbolEqualityComparer.Default.Equals(held, operation.Type)
                ? [Diagnostic.Create(Descriptors.RedundantNarrowing, Named(operation), operation.Syntax, held.ToDisplayString(s_shown), narrowed.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionHandlerAnalyzer() : RasmAnalyzer(Descriptors.OptionHandlerPassed, Descriptors.OptionHandlerNullable) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation) is not { Fin: { } fin, Option: { } option, Either: { } either, Validation: { } validation, Try: { } attempt } package) return;
        ISymbol? identity = Declared(start.Compilation, "M:LanguageExt.Prelude.identity``1(``0)").FirstOrDefault();
        ISymbol? matched = Declared(start.Compilation, "P:LanguageExt.Option`1.Case").FirstOrDefault();
        ISymbol? some = Declared(start.Compilation, "P:LanguageExt.Option`1.IsSome").FirstOrDefault();
        ISymbol? none = Declared(start.Compilation, "P:LanguageExt.Option`1.IsNone").FirstOrDefault();
        IMethodSymbol? toNullable = Members(package.OptionExtensions, "ToNullable").SingleOrDefault();
        IMethodSymbol? unsafeValue = Members(package.UnsafeValueAccessExtensions, "ValueUnsafe").FirstOrDefault(method => Same(method.Parameters[0].Type, option));
        ImmutableArray<IMethodSymbol> maps = Members(option, "Map");
        ImmutableArray<INamedTypeSymbol> results = [fin, option, either, validation, attempt];
        ImmutableArray<IMethodSymbol> matches = [.. results.SelectMany(static result => Members(result, "Match"))];
        ImmutableArray<IMethodSymbol> fallbacks = Members(option, "IfNone");
        ITypeSymbol? Identity(IOperation value) =>
            Stripped(value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: { Length: 1 } parameters } function }
                    when Sole(function.Body) is IParameterReferenceOperation reference && Same(reference.Parameter, parameters[0]) => parameters[0].Type,
                IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: { Parameters: { Length: 1 } parameters } method } } when Same(method, identity) => parameters[0].Type,
                _ => null,
            };
        static bool Empty(IOperation value) =>
            Stripped(value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters.IsEmpty: true } function } => Sole(function.Body) is { } returned && Empty(returned),
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => true,
                _ => false,
            };
        bool Nulled(ITypeSymbol element, ITypeSymbol? produced) =>
            element.IsReferenceType ? SymbolEqualityComparer.Default.Equals(produced, element)
            : produced is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable && SymbolEqualityComparer.Default.Equals(nullable.TypeArguments[0], element);
        object[] Read(IOperation holder, ITypeSymbol element) => [holder.Syntax, $"{holder.Syntax}.{(element.IsReferenceType ? unsafeValue : toNullable)!.Name}()"];
        bool Held(IOperation? first, IOperation? second, CancellationToken token) =>
            (first, second) switch {
                (IMemberReferenceOperation one, IMemberReferenceOperation other) when Same(one.Member, other.Member) && one switch {
                    IFieldReferenceOperation field => !field.Field.IsVolatile,
                    IPropertyReferenceOperation property => property.Property.GetMethod is { } getter
                        && (getter.IsImplicitlyDeclared || (getter.DeclaringSyntaxReferences is { IsEmpty: false } declarations
                            && declarations.All(declared => declared.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null })))
                        && property.Property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property.Property)),
                    _ => false,
                } => Held(one.Instance, other.Instance, token),
                (ILocalReferenceOperation one, ILocalReferenceOperation other) => Same(one.Local, other.Local),
                (IParameterReferenceOperation one, IParameterReferenceOperation other) => Same(one.Parameter, other.Parameter),
                (IInstanceReferenceOperation, IInstanceReferenceOperation) or (null, null) => true,
                _ => false,
            };
        bool Unwraps(IOperation value, IOperation tested, CancellationToken token) => Stripped(value) is IConversionOperation { IsImplicit: false, Operand: var source } && Held(source, tested, token);
        static bool Compatible(ITypeSymbol? left, ITypeSymbol? right) =>
            left is not null && right is not null
            && SymbolEqualityComparer.Default.Equals(left, right)
            && (left.NullableAnnotation is NullableAnnotation.Annotated) == (right.NullableAnnotation is NullableAnnotation.Annotated)
            && (left, right) switch {
                (INamedTypeSymbol first, INamedTypeSymbol second) => first.TypeArguments.Zip(second.TypeArguments, Compatible).All(static same => same),
                (IArrayTypeSymbol first, IArrayTypeSymbol second) => Compatible(first.ElementType, second.ElementType),
                _ => true,
            };
        (DiagnosticDescriptor Rule, object[] Arguments)? Handled(IInvocationOperation call) =>
            Receiver(call) is { } receiver && call.TargetMethod.ContainingType is { } owner && Among(owner, results) && Read(receiver, owner.TypeArguments[0]) is var unwrapped
            && call.Arguments.Where(argument => argument.Value != receiver).ToImmutableArray() is var handled && handled.FirstOrDefault(argument => Identity(argument.Value) is not null) is var kept
                ? (Same(owner, option), owner.TypeArguments[0], handled, kept, handled.FirstOrDefault(argument => argument != kept)) switch {
                    (true, var element, { Length: 1 }, _, _) when Among(call.TargetMethod, fallbacks) && Empty(handled[0].Value) && Nulled(element, call.Type) => (Descriptors.OptionHandlerNullable, unwrapped),
                    (true, var element, { Length: 2 }, not null, { } other) when Among(call.TargetMethod, matches) && Empty(other.Value) && Nulled(element, call.Type) => (Descriptors.OptionHandlerNullable, unwrapped),
                    (true, _, { Length: 2 }, null, _) when Among(call.TargetMethod, matches)
                        && handled.FirstOrDefault(static argument => !Empty(argument.Value) && argument.Parameter?.Type is INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }) is { } mapped
                        && handled.Any(static argument => Empty(argument.Value))
                        && call.Type is { IsReferenceType: true } or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } =>
                        (Descriptors.OptionHandlerNullable, [receiver.Syntax, $"{receiver.Syntax}.{maps[0].Name}<{call.Type.ToDisplayString(s_shown)}>({mapped.Value.Syntax}).{unsafeValue!.Name}()"]),
                    (_, _, { Length: 2 }, { Value: var value, Parameter: var parameter }, { } other) when Among(call.TargetMethod, matches) && SymbolEqualityComparer.Default.Equals(Identity(value), call.Type)
                        && owner.GetMembers().OfType<IMethodSymbol>().Where(member => member is { IsStatic: false, Parameters.Length: 1 } && !Same(member, call.TargetMethod)
                            && Compatible(member.Parameters[0].Type, other.Parameter!.Type)
                            && Compatible(member.ReturnType, call.Type)).ToImmutableArray() is { Length: 1 } fits =>
                        (Descriptors.OptionHandlerPassed, [call.TargetMethod.Name, parameter!.Name, $"{receiver.Syntax}.{fits[0].Name}({other.Value.Syntax})"]),
                    _ => null,
                }
                : null;
        Report<IOperation>(start, [OperationKind.Invocation, OperationKind.Conversion, OperationKind.Conditional], (operation, analysis) =>
            operation switch {
                IInvocationOperation call when Handled(call) is { } handled => [Diagnostic.Create(handled.Rule, call.Syntax.GetLocation(), handled.Arguments)],
                IInvocationOperation { TargetMethod.TypeArguments: { Length: 1 } elements } call when Same(call.TargetMethod, unsafeValue) && elements[0].IsValueType
                    && elements[0].OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T && Receiver(call) is { } holder =>
                    [Diagnostic.Create(Descriptors.OptionHandlerNullable, call.Syntax.GetLocation(), Read(holder, elements[0]))],
                IConversionOperation { IsImplicit: false, Type: { } target } cast when Stripped(cast.Operand) is IPropertyReferenceOperation { Instance: { } holder, Property.ContainingType: var owner } read
                    && Same(read.Property, matched) && Nulled(owner.TypeArguments[0], target) =>
                    [Diagnostic.Create(Descriptors.OptionHandlerNullable, cast.Syntax.GetLocation(), Read(holder, owner.TypeArguments[0]))],
                IConditionalOperation { Condition: IPropertyReferenceOperation { Instance: { } tested, Property.ContainingType: var owner } test, WhenTrue: var present, WhenFalse: { } absent } conditional
                    when ((Same(test.Property, some) && Unwraps(present, tested, analysis.CancellationToken) && Empty(absent))
                            || (Same(test.Property, none) && Unwraps(absent, tested, analysis.CancellationToken) && Empty(present)))
                        && Nulled(owner.TypeArguments[0], conditional.Type) =>
                    [Diagnostic.Create(Descriptors.OptionHandlerNullable, conditional.Syntax.GetLocation(), Read(tested, owner.TypeArguments[0]))],
                _ => [],
            });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class LiftedContinuationAnalyzer() : RasmAnalyzer(Descriptors.LiftedContinuation) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation) is not { IOModule: { } io, IO: { } effect } package) return;
        (ImmutableArray<IMethodSymbol> lifts, ImmutableArray<IMethodSymbol> binds, ImmutableArray<IMethodSymbol> maps) = (Members(io, "lift"), Members(effect, "Bind"), Members(effect, "Map"));
        ImmutableArray<IMethodSymbol> pures = [.. Members(io, "pure"), .. Members(package.Prelude, "Pure")];
        ImmutableArray<IMethodSymbol> continuations = [.. binds, .. Members(effect, "SelectMany")];
        ImmutableArray<ITypeSymbol> values = [.. lifts.Where(static lift => lift.Parameters is { Length: 1 } parameters && parameters[0].Type.TypeKind is not TypeKind.Delegate).Select(static lift => lift.Parameters[0].Type.OriginalDefinition)];
        if (lifts.IsEmpty || maps.IsEmpty) return;
        bool Valued(ITypeSymbol? type) => type is not null && values.Contains(type.OriginalDefinition, SymbolEqualityComparer.Default);
        bool Held(IOperation? receiver, CancellationToken token) =>
            (receiver is null ? null : Stripped(receiver)) switch {
                { } source when package.Narrowed(source) is { } inner => Stripped(inner),
                var source => source,
            } switch {
                ILocalReferenceOperation { Local.DeclaringSyntaxReferences: { Length: 1 } declared } local
                    when declared[0].GetSyntax(token) is VariableDeclaratorSyntax { Initializer.Value: var initial } => local.SemanticModel?.GetOperation(initial, token),
                var source => source,
            } is IInvocationOperation { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: GenericNameSyntax } } } lifted
            && Among(lifted.TargetMethod, lifts) && Valued(lifted.TargetMethod.TypeArguments[0]);
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (step, analysis) => {
            IAnonymousFunctionOperation? thunk = step.Arguments is { Length: 1 }
                && Lambda(step.Arguments[0].Value) is { Symbol.Parameters.IsEmpty: true, Syntax: LambdaExpressionSyntax { ExpressionBody: not null } and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null } } function
                    ? function
                    : null;
            (IOperation? body, ExpressionSyntax? syntax) = thunk is { Syntax: LambdaExpressionSyntax { ExpressionBody: { } thunked } } && Among(step.TargetMethod, lifts) ? (Sole(thunk.Body), thunked)
                : thunk is null && Among(step.TargetMethod, pures) && step.Arguments is { Length: 1 } && step.Arguments[0].Value is { Syntax: ExpressionSyntax given } value ? (Stripped(value), given)
                : (null, null);
            if (body is null || syntax is null
                || Consumer(step) is not IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation outer } } || Sole(outer.Body) != step
                || Consumer(outer) is not IDelegateCreationOperation creation || Consumer(creation) is not IArgumentOperation { Parent: IInvocationOperation bind } || !Among(bind.TargetMethod, continuations))
                return [];
            ITypeSymbol accepted = step.TargetMethod.OriginalDefinition.Parameters[0].Type;
            ITypeSymbol? produced = accepted is INamedTypeSymbol { DelegateInvokeMethod: { } invoke } ? invoke.ReturnType : accepted;
            IParameterSymbol? parameter = outer.Symbol.Parameters.FirstOrDefault();
            string shown = syntax.ToString();
            bool projected = !body.DescendantsAndSelf().Any(static operation => operation is IInvocationOperation or IDynamicInvocationOperation or IAssignmentOperation or IIncrementOrDecrementOperation
                or IEventAssignmentOperation or IRaiseEventOperation or IDynamicObjectCreationOperation or ITypeParameterObjectCreationOperation or IObjectCreationOperation { Type.IsRecord: false });
            (LambdaExpressionSyntax Continuation, ExpressionSyntax Lifted, ExpressionSyntax Receiver, ITypeSymbol Bound, bool Inferred)? mapped = produced is ITypeParameterSymbol && projected
                && outer.Syntax is LambdaExpressionSyntax { AsyncKeyword.RawKind: 0, ExpressionBody: { } lifted } continuation and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
                && Among(bind.TargetMethod, binds) && bind.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } && bind.TargetMethod.TypeArguments is { Length: 1 } bound
                    ? (continuation, lifted, access.Expression, bound[0], SymbolEqualityComparer.Default.Equals(body.Type, bound[0]))
                    : null;
            (string Text, ImmutableDictionary<string, string?> Properties, Location Location)? written = (produced, step.Syntax.Parent, mapped, body) switch {
                (ITypeParameterSymbol, FromClauseSyntax { Type: null, Parent: QueryBodySyntax } clause, _, _)
                    when projected && !Among(bind.TargetMethod, binds) && SymbolEqualityComparer.Default.Equals(body.Type, step.TargetMethod.TypeArguments[0]) =>
                    ($"let {clause.Identifier.Text} = {shown}", ImmutableDictionary<string, string?>.Empty.Add(nameof(LetClauseSyntax), value: null), step.Syntax.GetLocation()),
                (_, _, { Inferred: true } map, IParameterReferenceOperation reference) when Same(reference.Parameter, parameter) =>
                    (map.Receiver.ToString(), ImmutableDictionary<string, string?>.Empty.Add(nameof(IParameterReferenceOperation), value: null), Named(bind)),
                (_, _, { Inferred: true } map, _) =>
                    ($"{maps[0].Name}({map.Continuation.ToString().Substring(0, map.Lifted.SpanStart - map.Continuation.SpanStart)}{shown})",
                        ImmutableDictionary<string, string?>.Empty.Add(nameof(IMethodSymbol), maps[0].Name), Named(bind)),
                (_, _, { } map, _) => map.Bound.ToMinimalDisplayString(step.SemanticModel!, step.Syntax.SpanStart) switch {
                    var type => ($"{maps[0].Name}<{type}>({map.Continuation.ToString().Substring(0, map.Lifted.SpanStart - map.Continuation.SpanStart)}{shown})",
                        ImmutableDictionary<string, string?>.Empty.Add(nameof(IMethodSymbol), maps[0].Name).Add(nameof(ITypeSymbol), type), Named(bind)),
                },
                (INamedTypeSymbol, _, _, _) when Valued(produced) && !Held(Receiver(bind), analysis.CancellationToken) =>
                    (FormattableString.Invariant($"{((InvocationExpressionSyntax)step.Syntax).Expression}({shown})"), ImmutableDictionary<string, string?>.Empty, step.Syntax.GetLocation()),
                _ => null,
            };
            return written is { } found ? [Diagnostic.Create(Descriptors.LiftedContinuation, found.Location, found.Properties, bind.TargetMethod.Name, step.Syntax, found.Text)] : [];
        });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MapFlattenAnalyzer() : RasmAnalyzer(Descriptors.MapFlatten) {
    protected override void Start(CompilationStartAnalysisContext start) {
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        (ImmutableArray<IMethodSymbol> maps, ImmutableArray<IMethodSymbol> flattens) = (package.Methods("Map"), package.Methods("Flatten"));
        if (maps.IsEmpty || flattens.IsEmpty) return;
        Report<IInvocationOperation>(start, [OperationKind.Invocation], Descriptors.MapFlatten, (flatten, _) =>
            Parameterless(flatten) && Among(flatten.TargetMethod, flattens) && Receiver(flatten) is { } receiver && Stripped(receiver) is IInvocationOperation map && Among(map.TargetMethod, maps)
            && map.Arguments.Where(argument => argument.Value != Receiver(map)).ToImmutableArray() is { Length: 1 } stepped
            && stepped[0].Parameter?.Type is INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchPredicateAnalyzer() : RasmAnalyzer(Descriptors.CatchPredicate) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation) is not { IOModule: { } module, IO: { } io } package) return;
        ControlFlow flow = ControlFlow.For(start.Compilation);
        ImmutableArray<IParameterSymbol> predicates = [.. Members(io, "Catch").SelectMany(static method => method.Parameters)
            .Where(static parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean })];
        ImmutableArray<IMethodSymbol> suspended = [
            .. Members(module, "pure"),
            .. Members(module, "lift", "liftAsync", "liftVAsync").Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
            .. Members(io, "Uninterruptible", "Timeout", "ApplyBack"),
        ];
        ImmutableArray<IMethodSymbol> recoveries = Members(io, "Catch", "IfFail", "Match", "Combine");
        bool Evaluated(IOperation source, CancellationToken token) =>
            ControlFlow.Trace<ControlFlow.Value, IOperation>([ControlFlow.At(source)], current => current.Operation switch {
                IConversionOperation { OperatorMethod.ContainingType: { } owner } when Same(owner, io) => ([], []),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation handler } creation
                    when Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation recovery } && Among(recovery.TargetMethod, recoveries) && Sole(handler.Body) is { } returned =>
                    ([ControlFlow.At(returned)], []),
                IInvocationOperation call when Among(call.TargetMethod, suspended) => ([], []),
                IInvocationOperation call when Among(call.TargetMethod, recoveries) => (call.Arguments
                    .Where(argument => argument.Parameter?.OriginalDefinition.Type is INamedTypeSymbol parameter &&
                        (Same(parameter, io) || (parameter.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned &&
                            (Same(returned, io) || Same(returned, package.Kind)))))
                    .Select(argument => current.With(argument.Value)), []),
                IInvocationOperation { Instance: { } receiver } call when Same(call.TargetMethod.ContainingType, io) => ([current.With(receiver)], []),
                _ when package.Narrowed(current.Operation) is { } narrowed => ([current.With(narrowed)], []),
                _ when flow.Sources(current, token) is var sources && sources.All(static source => source.HasValue) => (sources.Select(static source => source.Value), []),
                _ => ([], [current.Operation]),
            }, depthFirst: true, token).Any();
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, analysis) =>
            call is { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax }, Instance: { } source }
            && call.Arguments.FirstOrDefault(argument => Among(argument.Parameter, predicates)) is { } predicate
            && !(Lambda(predicate.Value) is { } function && Sole(function.Body)?.ConstantValue is { HasValue: true, Value: true })
            && Evaluated(source, analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.CatchPredicate, call.Syntax.GetLocation())]
                : []);
    }
}


[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AtomUnderLockAnalyzer() : RasmAnalyzer(Descriptors.AtomUnderLock) {
    protected override void Start(CompilationStartAnalysisContext start) {
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        if (package.Atoms.IsEmpty) return;
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        INamedTypeSymbol? gate = types.GetOrCreateTypeByMetadataName("System.Threading.Lock");
        ImmutableArray<IMethodSymbol> scopes = Members(gate, "EnterScope");
        ImmutableArray<IMethodSymbol> releases = [
            .. Members(types.GetOrCreateTypeByMetadataName("System.Threading.Monitor"), "Exit"),
            .. Members(gate, "Exit"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Threading.SemaphoreSlim"), "Release"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Threading.Semaphore"), "Release"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Threading.Mutex"), "ReleaseMutex"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Threading.ReaderWriterLockSlim"), "ExitWriteLock", "ExitReadLock", "ExitUpgradeableReadLock"),
        ];
        bool Scoped(IOperation operation) => operation.DescendantsAndSelf().OfType<IInvocationOperation>().Any(call => Among(call.TargetMethod, scopes));
        bool Locked(IOperation region, IOperation call) =>
            region switch {
                ILockOperation => true,
                IUsingOperation { Resources: var resource } => Scoped(resource),
                ITryOperation { Finally: { } final } => final.Descendants().OfType<IInvocationOperation>().Any(release => Among(release.TargetMethod, releases)),
                IBlockOperation block => block.Operations.OfType<IUsingDeclarationOperation>().Any(declared => declared.Syntax.SpanStart < call.Syntax.SpanStart && Scoped(declared)),
                _ => false,
            };
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            package.Mutated(call) is not null
            && Chain(call.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).FirstOrDefault(region => Locked(region, call)) is { } region
                ? [Diagnostic.Create(Descriptors.AtomUnderLock, call.Syntax.GetLocation(), new[] { region.Syntax.GetLocation() }, call.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EffectInSwapAnalyzer() : RasmAnalyzer(Descriptors.EffectInSwap) {
    protected override void Start(CompilationStartAnalysisContext start) {
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        if (package.Atoms.IsEmpty) return;
        INamedTypeSymbol? unit = start.Compilation.GetTypeByMetadataName("LanguageExt.Unit");
        static bool Owned(IOperation? target, ISymbol owner) =>
            target is not null && Variable(Stripped(target)) is ILocalSymbol or IParameterSymbol && Containers(Variable(Stripped(target))).Skip(1).Any(held => Same(held, owner));
        bool Effect(IOperation step, ISymbol owner) =>
            step switch {
                IExpressionStatementOperation { Operation: IInvocationOperation call } => !Owned(call.Instance ?? (call.TargetMethod.IsExtensionMethod ? Receiver(call) : null), owner),
                IExpressionStatementOperation { Operation: IAssignmentOperation assignment } => !Owned(assignment.Target, owner),
                IExpressionStatementOperation { Operation: IIncrementOrDecrementOperation changed } => !Owned(changed.Target, owner),
                IAssignmentOperation { Parent: not (IExpressionStatementOperation or IObjectOrCollectionInitializerOperation) } assignment => !Owned(assignment.Target, owner),
                IVariableDeclaratorOperation { Initializer.Value: var value, Symbol: var declared } => Stripped(value) is IInvocationOperation or IAwaitOperation && (declared.IsDiscard || Same(declared.Type, unit)),
                _ => false,
            };
        IEnumerable<(IOperation Body, ISymbol Owner)> Declarations(IMethodSymbol method, SemanticModel model) =>
            method.DeclaringSyntaxReferences.Where(reference => reference.SyntaxTree == model.SyntaxTree).Select(reference => model.GetOperation(reference.GetSyntax())).OfType<IOperation>()
                .Select(body => (body, (ISymbol)method));
        IEnumerable<(IOperation Body, ISymbol Owner)> Transitions(IOperation value, SemanticModel model) =>
            Stripped(value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } =>
                    [(function.Body, function.Symbol), .. function.Body.Descendants().OfType<IInvocationOperation>().SelectMany(called => Declarations(called.TargetMethod, model))],
                IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method } } => Declarations(method, model),
                _ => [],
            };
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            package.Transitioned(call) is not null && call.SemanticModel is { } model
            && call.Arguments.SelectMany(argument => Transitions(argument.Value, model)).Any(transition => transition.Body.Descendants().Any(step => Effect(step, transition.Owner)))
                ? [Diagnostic.Create(Descriptors.EffectInSwap, call.Syntax.GetLocation(), call.Syntax is InvocationExpressionSyntax { Expression: var callee } ? callee : call.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageMatchAnalyzer() : RasmAnalyzer(Descriptors.ErrorMessageMatch) {
    protected override void Start(CompilationStartAnalysisContext start) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        ImmutableArray<INamedTypeSymbol> failures = [.. new[] { types.GetOrCreateTypeByMetadataName("System.Exception"), LanguageExtTypes.For(start.Compilation).Error }.OfType<INamedTypeSymbol>()];
        INamedTypeSymbol text = start.Compilation.GetSpecialType(SpecialType.System_String);
        ImmutableArray<IMethodSymbol> transforms = Members(text, "Trim", "TrimStart", "TrimEnd", "ToLower", "ToLowerInvariant", "ToUpper", "ToUpperInvariant", "Normalize", "Substring");
        ImmutableArray<IMethodSymbol> searches = [
            .. Members(text, "Contains", "StartsWith", "EndsWith", "Equals", "IndexOf", "LastIndexOf", "IndexOfAny", "CompareTo", "Compare", "CompareOrdinal"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.Text.RegularExpressions.Regex"), "IsMatch", "Match", "Matches"),
            .. Members(types.GetOrCreateTypeByMetadataName("System.MemoryExtensions"), "Contains", "StartsWith", "EndsWith", "Equals", "SequenceEqual", "IndexOf"),
        ];
        bool Failure(ITypeSymbol? type) => failures.Any(root => Derives(type, root));
        IOperation? Message(IOperation value) =>
            Stripped(value) switch {
                IPropertyReferenceOperation { Property.Name: nameof(Exception.Message), Instance: { } failure } when Failure(failure.Type) => failure,
                IInvocationOperation { TargetMethod.Name: nameof(ToString), Arguments.IsEmpty: true, Instance: { } failure } when Failure(failure.Type) => failure,
                IInvocationOperation { Instance: { } held } call when Among(call.TargetMethod, transforms) => Message(held),
                IConditionalAccessOperation { WhenNotNull: var read } => Message(read),
                IInterpolatedStringOperation interpolated => interpolated.Parts.OfType<IInterpolationOperation>().Select(part => Message(part.Expression)).FirstOrDefault(static found => found is not null),
                ILocalReferenceOperation { Local: var local, SemanticModel: { } model } => local.DeclaringSyntaxReferences.Select(declared => model.GetOperation(declared.GetSyntax())).OfType<IVariableDeclaratorOperation>()
                    .Select(static declarator => declarator.Initializer?.Value).OfType<IOperation>().Select(Message).FirstOrDefault(static found => found is not null),
                _ => null,
            };
        static bool Textual(IOperation pattern) => pattern.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static constant => Stripped(constant.Value).ConstantValue is { HasValue: true, Value: string });
        Report<IOperation>(start, [OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.SwitchExpression], (operation, _) =>
            (operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } binary
                    when Stripped(binary.LeftOperand).ConstantValue is not { HasValue: true, Value: null } && Stripped(binary.RightOperand).ConstantValue is not { HasValue: true, Value: null } =>
                    Message(binary.LeftOperand) ?? Message(binary.RightOperand),
                IInvocationOperation call when Among(call.TargetMethod, searches) =>
                    (call.Instance is { } instance ? [instance] : Enumerable.Empty<IOperation>()).Concat(call.Arguments.Select(static argument => argument.Value)).Select(Message).FirstOrDefault(static found => found is not null),
                IIsPatternOperation { Pattern: var pattern, Value: var tested } when Textual(pattern) => Message(tested),
                ISwitchExpressionOperation { Value: var tested } switched when switched.Arms.Any(arm => Textual(arm.Pattern)) => Message(tested),
                _ => null,
            }) is { } failure
                ? [Diagnostic.Create(Descriptors.ErrorMessageMatch, operation.Syntax.GetLocation(), failure.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageTemplateAnalyzer() : RasmAnalyzer(Descriptors.ErrorMessageTemplate) {
    private static readonly Regex s_placeholder = new(@"\{[_\p{L}\p{Nl}][\p{L}\p{Nl}\p{Mn}\p{Mc}\p{Nd}\p{Pc}\p{Cf}]*\}", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation).Error is not { } error) return;
        Report<IArgumentOperation>(start, [OperationKind.Argument], (argument, _) =>
            argument is { Value: ILiteralOperation { ConstantValue: { HasValue: true, Value: string message } } literal, Parameter.Type.SpecialType: SpecialType.System_String, Parent: { } owner }
            && Target(owner) is IMethodSymbol { ContainingType: var type } && Derives(type, error) && s_placeholder.IsMatch(message)
                ? [Diagnostic.Create(Descriptors.ErrorMessageTemplate, literal.Syntax.GetLocation(), literal.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FinInEffectAnalyzer() : RasmAnalyzer(Descriptors.FinInEffect) {
    protected override void Start(CompilationStartAnalysisContext start) {
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        if (package is not { IO: { } io, Kind: { } kind, Fin: { } fin, Validation: { } validation, Try: { } attempt, Either: { } either, Error: { } error }) return;
        ImmutableArray<INamedTypeSymbol> effects = [io, .. Declared(start.Compilation, "T:LanguageExt.Eff`1", "T:LanguageExt.Eff`2").OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> results = [fin, validation, attempt];
        bool Result(ITypeSymbol type) => type is INamedTypeSymbol named && (Among(named, results) || (Same(named, either) && Same(named.TypeArguments[0], error)));
        bool Doubled(ITypeSymbol? type) =>
            type is INamedTypeSymbol { TypeArguments: { IsEmpty: false } arguments } named
            && (Among(named, effects) || (Same(named, kind) && arguments[0] is INamedTypeSymbol carrier && Among(carrier, effects)))
            && Result(arguments[^1]);
        start.RegisterSymbolAction(analysis =>
            (analysis.Symbol switch {
                IMethodSymbol { MethodKind: MethodKind.Ordinary, IsOverride: false } method => [(method.ReturnType, method.Locations.FirstOrDefault())],
                IPropertySymbol { IsOverride: false } property => [(property.Type, property.Locations.FirstOrDefault())],
                IFieldSymbol { IsImplicitlyDeclared: false } field => [(field.Type, field.Locations.FirstOrDefault())],
                IParameterSymbol { ContainingSymbol: IMethodSymbol { IsOverride: false } } parameter => [(parameter.Type, parameter.Locations.FirstOrDefault())],
                _ => Enumerable.Empty<(ITypeSymbol Type, Location? At)>(),
            }).Where(held => Doubled(held.Type)).Select(held => Diagnostic.Create(Descriptors.FinInEffect, held.At, held.Type.ToDisplayString(s_shown))).ToList().ForEach(analysis.ReportDiagnostic),
            SymbolKind.Method, SymbolKind.Property, SymbolKind.Field, SymbolKind.Parameter);
        Report<IOperation>(start, [OperationKind.VariableDeclarator, OperationKind.Invocation], (operation, _) =>
            operation switch {
                IVariableDeclaratorOperation { Symbol.Type: var type } declarator when Doubled(type) => [Diagnostic.Create(Descriptors.FinInEffect, declarator.Syntax.GetLocation(), type.ToDisplayString(s_shown))],
                IInvocationOperation { Type: { } type } call when Doubled(type) && call.Arguments.Any(argument => argument.Value.Type is { } value && Result(value))
                    && Consumer(call) is not (IReturnOperation or IVariableInitializerOperation) => [Diagnostic.Create(Descriptors.FinInEffect, call.Syntax.GetLocation(), type.ToDisplayString(s_shown))],
                _ => [],
            });
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionalFailureFieldAnalyzer() : RasmAnalyzer(Descriptors.OptionalFailureField) {
    private static readonly Regex s_status = new("^(Is)?(Success|Succeeded|Failure|Failed|Ok)$", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    private static readonly Regex s_failure = new("^(error|failure|fault|reason|problem|cause)|(^|[a-z0-9])(Error|Failure|Fault|Reason|Problem|Cause)([A-Z0-9]|$)", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    protected override void Start(CompilationStartAnalysisContext start) {
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(start.Compilation);
        ImmutableArray<INamedTypeSymbol> failures = [.. new[] { types.GetOrCreateTypeByMetadataName("System.Exception"), package.Error }.OfType<INamedTypeSymbol>()];
        INamedTypeSymbol? unit = types.GetOrCreateTypeByMetadataName("LanguageExt.Unit");
        INamedTypeSymbol? wire = types.GetOrCreateTypeByMetadataName("System.Text.Json.Serialization.JsonPropertyNameAttribute");
        static ITypeSymbol Held(ISymbol member) => member is IPropertySymbol property ? property.Type : ((IFieldSymbol)member).Type;
        bool Failure(ITypeSymbol type) => failures.Any(root => Derives(type, root));
        bool Optional(ISymbol member) =>
            Held(member) switch {
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } nullable => Failure(nullable.TypeArguments[0]),
                { NullableAnnotation: NullableAnnotation.Annotated, SpecialType: SpecialType.System_String } => s_failure.IsMatch(member.Name),
                { NullableAnnotation: NullableAnnotation.Annotated } annotated => Failure(annotated),
                INamedTypeSymbol { TypeArguments: [var element] } named when Same(named, package.Option) => Failure(element) || (element.SpecialType is SpecialType.System_String && s_failure.IsMatch(member.Name)),
                INamedTypeSymbol { TypeArguments: [var element] } named when Same(named, package.Fin) => Same(element, unit),
                INamedTypeSymbol { TypeArguments: [var left, var right] } named when Same(named, package.Either) || Same(named, package.Validation) => Same(left, package.Error) && Same(right, unit),
                _ => false,
            };
        start.RegisterSymbolAction(analysis =>
            (analysis.Symbol is INamedTypeSymbol { TypeKind: TypeKind.Class or TypeKind.Struct, IsImplicitlyDeclared: false } type
            && !(type is { IsRecord: true, IsValueType: false } && (type.BaseType is { SpecialType: not SpecialType.System_Object } || !type.Interfaces.IsEmpty))
            && type.GetMembers().Where(static member => member is IPropertySymbol { IsStatic: false, IsIndexer: false } or IFieldSymbol { IsStatic: false, IsImplicitlyDeclared: false }).ToImmutableArray() is var members
            && !members.Any(member => Marked(member, wire) is not null)
            && members.Any(member => Held(member).SpecialType is SpecialType.System_Boolean && s_status.IsMatch(member.Name))
                ? members.Where(Optional).Select(member => Diagnostic.Create(Descriptors.OptionalFailureField, member.Locations.FirstOrDefault(), member.Name))
                : []).ToList().ForEach(analysis.ReportDiagnostic), SymbolKind.NamedType);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class PreludeShadowAnalyzer() : RasmAnalyzer(Descriptors.PreludeShadow) {
    protected override void Start(CompilationStartAnalysisContext start) {
        if (LanguageExtTypes.For(start.Compilation).Prelude is not { } prelude) return;
        ImmutableHashSet<string> values = [
            with(StringComparer.Ordinal),
            .. prelude.GetMembers().Where(static member => member is IFieldSymbol { IsStatic: true, DeclaredAccessibility: Accessibility.Public } or IPropertySymbol { IsStatic: true, DeclaredAccessibility: Accessibility.Public }).Select(static member => member.Name),
            .. Members(prelude, "identity").Select(static member => member.Name),
        ];
        start.RegisterSyntaxNodeAction(node =>
            (node.Node switch {
                VariableDeclaratorSyntax declarator => [declarator.Identifier],
                ParameterSyntax parameter => [parameter.Identifier],
                SingleVariableDesignationSyntax designation => [designation.Identifier],
                ForEachStatementSyntax each => [each.Identifier],
                FromClauseSyntax range => [range.Identifier],
                LetClauseSyntax range => [range.Identifier],
                JoinClauseSyntax range => [range.Identifier],
                JoinIntoClauseSyntax range => [range.Identifier],
                QueryContinuationSyntax range => [range.Identifier],
                LocalFunctionStatementSyntax local => [local.Identifier],
                _ => Enumerable.Empty<SyntaxToken>(),
            }).Where(name => values.Contains(name.ValueText)
                && node.SemanticModel.GetImportScopes(node.Node.SpanStart, node.CancellationToken).SelectMany(static scope => scope.Imports).Any(import => Same(import.NamespaceOrType, prelude)))
                .Select(name => Diagnostic.Create(Descriptors.PreludeShadow, name.GetLocation(), name.ValueText)).ToList().ForEach(node.ReportDiagnostic),
            SyntaxKind.VariableDeclarator, SyntaxKind.Parameter, SyntaxKind.SingleVariableDesignation, SyntaxKind.ForEachStatement, SyntaxKind.FromClause, SyntaxKind.LetClause,
            SyntaxKind.JoinClause, SyntaxKind.JoinIntoClause, SyntaxKind.QueryContinuation, SyntaxKind.LocalFunctionStatement);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ReadThenSwapAnalyzer() : RasmAnalyzer(Descriptors.ReadThenSwap) {
    protected override void Start(CompilationStartAnalysisContext start) {
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        if (package.Atoms.IsEmpty) return;
        ImmutableArray<IMethodSymbol> transactions = Members(package.Prelude, "atomic", "atomicIO", "snapshot", "serial");
        static ISymbol? Cell(IOperation value) => Variable(Stripped(value)) ?? (Stripped(value) as IMemberReferenceOperation)?.Member;
        IOperation? Read(IOperation value, ISymbol cell) =>
            value.DescendantsAndSelf().FirstOrDefault(held => held switch {
                IInvocationOperation call => package.Mutated(call) is null && Receiver(call) is { } receiver && Among(receiver.Type, package.Atoms) && Same(Cell(receiver), cell),
                IPropertyReferenceOperation { Instance: { } receiver } => Among(receiver.Type, package.Atoms) && Same(Cell(receiver), cell),
                _ => false,
            });
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            package.Mutated(call) is { } receiver && Cell(receiver) is { } cell
            && Ancestor<IInvocationOperation>(call, held => Among(held.TargetMethod, transactions)) is null
            && Ancestor<IBlockOperation>(call, static _ => true) is { } block
            && (from argument in call.Arguments
                where argument.Value != receiver
                from local in argument.Value.DescendantsAndSelf().Select(Variable).OfType<ILocalSymbol>()
                from declared in block.Operations.TakeWhile(step => step.Syntax.SpanStart < call.Syntax.SpanStart).SelectMany(static step => step.DescendantsAndSelf()).OfType<IVariableDeclaratorOperation>()
                where Same(declared.Symbol, local) && declared.Initializer is not null
                select Read(declared.Initializer!.Value, cell)).FirstOrDefault(static found => found is not null) is { } read
                ? [Diagnostic.Create(Descriptors.ReadThenSwap, call.Syntax.GetLocation(), new[] { read.Syntax.GetLocation() }, receiver.Syntax, read.Syntax, call.TargetMethod.Name)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ThrownFailureInLiftAnalyzer() : RasmAnalyzer(Descriptors.ThrownFailureInLift) {
    protected override void Start(CompilationStartAnalysisContext start) {
        LanguageExtTypes package = LanguageExtTypes.For(start.Compilation);
        ImmutableArray<IMethodSymbol> lifts = Members(package.IOModule, "lift");
        ImmutableArray<IMethodSymbol> throws = Members(package.Fin, "ThrowIfFail");
        if (lifts.IsEmpty || throws.IsEmpty) return;
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (call, _) =>
            Among(call.TargetMethod, throws) && call.Instance is { } value
            && Ancestor<IAnonymousFunctionOperation>(call, static _ => true) is { Symbol.Parameters.IsEmpty: true } thunk
            && Chain(call.Parent, static held => held.Parent).TakeWhile(held => held != thunk.Body).All(static held => held is IReturnOperation or IConversionOperation { IsImplicit: true })
            && Consumer(thunk) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation lift } && Among(lift.TargetMethod, lifts)
                ? [Diagnostic.Create(Descriptors.ThrownFailureInLift, call.Syntax.GetLocation(), value.Syntax)]
                : []);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TriedDisposeAnalyzer() : RasmAnalyzer(Descriptors.TriedDispose) {
    protected override void Start(CompilationStartAnalysisContext start) {
        ImmutableArray<IMethodSymbol> lifts = Members(start.Compilation.GetTypeByMetadataName("LanguageExt.Try"), "lift");
        ImmutableArray<IMethodSymbol> runs = Members(start.Compilation.GetTypeByMetadataName("LanguageExt.TryExtensions"), "Run");
        ImmutableArray<IMethodSymbol> releases = [
            .. Members(start.Compilation.GetSpecialType(SpecialType.System_IDisposable), nameof(IDisposable.Dispose)),
            .. Members(start.Compilation.GetTypeByMetadataName("System.IAsyncDisposable"), "DisposeAsync"),
        ];
        if (lifts.IsEmpty || runs.IsEmpty) return;
        IOperation? Released(IOperation value) =>
            Stripped(value) switch {
                IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method, Instance: { } instance } } when releases.Any(release => Implements(method, release)) => instance,
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } =>
                    function.Body.Descendants().OfType<IInvocationOperation>().FirstOrDefault(called => called.Instance is not null && releases.Any(release => Implements(called.TargetMethod, release)))?.Instance,
                _ => null,
            };
        Report<IInvocationOperation>(start, [OperationKind.Invocation], (run, _) =>
            Among(run.TargetMethod, runs) && Receiver(run) is { } tried && Stripped(tried) is IInvocationOperation { Arguments: [var argument] } lift && Among(lift.TargetMethod, lifts)
            && Released(argument.Value) is { } released
                ? [Diagnostic.Create(Descriptors.TriedDispose, run.Syntax.GetLocation(), run.Syntax, released.Syntax)]
                : []);
    }
}
