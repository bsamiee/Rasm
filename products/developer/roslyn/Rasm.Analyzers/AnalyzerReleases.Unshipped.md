### New Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
RASM1015 | Code.LanguageExt | Error | AtomUnderLockAnalyzer
RASM1017 | Code.LanguageExt | Error | ErrorMessageMatchAnalyzer
RASM1018 | Code.LanguageExt | Error | ErrorMessageTemplateAnalyzer
RASM1019 | Code.LanguageExt | Error | FinInEffectAnalyzer
RASM1020 | Code.LanguageExt | Error | OptionalFailureFieldAnalyzer
RASM1021 | Code.LanguageExt | Error | PreludeShadowAnalyzer
RASM1022 | Code.LanguageExt | Error | ReadThenSwapAnalyzer
RASM1023 | Code.LanguageExt | Error | ThrownFailureInLiftAnalyzer
RASM1024 | Code.LanguageExt | Error | TriedDisposeAnalyzer
RASM1108 | Code.Thinktecture | Error | EnumScanAnalyzer
RASM1301 | Code.Mapperly | Error | MemberPathMappingAnalyzer
RASM1302 | Code.Mapperly | Error | WrappedMappingResultAnalyzer
RASM2015 | Rhino.RhinoCommon | Error | DiscardedUndoSerialAnalyzer
RASM2016 | Rhino.RhinoCommon | Error | EmptyStringDeleteAnalyzer
RASM2017 | Rhino.RhinoCommon | Error | LoadProtectionBesideOutAnalyzer
RASM2018 | Rhino.RhinoCommon | Error | LocationBeforeTwoPointAnalyzer
RASM2019 | Rhino.RhinoCommon | Error | SingleFailureCodeAnalyzer
RASM2020 | Rhino.RhinoCommon | Error | UnclearedObjectEffectAnalyzer
RASM2021 | Rhino.RhinoCommon | Error | UnsetSentinelAnalyzer
RASM2301 | Rhino.Grasshopper | Error | UiThreadReadAnalyzer
RASM3016 | Code.CSharp | Error | DefaultComparisonAnalyzer
RASM3017 | Code.CSharp | Error | FuncEquivalentDelegateAnalyzer
RASM3018 | Code.CSharp | Error | MutableStateAnalyzer
RASM3020 | Code.CSharp | Error | SameNameEnumMappingAnalyzer
RASM3021 | Code.CSharp | Error | SelfNestingStateAnalyzer
RASM3022 | Code.CSharp | Error | QualifiedNameAnalyzer
RASM3103 | Code.CSharp | Error | SentinelAnalyzer
RASM3118 | Code.CSharp | Error | StoredCollectionViewAnalyzer
RASM3119 | Code.CSharp | Error | StatementAnalyzer
RASM3120 | Code.CSharp | Error | SuppressionAnalyzer
RASM3121 | Code.CSharp | Error | QueryBindAnalyzer
RASM3122 | Code.CSharp | Error | FoldedSumAnalyzer
RASM3123 | Code.CSharp | Error | RetriedEffectAnalyzer

### Removed Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
RASM3106 | CSharp | Error | AmbientClockAnalyzer
RASM3107 | CSharp | Error | AmbientClockAnalyzer
RASM3108 | CSharp | Error | RuntimeBindingAnalyzer
RASM3111 | CSharp | Error | PlatformMemberAnalyzer
RASM3113 | CSharp | Error | PlatformMemberAnalyzer

### Changed Rules

Rule ID | New Category | New Severity | Old Category | Old Severity | Notes
--------|--------------|--------------|--------------|--------------|-------
RASM1001 | Code.LanguageExt | Error | LanguageExt | Error | ResultLiftAnalyzer
RASM1003 | Code.LanguageExt | Error | LanguageExt | Error | ErrorTypeTestAnalyzer
RASM1004 | Code.LanguageExt | Error | LanguageExt | Error | ValidationRoundTripAnalyzer
RASM1005 | Code.LanguageExt | Error | LanguageExt | Error | SeqSpreadAnalyzer
RASM1007 | Code.LanguageExt | Error | LanguageExt | Error | RedundantNarrowingAnalyzer
RASM1008 | Code.LanguageExt | Error | LanguageExt | Error | OptionHandlerAnalyzer
RASM1009 | Code.LanguageExt | Error | LanguageExt | Error | OptionHandlerAnalyzer
RASM1011 | Code.LanguageExt | Error | LanguageExt | Error | LiftedContinuationAnalyzer
RASM1012 | Code.LanguageExt | Error | LanguageExt | Error | MapFlattenAnalyzer
RASM1013 | Code.LanguageExt | Error | LanguageExt | Error | CatchPredicateAnalyzer
RASM1101 | Code.Thinktecture | Error | Thinktecture | Error | ClosedCatchAllAnalyzer
RASM1104 | Code.Thinktecture | Error | Thinktecture | Error | ThrowingFactoryAnalyzer
RASM1107 | Code.Thinktecture | Error | Thinktecture | Error | OneSidedBoundAnalyzer
RASM2004 | Rhino.RhinoCommon | Error | RhinoCommon | Error | ActiveDocumentAnalyzer
RASM2005 | Rhino.RhinoCommon | Error | RhinoCommon | Error | ScriptRunnerAnalyzer
RASM2007 | Rhino.RhinoCommon | Error | RhinoCommon | Error | DisplayModeOverrideAnalyzer
RASM2008 | Rhino.RhinoCommon | Error | RhinoCommon | Error | MacGuardAnalyzer
RASM2201 | Rhino.Eto | Error | Eto | Error | CachedInstanceAnalyzer
RASM3001 | Code.CSharp | Error | CSharp | Error | SingleReaderAnalyzer
RASM3002 | Code.CSharp | Error | CSharp | Error | CatchAllArmAnalyzer
RASM3004 | Code.CSharp | Error | CSharp | Error | CatchAllArmAnalyzer
RASM3007 | Code.CSharp | Error | CSharp | Error | TypeParameterTestAnalyzer
RASM3009 | Code.CSharp | Error | CSharp | Error | QualifiedNameAnalyzer
RASM3010 | Code.CSharp | Error | CSharp | Error | QualifiedNameAnalyzer
RASM3012 | Code.CSharp | Error | CSharp | Error | SingleReaderAnalyzer
RASM3013 | Code.CSharp | Error | CSharp | Error | ValueFactoryOverloadAnalyzer
RASM3014 | Code.CSharp | Error | CSharp | Error | QualifiedNameAnalyzer
RASM3015 | Code.CSharp | Error | CSharp | Error | SingleReaderAnalyzer
RASM3101 | Code.CSharp | Error | CSharp | Error | TypeNameTextAnalyzer
RASM3102 | Code.CSharp | Error | CSharp | Error | SentinelAnalyzer
RASM3104 | Code.CSharp | Error | CSharp | Error | CapturedWriteAnalyzer
RASM3105 | Code.CSharp | Error | CSharp | Error | NullForgivingAnalyzer
RASM3110 | Code.CSharp | Error | CSharp | Error | TrySiblingAnalyzer
RASM3115 | Code.CSharp | Error | CSharp | Error | EncodedHandoffAnalyzer
RASM3116 | Code.CSharp | Error | CSharp | Error | EscapeCharacterAnalyzer
RASM3117 | Code.CSharp | Error | CSharp | Error | TrailingCommaAnalyzer
