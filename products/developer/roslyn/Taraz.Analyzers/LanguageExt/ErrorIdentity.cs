using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchPredicateRule() : CompilationStartAnalyzer(Descriptors.CatchPredicate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        static bool Testing(ITypeSymbol? type) => type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean };
        IMethodSymbol? recovery = package.Handlers.OfType<IMethodSymbol>().FirstOrDefault(method
            => method is { Arity: 2, Parameters: [{ Type: var tested }, { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var handled } }] }
            && Testing(tested) && Same(handled, package.Kind));
        ImmutableArray<IMethodSymbol> caught = [.. package.Catches.OfType<IMethodSymbol>()
            .Where(static method => method.Parameters.Any(static parameter => Testing(parameter.Type)))];
        ImmutableArray<IMethodSymbol> suspended = [
            .. Members(package.IOModule, "pure"),
            .. Members(package.IOModule, "lift", "liftAsync", "liftVAsync")
                .Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
            .. Members(package.IO, "Uninterruptible", "Timeout", "ApplyBack"),
        ];
        ImmutableArray<IMethodSymbol> recoveries = Members(package.IO, "Catch", "IfFail", "Match", "Combine");
        bool Recovering(IParameterSymbol? parameter)
            => parameter?.OriginalDefinition.Type is INamedTypeSymbol type
            && (Same(type, package.IO) || (type.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned && (Same(returned, package.IO) || Same(returned, package.Kind))));
        IEnumerable<IOperation> Handlers(IOperation end)
            => end is IInvocationOperation call && Among(call.TargetMethod, recoveries)
                ? call.Arguments.Where(argument => Recovering(argument.Parameter)).Select(static argument => argument.Value)
                : [];
        IOperation? Moved(IOperation held)
            => held switch {
                IAnonymousFunctionOperation function => Sole(function.Body),
                IInvocationOperation call when Among(call.TargetMethod, suspended) || Among(call.TargetMethod, recoveries) => null,
                IInvocationOperation { Instance: { } receiver } call when Same(call.TargetMethod.ContainingType, package.IO) => receiver,
                _ => package.Narrowed(held),
            };
        bool Deferred(IOperation end)
            => end switch {
                IConversionOperation { OperatorMethod.ContainingType: { } owner } => Same(owner, package.IO),
                IInvocationOperation call => Among(call.TargetMethod, suspended) || Among(call.TargetMethod, recoveries),
                _ => false,
            };
        return recovery is null || caught.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. caught], (found, analysis) => {
            if (found is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access },
                    Instance: { } source,
                    SemanticModel: { } model,
                } call
                && !Quoted(call, host) && call.Arguments.Length == recovery.Parameters.Length
                && call.Arguments.All(argument => argument.Parameter is { Ordinal: var ordinal } && ordinal < recovery.Parameters.Length)
                && call.Arguments.FirstOrDefault(static argument => Testing(argument.Parameter?.Type)) is { Value: var predicate }
                && !(Lambda(predicate) is { } function && Sole(function.Body)?.ConstantValue is { HasValue: true, Value: true })
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && Reached(flow.ReachingDefinitions(source, Moved), end => Handlers(end).SelectMany(handler => flow.ReachingDefinitions(handler, Moved))).Any(end => !Deferred(end))
                && call.Arguments.Where(static argument => argument.ArgumentKind is not ArgumentKind.DefaultValue)
                    .OrderBy(static argument => argument.Syntax.SpanStart)
                    .Join(recovery.Parameters, static argument => argument.Parameter?.Ordinal, static parameter => parameter.Ordinal,
                        static (argument, parameter) => (argument, parameter)) is var passed)
                analysis.ReportDiagnostic(Descriptors.CatchPredicate.With(
                    call.Syntax.GetLocation(), model, [Edits.Replace(call.Syntax, $"{access.Expression} | {recovery}({passed:,})")], analysis.CancellationToken));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorTypeTestRule() : CompilationStartAnalyzer(Descriptors.ErrorTypeTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<ISymbol> filters = [.. host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}"), .. package.Filters];
        ISymbol? runtime = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(GetType)).FirstOrDefault();
        ISymbol? display = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<ISymbol> names = host.Members("P:System.Reflection.MemberInfo.Name", "P:System.Type.FullName");
        ISymbol? count = host.Members("P:LanguageExt.Common.Error.Count").FirstOrDefault();
        ISymbol? head = host.Members("P:LanguageExt.Common.Error.Head").FirstOrDefault();
        bool Shown(IInvocationOperation call)
            => Consumer(call) switch {
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } => Stripped(receiver) == call && Overridden(method).Any(held => Same(held, display)),
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                    => Stripped(receiver) == call && Overridden(property).Any(held => Among(held, names)),
                IInterpolationOperation or IArgumentOperation { Parent: IInvocationOperation { Parent: IInterpolatedStringAppendOperation } } => true,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                _ => false,
            };
        bool Single(IPatternOperation nested)
            => nested.Parent is IPropertySubpatternOperation { Member: IPropertyReferenceOperation { Property: var read }, Parent: IRecursivePatternOperation whole }
            && Overridden(read).Any(held => Same(held, head))
            && whole.PropertySubpatterns.Any(sibling => sibling is {
                Member: IPropertyReferenceOperation { Property: var tally },
                Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 1 } }
            }
                && Overridden(tally).Any(held => Same(held, count)));
        bool IsError(IOperation value) => Same(value.Type, package.Error);
        bool Many(ITypeSymbol? type) => Bases(type).Any(held => Same(held, package.ManyErrors));
        bool Case(ITypeSymbol? type) => !Many(type) && Bases(type).Skip(1).Any(held => Same(held, package.Error));
        bool Accumulated(IOperation pattern)
            => pattern.DescendantsAndSelf().OfType<IPatternOperation>().Any(nested => Same(nested.InputType, package.Error) && Many(nested.NarrowedType));
        bool CoversAggregate(IOperation? pattern)
            => pattern switch {
                ITypePatternOperation or IDeclarationPatternOperation => Accumulated(pattern),
                IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => CoversAggregate(either.LeftPattern) || CoversAggregate(either.RightPattern),
                _ => false,
            };
        ITypeSymbol? Narrowed(IOperation pattern)
            => pattern.DescendantsAndSelf().OfType<IPatternOperation>().Where(nested => Same(nested.InputType, package.Error) && !Single(nested))
                .Select(static nested => nested.NarrowedType).FirstOrDefault(Case);
        bool Visits(ISymbol member) => Overridden(member).Any(held => Among(held, package.Leaves));
        bool Iterated(IOperation? source)
            => source is not null && Stripped(source) switch {
                IInvocationOperation call => Visits(call.TargetMethod) || (Among(call.TargetMethod, filters) && Iterated(Receiver(call))),
                IPropertyReferenceOperation reference => Visits(reference.Property),
                _ => false,
            };
        bool Leaf(IOperation tested)
            => Stripped(tested) switch {
                IPropertyReferenceOperation reference => Visits(reference.Property),
                IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } callback } reference =>
                    Ancestor<IAnonymousFunctionOperation>(reference, held => Same(held.Symbol, callback))
                        is { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } } }
                    && (Visits(call.TargetMethod) || Iterated(Receiver(call))),
                ILocalReferenceOperation reference => Ancestor<IForEachLoopOperation>(reference, loop => loop.Locals.Any(local => Same(local, reference.Local))) is { } loop
                    && Iterated(loop.Collection),
                _ => false,
            };
        IEnumerable<(IOperation Site, IOperation Tested, ITypeSymbol? Type)> Tests(IOperation operation)
            => operation switch {
                IIsTypeOperation test when IsError(test.ValueOperand) && Case(test.TypeOperand) => [(test, test.ValueOperand, test.TypeOperand)],
                IIsPatternOperation test when IsError(test.Value) && Narrowed(test.Pattern) is { } type && !Accumulated(test.Pattern) => [(test, test.Value, type)],
                IConversionOperation { IsImplicit: false } cast when IsError(cast.Operand) && Case(cast.Type) => [(cast, cast.Operand, cast.Type)],
                IInvocationOperation { Instance: { } instance } call when IsError(instance)
                    && Same(call.TargetMethod, runtime) && !Inside<INameOfOperation>(call) && !Shown(call) => [(call, instance, null)],
                _ when Dispatch(operation) is ( { } subject, var arms) && IsError(subject) =>
                    arms.TakeWhile(arm => !CoversAggregate(arm.Test) || arm.Guard is not (null or { ConstantValue.Value: true }))
                        .Select(static arm => arm.Test).OfType<IPatternOperation>()
                        .Select(pattern => (Site: (IOperation)pattern, Tested: subject, Type: Narrowed(pattern))).Where(static test => test.Type is not null),
                _ => [],
            };
        return package.Leaves.IsEmpty ? [] : [new AnalyzerAction.Operation(
            [OperationKind.IsType, OperationKind.IsPattern, OperationKind.Conversion, OperationKind.Invocation, OperationKind.SwitchExpression, OperationKind.Switch],
            (operation, analysis) => {
                foreach ((IOperation site, IOperation tested, ITypeSymbol? type) in Tests(operation).Where(test => !Leaf(test.Tested)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.ErrorTypeTest, site.Syntax.GetLocation(), site.Syntax, tested.Syntax, type?.ToDisplayString(s_shown) ?? "E"));
            })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageMatchRule() : CompilationStartAnalyzer(Descriptors.ErrorMessageMatch) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol text = host.Compilation.GetSpecialType(SpecialType.System_String);
        ImmutableArray<ISymbol> messages = [.. package.Failures.SelectMany(static root => root.GetMembers(nameof(Exception.Message))).OfType<IPropertySymbol>()];
        ISymbol? rendered = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<IMethodSymbol> transforms = Members(text,
            nameof(string.Trim), nameof(string.TrimStart), nameof(string.TrimEnd), nameof(string.ToLower), nameof(string.ToLowerInvariant), nameof(string.ToUpper),
            nameof(string.ToUpperInvariant), nameof(string.Normalize), nameof(string.Substring));
        ImmutableArray<IMethodSymbol> searches = [
            .. Members(text,
                nameof(string.Contains), nameof(string.StartsWith), nameof(string.EndsWith), nameof(string.Equals), nameof(string.IndexOf), nameof(string.LastIndexOf),
                nameof(string.IndexOfAny), nameof(string.CompareTo), nameof(string.Compare), nameof(string.CompareOrdinal)),
            .. Members(host.Type(typeof(Regex)), nameof(Regex.IsMatch), nameof(Regex.Match), nameof(Regex.Matches)),
            .. Members(host.Type("T:System.MemoryExtensions"), "Contains", "StartsWith", "EndsWith", "Equals", "SequenceEqual", "IndexOf"),
        ];
        IOperation? Transformed(IOperation held)
            => held is IInvocationOperation { Instance: { } inner } call && Among(call.TargetMethod, transforms) ? inner : null;
        IOperation? Message(IEnumerable<IOperation> values, DataFlow flow)
            => Reached(values.SelectMany(value => flow.ReachingDefinitions(value, Transformed)), origin => origin is IInterpolatedStringOperation interpolated
                ? interpolated.Parts.OfType<IInterpolationOperation>().SelectMany(part => flow.ReachingDefinitions(part.Expression, Transformed))
                : [])
                .Select(origin => origin switch {
                    IPropertyReferenceOperation { Instance: { } failure } reference when Overridden(reference.Property).Any(held => Among(held, messages)) => failure,
                    IInvocationOperation { Arguments.IsEmpty: true, Instance: { } failure } call
                        when package.Failure(failure.Type) && Overridden(call.TargetMethod).Any(held => Same(held, rendered)) => failure,
                    _ => null,
                })
                .FirstOrDefault(static found => found is not null);
        static bool Literal(IOperation value) => Stripped(value).ConstantValue.Value is string;
        static bool Textual(IOperation pattern)
            => Literal(pattern) || pattern.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static constant => Literal(constant.Value));
        return [new AnalyzerAction.Operation(
            [OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) => {
                IEnumerable<IOperation>? values = operation switch {
                    IBinaryOperation {
                        OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                        LeftOperand.Type.SpecialType: SpecialType.System_String, RightOperand.Type.SpecialType: SpecialType.System_String,
                    } binary when !Null(Stripped(binary.LeftOperand)) && !Null(Stripped(binary.RightOperand)) =>
                        [binary.LeftOperand, binary.RightOperand],
                    IInvocationOperation call when Among(call.TargetMethod, searches) =>
                        (call.Instance is { } instance ? [instance] : Enumerable.Empty<IOperation>()).Concat(call.Arguments.Select(static argument => argument.Value)),
                    IIsPatternOperation { Pattern: var pattern, Value: var tested } when Textual(pattern) => [tested],
                    _ when Dispatch(operation) is ({ } tested, var arms) && arms.Any(static arm => arm.Test is { } test && Textual(test)) => [tested],
                    _ => null,
                };
                if (values is not null && Message(values, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } failure)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ErrorMessageMatch, operation.Syntax.GetLocation(), failure.Syntax));
            })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageTemplateRule() : CompilationStartAnalyzer(Descriptors.ErrorMessageTemplate) {
    private static readonly Regex s_placeholder = new(@"(?<=(?<!\{)\{)[^{}]+(?=\}(?!\}))", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<INamedTypeSymbol> roots = [.. new[] { package.Expected, package.Exceptional }.OfType<INamedTypeSymbol>()];
        ConcurrentDictionary<IParameterSymbol, bool> messages = new(SymbolEqualityComparer.Default);
        IEnumerable<IParameterSymbol> Forwarded(IParameterSymbol parameter, CancellationToken cancellation)
            => from reference in parameter.ContainingSymbol.DeclaringSyntaxReferences
               from argument in reference.GetSyntax(cancellation) switch {
                   ConstructorDeclarationSyntax { Initializer: { } initializer } => initializer.ArgumentList.Arguments.AsEnumerable(),
                   TypeDeclarationSyntax { BaseList: { } bases } => bases.Types.OfType<PrimaryConstructorBaseTypeSyntax>().SelectMany(static type => type.ArgumentList.Arguments),
                   _ => [],
               }
               let passed = host.Operation(argument, cancellation) as IArgumentOperation
               where passed?.Parameter is not null && Same(Variable(Stripped(passed.Value)), parameter)
               select passed!.Parameter!;
        bool Message(IParameterSymbol parameter, CancellationToken cancellation)
            => messages.GetOrAdd(parameter, input => Reached<IParameterSymbol>([input], held => Forwarded(held, cancellation), SymbolEqualityComparer.Default)
                .Any(held => Among(held.ContainingType, roots) || Among(held.ContainingSymbol, package.Errors)));
        void Report(IOperation operation, OperationAnalysisContext analysis) {
            foreach (IOperation literal in
                from argument in operation switch {
                    IInvocationOperation call => call.Arguments,
                    IObjectCreationOperation creation => creation.Arguments,
                    _ => [],
                }
                where argument.Parameter is { Type.SpecialType: SpecialType.System_String }
                select (Argument: argument, Value: Stripped(argument.Value)) into supplied
                where supplied.Value is ILiteralOperation { ConstantValue: { HasValue: true, Value: string written } }
                    && s_placeholder.Matches(written).Cast<Match>().Any(static match => SyntaxFacts.IsValidIdentifier(match.Value.Split([':', ','], count: 2)[0]))
                    && Message(supplied.Argument.Parameter!, analysis.CancellationToken)
                select supplied.Value)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ErrorMessageTemplate, literal.Syntax.GetLocation(), literal.Syntax));
        }

        return package.Errors.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. package.Errors, .. roots.SelectMany(static root => root.InstanceConstructors)], Report),
            new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, analysis) => {
                if (operation is IObjectCreationOperation { Constructor.ContainingType: var made }
                    && !Among(made, roots) && roots.Any(root => Derives(made, root)))
                    Report(operation, analysis);
            }),
        ];
    }
}
