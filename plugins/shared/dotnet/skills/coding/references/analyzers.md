# [ANALYZERS]

Covers Roslyn analyzers, which derive diagnostics from bound source, and code actions, which transform immutable document snapshots.

## [01]-[OWNERSHIP]

Checks go to the first owner able to state them, as each later owner costs a package and its upkeep:
1. SDK analyzers (`CA`, `IDE`, compiler `CS`) at the severity `AnalysisLevel` and the global config set
2. Analyzer packages (Meziantou, Roslynator, VS Threading, ErrorProne.NET), one owner per defect and every overlapping rule off
3. BannedApiAnalyzers for members banned by name, each line stating its replacement
4. Custom analyzer package for defects no package states: code standards of the libraries a codebase builds on, and traps of its host SDKs

Custom packages take one shape:
- Folders group analyzers by field (code standards, host SDKs), each field one category the descriptors name
- One file holds every `DiagnosticDescriptor`, its ID ranges grouped by field
- Code fixes sit beside their analyzer in a separate assembly, as the analyzer assembly loads into every build and fixes load into the editor alone
- Banned-symbol lists ship as `buildTransitive` `AdditionalFiles` named `BannedSymbols.*.txt`, a list for libraries alone conditioned on `OutputType`
- `CompilerVisibleProperty` items in `buildTransitive` props expose MSBuild properties a rule reads through `AnalyzerConfigOptionsProvider`
- `PrivateAssets="none"` on the BannedApiAnalyzers reference carries it to each consumer with the lists
- Use `DiagnosticSuppressor` for a generated construct (`CA1034` and `CA1000` on nested union cases). Keep the diagnostic active elsewhere
- Nesting depth and other syntax counts are syntax node actions of the custom package, so `nx check` reports them beside every other diagnostic

## [02]-[REGISTRATION]

Scope of a relationship selects its action:
- Grammar -> syntax node action
- Use of a bound member -> operation action
- Declaration -> symbol action
- Relationship within a body -> operation-block start and end
- Relationship within a type -> symbol start and end
- Aggregate across files -> compilation start and end

Compilation-start state holds resolved symbols and compilation-dependent caches, as one analyzer instance serves successive compilations:
- `GetSpecialType`, `WellKnownMemberNames`, and `DocumentationCommentId` state compiler and API names, and other metadata names resolve there once
- Rules register with the symbols they require, and a missing dependency turns off its own rules alone
- Collecting actions run concurrently under `EnableConcurrentExecution` and write to concurrent storage, and end actions read it complete
- Cancellation can omit end actions, and a resource belongs to a scope that ends without them
- Contexts and operations supply the shared semantic model, and `Compilation.GetSemanticModel` creates another
- Rules joining models across trees collect semantic-model actions and candidates, and join them at compilation end
- `GeneratedCodeAnalysisFlags.Analyze` enables callbacks in generated code, and `ReportDiagnostics` controls findings located there
- `AnalyzerConfigOptionsProvider` answers per syntax tree and additional file, and global options hold none of those values
- Severity can skip an analyzer's work, and filtering its produced diagnostics saves none

## [03]-[BINDING]

Symbols compare through `SymbolEqualityComparer.Default`, or `IncludeNullability` where annotations affect the contract. Generic interfaces match by `OriginalDefinition`, then bind members of each constructed interface:

```csharp
internal static class Contracts {
    extension(INamedTypeSymbol type) {
        public ImmutableArray<ISymbol> Implementations(INamedTypeSymbol contract) =>
            [.. type.AllInterfaces
                .Where(face => SymbolEqualityComparer.Default.Equals(face.OriginalDefinition, contract.OriginalDefinition))
                .SelectMany(static face => face.GetMembers())
                .Where(static member => member.Kind is SymbolKind.Method or SymbolKind.Property or SymbolKind.Event)
                .Select(type.FindImplementationForInterfaceMember)
                .OfType<ISymbol>()];
    }
}
```

`FindImplementationForInterfaceMember` receives constructed members and returns implicit, explicit, inherited, and default implementations, where `ExplicitInterfaceImplementations` lists explicit ones alone.

- `ReducedFrom` leads a reduced extension method to its declaration
- `IArgumentOperation.Parameter` names the bound parameter under any argument spelling or order, and `ArgumentKind` marks defaults and expanded arrays
- `IArrayElementReferenceOperation.Indices` holds array indices, and indexer arguments sit on `IPropertyReferenceOperation`
- Equivalent expressions agree in selected overload, instantiated types, constant kind, and comparer
- `ConstantValue` is read before implicit conversions are removed, and decimal scale and floating-point bits stay distinct
- Property reads, indexers, conversions, and operators can run user code, and speculative binding proves binding alone
- `nameof` of a method group answers through `SymbolInfo.CandidateSymbols`, and `GetAwaitExpressionInfo` returns bound awaiter members
- Name filters reduce candidates, and symbol identity decides a match
- Incomplete editor input gives missing symbols and invalid operations, and a rule reports only resolved evidence

## [04]-[SCOPES_AND_FLOW]

