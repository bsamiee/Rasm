using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class OptionHandlers(LanguageExtSymbols package) {
    internal LanguageExtSymbols Package { get; } = package;

    internal ImmutableArray<INamedTypeSymbol> Results { get; }
        = [.. new[] { package.Fin, package.Option, package.Either, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];

    // --- [FINDINGS]

    internal (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Handled(IInvocationOperation call, CancellationToken token)
        => Receiver(call) is { } receiver && call.TargetMethod.ContainingType is { } owner && IsOneOf(owner, Results)
        && call.Arguments.Where(argument => argument.Value != receiver).ToImmutableArray() is var handled
        && handled.FirstOrDefault(argument => Identity(argument, token)) is var kept
            ? (IsSame(owner, Package.Option), owner.TypeArguments[0], handled, kept, handled.FirstOrDefault(argument => argument != kept)) switch {
                (true, var element, [var only], _, _) when IsOneOf(call.TargetMethod, Package.Fallbacks) && Empty(only.Value) && Nulled(element, call.Type)
                    && Read(call, receiver, element) is { } read => read,
                (true, var element, { Length: 2 }, not null, { } other) when IsOneOf(call.TargetMethod, Package.Matches) && Empty(other.Value) && Nulled(element, call.Type)
                    && Read(call, receiver, element) is { } read => read,
                (_, _, { Length: 2 }, { Parameter: { Name: var named, Type: INamedTypeSymbol handler } }, { Parameter.Type: var accepted } other)
                    when IsOneOf(call.TargetMethod, Package.Matches) && handler.DelegateInvokeMethod is { Parameters: [var input] }
                    && SymbolEqualityComparer.Default.Equals(input.Type, call.TargetMethod.ReturnType)
                    && (call.TargetMethod.ReturnType.NullableAnnotation is NullableAnnotation.None
                        ? SymbolEqualityComparer.Default
                        : SymbolEqualityComparer.IncludeNullability) is var annotated
                    && owner.GetMembers().OfType<IMethodSymbol>().Where(member => member is { IsStatic: false, Parameters: [var taken] } && !IsSame(member, call.TargetMethod)
                        && annotated.Equals(taken.Type, accepted) && annotated.Equals(member.ReturnType, call.TargetMethod.ReturnType)).ToImmutableArray() is [var fit] =>
                    (Descriptors.OptionHandlerPassed, Edits.Replace(call.Syntax, $"{receiver}.{fit}({other.Value})"),
                        [call.TargetMethod.Name, named, $"{receiver.Syntax}.{fit.Name}({other.Value.Syntax})"]),
                _ => null,
            }
            : null;

    internal (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Cast(IConversionOperation cast)
        => cast is { IsImplicit: false, Type: { } target }
        && SkipConversions(cast.Operand) is IPropertyReferenceOperation { Instance: { } holder, Property.ContainingType.TypeArguments: [var element] } reference
        && IsSame(reference.Property, Package.Case) && Nulled(element, target)
            ? Read(cast, holder, element)
            : null;

    internal (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Tested(IConditionalOperation conditional, CancellationToken token)
        => conditional is {
            Condition: IPropertyReferenceOperation { Instance: { } tested, Property.ContainingType.TypeArguments: [var element] } test,
            WhenTrue: var present,
            WhenFalse: { } absent,
        }
        && IsSame(test.Property.ContainingType, Package.Option)
        && ((IsOneOf(test.Property, Package.Succeeded) && Unwraps(present, tested, token) && Empty(absent))
            || (IsOneOf(test.Property, Package.Failed) && Unwraps(absent, tested, token) && Empty(present)))
        && Nulled(element, conditional.Type)
            ? Read(conditional, tested, element)
            : null;

    internal IOperation? Unboxed(IOperation test)
        => (test switch {
            IIsTypeOperation type => type.ValueOperand,
            IIsPatternOperation match => match.Value,
            _ => SwitchArms(test)?.Subject,
        }) is { } value
        && SkipConversions(value) is IPropertyReferenceOperation { Instance: { } holder, Property: var read } && IsSame(read, Package.Case)
            ? holder
            : null;

    // --- [SHAPES]

    private (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Read(IOperation site, IOperation holder, ITypeSymbol element)
        => (element.IsReferenceType
            ? Package.Unchecked.OfType<IMethodSymbol>().FirstOrDefault(method => method.Parameters is [{ Type: var held }, ..] && IsSame(held, Package.Option))
            : Package.Nullables.OfType<IMethodSymbol>().FirstOrDefault()) is { } reading
            ? (Descriptors.OptionHandlerNullable, Edits.Replace(site.Syntax, $"{holder}.{reading}()"), [holder.Syntax, $"{holder.Syntax}.{reading.Name}()"])
            : null;

    private bool Identity(IArgumentOperation argument, CancellationToken token)
        => SkipConversions(argument.Value) switch {
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: [var parameter] } function } when
                (SingleOperation(function.Body) switch {
                    IConversionOperation { OperatorMethod: null, Conversion.IsNullable: true, Operand: IParameterReferenceOperation reference } => reference.Parameter,
                    IParameterReferenceOperation reference => reference.Parameter,
                    _ => null,
                }) is { } returned && IsSame(returned, parameter) => true,
            IDelegateCreationOperation { Target: IMethodReferenceOperation reference } => IsOneOf(reference.Method, Package.Identities),
            { Syntax: ExpressionSyntax expression, SemanticModel: { } model } when argument.Parameter?.Type.TypeKind is TypeKind.Delegate
                => IsOneOf(model.GetSymbolInfo(expression, token).Symbol, Package.Identities),
            _ => false,
        };

    private static bool Empty(IOperation value)
        => SkipConversions(value) switch {
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters.IsEmpty: true } function }
                => SingleOperation(function.Body) is { } returned && Empty(returned),
            IDefaultValueOperation { Type: { IsReferenceType: true } or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } }
                or { ConstantValue: { HasValue: true, Value: null } } => true,
            _ => false,
        };

    private static bool Nulled(ITypeSymbol element, ITypeSymbol? produced)
        => element.IsReferenceType ? SymbolEqualityComparer.Default.Equals(produced, element)
        : produced is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] }
            && SymbolEqualityComparer.Default.Equals(underlying, element);

    private static bool Unwraps(IOperation value, IOperation tested, CancellationToken token)
        => SkipConversions(value) is IConversionOperation { IsImplicit: false, Operand: var source } && Stable(source, tested, token);

    private static bool Stable(IOperation? first, IOperation? second, CancellationToken token)
        => (first, second) switch {
            (IMemberReferenceOperation one, IMemberReferenceOperation other) when IsSame(one.Member, other.Member) && one switch {
                IFieldReferenceOperation field => !field.Field.IsVolatile,
                IPropertyReferenceOperation property => property.Property.GetMethod is { } getter && IsNonVirtual(getter)
                    && (getter.IsImplicitlyDeclared || (getter.DeclaringSyntaxReferences is { IsEmpty: false } declarations
                        && declarations.All(declared => declared.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null })))
                    && property.Property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => IsSame(field.AssociatedSymbol, property.Property)),
                _ => false,
            } => Stable(one.Instance, other.Instance, token),
            (ILocalReferenceOperation one, ILocalReferenceOperation other) => IsSame(one.Local, other.Local),
            (IParameterReferenceOperation one, IParameterReferenceOperation other) => IsSame(one.Parameter, other.Parameter),
            (IInstanceReferenceOperation, IInstanceReferenceOperation) or (null, null) => true,
            _ => false,
        };

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ResultLiftRule() : CompilationStartAnalyzer(Descriptors.ResultLift) {
    private readonly record struct Lift(IOperation Operation, SemanticModel Model, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope);

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<(INamedTypeSymbol? Owner, ImmutableArray<(string Name, int Arity)> Factories)> rows = [
            (LanguageExtSymbols.Module(package.Fin), [("Succ", 1), ("Fail", 1)]),
            (LanguageExtSymbols.Module(package.Either), [("Right", 2), ("Left", 2)]),
            (LanguageExtSymbols.Module(package.Validation), [("Success", 2), ("Fail", 2)]),
            (LanguageExtSymbols.Module(package.Try), [("Fail", 1)]),
            (package.Prelude, [("Right", 1), ("Left", 1), ("Pure", 1), ("Fail", 1), ("Success", 2), ("Fail", 2)]),
        ];
        ImmutableArray<IMethodSymbol> factories = [
            .. from row in rows
               let owner = row.Owner
               from factory in row.Factories
               from method in GetMethods(owner, factory.Name)
               where method is { IsStatic: true, Parameters: [{ Type: var lifted }] } && method.Arity == factory.Arity
                   && (lifted is ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } || IsSame(lifted, package.Error))
               select method,
        ];
        ImmutableArray<INamedTypeSymbol> targets = [.. new[] { package.Fin, package.Either, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> cases = [.. targets.SelectMany(static target => target.GetTypeMembers().Where(nested => InheritsFrom(nested, target)))];
        Lift? Candidate(IOperation operation)
            => operation switch {
                IInvocationOperation { Arguments: [{ Parameter: var argument, Syntax: ArgumentSyntax supplied }] } call
                    when IsOneOf(call.TargetMethod, factories) => (argument, supplied.Expression),
                IObjectCreationOperation { Arguments: [{ Parameter: var argument, Syntax: ArgumentSyntax supplied }], Initializer: null, Constructor: { } made }
                    when IsOneOf(made.ContainingType, cases) => (argument, supplied.Expression),
                IConversionOperation {
                    IsImplicit: false, Syntax: CastExpressionSyntax cast, OperatorMethod.Parameters: [var operand], Parent: IConditionalOperation or ISwitchExpressionArmOperation,
                } => (operand, cast.Expression),
                _ => default,
            } is ( { } parameter, { } value)
                && (operation.Parent is IConversionOperation { IsImplicit: true } converted ? converted.Type : operation.Type) is INamedTypeSymbol target
                && IsOneOf(target, targets)
                && operation.SemanticModel is { } model
                && model.ClassifyConversion(value, target) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: { Parameters: [{ Type: var convertedFrom }] } conversion }
                && SymbolEqualityComparer.Default.Equals(convertedFrom, parameter.Type)
                && !operation.Syntax.ContainsDiagnostics && !Inferred(operation)
                && !IsCapturedAsSyntax(operation, host)
                && Scope(operation.Syntax) is { } scope
                ? new Lift(operation, model, target, conversion, value, scope)
                : null;
        return targets.IsEmpty ? [] : [new AnalyzerAction.OperationBlock(block => {
            foreach (Lift lift in
                from scope in block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())
                    .Where(static operation => operation.Kind is OperationKind.Invocation or OperationKind.ObjectCreation or OperationKind.Conversion)
                    .Select(Candidate).OfType<Lift>()
                    .GroupBy(static candidate => candidate.Scope)
                let lifts = scope.OrderByDescending(static lift => lift.Operation.Syntax.SpanStart).ThenBy(static lift => lift.Operation.Syntax.Span.Length).ToImmutableArray()
                let calls = Calls(lifts[0].Model.GetOperation(scope.Key, block.CancellationToken))
                from lift in Removable(scope.Key, calls, lifts, block.CancellationToken) ?? (lifts is [_] ? [] : lifts.Aggregate(ImmutableArray<Lift>.Empty,
                    (held, next) => Removable(scope.Key, calls, held.Add(next), block.CancellationToken) ?? held))
                select lift)
                block.ReportDiagnostic(Descriptors.ResultLift.With(
                    lift.Operation.Syntax.GetLocation(), lift.Model, [Edits.Replace(lift.Operation.Syntax, $"{lift.Value}")], block.CancellationToken,
                    lift.Operation.Syntax, lift.Value, lift.Target.ToDisplayString(s_displayFormat)));
        })];
    }

    // --- [LIFTS]

    private static bool Inferred(IOperation lift)
        => ExplicitParent(lift) switch {
            IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation function } } when SingleOperation(function.Body) == lift =>
                ExplicitParent(function) is IDelegateCreationOperation creation ? ExplicitParent(creation) : null,
            var consumer => consumer,
        } switch {
            IVariableInitializerOperation { Parent.Syntax: VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Type.IsVar: true } } } => true,
            IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { IsGenericMethod: true } method } call, Parameter: { } parameter }
                when call.Syntax is InvocationExpressionSyntax { Expression: not (GenericNameSyntax or MemberAccessExpressionSyntax { Name: GenericNameSyntax }) }
                && (method.ReducedFrom ?? method).OriginalDefinition is { } definition
                && definition.Parameters[parameter.Ordinal + (method.ReducedFrom is null ? 0 : 1)] is var held =>
                definition.TypeParameters.Any(type => ContainsTypeParameter(held.Type, type)
                    && !definition.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && ContainsTypeParameter(other.Type, type))),
            _ => false,
        };

    private static SyntaxNode? Scope(SyntaxNode node)
        => Iterate(node, static held => held.Ancestors()
                .FirstOrDefault(static above => above is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or MemberDeclarationSyntax or AttributeSyntax)
                as AnonymousFunctionExpressionSyntax)
            .Last().Ancestors().FirstOrDefault(static held => held is (StatementSyntax and not BlockSyntax)
                or ArrowExpressionClauseSyntax { Parent: not LocalFunctionStatementSyntax }
                or EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or ParameterSyntax or VariableDeclaratorSyntax { Parent.Parent: FieldDeclarationSyntax } }
                or MemberDeclarationSyntax or AttributeSyntax) is { } scope and (StatementSyntax or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax)
            ? scope
            : null;

    private static ImmutableArray<Lift>? Removable(
        SyntaxNode scope, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, ImmutableArray<Lift> removed, CancellationToken token)
        => removed is [{ Model: var model }, ..]
        && scope.TrackNodes(removed.SelectMany(static lift => new[] { lift.Operation.Syntax, lift.Value })) is var tracked
        && removed.ToImmutableDictionary(static lift => lift.Operation.Syntax, static lift => (Lift: lift, Mark: new SyntaxAnnotation())) is var marked
        && marked.ToImmutableDictionary(pair => tracked.GetCurrentNode(pair.Key)!, static pair => pair.Value) is var sites
        && new SyntaxAnnotation() is var outer
        && tracked.ReplaceNodes(sites.Keys, (site, rewritten) =>
                rewritten.GetCurrentNode(sites[site].Lift.Value) is { } kept
                    ? rewritten.CopyAnnotationsTo(SyntaxFactory.ParenthesizedExpression(kept.WithoutTrivia()).WithTriviaFrom(rewritten))
                        .WithAdditionalAnnotations(sites[site].Mark)
                    : rewritten)
            .WithAdditionalAnnotations(outer) switch {
                StatementSyntax statement when model.TryGetSpeculativeSemanticModel(scope.SpanStart, statement, out SemanticModel? bound) => bound,
                ArrowExpressionClauseSyntax arrow when model.TryGetSpeculativeSemanticModel(scope.SpanStart, arrow, out SemanticModel? bound) => bound,
                EqualsValueClauseSyntax initializer when model.TryGetSpeculativeSemanticModel(scope.SpanStart, initializer, out SemanticModel? bound) => bound,
                _ => null,
            } is { } speculative
        && speculative.SyntaxTree.GetRoot(token).GetAnnotatedNodes(outer).FirstOrDefault() is { } rebound
        && marked.Values.Select(mark => (mark.Lift, Site: rebound.GetAnnotatedNodes(mark.Mark).OfType<ExpressionSyntax>().FirstOrDefault()))
            .All(site => site.Site is not null
                && speculative.GetConversion(site.Site, token) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: var conversion }
                && SymbolEqualityComparer.Default.Equals(conversion, site.Lift.Conversion)
                && SymbolEqualityComparer.Default.Equals(speculative.GetTypeInfo(site.Site, token).ConvertedType, site.Lift.Target))
        && calls.Where(call => !marked.ContainsKey(call.Site)).Select(static call => call.Symbol).SequenceEqual(
            Calls(speculative.GetOperation(rebound, token)).Select(static call => call.Symbol), SymbolEqualityComparer.Default)
            ? removed
            : null;

    private static ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> Calls(IOperation? scope)
        => scope is null ? [] : [.. scope.DescendantsAndSelf().SelectMany<IOperation, (SyntaxNode Site, ISymbol? Symbol)>(static operation => operation switch {
            IInvocationOperation { Syntax: InvocationExpressionSyntax site } call => [(site, call.TargetMethod)],
            IObjectCreationOperation { Syntax: BaseObjectCreationExpressionSyntax site } made => [(site, made.Constructor)],
            _ => [],
        })];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValidationRoundTripRule() : CompilationStartAnalyzer(Descriptors.ValidationRoundTrip) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<IMethodSymbol> traversals = package.Methods("Traverse", "TraverseM");
        IOperation? Source(IOperation operation, INamedTypeSymbol? from, INamedTypeSymbol? to)
            => operation is IInvocationOperation call && IsSame(call.TargetMethod.ContainingAssembly, package.Fin?.ContainingAssembly) && HasNoArguments(call)
            && Receiver(call) is { } held && IsSame(held.Type, from) && IsSame(call.Type, to) ? SkipConversions(held) : null;
        ImmutableArray<IInvocationOperation>? Hops(IOperation operand, ImmutableArray<IInvocationOperation>? walked)
            => (SkipConversions(operand), walked) switch {
                (_, null) => null,
                (IInvocationOperation held, { } hops) when Source(held, package.Fin, package.Validation) is not null => hops.Add(held),
                (var held, { } hops) => Source(held, package.Kind, package.Validation) switch {
                    IInvocationOperation lifted when IsOneOf(lifted.TargetMethod, package.Applies) && Receiver(lifted) is { } tupled && SkipConversions(tupled) is ITupleOperation tuple =>
                        tuple.Elements.Aggregate(walked, (prior, element) => Hops(element, prior)),
                    IInvocationOperation lifted when IsOneOf(lifted.TargetMethod, traversals)
                        && lifted.Arguments.FirstOrDefault(static argument => argument.Parameter is { Type.TypeKind: TypeKind.Delegate })?.Value is { } mapped
                        && Lambda(mapped) is { } function && SingleOperation(function.Body) is { } returned => Hops(returned, hops),
                    _ => null,
                },
            };
        ImmutableArray<ISymbol> rebound = [.. package.Methods("As"), .. traversals, .. package.Applies];
        return package is { Fin: null } or { Validation: null } or { Kind: null } ? [] : [new AnalyzerAction.Operation([OperationKind.Invocation], (operation, analysis) => {
            if (operation is IInvocationOperation { SemanticModel: { } model } exit && !IsCapturedAsSyntax(exit, host) && Source(exit, package.Validation, package.Fin) is { } inner
                && Hops(inner, ImmutableArray<IInvocationOperation>.Empty) is { IsEmpty: false } hops
                && (Source(inner, package.Kind, package.Validation) ?? inner) is IInvocationOperation named) {
                ImmutableArray<object?> shown = [named.TargetMethod.Name, hops[0].TargetMethod.Name, exit.TargetMethod.Name];
                DiagnosticDescriptor rule = Descriptors.ValidationRoundTrip;
                Diagnostic? bare = hops is [var hop] && hop == inner && Receiver(hop)?.Syntax is ParenthesizedExpressionSyntax { Expression: var held }
                    ? rule.Fitted(NameLocation(exit), model, [Edits.Replace(exit.Syntax, $"{held}")], analysis.CancellationToken, shown)
                    : null;
                analysis.ReportDiagnostic(bare ?? rule.With(NameLocation(exit), model, [
                    Edits.Replace(exit.Syntax, $"{inner}") with { Rebound = rebound },
                    .. hops.Select(static call => Edits.Replace(call.Syntax, $"{Receiver(call)!}")),
                ], analysis.CancellationToken, shown));
            }
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RedundantNarrowingRule() : CompilationStartAnalyzer(Descriptors.RedundantNarrowing) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static held => new LanguageExtSymbols(held)) is { Kind: { } kind } package
            ? [new AnalyzerAction.MemberReference([.. package.Narrowings], (operation, analysis) => {
                if (package.Narrowed(operation) is IConversionOperation { IsImplicit: true, Type: var trait, Operand: { Type: { } held } narrowed }
                    && IsSame(trait, kind) && !IsCapturedAsSyntax(operation, host) && SymbolEqualityComparer.Default.Equals(held, operation.Type) && operation.SemanticModel is { } model)
                    analysis.ReportDiagnostic(Descriptors.RedundantNarrowing.With(
                        NameLocation(operation), model, [Edits.Replace(operation.Syntax, $"{narrowed}")], analysis.CancellationToken,
                        operation.Syntax, held.ToDisplayString(s_displayFormat), narrowed.Syntax));
            })]
            : [];
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionHandlerRule() : CompilationStartAnalyzer(Descriptors.OptionHandlerPassed, Descriptors.OptionHandlerNullable) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        OptionHandlers handlers = host.Table(static held => new OptionHandlers(held.Table(static package => new LanguageExtSymbols(package))));
        void Report(IOperation operation, (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? found, OperationAnalysisContext analysis) {
            if (found is { } held && !IsCapturedAsSyntax(operation, host) && operation.SemanticModel is { } model)
                analysis.ReportDiagnostic(held.Rule.With(operation.Syntax.GetLocation(), model, [held.Edit], analysis.CancellationToken, held.Arguments));
        }

        return handlers.Results.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. handlers.Package.Matches, .. handlers.Package.Fallbacks], (operation, analysis)
                => Report(operation, operation is IInvocationOperation call ? handlers.Handled(call, analysis.CancellationToken) : null, analysis)),
            new AnalyzerAction.Operation([OperationKind.Conversion, OperationKind.Conditional], (operation, analysis)
                => Report(operation, operation switch {
                    IConversionOperation cast => handlers.Cast(cast),
                    IConditionalOperation conditional => handlers.Tested(conditional, analysis.CancellationToken),
                    _ => null,
                }, analysis)),
            new AnalyzerAction.Operation([OperationKind.IsType, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) => {
                if (handlers.Unboxed(operation) is { Syntax: var holder } && !IsCapturedAsSyntax(operation, host))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.OptionHandlerNullable, (SwitchArms(operation)?.Subject ?? operation).Syntax.GetLocation(),
                        holder, $"{holder}.Match(Some: <present>, None: <absent>)"));
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MapFlattenRule() : CompilationStartAnalyzer(Descriptors.MapFlatten) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        (ImmutableArray<IMethodSymbol> maps, ImmutableArray<IMethodSymbol> flattens) = (package.Methods("Map"), package.Methods("Flatten"));
        ImmutableArray<IMethodSymbol> binds = package.Methods("Bind");
        return maps.IsEmpty || flattens.IsEmpty || binds.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. flattens], (operation, analysis) => {
            if (operation is IInvocationOperation { SemanticModel: { } model } flatten && HasNoArguments(flatten) && Receiver(flatten) is { } receiver
                && SkipConversions(receiver) is IInvocationOperation map && IsOneOf(map.TargetMethod, maps) && Receiver(map) is { } source
                && map.Arguments.Where(argument => argument.Value != source).ToImmutableArray()
                    is [{ Parameter.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }, Value.Syntax: ExpressionSyntax step }]
                && source.Syntax is ExpressionSyntax held && !IsCapturedAsSyntax(flatten, host)
                && model.GetSpeculativeSymbolInfo(flatten.Syntax.SpanStart, SyntaxFactory.InvocationExpression(
                    SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression,
                        SyntaxFactory.ParenthesizedExpression(held), SyntaxFactory.IdentifierName(binds[0].Name)),
                    SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(step)))),
                    SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bind
                && IsOneOf(bind, binds) && SymbolEqualityComparer.IncludeNullability.Equals(bind.ReturnType, flatten.Type))
                analysis.ReportDiagnostic(Descriptors.MapFlatten.With(
                    flatten.Syntax.GetLocation(), model, [Edits.Replace(flatten.Syntax, $"{source}.{bind}({step})")], analysis.CancellationToken, flatten.Syntax));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OptionalFailureFieldRule() : CompilationStartAnalyzer(Descriptors.OptionalFailureField) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        bool Optional(ITypeSymbol? type)
            => type switch {
                { IsReferenceType: true, NullableAnnotation: NullableAnnotation.Annotated } annotated => package.Failure(annotated),
                INamedTypeSymbol { TypeArguments: [var element] } named when IsSame(named, package.Option) => package.Failure(element),
                INamedTypeSymbol { TypeArguments: [var element] } named when IsSame(named, package.Fin) => IsSame(element, package.Unit),
                INamedTypeSymbol { TypeArguments: [var left, var right] } named when IsSame(named, package.Either) || IsSame(named, package.Validation) =>
                    package.Failure(left) && IsSame(right, package.Unit),
                _ => false,
            };
        static bool Stored(ISymbol member)
            => member is IFieldSymbol { IsReadOnly: true, IsStatic: false }
            || (member is IPropertySymbol { IsStatic: false, IsIndexer: false, GetMethod: { } getter, SetMethod: null } property && IsNonVirtual(getter)
                && property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => IsSame(field.AssociatedSymbol, property)));
        ConcurrentDictionary<IParameterSymbol, ImmutableArray<ISymbol>> storage = new(SymbolEqualityComparer.Default);
        IEnumerable<ISymbol> StoredInputs(IParameterSymbol input, CancellationToken cancellation)
            => storage.GetOrAdd(input, parameter => [
                .. from member in parameter.ContainingType.GetMembers()
                   where Stored(member)
                   from reference in member.DeclaringSyntaxReferences
                   let initializer = reference.GetSyntax(cancellation) switch {
                       VariableDeclaratorSyntax field => field.Initializer,
                       PropertyDeclarationSyntax property => property.Initializer,
                       _ => null,
                   }
                   where initializer is not null && host.Operation(initializer.Value, cancellation) is { } value
                       && IsSame(Variable(SkipConversions(value)), parameter)
                   select member,
            ]);
        static IOperation Unnegated(IOperation value)
            => SkipConversions(value) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var inner } => SkipConversions(inner),
                var held => held,
            };
        IOperation? Tested(IOperation value)
            => Unnegated(value) switch {
                IPropertyReferenceOperation test when IsOneOf(test.Property, package.Succeeded) || IsOneOf(test.Property, package.Failed) => test.Instance,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } test when IsNullConstant(test.RightOperand) =>
                    SkipConversions(test.LeftOperand),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } test when IsNullConstant(test.LeftOperand) =>
                    SkipConversions(test.RightOperand),
                IIsPatternOperation { Pattern: IConstantPatternOperation nil, Value: var operand } when IsNullConstant(nil.Value) => SkipConversions(operand),
                IIsPatternOperation { Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation nil }, Value: var operand } when IsNullConstant(nil.Value) => SkipConversions(operand),
                _ => null,
            };
        bool? Present(IOperation value)
            => SkipConversions(value) switch {
                var held when IsNullConstant(held) => false,
                IDefaultValueOperation held when IsSame(held.Type, package.Option) => false,
                IFieldReferenceOperation field when IsOneOf(field.Field, package.Nones) => false,
                IConversionOperation { Operand: IFieldReferenceOperation field, OperatorMethod.ContainingType: var owner }
                    when IsSame(owner, package.Option) && IsOneOf(field.Field, package.Nones) => false,
                IInvocationOperation call when IsOneOf(call.TargetMethod, package.Somes) => true,
                IObjectCreationOperation made when package.Failure(made.Type) => true,
                _ => null,
            };
        static (ISymbol Target, IOperation Value)? Assignment(IOperation operation)
            => operation switch {
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member,
                    }, Value: var value,
                } => (member, SkipConversions(value)),
                IFieldInitializerOperation { InitializedFields: [var field], Value: var value } => (field, SkipConversions(value)),
                IPropertyInitializerOperation { InitializedProperties: [var property], Value: var value } => (property, SkipConversions(value)),
                _ => null,
            };
        ISymbol? Source(IOperation operation, CancellationToken cancellation)
            => operation switch {
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } read
                    when Stored(read.Member) => read.Member,
                IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } input
                    => StoredInputs(input.Parameter, cancellation).FirstOrDefault(),
                _ => null,
            };
        (ISymbol? Member, ISymbol? Flag) Repeated(IOperation operation, CancellationToken cancellation)
            => Assignment(operation) is ( { } target, var value) && Stored(target)
                ? (MemberType(target), value) switch {
                    ( { SpecialType: SpecialType.System_Boolean }, _) when Tested(value) is { } tested && Optional(tested.Type) => (Source(tested, cancellation), target),
                    (var type, IConditionalOperation { WhenFalse: { } otherwise } choice) when Optional(type)
                        && (Present(choice.WhenTrue), Present(otherwise)) is (true, false) or (false, true)
                        && Unnegated(choice.Condition) is { Type.SpecialType: SpecialType.System_Boolean } test => (target, Source(test, cancellation)),
                    _ => default,
                }
                : default;
        bool Constructed(IMethodSymbol constructor, ISymbol member, ISymbol flag, bool initialized, CancellationToken cancellation)
            => constructor.DeclaringSyntaxReferences.Select(reference => reference.GetSyntax(cancellation)).OfType<ConstructorDeclarationSyntax>().All(declared
                => host.Operation(declared, cancellation) is { } body
                && (body.Descendants().Any(step => Repeated(step, cancellation) is var (kept, tested) && IsSame(kept, member) && IsSame(tested, flag))
                    || ((initialized || declared.Initializer.IsKind(SyntaxKind.ThisConstructorInitializer))
                        && !body.Descendants().Any(step => Assignment(step) is ( { } target, _) && (IsSame(target, member) || IsSame(target, flag))))));
        string remedy = package.Fin is null ? "a union with one case per result state" : "a `Fin<T>` or a union with one case per result state";
        return [new AnalyzerAction.Operation([OperationKind.SimpleAssignment, OperationKind.FieldInitializer, OperationKind.PropertyInitializer], (operation, analysis) => {
            if (Repeated(operation, analysis.CancellationToken) is ({ } member, { } flag)
                && member.ContainingType.InstanceConstructors.All(constructor
                    => Constructed(constructor, member, flag, operation is not ISimpleAssignmentOperation, analysis.CancellationToken)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.OptionalFailureField, operation.Syntax.GetLocation(), member.Name, flag.Name, remedy));
        })];
    }
}
