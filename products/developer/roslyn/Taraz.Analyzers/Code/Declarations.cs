using System.Collections.Frozen;
using System.Collections.Immutable;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleReaderAnalyzer() : RuleAnalyzer(Descriptors.s_singleReader, Descriptors.s_forwardingProperty, Descriptors.s_foldedMember, Descriptors.s_forwardingMethod) {
    private abstract record Sighting {
        private Sighting() { }

        internal sealed record Value(IOperation Body) : Sighting;

        internal sealed record Read(IOperation Site, ISymbol Reader) : Sighting;

        internal sealed record Pin : Sighting;

        internal sealed record Use(IPropertyReferenceOperation Access, INamedTypeSymbol Reader) : Sighting;
    }

    private static readonly ImmutableArray<Type> s_cells = [typeof(Lazy<>), typeof(ThreadLocal<>), typeof(AsyncLocal<>), typeof(StrongBox<>)];

    private static readonly ImmutableArray<string> s_channels = ["System.Threading.Channels.Channel`1", "System.Threading.Channels.Channel`2"];

    private static readonly ImmutableArray<Type> s_sets = [typeof(HashSet<>), typeof(FrozenSet<>), typeof(ImmutableHashSet<>)];

    private static readonly Regex s_word = new("[A-Z]?[a-z0-9]+|[A-Z]+(?![a-z])", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    protected override GeneratedCodeAnalysisFlags GeneratedCode => GeneratedCodeAnalysisFlags.Analyze;

    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<INamedTypeSymbol> cells = [.. s_cells.Select(types.Resolved).OfType<INamedTypeSymbol>(), .. types.Present(s_channels), .. LanguageExtTypes.For(compilation).Atoms];
        ImmutableArray<INamedTypeSymbol> sets = [.. s_sets.Select(types.Resolved).OfType<INamedTypeSymbol>()];
        INamedTypeSymbol? sequence = types.Resolved(typeof(Enumerable));
        ImmutableArray<IMethodSymbol> contains = [
            .. new[] { types.Resolved(typeof(ICollection<>)), types.GetOrCreateTypeByMetadataName("System.Collections.Generic.IReadOnlySet`1") }.Concat(sets)
                .SelectMany(static owner => Members(owner, nameof(ICollection<>.Contains))),
            .. new[] { sequence, types.GetOrCreateTypeByMetadataName("System.MemoryExtensions") }
                .SelectMany(static owner => Members(owner, nameof(Enumerable.Contains))).Where(static method => method.Parameters.Length is 2),
        ];
        ImmutableArray<IMethodSymbol> factories = [
            .. Members(types.Resolved(typeof(FrozenSet)), nameof(FrozenSet.ToFrozenSet)),
            .. Members(types.Resolved(typeof(ImmutableHashSet)), nameof(ImmutableHashSet.ToImmutableHashSet)),
            .. Members(sequence, "ToHashSet", nameof(Enumerable.ToArray)),
        ];
        static bool Candidate(ISymbol symbol)
            => symbol is { DeclaredAccessibility: Accessibility.Private, IsImplicitlyDeclared: false, ContainingType.IsExtension: false } && symbol.GetAttributes().IsEmpty && symbol switch {
                IFieldSymbol field => field.IsConst || field is { IsStatic: true, IsReadOnly: true },
                IPropertySymbol property => property is { IsIndexer: false, SetMethod: null, IsVirtual: false, IsAbstract: false, IsOverride: false, ReturnsByRef: false, ReturnsByRefReadonly: false }
                    && (property.IsStatic || !property.ContainingType.IsValueType),
                IMethodSymbol method => method is { MethodKind: MethodKind.Ordinary, IsExtern: false, IsVirtual: false, IsAbstract: false, IsOverride: false, IsExtensionMethod: false, IsPartialDefinition: false, PartialDefinitionPart: null, ReturnsByRef: false, ReturnsByRefReadonly: false }
                    && method.GetReturnTypeAttributes().IsEmpty && method.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, IsParams: false, HasExplicitDefaultValue: false } && parameter.GetAttributes().IsEmpty)
                    && (method.IsStatic || !method.ContainingType.IsValueType),
                _ => false,
            };
        static bool Shaped(SyntaxNode syntax)
            => syntax switch {
                VariableDeclaratorSyntax { Initializer: not null } or MethodDeclarationSyntax { ExpressionBody: not null } or MethodDeclarationSyntax { Body: not null } or PropertyDeclarationSyntax { ExpressionBody: not null } => true,
                PropertyDeclarationSyntax { AccessorList.Accessors: { Count: 1 } accessors } => accessors[0] is { RawKind: (int)SyntaxKind.GetAccessorDeclaration } and ({ ExpressionBody: not null } or { Body: not null }),
                _ => false,
            };
        ImmutableArray<IOperation> Elements(IOperation value)
            => Stripped(Chain(value, held => Stripped(held) is IInvocationOperation { Instance: null, Arguments: { IsEmpty: false } arguments, TargetMethod: { } method } && Among(method, factories)
                && arguments[0].Value is { Syntax.Parent: MemberAccessExpressionSyntax } source
                && arguments.Skip(1).All(static argument => argument.Value.ConstantValue is { HasValue: true, Value: null }) ? source : null).Last()) switch {
                    ICollectionExpressionOperation collection => collection.Elements,
                    IArrayCreationOperation { Initializer: { } initializer } => initializer.ElementValues,
                    IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: { } initializer } when initializer.Initializers.All(static added => added is IInvocationOperation { Arguments.Length: 1 }) =>
                        [.. initializer.Initializers.OfType<IInvocationOperation>().Select(static added => added.Arguments[0].Value)],
                    _ => [],
                };
        bool Listed(IFieldSymbol field, IOperation value)
            => !field.IsConst && Elements(value) is { IsEmpty: false } elements && elements.All(static element => element.ConstantValue.HasValue)
            && (Stripped(value).Type is IArrayTypeSymbol || Among(Stripped(value).Type, sets));
        static bool Literal(IFieldSymbol field, IOperation value)
            => value is ILiteralOperation or IUnaryOperation { Operand: ILiteralOperation } or IFieldReferenceOperation { Field.IsConst: true } && SymbolEqualityComparer.Default.Equals(value.Type, field.Type);
        static ImmutableHashSet<string> Words(string name) => [with(StringComparer.Ordinal), .. s_word.Matches(name).Cast<Match>().Select(static word => word.Value.ToUpperInvariant())];
        static string? Naming(IOperation read, ImmutableHashSet<ISymbol> candidates)
            => Consumer(read) switch {
                IArgumentOperation { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter } when !candidates.Contains(parameter.ContainingSymbol.OriginalDefinition) => parameter.Name,
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declarator } => declarator.Symbol.Name,
                IFieldInitializerOperation { InitializedFields: { Length: 1 } fields } => fields[0].Name,
                IPropertyInitializerOperation { InitializedProperties: { Length: 1 } properties } => properties[0].Name,
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation target, Parent: IObjectOrCollectionInitializerOperation or IAnonymousObjectCreationOperation } assignment when Stripped(assignment.Value) == read =>
                    target.Member.Name,
                _ => null,
            };
        bool Contained(IOperation read)
            => Consumer(read) switch {
                IInvocationOperation { TargetMethod: { } method, Instance: not null, Arguments.Length: 1 } => Among(method, contains),
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { TargetMethod: { } method, Arguments.Length: 2 } } => Among(method, contains),
                _ => false,
            };
        static bool Targeted(IOperation value)
            => Stripped(value) switch {
                ICollectionExpressionOperation or IDefaultValueOperation or IAnonymousFunctionOperation or IDelegateCreationOperation or IThrowOperation
                    or ILiteralOperation { ConstantValue: { HasValue: true, Value: null } } or IObjectCreationOperation { Syntax: ImplicitObjectCreationExpressionSyntax }
                    or IConditionalOperation { WhenFalse: null } => true,
                IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } => Targeted(chosen) || Targeted(otherwise),
                ISwitchExpressionOperation switched => switched.Arms.Any(static arm => Targeted(arm.Value)),
                _ => false,
            };
        static bool Pure(IOperation value)
            => !value.DescendantsAndSelf().Any(static held => held is IInvocationOperation or IObjectCreationOperation or ITypeParameterObjectCreationOperation or IAnonymousObjectCreationOperation
                or IArrayCreationOperation or ICollectionExpressionOperation or IAssignmentOperation or IIncrementOrDecrementOperation or IAwaitOperation or IAnonymousFunctionOperation
                or IDelegateCreationOperation or IThrowOperation or IDynamicInvocationOperation or IDynamicMemberReferenceOperation or IDynamicIndexerAccessOperation
                or IArrayElementReferenceOperation
                or IPropertyReferenceOperation or IEventReferenceOperation or IFieldReferenceOperation { ConstantValue.HasValue: false }
                or IConversionOperation { OperatorMethod: not null } or IConversionOperation { IsImplicit: false, IsTryCast: false }
                or IUnaryOperation { OperatorMethod: not null } or IUnaryOperation { IsChecked: true }
                or IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { IsChecked: true }
                or IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder });
        static bool Deferred(SyntaxNode node, SyntaxNode root)
            => node.AncestorsAndSelf().TakeWhile(held => held != root).Any(static held => held.Parent switch {
                ConditionalExpressionSyntax conditional => conditional.Condition != held,
                BinaryExpressionSyntax binary => binary.Right == held && binary.Kind() is SyntaxKind.LogicalAndExpression or SyntaxKind.LogicalOrExpression or SyntaxKind.CoalesceExpression,
                ConditionalAccessExpressionSyntax access => access.WhenNotNull == held,
                IfStatementSyntax branch => branch.Condition != held,
                CommonForEachStatementSyntax each => each.Expression != held,
                SwitchExpressionArmSyntax or AnonymousFunctionExpressionSyntax or QueryExpressionSyntax or ForStatementSyntax or WhileStatementSyntax or DoStatementSyntax
                    or SwitchSectionSyntax or CatchClauseSyntax or LocalFunctionStatementSyntax => true,
                _ => false,
            });
        static bool Unsafe(SyntaxNode node)
            => node.AncestorsAndSelf().Any(static held => held is UnsafeStatementSyntax || (held is MemberDeclarationSyntax member && member.Modifiers.Any(SyntaxKind.UnsafeKeyword)));
        static bool Grouped(IOperation reference)
            => Ancestor<ISymbolInitializerOperation>(reference, static _ => true) is { } initializer
            && initializer.Descendants().OfType<IMethodReferenceOperation>().Select(static group => group.Method.OriginalDefinition).Distinct(SymbolEqualityComparer.Default).Skip(1).Any();
        static string Named(ISymbol symbol)
            => symbol is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } constructor ? constructor.ContainingType.Name : Member(symbol).Name;
        static bool Once(IOperation read)
            => !Inside<IAnonymousFunctionOperation>(read) && Ancestor<ISymbolInitializerOperation>(read, static _ => true) switch {
                IFieldInitializerOperation initializer => initializer.InitializedFields.All(static field => field.IsStatic),
                IPropertyInitializerOperation initializer => initializer.InitializedProperties.All(static property => property.IsStatic),
                _ => false,
            };
        static bool Free(SyntaxNode moved, ImmutableHashSet<string> bound, ImmutableHashSet<string> local)
            => !Referenced(moved).Any(used => !bound.Contains(used.Identifier.ValueText) && local.Contains(used.Identifier.ValueText));
        bool closed = Marked(compilation.Assembly, types.Resolved(typeof(InternalsVisibleToAttribute))) is null;
        bool Hidden(ISymbol symbol)
            => Containers(symbol).TakeWhile(static held => held is not INamespaceSymbol).Any(held => held.DeclaredAccessibility is Accessibility.Private
                || (closed && held.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal));
        INamedTypeSymbol? captioned = types.Resolved(typeof(CallerArgumentExpressionAttribute));
        ImmutableArray<INamedTypeSymbol> callerInfo = [.. new[] { typeof(CallerMemberNameAttribute), typeof(CallerLineNumberAttribute), typeof(CallerFilePathAttribute) }
            .Select(types.Resolved).OfType<INamedTypeSymbol>()];
        bool UsesCallerInfo(IOperation body) => body.DescendantsAndSelf().OfType<IArgumentOperation>()
            .Any(argument => argument is { ArgumentKind: ArgumentKind.DefaultValue, Parameter: { } parameter }
                && parameter.GetAttributes().Any(mark => Among(mark.AttributeClass, callerInfo)));
        bool Checked(SyntaxNode node) => node.Ancestors().FirstOrDefault(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax) switch {
            { RawKind: (int)SyntaxKind.CheckedExpression or (int)SyntaxKind.CheckedStatement } => true,
            { } => false,
            _ => compilation.Options.CheckOverflow,
        };
        INamedTypeSymbol? expression = types.Resolved(typeof(Expression<>));
        bool Folding(ISymbol symbol, IMethodSymbol? entry)
            => symbol is { IsImplicitlyDeclared: false, IsVirtual: false, IsAbstract: false, IsOverride: false, ContainingType: { IsExtension: false, IsAnonymousType: false, TypeKind: not TypeKind.Enum } owner } && symbol.GetAttributes().IsEmpty
            && Hidden(symbol)
            && !owner.AllInterfaces.SelectMany(static face => face.GetMembers()).Any(member => Same(owner.FindImplementationForInterfaceMember(member), symbol))
            && symbol switch {
                IFieldSymbol field => field.IsConst || field is { IsStatic: true, IsReadOnly: true },
                IPropertySymbol property => property is { IsIndexer: false, IsPartialDefinition: false, PartialDefinitionPart: null, ExplicitInterfaceImplementations.IsEmpty: true }
                    && !owner.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property)),
                IMethodSymbol method => method is { MethodKind: MethodKind.Ordinary, IsAsync: false, IsPartialDefinition: false, PartialDefinitionPart: null, ExplicitInterfaceImplementations.IsEmpty: true }
                    && method.Parameters.All(static parameter => parameter.RefKind is RefKind.None && parameter.GetAttributes().IsEmpty)
                    && !Same(method, entry),
                _ => false,
            };
        static ImmutableArray<ISymbol> Mentioned(SymbolInfo info) => info.Symbol is { } found ? [found] : info.CandidateSymbols;
        IEnumerable<(ISymbol Key, Sighting Seen)> Sight(IOperation operation, OperationAnalysisContext analysis)
            => (operation, Target(operation)) switch {
                (INameOfOperation { SemanticModel: { } model } name, _) => Mentioned(model.GetSymbolInfo(name.Argument.Syntax, analysis.CancellationToken))
                    .Select(static symbol => (symbol.OriginalDefinition, (Sighting)new Sighting.Pin())),
                (_, { } referenced) => Observed(operation, (referenced is IMethodSymbol { ReducedFrom: { } reduced } ? reduced : referenced).OriginalDefinition, analysis),
                _ => [],
            };
        IEnumerable<(ISymbol Key, Sighting Seen)> Observed(IOperation operation, ISymbol target, OperationAnalysisContext analysis)
            => analysis.IsGeneratedCode
                ? [(Member(target), new Sighting.Pin())]
                : [
                    .. operation is IPropertyReferenceOperation read && Hidden(read.Property) && analysis.ContainingSymbol.ContainingType is { } containing
                        ? [(read.Property.OriginalDefinition, new Sighting.Use(read, containing))]
                        : Enumerable.Empty<(ISymbol, Sighting)>(),
                    .. Candidate(target) || (target.DeclaredAccessibility is not Accessibility.Private && Sourced(target))
                        ? [(Member(target), new Sighting.Read(operation, Member(Enclosing(analysis.ContainingSymbol))))]
                        : Enumerable.Empty<(ISymbol, Sighting)>(),
                ];
        IEnumerable<(ISymbol Key, Sighting Seen)> Survey(OperationBlockAnalysisContext block)
            => !block.IsGeneratedCode && block.OperationBlocks is [var root] && block.OwningSymbol is not IMethodSymbol { MethodKind: MethodKind.PropertySet }
                ? [(Member(block.OwningSymbol), new Sighting.Value(root))]
                : [];
        return [new Rule.Census<Sighting>([OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.MethodReference, OperationKind.NameOf], Sight, Survey, (ledger, end) => {
            Sighting.Read? OnceRead(ISymbol member) => ledger.Cases<Sighting.Read>(member).Take(2).ToImmutableArray() is [var read] ? read : null;
            IOperation? Held(ISymbol member) => ledger.Cases<Sighting.Value>(member).LastOrDefault()?.Body;
            bool Pin(ISymbol member) => ledger.Cases<Sighting.Pin>(member).Any();
            ImmutableDictionary<IPropertySymbol, IOperation> forwards = ledger.Seen.Keys.OfType<IPropertySymbol>()
                .SelectMany(property => Expressed(Held(property)) is { } returned && Forwarding(property, returned, cells, end.CancellationToken)
                    ? [new KeyValuePair<IPropertySymbol, IOperation>(property, returned)]
                    : Enumerable.Empty<KeyValuePair<IPropertySymbol, IOperation>>())
                .ToImmutableDictionary(SymbolEqualityComparer.Default);
            IOperation? Valued(ISymbol member)
                => (Held(member), member.DeclaredAccessibility) switch {
                    ({ } root, not Accessibility.Private) => root,
                    ({ } root, _) when Candidate(member) && !(member is IPropertySymbol property && forwards.ContainsKey(property))
                        && member.DeclaringSyntaxReferences is [var declared] && Shaped(declared.GetSyntax(end.CancellationToken)) => Expressed(root),
                    _ => null,
                };
            IMethodSymbol? entry = end.Compilation.GetEntryPoint(end.CancellationToken);
            ImmutableArray<(ISymbol Member, Diagnostic Found)> methods = [
                .. from method in ledger.Seen.Keys.OfType<IMethodSymbol>()
                   where method is { IsStatic: true, MethodKind: MethodKind.Ordinary, ReturnsByRef: false, ReturnsByRefReadonly: false, ContainingType.StaticConstructors.IsEmpty: true }
                   let call = Expressed(Held(method)) as IInvocationOperation
                   where call is { Instance: null, TargetMethod: { MethodKind: MethodKind.Ordinary, IsExtensionMethod: false, ContainingType.IsGenericType: false } } && !Pin(method)
                   let target = call.TargetMethod
                   where !Same(target.ContainingType, method.ContainingType) && method.Arity == target.Arity
                       && SymbolEqualityComparer.IncludeNullability.Equals(method.ReturnType, target.ReturnType)
                       && method.ReturnNullableAnnotation == target.ReturnNullableAnnotation
                       && method.GetReturnTypeAttributes().IsEmpty && target.GetReturnTypeAttributes().IsEmpty
                       && method.TypeParameters.Zip(target.TypeArguments, static (parameter, supplied) => SymbolEqualityComparer.Default.Equals(parameter, supplied)).All(static same => same)
                       && call.Arguments.Length == method.Parameters.Length
                       && call.Arguments.All(static argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { RefKind: RefKind.None } parameter, Value: IParameterReferenceOperation source }
                           && parameter.Ordinal == source.Parameter.Ordinal && !source.Parameter.IsParams && !source.Parameter.HasExplicitDefaultValue
                           && parameter.GetAttributes().IsEmpty && parameter.NullableAnnotation == source.Parameter.NullableAnnotation
                           && SymbolEqualityComparer.IncludeNullability.Equals(parameter.Type, source.Parameter.Type))
                       && Folding(method, entry)
                   let reads = ledger.Cases<Sighting.Read>(method).ToImmutableArray()
                   where !reads.IsEmpty && reads.All(read => read.Site is IInvocationOperation invocation
                       && !CapturesText(invocation, captioned) && Ancestor<IConversionOperation>(invocation, conversion => Same(conversion.Type, expression)) is null
                       && Rebound(invocation, target))
                       && !ControlFlow.Trace<IMethodSymbol, bool>([target.OriginalDefinition], next =>
                           Same(next, method) ? ([], [true])
                           : Expressed(Held(next)) is IInvocationOperation { TargetMethod: { } destination } ? ([destination.OriginalDefinition], [])
                           : ([], []), depthFirst: true, end.CancellationToken).Any()
                   select ((ISymbol)method, Diagnostic.Create(Descriptors.s_forwardingMethod, method.Locations[0], Label(method), Label(target))),
            ];
            ImmutableHashSet<ISymbol> methodForwards = [with(SymbolEqualityComparer.Default), .. methods.Select(static found => found.Member)];
            ImmutableHashSet<ISymbol> candidates = ImmutableHashSet.CreateRange(SymbolEqualityComparer.Default,
                ledger.Seen.Keys.Where(member => !methodForwards.Contains(member) && Candidate(member) && Valued(member) is not null && OnceRead(member) is not null));
            static bool Mutated(IOperation value)
                => Chain(value, static part => part.Type is { IsReferenceType: false }
                    && part.Parent is IFieldReferenceOperation { Instance: var receiver } field && receiver == part ? field : null)
                    .Any(static part => Written(part) || (part.Type is { IsReferenceType: false } && part.Parent switch {
                        IInvocationOperation { Instance: var receiver, TargetMethod.IsReadOnly: false } => receiver == part,
                        IPropertyReferenceOperation { Instance: var receiver } property => receiver == part
                            && (Written(property) || property.Property.GetMethod is { IsReadOnly: false }),
                        _ => false,
                    }));
            static bool Unchanged(ILookup<ISymbol?, IOperation> used, IOperation value, IOperation passed, ISymbol? parameter)
                => !used[parameter].Any(Mutated) && (passed.ConstantValue.HasValue
                    || (passed.Syntax is IdentifierNameSyntax && Variable(passed) is { } held and not IParameterSymbol { RefKind: not RefKind.None } && !Root(passed).DescendantsAndSelf().Any(use => Same(Variable(use), held) && Mutated(use)))
                    || (used[parameter].Take(2).ToImmutableArray() is { Length: 1 } uses && !Deferred(uses[0].Syntax, value.Syntax) && Pure(passed) && Pure(value)));
            bool Passed(IOperation value, IOperation? instance, ImmutableArray<IArgumentOperation> arguments)
                => value.DescendantsAndSelf().Where(static held => held is IParameterReferenceOperation or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance })
                    .ToLookup(static held => Variable(held)?.OriginalDefinition, SymbolEqualityComparer.Default) is var used
                && (instance is null or IInstanceReferenceOperation || Unchanged(used, value, instance, parameter: null))
                && ((instance is null or IInstanceReferenceOperation && arguments.All(static argument => argument.Value.Syntax is IdentifierNameSyntax name && string.Equals(name.Identifier.ValueText, argument.Parameter?.Name, StringComparison.Ordinal)))
                    || !(from call in value.DescendantsAndSelf().OfType<IInvocationOperation>()
                         from supplied in call.Arguments
                         where supplied.ArgumentKind is ArgumentKind.DefaultValue
                         from mark in supplied.Parameter?.GetAttributes() ?? []
                         where Same(mark.AttributeClass, captioned) && mark.ConstructorArguments.Length is 1
                         from shown in call.Arguments
                         where string.Equals(shown.Parameter?.Name, mark.ConstructorArguments[0].Value as string, StringComparison.Ordinal)
                         from held in shown.Value.DescendantsAndSelf()
                         where held is IInstanceReferenceOperation { IsImplicit: true } or IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: not (MethodKind.AnonymousFunction or MethodKind.LocalFunction) } }
                         select held).Any())
                && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter, Value: var passed } && passed is not IConversionOperation { IsImplicit: true }
                    && Unchanged(used, value, passed, parameter.OriginalDefinition));
            bool Substituted(IOperation value, ImmutableHashSet<string> local, ImmutableArray<IParameterSymbol> parameters, ImmutableArray<IArgumentOperation> arguments)
                => value is not IConversionOperation { IsImplicit: true } && !Targeted(value)
                && parameters.Select(static parameter => parameter.Name).ToImmutableHashSet(StringComparer.Ordinal) is var names && Free(value.Syntax, names, local)
                && value.Syntax.SyntaxTree.GetLineSpan(value.Syntax.Span, end.CancellationToken) is var lines && lines.StartLinePosition.Line == lines.EndLinePosition.Line
                && !value.DescendantsAndSelf().OfType<INameOfOperation>().Any()
                && arguments.SelectMany(static argument => Referenced(argument.Syntax)).Select(static name => name.Identifier.ValueText).ToImmutableHashSet(StringComparer.Ordinal) is var passed
                && !Bound(value.Syntax).Any(name => names.Contains(name) || local.Contains(name) || passed.Contains(name))
                && Passed(value, instance: null, arguments);
            bool Worded(ISymbol member, IOperation value, IOperation named)
                => Words(member.Name).IsSubsetOf(value.Syntax.DescendantTokens().Where(static token => token.IsKind(SyntaxKind.IdentifierToken)).Select(static token => token.ValueText)
                    .Prepend(Naming(named, candidates)).OfType<string>().SelectMany(static text => Words(text)));
            bool Inlined(ISymbol member, IOperation value, IOperation read, ISymbol reader)
                => read.Syntax.SyntaxTree == value.Syntax.SyntaxTree && Same(reader.ContainingType, member.ContainingType) && !Inside<IAttributeOperation>(read)
                && !CapturesText(read, captioned) && !UsesCallerInfo(value)
                && Ancestor<IConversionOperation>(read, conversion => Same(conversion.Type, expression)) is null
                && (Checked(read.Syntax) == Checked(value.Syntax) || !value.DescendantsAndSelf().Any(static part =>
                    part is IBinaryOperation or IUnaryOperation or IConversionOperation or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
                && (!Unsafe(value.Syntax) || Unsafe(read.Syntax)) && read.Syntax.FirstAncestorOrSelf<MemberDeclarationSyntax>() is { } site
                && (read switch { IMemberReferenceOperation reference => reference.Instance, IInvocationOperation call => call.Instance, _ => null }) is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                && ImmutableHashSet.CreateRange(StringComparer.Ordinal, Bound(site).Append("value")) is var local
                && (member, read) switch {
                    (IFieldSymbol field, _) when Listed(field, value) => Contained(read) && Free(value.Syntax, [with(StringComparer.Ordinal)], local),
                    (IFieldSymbol field, _) => Literal(field, value) && Naming(read, candidates) is { } name && Words(field.Name).IsSubsetOf(Words(name)) && Free(value.Syntax, [with(StringComparer.Ordinal)], local),
                    (IPropertySymbol, IPropertyReferenceOperation) => Worded(member, value, read) && Substituted(value, local, [], []),
                    (IMethodSymbol { IsAsync: true } method, IInvocationOperation call) => Consumer(call) is IAwaitOperation awaited && Stripped(value) is IAwaitOperation
                        && Worded(member, value, awaited) && Substituted(value, local, method.Parameters, call.Arguments),
                    (IMethodSymbol method, IInvocationOperation call) => Worded(member, value, read) && Substituted(value, local, method.Parameters, call.Arguments),
                    (IMethodSymbol { IsAsync: false, TypeParameters.IsEmpty: true } method, IMethodReferenceOperation { Parent: IDelegateCreationOperation creation } group) when !Grouped(group) =>
                        Worded(member, value, creation) && Substituted(value, local, method.Parameters, []),
                    _ => false,
                };
            ISymbol? Reader(ISymbol member)
                => (candidates.Contains(member) || !Candidate(member)) ? OnceRead(member)?.Reader : null;
            bool Cyclic(ISymbol member)
                => ControlFlow.Trace<ISymbol, bool>([member], current => Reader(current) switch {
                    { } next when Same(next, member) => ([], [true]),
                    { } next => ([next], []),
                    null => ([], []),
                }, depthFirst: true, end.CancellationToken).Any();
            ImmutableArray<(ISymbol Member, Diagnostic Found)> single = [
                .. from member in candidates
                   let read = OnceRead(member)
                   where read is not null && !Pin(member) && Valued(member) is { } value && !Cyclic(member)
                       && Inlined(member, value, read.Site, read.Reader)
                   select (member, Diagnostic.Create(Descriptors.s_singleReader, member.Locations[0], [read.Site.Syntax.GetLocation()], member.Name, Named(read.Reader))),
            ];
            static bool Public(ISymbol symbol, INamedTypeSymbol owner)
                => symbol switch {
                    _ when symbol is ITypeParameterSymbol or IDynamicTypeSymbol || SymbolEqualityComparer.Default.Equals(symbol, owner) => true,
                    IArrayTypeSymbol array => Public(array.ElementType, owner),
                    IErrorTypeSymbol or { DeclaredAccessibility: not Accessibility.Public } or IPropertySymbol { GetMethod: null } => false,
                    { ContainingType: { } containing } when !Public(containing, owner) => false,
                    INamedTypeSymbol type => type.TypeArguments.All(argument => Public(argument, owner)),
                    IMethodSymbol method => method.TypeArguments.All(argument => Public(argument, owner)),
                    IPropertySymbol { GetMethod: { } getter } => Public(getter, owner),
                    _ => true,
                };
            static bool Binds(Sighting.Use use, ISymbol symbol, SyntaxNode syntax)
                => syntax is ExpressionSyntax expression && use.Access.SemanticModel is { } model
                && model.GetSpeculativeSymbolInfo(use.Access.Syntax.SpanStart, expression, SpeculativeBindingOption.BindAsExpression) is var binding
                && (SymbolEqualityComparer.Default.Equals(binding.Symbol, symbol)
                    || (symbol is IMethodSymbol && binding.CandidateReason is CandidateReason.MemberGroup && binding.CandidateSymbols.Contains(symbol, SymbolEqualityComparer.Default)));
            bool Visible(IPropertySymbol property, Sighting.Use use, ImmutableArray<IMemberReferenceOperation> members, ImmutableArray<IParameterReferenceOperation> parameters)
                => (SymbolEqualityComparer.Default.Equals(use.Reader, property.ContainingType)
                    && use.Access.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) is var own
                && parameters.All(parameter => own && Binds(use, parameter.Parameter, parameter.Syntax))
                && members.All(member => end.Compilation.IsSymbolAccessibleWithin(member.Member, use.Reader, member.Instance?.Type)
                    && (member is not IPropertyReferenceOperation getter || (getter.Property.GetMethod is { } method && end.Compilation.IsSymbolAccessibleWithin(method, use.Reader, getter.Instance?.Type)))
                    && (!own || member.Instance is not (null or IInstanceReferenceOperation) || Binds(use, member.Member, member.Syntax)));
            static bool Invoked(Sighting.Use use, IMethodReferenceOperation reference)
                => use.Access.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                && Consumer(use.Access) is IInvocationOperation { TargetMethod: { MethodKind: MethodKind.DelegateInvoke } invoke, Syntax: InvocationExpressionSyntax call, SemanticModel: { } model }
                && reference.Syntax is ExpressionSyntax method
                && SymbolEqualityComparer.IncludeNullability.Equals(reference.Method.ReturnType, invoke.ReturnType)
                && reference.Method.Parameters.Length == invoke.Parameters.Length
                && reference.Method.Parameters.Zip(invoke.Parameters, static (target, source) =>
                    target.RefKind == source.RefKind && SymbolEqualityComparer.IncludeNullability.Equals(target.Type, source.Type)).All(static same => same)
                && SymbolEqualityComparer.IncludeNullability.Equals(reference.Method,
                    model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(method), SpeculativeBindingOption.BindAsExpression).Symbol);
            bool Readable(IPropertySymbol property, IOperation value)
                => value.DescendantsAndSelf().OfType<IMemberReferenceOperation>().ToImmutableArray() is var members
                && value.DescendantsAndSelf().OfType<IParameterReferenceOperation>().Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor })
                    .ToImmutableArray() is var parameters
                && ((value is not IDelegateCreationOperation && property.DeclaredAccessibility is not Accessibility.Private && parameters.IsEmpty
                        && members.All(member => Public(member.Member, property.ContainingType)))
                    || (Hidden(property) && !Pin(property.OriginalDefinition) && ledger.Cases<Sighting.Use>(property.OriginalDefinition).ToImmutableArray() is { IsEmpty: false } held
                        && held.All(use => Visible(property, use, members, parameters)
                            && (value is not IDelegateCreationOperation { Target: IMethodReferenceOperation method } || Invoked(use, method)))));
            ImmutableArray<(ISymbol Member, Diagnostic Found)> forwarded = [
                .. from forward in forwards
                   where Readable(forward.Key, forward.Value)
                   select ((ISymbol)forward.Key, Diagnostic.Create(Descriptors.s_forwardingProperty, forward.Key.Locations[0], forward.Key.Name, forward.Value.Syntax)),
            ];
            ImmutableHashSet<ISymbol> reported = [with(SymbolEqualityComparer.Default), .. methodForwards, .. single.Select(static held => held.Member), .. forwarded.Select(static held => held.Member)];
            bool Accessible(IOperation body, ISymbol member, INamedTypeSymbol within)
                => body.DescendantsAndSelf().SelectMany(static held => new[] { Target(held), Variable(held), held.Type }).OfType<ISymbol>()
                    .All(used => (used is not IParameterSymbol { ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } || Same(within, member.ContainingType))
                        && (used.ContainingSymbol is not INamedTypeSymbol || end.Compilation.IsSymbolAccessibleWithin(used, within)));
            return [
                .. single.Select(static held => held.Found),
                .. forwarded.Select(static held => held.Found),
                .. methods.Select(static held => held.Found),
                .. from member in ledger.Seen.Keys.Where(static member => !Candidate(member))
                   let read = OnceRead(member)
                   where read is not null
                   let site = read.Site
                   let reader = read.Reader
                   let instance = site switch { IInvocationOperation call => call.Instance, IMemberReferenceOperation reference => reference.Instance, _ => null }
                   let arguments = site is IInvocationOperation invoked ? invoked.Arguments : []
                   where Folding(member, entry) && !Pin(member) && !reported.Contains(member) && !methodForwards.Contains(reader) && reader.ContainingType is not null
                       && member.DeclaringSyntaxReferences is [{ SyntaxTree: var tree }] && Valued(member) is { } body && !Cyclic(member)
                       && (!end.Options.AnalyzerConfigOptionsProvider.GetOptions(tree).TryGetValue("build_metadata.Compile.Link", out string? link) || string.IsNullOrEmpty(link))
                       && (member is not IFieldSymbol { IsConst: false } || Once(site) || (body is IFieldInitializerOperation { Value.ConstantValue.HasValue: true }))
                       && !CapturesText(site, captioned) && !UsesCallerInfo(body)
                       && ((arguments.IsEmpty && instance is null or IInstanceReferenceOperation) || Passed(body, instance, arguments))
                       && Accessible(body, member, reader.ContainingType)
                   select Diagnostic.Create(Descriptors.s_foldedMember, member.Locations[0], [site.Syntax.GetLocation()], $"{member.ContainingType.Name}.{member.Name}", $"{reader.ContainingType.Name}.{Named(reader)}"),
            ];
        })];
    }

    // --- [BODIES]

    private static IOperation? Expressed(IOperation? block)
        => block switch {
            IFieldInitializerOperation { Value: var value } => value,
            IMethodBodyOperation { BlockBody: { } body } => Expressed(body),
            IMethodBodyOperation { BlockBody: null, ExpressionBody: { } body } => Expressed(body),
            IBlockOperation { Operations: { Length: 1 } held } when held[0] is IReturnOperation { ReturnedValue: { } value } => value,
            IBlockOperation { Operations: { IsEmpty: false } held } when held[0] is IExpressionStatementOperation { Operation: var value } && held.Skip(1).All(static rest => rest.IsImplicit) => value,
            _ => null,
        };

    // --- [SCOPES]

    private static IEnumerable<string> Bound(SyntaxNode node)
        => node.DescendantNodesAndSelf().Select(static declared => declared switch {
            ParameterSyntax parameter => parameter.Identifier,
            VariableDeclaratorSyntax variable => variable.Identifier,
            SingleVariableDesignationSyntax designation => designation.Identifier,
            LocalFunctionStatementSyntax local => local.Identifier,
            ForEachStatementSyntax each => each.Identifier,
            CatchDeclarationSyntax caught => caught.Identifier,
            FromClauseSyntax range => range.Identifier,
            LetClauseSyntax range => range.Identifier,
            JoinClauseSyntax range => range.Identifier,
            JoinIntoClauseSyntax range => range.Identifier,
            QueryContinuationSyntax range => range.Identifier,
            TypeParameterSyntax parameter => parameter.Identifier,
            _ => default,
        }).Where(static token => !token.IsKind(SyntaxKind.None)).Select(static token => token.ValueText);

    private static IEnumerable<IdentifierNameSyntax> Referenced(SyntaxNode node) {
        ImmutableHashSet<string> own = [with(StringComparer.Ordinal), .. Bound(node)];
        return node.DescendantNodesAndSelf().OfType<IdentifierNameSyntax>().Where(used => !own.Contains(used.Identifier.ValueText)
            && used.Parent switch { MemberAccessExpressionSyntax access => access.Name != used, MemberBindingExpressionSyntax or NameColonSyntax or NameEqualsSyntax => false, _ => true });
    }

    // --- [FORWARDS]

    private static bool Rebound(IInvocationOperation invocation, IMethodSymbol target)
        => invocation.Syntax is InvocationExpressionSyntax call && invocation.SemanticModel is { } model
        && (call.Expression switch { MemberAccessExpressionSyntax access => access.Name, SimpleNameSyntax simple => simple, _ => null }) is { } name
        && SyntaxFactory.ParseToken($"@{target.Name}") is var identifier
        && SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression,
            SyntaxFactory.ParseExpression(target.ContainingType.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat)),
            name is GenericNameSyntax generic ? generic.WithIdentifier(identifier) : SyntaxFactory.IdentifierName(identifier)) is var qualified
        && model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(qualified), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bound
        && Same(bound, target)
        && SymbolEqualityComparer.IncludeNullability.Equals(bound.ContainingType, target.ContainingType)
        && bound.TypeArguments.Zip(invocation.TargetMethod.TypeArguments,
            static (actual, expected) => SymbolEqualityComparer.IncludeNullability.Equals(actual, expected)).All(static same => same);

    private static bool Forwarding(IPropertySymbol property, IOperation returned, ImmutableArray<INamedTypeSymbol> cells, CancellationToken token) {
        bool Rooted(IOperation value)
            => Chain(value, static held => held switch {
                IConditionalAccessInstanceOperation conditional => Ancestor<IConditionalAccessOperation>(conditional, outer => outer.Operation.Syntax == conditional.Syntax)?.Operation,
                IMemberReferenceOperation { Instance: { } instance and not IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } => instance,
                _ => null,
            }).Last() switch {
                IMemberReferenceOperation { Instance: null } member => member.Member.IsStatic && (!Same(member.Member.ContainingType, property.ContainingType) || !Among(member.Type, cells)),
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member => !Among(member.Type, cells),
                IParameterReferenceOperation parameter => parameter.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor } constructor
                    && Same(constructor.ContainingType, property.ContainingType) && !Among(parameter.Type, cells),
                _ => false,
            };
        bool Parameter(IOperation value, int ordinal) => value is IParameterReferenceOperation parameter
            && Same(Member(parameter.Parameter.ContainingSymbol), property) && parameter.Parameter.Ordinal == ordinal;
        bool Indexed(ImmutableArray<IArgumentOperation> arguments) => arguments.Length == property.Parameters.Length
            && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter } && Parameter(argument.Value, parameter.Ordinal));
        return property is { SetMethod: null, IsVirtual: false, IsAbstract: false, IsOverride: false, IsExtern: false, IsPartialDefinition: false, PartialDefinitionPart: null, ReturnsByRef: false, ReturnsByRefReadonly: false }
            && property.GetAttributes().IsEmpty && property.GetMethod is { } getter && getter.GetAttributes().IsEmpty && getter.GetReturnTypeAttributes().IsEmpty
            && !property.DeclaringSyntaxReferences.Any(declared => declared.GetSyntax(token) is BasePropertyDeclarationSyntax syntax && syntax.Modifiers.Any(SyntaxKind.NewKeyword))
            && !property.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers()).OfType<IPropertySymbol>()
                .Any(member => Same(property.ContainingType.FindImplementationForInterfaceMember(member), property))
            && Chain(returned is IDelegateCreationOperation { IsImplicit: true } creation ? creation.Target : returned, static held => (held as IConditionalAccessOperation)?.WhenNotNull)
                .ToImmutableArray() is var chain && chain.OfType<IConditionalAccessOperation>().All(access => Rooted(access.Operation))
            && chain.Last() switch {
                IPropertyReferenceOperation { Instance: { } instance, Property.IsIndexer: true } indexer => Rooted(instance) && Indexed(indexer.Arguments),
                IArrayElementReferenceOperation element => Rooted(element.ArrayReference) && element.Indices.Length == property.Parameters.Length
                    && element.Indices.Select(Parameter).All(static same => same),
                IMemberReferenceOperation member when member is IFieldReferenceOperation or IPropertyReferenceOperation or IMethodReferenceOperation => member.Instance is { } instance
                    ? Rooted(instance) : member.Member.IsStatic && !Same(member.Member.ContainingType, property.ContainingType),
                _ => false,
            };
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueFactoryOverloadAnalyzer() : RuleAnalyzer(Descriptors.s_valueFactoryOverload) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation)
        => [new SymbolRule([SymbolKind.NamedType], static (symbol, _) =>
            symbol is INamedTypeSymbol owner
                ? from named in owner.GetMembers().OfType<IMethodSymbol>()
                      .Where(static method => !method.TypeParameters.IsEmpty && !method.IsImplicitlyDeclared && !method.IsOverride && method.ExplicitInterfaceImplementations.IsEmpty)
                      .GroupBy(static method => method.Name, StringComparer.Ordinal)
                  where named.Skip(1).Any()
                  let set = named.Where(static method => !method.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers()).Any(member => Implements(method, member))).ToImmutableArray()
                  where set.Length > 1
                  from value in set
                  from pair in (
                      from held in value.Parameters
                      from type in held is { RefKind: RefKind.None or RefKind.In, Type: ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } generic } ? [generic] : Enumerable.Empty<ITypeParameterSymbol>()
                      where value.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && Delegates(other, type))
                      from factory in set
                      where value.IsStatic == factory.IsStatic && value.Arity == factory.Arity && value.Parameters.Length == factory.Parameters.Length
                          && factory.Construct([.. value.TypeParameters]) is var substituted
                          && factory.Parameters[held.Ordinal] is { RefKind: RefKind.None or RefKind.In,
                              Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters.IsEmpty: true, ReturnsByRef: false, ReturnsByRefReadonly: false,
                                  ReturnType: ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } made } } }
                          && made.Ordinal == type.Ordinal
                          && factory.Parameters.Any(other => other.Ordinal != held.Ordinal && Delegates(other, made))
                          && SymbolEqualityComparer.Default.Equals(value.ReturnType, substituted.ReturnType)
                          && value.Parameters.Zip(substituted.Parameters, (left, right) => left.Ordinal == held.Ordinal
                              || (left.RefKind == right.RefKind && SymbolEqualityComparer.Default.Equals(left.Type, right.Type))).All(static same => same)
                      select (Held: held, Made: factory.Parameters[held.Ordinal], Factory: factory)).Take(1)
                  select Diagnostic.Create(Descriptors.s_valueFactoryOverload, value.Locations[0], [pair.Factory.Locations[0]], Label(value), pair.Held.Name, pair.Made.Name)
                : [])];

    private static bool Delegates(IParameterSymbol parameter, ITypeParameterSymbol held)
        => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
        && (Mentions(invoke.ReturnType, held) || invoke.Parameters.Any(argument => Mentions(argument.Type, held)));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DefaultComparisonAnalyzer() : RuleAnalyzer(Descriptors.s_defaultComparison) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<INamedTypeSymbol> numbers = compilation.GetTypesByMetadataName("System.Numerics.INumberBase`1");
        ControlFlow flow = ControlFlow.For(compilation);
        INamedTypeSymbol root = compilation.GetSpecialType(SpecialType.System_Object);
        ImmutableArray<IMethodSymbol> comparisons = [
            .. Members(root, nameof(Equals), nameof(ReferenceEquals)),
            .. Members(types.Resolved(typeof(EqualityComparer<>)), nameof(EqualityComparer<>.Equals)),
            .. Members(types.Resolved(typeof(Comparer<>)), nameof(Comparer<>.Compare)),
            .. Members(types.Resolved(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
        ];
        bool Generic(ITypeSymbol? type)
            => type is ITypeParameterSymbol { HasReferenceTypeConstraint: false } parameter
            && !parameter.ConstraintTypes.Any(constraint => Among(constraint, numbers) || constraint.AllInterfaces.Any(contract => Among(contract, numbers)));
        bool Absent(IOperation value, CancellationToken token)
            => flow.Origins(ControlFlow.At(value), token) is { IsEmpty: false } origins
            && origins.All(origin => origin.Operation is IDefaultValueOperation defaultValue && Generic(defaultValue.Type));
        bool Called(IMethodSymbol method)
            => method.Name is nameof(Equals) or nameof(ReferenceEquals) or nameof(Comparer<>.Compare)
            && (Overridden(method).Any(held => Among(held, comparisons)) || comparisons.Any(held => Implements(method, held)));
        return [new Rule.Operations<IOperation>([OperationKind.Binary, OperationKind.Invocation], (operation, analysis) =>
            operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    when (Generic(Stripped(left).Type) && Absent(right, analysis.CancellationToken))
                        || (Generic(Stripped(right).Type) && Absent(left, analysis.CancellationToken)) => true,
                IInvocationOperation call when Called(call.TargetMethod)
                    && ((call.TargetMethod.ContainingType is { TypeArguments: [var element] } && Generic(element))
                        || (call.Instance is { } instance && Generic(Stripped(instance).Type)) || call.Arguments.Any(argument => Generic(Stripped(argument.Value).Type)))
                    && call.Arguments.Any(argument => Absent(argument.Value, analysis.CancellationToken)) => true,
                _ => false,
            }
                ? [Diagnostic.Create(Descriptors.s_defaultComparison, operation.Syntax.GetLocation(), operation.Syntax)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FuncEquivalentDelegateAnalyzer() : RuleAnalyzer(Descriptors.s_funcEquivalentDelegate) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        INamedTypeSymbol? arguments = WellKnownTypeProvider.GetOrCreate(compilation).Resolved(typeof(EventArgs));
        INamedTypeSymbol root = compilation.GetSpecialType(SpecialType.System_Object);
        ImmutableDictionary<int, INamedTypeSymbol> actions = root.ContainingNamespace.GetTypeMembers(nameof(Action)).ToImmutableDictionary(static type => type.Arity);
        ImmutableDictionary<int, INamedTypeSymbol> functions = root.ContainingNamespace.GetTypeMembers(nameof(Func<>)).ToImmutableDictionary(static type => type.Arity);
        static bool Supported(ITypeSymbol type, ITypeParameterSymbol slot)
            => type is not (IPointerTypeSymbol or IFunctionPointerTypeSymbol or IErrorTypeSymbol)
            && type.SpecialType is not (SpecialType.System_TypedReference or SpecialType.System_ArgIterator or SpecialType.System_RuntimeArgumentHandle)
            && (slot.AllowsRefLikeType || (!type.IsRefLikeType && type is not ITypeParameterSymbol { AllowsRefLikeType: true }));
        return [new SymbolRule([SymbolKind.NamedType], (symbol, _) =>
            symbol is INamedTypeSymbol { TypeKind: TypeKind.Delegate, DelegateInvokeMethod: { } invoke } type && Sourced(type) && type.GetAttributes().IsEmpty
            && type.TypeParameters.All(static parameter => !parameter.HasReferenceTypeConstraint && !parameter.HasValueTypeConstraint
                && !parameter.HasUnmanagedTypeConstraint && !parameter.HasNotNullConstraint && !parameter.HasConstructorConstraint && parameter.ConstraintTypes.IsEmpty)
            && invoke is { ReturnsByRef: false, ReturnsByRefReadonly: false } && invoke.GetReturnTypeAttributes().IsEmpty
            && invoke.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, IsParams: false, HasExplicitDefaultValue: false, ScopedKind: ScopedKind.None }
                && parameter.GetAttributes().IsEmpty)
            && !(invoke is { ReturnsVoid: true, Parameters: [var sender, var payload] } && Same(sender.Type, root) && arguments is not null && Derives(payload.Type, arguments))
            && (invoke.ReturnsVoid ? actions : functions).TryGetValue(invoke.Parameters.Length + (invoke.ReturnsVoid ? 0 : 1), out INamedTypeSymbol? standard)
            && invoke.Parameters.Select(static parameter => parameter.Type).ToImmutableArray() is var inputs
            && inputs.ToImmutableHashSet<ITypeSymbol>(SymbolEqualityComparer.Default).Count == inputs.Length
            && (invoke.ReturnsVoid ? inputs : inputs.Add(invoke.ReturnType)).Zip(standard.TypeParameters, Supported).All(static supported => supported)
                ? [Diagnostic.Create(Descriptors.s_funcEquivalentDelegate, type.Locations.FirstOrDefault(), type.Name)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SameNameEnumMappingAnalyzer() : RuleAnalyzer(Descriptors.s_sameNameEnumMapping) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        INamedTypeSymbol enumeration = compilation.GetSpecialType(SpecialType.System_Enum);
        INamedTypeSymbol text = compilation.GetSpecialType(SpecialType.System_String);
        INamedTypeSymbol root = compilation.GetSpecialType(SpecialType.System_Object);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        ImmutableArray<IMethodSymbol> names = Members(enumeration, nameof(Enum.GetName));
        ImmutableArray<IMethodSymbol> parses = Members(enumeration, nameof(Enum.Parse), nameof(Enum.TryParse));
        ImmutableArray<IMethodSymbol> listings = Members(enumeration, nameof(Enum.GetValues));
        ImmutableArray<IMethodSymbol> printed = [.. Members(enumeration, nameof(ToString)), .. Members(root, nameof(ToString))];
        ImmutableArray<IMethodSymbol> converted = Members(types.Resolved(typeof(Convert)), nameof(Convert.ToString));
        ImmutableArray<IMethodSymbol> formats = Members(text, nameof(string.Format));
        ImmutableArray<IMethodSymbol> equalities = [.. Members(text, nameof(Equals)), .. Members(root, nameof(Equals))];
        ImmutableArray<IMethodSymbol> transforms = [
            .. Members(text, nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.ToUpper), nameof(string.ToLower), nameof(string.Trim)),
            .. Members(types.GetOrCreateTypeByMetadataName("System.MemoryExtensions"), "AsSpan", "AsMemory"),
        ];
        static bool Shown(IInvocationOperation call)
            => call.Arguments is [] || (call.Arguments is [var format] && format.Value.ConstantValue is { HasValue: true, Value: "G" or "g" or "F" or "f" });
        static ITypeSymbol? Enumerated(IOperation value)
            => Stripped(value) switch { ITypeOfOperation typed => typed.TypeOperand, var held => held.Type } switch {
                { } type when type.TypeKind is TypeKind.Enum || type.SpecialType is SpecialType.System_Enum => type,
                _ => null,
            };
        static ITypeSymbol? Listed(IInvocationOperation call)
            => call.TargetMethod.TypeArguments.FirstOrDefault() ?? call.Arguments.Select(static argument => Enumerated(argument.Value)).OfType<ITypeSymbol>().FirstOrDefault();
        ITypeSymbol? Member(IOperation value)
            => Stripped(value) switch {
                INameOfOperation { Argument: IFieldReferenceOperation { Field.ContainingType: { TypeKind: TypeKind.Enum } owner } } => owner,
                IInvocationOperation call when Among(call.TargetMethod, names) => Listed(call) ?? enumeration,
                IInvocationOperation { Instance: { } receiver } call when Among(call.TargetMethod, printed) && Shown(call) => Enumerated(receiver),
                IInvocationOperation { Arguments: [var only] } call when Among(call.TargetMethod, converted) => Enumerated(only.Value),
                IInvocationOperation { Arguments.Length: 2 } call when Among(call.TargetMethod, formats)
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { } format
                    && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { } shown
                    && format.Value.ConstantValue is { HasValue: true, Value: "{0}" or "{0:G}" or "{0:g}" or "{0:F}" or "{0:f}" } => Enumerated(shown.Value),
                IInterpolatedStringOperation { Parts: [IInterpolationOperation { Expression: var shown, FormatString: null or { ConstantValue: { HasValue: true, Value: "G" or "g" or "F" or "f" } } }] } => Enumerated(shown),
                _ => null,
            };
        ITypeSymbol? Named(IOperation value, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, ITypeSymbol?>([ControlFlow.At(value)], current => (Member(current.Operation), Stripped(current.Operation)) switch {
                ( { } type, _) => ([], [type]),
                (null, IInvocationOperation call) when Among(call.TargetMethod, transforms) && Parameterless(call) && Receiver(call) is { } source => ([current.With(source)], []),
                _ => flow.Sources(current, token) switch {
                    var sources => (sources.Where(static source => source.HasValue).Select(static source => source.Value),
                        sources.Any(static source => !source.HasValue) ? [null] : []),
                },
            }, depthFirst: true, token).Distinct<ITypeSymbol?>(SymbolEqualityComparer.Default).ToImmutableArray() is [{ } type] ? type : null;
        ImmutableArray<ITypeSymbol> Equated(IOperation? body, CancellationToken token)
            => (body switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, LeftOperand: var left, RightOperand: var right } => (Named(left, token), Named(right, token)),
                IInvocationOperation { Instance: { } left, Arguments: [var right, ..] } call when Overridden(call.TargetMethod).Any(held => Among(held, equalities)) => (Named(left, token), Named(right.Value, token)),
                IInvocationOperation { Instance: null, Arguments: [var left, var right, ..] } call when Among(call.TargetMethod, equalities) => (Named(left.Value, token), Named(right.Value, token)),
                _ => default,
            }) is ( { } first, { } second) ? [first, second] : [];
        static (ITypeSymbol Source, ITypeSymbol Target)? Paired(ISwitchExpressionArmOperation arm)
            => arm is { Guard: null, Pattern: IConstantPatternOperation { Value: var tested } } && Stripped(tested) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } from }
            && Stripped(arm.Value) is IFieldReferenceOperation { Field: { ContainingType.TypeKind: TypeKind.Enum } to }
            && string.Equals(from.Name, to.Name, StringComparison.Ordinal) && !Same(from.ContainingType, to.ContainingType)
                ? (from.ContainingType, to.ContainingType)
                : null;
        (ITypeSymbol Source, ITypeSymbol Target)? Mapped(IOperation operation, CancellationToken token)
            => operation switch {
                ISwitchExpressionOperation switched when switched.Arms.Where(static arm => arm.Pattern is not IDiscardPatternOperation).Select(Paired).ToImmutableArray() is { Length: >= 2 } pairs
                    && pairs.All(pair => pair is { } held && Same(held.Source, switched.Value.Type) && Same(held.Target, switched.Type)) => pairs[0],
                ISwitchExpressionOperation { Type: { TypeKind: TypeKind.Enum } target } switched
                    when Named(switched.Value, token) is { } source
                    && switched.Arms.Where(static arm => arm.Pattern is not IDiscardPatternOperation).ToImmutableArray() is { Length: >= 2 } names
                    && names.All(arm => arm is { Guard: null, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: string name } } }
                        && Stripped(arm.Value) is IFieldReferenceOperation { Field: var field } && Same(field.ContainingType, target)
                        && string.Equals(name, field.Name, StringComparison.Ordinal)) => (source, target),
                IInvocationOperation call when Among(call.TargetMethod, parses) && call.Arguments.Select(argument => Named(argument.Value, token)).OfType<ITypeSymbol>().FirstOrDefault() is { } source =>
                    (source, Listed(call) ?? enumeration),
                IInvocationOperation { Type: { TypeKind: TypeKind.Enum } target } call
                    when Receiver(call) is { } receiver && Stripped(receiver) is IInvocationOperation listed && Among(listed.TargetMethod, listings)
                    && Same(Listed(listed), target)
                    && call.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>()
                        .SelectMany(function => Equated(Sole(function.Body), token)).ToImmutableArray() is [var first, var second]
                    => Same(first, target) ? (second, target) : Same(second, target) ? (first, target) : null,
                _ => null,
            };
        return [new Rule.Operations<IOperation>([OperationKind.SwitchExpression, OperationKind.Invocation], (operation, analysis) =>
            Mapped(operation, analysis.CancellationToken) is ({ } source, { } target) && !Same(source, target)
                ? [Diagnostic.Create(Descriptors.s_sameNameEnumMapping, operation.Syntax.GetLocation(), source.ToDisplayString(s_shown), target.ToDisplayString(s_shown))]
                : [])];
    }
}