Shared facts are collected once at their narrowest common scope, in place of a whole-body walk per operation:
- `Descendants` and `DescendantsAndSelf` iterate with an explicit stack and enter nested functions, and `OperationWalker` recurses
- Nested functions take local-function or anonymous-function graphs from their parent graph
- Delegate targets and captured values follow the definitions reaching each invocation
- `ControlFlowGraph` holds lowered operations distinct from `OriginalOperation`, and one syntax span can name more than one of them
- `BasicBlock.BranchValue` is read beside block operations, initializers lower to assignments, and flow captures name intermediate values
- Reaching definitions replace overwritten values and join predecessors at each read, and an unknown incoming value differs from an unreachable read
- Exception regions supply paths normal successors omit, and a throwing branch without a destination takes them
- `FinallyRegions` run in order before a branch destination, and traversal state holds the remaining continuations

Recursive generic queries need a finite domain: summaries over type parameters and query modes join alternatives to a least fixed point, where a set of constructed types grows with each nested argument. Graph packages supply traversal, strongly connected components, and order.

## [05]-[CACHES]

Cached facts serve repeated consumers of the same semantic inputs:
- Keys hold constructed type, query mode, position, and flow continuation wherever one affects the answer
- Semantic models stay paired with their syntax tree and compilation, and `LookupSymbols` answers per source position
- Weak compilation keys share analysis and release completed compilations
- Concurrent dictionary factories can rerun, and each computes one value holding every related fact
- `Lazy` caches a canceled computation as its exception, and a cache publishes completed answers alone, absence included
- `SyntaxTreeValueProvider` takes no cancellation token and turns a callback exception into a failed lookup
- Long traversals observe the callback token and propagate its cancellation to Roslyn

## [06]-[EDITS]

Code actions read semantic facts from their captured snapshot, and diagnostic properties and additional locations hold what a fix consumes. Rewrites keep evaluation count, argument order, conversions, and scope. Findings group by original node in one lookup, and `ReplaceNodes` hands each replacement its rewritten descendants:

```csharp
internal static class Edits {
    extension(SyntaxNode root) {
        public SyntaxNode Replace<TNode>(
            ILookup<TNode, Diagnostic> findings, Func<TNode, ImmutableArray<Diagnostic>, TNode> replace, CancellationToken token) where TNode : SyntaxNode =>
            root.ReplaceNodes(findings.Select(static group => group.Key), (original, current) => token.IsCancellationRequested
                ? throw new OperationCanceledException(token)
                : current.CopyAnnotationsTo(replace(current, [.. findings[original]])).WithAdditionalAnnotations(Formatter.Annotation));
    }
}
```

- Replacement functions own trivia, comments inside removed syntax included
- `TrackNodes` and `GetCurrentNode` follow nodes across sequential edits, and copied annotations keep their identity through a replacement
- `SyntaxGenerator` writes escaped identifiers and type expressions, and `Simplifier` and `Formatter` annotations leave cleanup to Roslyn
- Removals of dependent declarations follow dependency order, as source positions order no reference across members
- `FixAllProvider.Create` runs independent document edits over document, project, and solution, and wider scopes are declared
- `BatchFixer` drops conflicting edits, and edits that overlap or share a declaration take one coordinated transformation
- Equivalence keys name the alternative a user picked, apart from the symbol at one site
- Edits across documents return a solution action under a provider owning that scope

## [07]-[LOADING]

Compiler and editor hosts own Roslyn and framework assembly identities, and a target framework states compile-time API alone:
- Compiler packages are referenced directly with `ExcludeAssets="runtime"`, and `PrivateAssets` stops propagation while runtime files still copy
- `GetTargetPath` of an analyzer project returns its dependencies through `TargetPathWithTargetPlatformMoniker`
- `RuntimeCopyLocalItems` supplies the resolved closure, and dependency rows take `IncludeRuntimeDependency="false"`
- `ResolveableAssembly="false"` on those rows keeps a consumer's compiler from referencing them
- Analyzer instances belong to their host, and MEF sharing attributes apply only in a host composing through that container

## [08]-[MEASUREMENT]

Analyzer cost is measured on a fresh driver over a compilation parsed, referenced, and generated before timing, as a reused `CompilationWithAnalyzers` returns retained results:

```csharp
internal static class Measurements {
    extension(Compilation compilation) {
        public IO<(AnalysisResult Result, Duration Elapsed, long Allocated)> Measured(
            ImmutableArray<DiagnosticAnalyzer> analyzers, CompilationWithAnalyzersOptions options, TimeProvider time) =>
            from driver in IO.lift(() => compilation.WithAnalyzers(analyzers, options))
            from allocated in IO.lift(static () => GC.GetTotalAllocatedBytes(precise: true))
            from started in IO.lift(time.GetTimestamp)
            from result in IO.liftAsync(env => driver.GetAnalysisResultAsync(env.Token))
            from ended in IO.lift(time.GetTimestamp)
            from total in IO.lift(static () => GC.GetTotalAllocatedBytes(precise: true))
            select (result, time.GetElapsedTime(started, ended).ToDuration(), total - allocated);
    }
}
```

- Driver time includes compiler binding unless it ran before the driver was created, and a result states which
- Allocation counters are process-wide, and one isolated workload makes the interval attributable
- `LogAnalyzerExecutionTime` enables telemetry, which counts registered actions and overlaps timers across concurrent analyzers
- Build comparisons hold source, packages, worker count, and compiler server equal, and record wall time, CPU, and peak memory apart
- Workloads vary declaration depth, reference count, generic nesting, and graph cycles, and runs cover cold, warm, concurrent, and canceled analysis
- Faster analysis keeps diagnostic count, locations, and rewrites equal
