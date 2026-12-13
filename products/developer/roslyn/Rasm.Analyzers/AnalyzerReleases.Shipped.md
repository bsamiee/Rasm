## Release 0.1.0

### New Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
RASM1001 | LanguageExt | Error | ResultLiftAnalyzer
RASM1003 | LanguageExt | Error | ErrorTypeTestAnalyzer
RASM1004 | LanguageExt | Error | ValidationRoundTripAnalyzer
RASM1005 | LanguageExt | Error | SeqSpreadAnalyzer
RASM1007 | LanguageExt | Error | RedundantNarrowingAnalyzer
RASM1008 | LanguageExt | Error | OptionHandlerAnalyzer
RASM1009 | LanguageExt | Error | OptionHandlerAnalyzer
RASM1010 | LanguageExt | Error | RecordLensAnalyzer
RASM1011 | LanguageExt | Error | LiftedContinuationAnalyzer
RASM1012 | LanguageExt | Error | MapFlattenAnalyzer
RASM1013 | LanguageExt | Error | CatchPredicateAnalyzer
RASM1014 | LanguageExt | Error | HandPairedExclusionAnalyzer
RASM1101 | Thinktecture | Error | CatchAllArmAnalyzer
RASM1102 | Thinktecture | Error | DefaultValidationErrorAnalyzer
RASM1103 | Thinktecture | Error | ValidationMessageAnalyzer
RASM1104 | Thinktecture | Error | ThrowingFactoryAnalyzer
RASM1105 | Thinktecture | Error | DataFreeSmartEnumAnalyzer
RASM1106 | Thinktecture | Error | HostPickingUnionAnalyzer
RASM1107 | Thinktecture | Error | OneSidedBoundAnalyzer
RASM1202 | Microsoft.Extensions.Logging | Error | HandWrittenLogAnalyzer
RASM1203 | Microsoft.Extensions.Logging | Error | DoubleReportAnalyzer
RASM1204 | Microsoft.Extensions.Logging | Error | StaticSinkAnalyzer
RASM1205 | Microsoft.Extensions.Logging | Error | LoggerCategoryAnalyzer
RASM1206 | Microsoft.Extensions.Logging | Error | StaticSinkAnalyzer
RASM2002 | RhinoCommon | Error | UncheckedCountAnalyzer
RASM2003 | RhinoCommon | Error | OffUiThreadAnalyzer
RASM2004 | RhinoCommon | Error | ActiveDocumentAnalyzer
RASM2005 | RhinoCommon | Error | ScriptRunnerAnalyzer
RASM2006 | RhinoCommon | Error | UiMarshalAnalyzer
RASM2007 | RhinoCommon | Error | DisplayModeOverrideAnalyzer
RASM2008 | RhinoCommon | Error | MacGuardAnalyzer
RASM2009 | RhinoCommon | Error | GrayscaleCaptureAnalyzer
RASM2010 | RhinoCommon | Error | PageControlAnalyzer
RASM2011 | RhinoCommon | Error | PropertyWriteAnalyzer
RASM2012 | RhinoCommon | Error | OwnedDisplayModeAnalyzer
RASM2014 | RhinoCommon | Error | TextRoundTripAnalyzer
RASM2101 | RhinoCommon | Error | DefaultedSettingAnalyzer
RASM2102 | RhinoCommon | Error | RedrawOwnerAnalyzer
RASM2103 | RhinoCommon | Error | NarrowedDuplicateAnalyzer
RASM2104 | RhinoCommon | Error | PropertyWriteAnalyzer
RASM2105 | RhinoCommon | Error | PropertyWriteAnalyzer
RASM2201 | Eto | Error | CachedInstanceAnalyzer
RASM2202 | Eto | Error | ContainerDisposeAnalyzer
RASM2203 | Eto | Error | RetainedTransferAnalyzer
RASM2204 | Eto | Error | NativeCallbackAnalyzer
RASM2205 | Eto | Error | PlatformHandlerAnalyzer
RASM3001 | CSharp | Error | SingleReaderAnalyzer
RASM3002 | CSharp | Error | CatchAllArmAnalyzer
RASM3003 | CSharp | Error | DiscardedAwaitableAnalyzer
RASM3004 | CSharp | Error | CatchAllArmAnalyzer
RASM3005 | CSharp | Error | NamespaceOwnerAnalyzer
RASM3006 | CSharp | Error | NamespaceOwnerAnalyzer
RASM3007 | CSharp | Error | TypeParameterTestAnalyzer
RASM3009 | CSharp | Error | QualifiedNameAnalyzer
RASM3010 | CSharp | Error | QualifiedNameAnalyzer
RASM3011 | CSharp | Error | RestatedInstanceAnalyzer
RASM3012 | CSharp | Error | SingleReaderAnalyzer
RASM3013 | CSharp | Error | ValueFactoryOverloadAnalyzer
RASM3014 | CSharp | Error | QualifiedNameAnalyzer
RASM3015 | CSharp | Error | SingleReaderAnalyzer
RASM3101 | CSharp | Error | TypeNameTextAnalyzer
RASM3102 | CSharp | Error | SentinelAnalyzer
RASM3104 | CSharp | Error | CapturedWriteAnalyzer
RASM3105 | CSharp | Error | NullForgivingAnalyzer
RASM3106 | CSharp | Error | AmbientClockAnalyzer
RASM3107 | CSharp | Error | AmbientClockAnalyzer
RASM3108 | CSharp | Error | RuntimeBindingAnalyzer
RASM3109 | CSharp | Error | PlaceholderValueAnalyzer
RASM3110 | CSharp | Error | TrySiblingAnalyzer
RASM3111 | CSharp | Error | PlatformMemberAnalyzer
RASM3112 | CSharp | Error | PlatformMemberAnalyzer
RASM3113 | CSharp | Error | PlatformMemberAnalyzer
RASM3114 | CSharp | Error | UnvisitedRecursionAnalyzer
RASM3115 | CSharp | Error | EncodedHandoffAnalyzer
RASM3116 | CSharp | Error | EscapeCharacterAnalyzer
RASM3117 | CSharp | Error | TrailingCommaAnalyzer

