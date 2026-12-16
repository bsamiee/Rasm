## Release 0.1.0

### New Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
TRZ1001 | Code.LanguageExt | Error | ResultLift. Handle incomplete syntax and speculative binding.
TRZ1003 | Code.LanguageExt | Error | ErrorTypeTest. Exclude compile-time type names.
TRZ1004 | Code.LanguageExt | Error | ValidationRoundTrip. Preserve quoted conversions.
TRZ1005 | Code.LanguageExt | Error | SeqSpread. Keep quoted spread syntax.
TRZ1007 | Code.LanguageExt | Error | RedundantNarrowing. Keep quoted trait conversions.
TRZ1008 | Code.LanguageExt | Error | OptionHandlerPassed. Match nullable annotations throughout the signature.
TRZ1009 | Code.LanguageExt | Error | OptionHandlerNullable. Distinguish null from lifted defaults.
TRZ1011 | Code.LanguageExt | Error | LiftedContinuation. Keep observable work inside the lift.
TRZ1012 | Code.LanguageExt | Error | MapFlatten. Resolve the replacement overload at the call site.
TRZ1013 | Code.LanguageExt | Error | CatchPredicate. Bind recovery arguments by ordinal.
TRZ1015 | Code.LanguageExt | Error | AtomUnderLock. Keep gates shared across callbacks.
TRZ1017 | Code.LanguageExt | Error | ErrorMessageMatch. Follow cyclic interpolations once.
TRZ1018 | Code.LanguageExt | Error | ErrorMessageTemplate. Resolve message parameters and escaped braces.
TRZ1019 | Code.LanguageExt | Error | FinInEffect. Report partial signatures once.
TRZ1020 | Code.LanguageExt | Error | OptionalFailureField. Follow primary constructor values into storage.
TRZ1021 | Code.LanguageExt | Error | PreludeShadow
TRZ1022 | Code.LanguageExt | Error | ReadThenSwap. Ignore compile-time name references.
TRZ1023 | Code.LanguageExt | Error | ThrownFailureInLift. Distinguish failure handlers from unrelated delegates.
TRZ1024 | Code.LanguageExt | Error | TriedDispose. Require a direct release.
TRZ1101 | Code.Thinktecture | Error | ClosedCatchAll. Respect explicit null arms and incomplete hierarchies.
TRZ1104 | Code.Thinktecture | Error | ThrowingFactory. Identify exception guards and parsing contracts.
TRZ1107 | Code.Thinktecture | Error | OneSidedBound. Propagate unknown conditions through Boolean patterns.
TRZ1108 | Code.Thinktecture | Error | EnumScan. Require a stable lookup key.
TRZ1301 | Code.Mapperly | Error | MemberPathMapping. Respect ignored members throughout the path.
TRZ1302 | Code.Mapperly | Error | WrappedMappingResult. Resolve the actual effect runners.
TRZ3001 | Code.CSharp | Error | SingleReader. Distinguish user conversions from constants.
TRZ3002 | Code.CSharp | Error | CoveredCatchAll. Preserve captured switch expressions.
TRZ3004 | Code.CSharp | Error | FallbackCatchAll. Compare distinct enum values and keep quoted branches.
TRZ3007 | Code.CSharp | Error | TypeParameterTest. Honor external dispatch contracts consistently.
TRZ3009 | Code.CSharp | Error | ShadowedName. Resolve qualified references in their import scope.
TRZ3010 | Code.CSharp | Error | QualifiedName
TRZ3012 | Code.CSharp | Error | ForwardingProperty. Respect pinned public accessors.
TRZ3013 | Code.CSharp | Error | ValueFactoryOverload. Preserve the rest of the overload contract.
TRZ3014 | Code.CSharp | Error | AliasDeclaration. Share the source name index across aliases.
TRZ3015 | Code.CSharp | Error | FoldedMember. Preserve user conversions and constant set membership.
TRZ3016 | Code.CSharp | Error | DefaultComparison. Include injected comparer interfaces.
TRZ3017 | Code.CSharp | Error | FuncEquivalentDelegate. Resolve the available delegate arity.
TRZ3018 | Code.CSharp | Error | MutableState. Use implemented collection contracts.
TRZ3020 | Code.CSharp | Error | SameNameEnumMapping. Require a known destination and a selection operation.
TRZ3021 | Code.CSharp | Error | SelfNestingState. Separate deferred work from loop state.
TRZ3022 | Code.CSharp | Error | AliasQualifier
TRZ3101 | Code.CSharp | Error | TypeNameText. Share parameter edges across type-name flows.
TRZ3102 | Code.CSharp | Error | Sentinel. Decode negated default tests.
TRZ3103 | Code.CSharp | Error | SentinelRecord. Require a write to the constructed instance.
TRZ3104 | Code.CSharp | Error | CapturedWrite. Follow implemented mutation contracts.
TRZ3105 | Code.CSharp | Error | NullForgiving. Distinguish an output assignment from its target.
TRZ3110 | Code.CSharp | Error | TrySibling. Resolve membership and both refusal branches.
TRZ3115 | Code.CSharp | Error | EncodedHandoff. Treat writes through stream copies as overwrites.
TRZ3116 | Code.CSharp | Error | EscapeCharacter
TRZ3117 | Code.CSharp | Error | TrailingComma. Leave incomplete syntax to the compiler.
TRZ3118 | Code.CSharp | Error | StoredCollectionView. Follow primary parameters across partial declarations.
TRZ3119 | Code.CSharp | Error | Statement. Trace effects across source files.
TRZ3120 | Code.CSharp | Error | Suppression. Bind aliased suppression attributes.
TRZ3121 | Code.CSharp | Error | QueryBind. Keep quoted queries intact.
TRZ3122 | Code.CSharp | Error | FoldedSum. Recognize either order of checked integer addition.
TRZ3123 | Code.CSharp | Error | RetriedEffect. Resolve inherited mutation contracts.