## Release 0.1.1

### Removed Rules

Rule ID | Category | Severity | Notes
--------|----------|----------|-------
RASM1010 | LanguageExt | Error | RecordLensAnalyzer
RASM1014 | LanguageExt | Error | HandPairedExclusionAnalyzer
RASM1102 | Thinktecture | Error | DefaultValidationErrorAnalyzer
RASM1103 | Thinktecture | Error | ValidationMessageAnalyzer
RASM1105 | Thinktecture | Error | DataFreeSmartEnumAnalyzer
RASM1106 | Thinktecture | Error | HostPickingUnionAnalyzer
RASM1202 | Microsoft.Extensions.Logging | Error | HandWrittenLogAnalyzer
RASM1203 | Microsoft.Extensions.Logging | Error | DoubleReportAnalyzer
RASM1204 | Microsoft.Extensions.Logging | Error | StaticSinkAnalyzer
RASM1205 | Microsoft.Extensions.Logging | Error | LoggerCategoryAnalyzer
RASM1206 | Microsoft.Extensions.Logging | Error | StaticSinkAnalyzer
RASM2002 | RhinoCommon | Error | UncheckedCountAnalyzer
RASM2003 | RhinoCommon | Error | OffUiThreadAnalyzer
RASM2006 | RhinoCommon | Error | UiMarshalAnalyzer
RASM2009 | RhinoCommon | Error | GrayscaleCaptureAnalyzer
RASM2010 | RhinoCommon | Error | PageControlAnalyzer
RASM2011 | RhinoCommon | Error | PropertyWriteAnalyzer
RASM2012 | RhinoCommon | Error | OwnedDisplayModeAnalyzer
RASM2014 | RhinoCommon | Error | TextRoundTripAnalyzer
RASM2101 | RhinoCommon | Error | DefaultedSettingAnalyzer
RASM2102 | RhinoCommon | Error | RedrawOwnerAnalyzer
RASM2103 | RhinoCommon | Error | NarrowedDuplicateAnalyzer
RASM2104 | RhinoCommon | Error | PropertyWriteAnalyzer
RASM2105 | RhinoCommon | Error | PropertyWriteAnalyzer
RASM2202 | Eto | Error | ContainerDisposeAnalyzer
RASM2203 | Eto | Error | RetainedTransferAnalyzer
RASM2204 | Eto | Error | NativeCallbackAnalyzer
RASM2205 | Eto | Error | PlatformHandlerAnalyzer
RASM3003 | CSharp | Error | DiscardedAwaitableAnalyzer
RASM3005 | CSharp | Error | NamespaceOwnerAnalyzer
RASM3006 | CSharp | Error | NamespaceOwnerAnalyzer
RASM3011 | CSharp | Error | RestatedInstanceAnalyzer
RASM3109 | CSharp | Error | PlaceholderValueAnalyzer
RASM3112 | CSharp | Error | PlatformMemberAnalyzer
RASM3114 | CSharp | Error | UnvisitedRecursionAnalyzer
