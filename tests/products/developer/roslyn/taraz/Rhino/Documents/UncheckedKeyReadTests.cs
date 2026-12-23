using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Documents;
using Xunit;

namespace Taraz.Tests.Rhino.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UncheckedKeyReadTests : CodeFixVerifier<UncheckedKeyReadRule, RhinoCodeFix, CSharpCodeFixTest<UncheckedKeyReadRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AKeyTestProtectsOnlyThatKeyInThatDictionaryUntilTheKeyChanges()
        => VerifyAnalyzerAsync("""
        using Rhino;
        using Rhino.Collections;

        internal static class Preferences {
            internal static object Read(ArchivableDictionary entries, ArchivableDictionary defaults, string key) {
                if (!entries.ContainsKey(key)) return {|#0:defaults[key]|};
                object value = entries[key];
                key = "fallback";
                return value is string ? value : {|#1:entries[key]|};
            }

            internal static string Unit(PersistentSettings settings, bool optional)
                => optional ? settings.GetString("unit", "mm") : {|#2:settings.GetString("unit")|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("defaults[key]", "ArchivableDictionary.TryGetValue"),
        Diagnostic().WithLocation(1).WithArguments("entries[key]", "ArchivableDictionary.TryGetValue"),
        Diagnostic().WithLocation(2).WithArguments("""settings.GetString("unit")""", "PersistentSettings.TryGetString"));

    [Fact]
    public Task AnOrdinarySettingAndAChildCanHaveTheSameName()
        => VerifyAnalyzerAsync("""
        using Rhino;

        internal static class Preferences {
            internal static PersistentSettings? Panel(PersistentSettings settings, string name)
                => settings.TryGetString(name, out _) ? {|TRH0205:settings.GetChild(name)|} : null;

            internal static string? Title(PersistentSettings settings, string name)
                => settings.TryGetChild(name, out _) ? {|TRH0205:settings.GetString(name)|} : null;

            internal static PersistentSettings? Child(PersistentSettings settings, string name)
                => settings.TryGetChild(name, out _) ? settings.GetChild(name) : null;
        }
        """);

    [Fact]
    public Task AFilteredCatchCanStillLetAMissingEnumKeyEscape()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Collections.Generic;
        using Rhino.Collections;

        internal enum View { Plan, Elevation }

        internal static class Preferences {
            internal static View Read(ArchivableDictionary values, bool optional) {
                try {
                    return {|TRH0205:values.GetEnumValue<View>()|};
                } catch (KeyNotFoundException) when (optional) {
                    return View.Plan;
                }
            }

            internal static View Read(ArchivableDictionary values) {
                try {
                    return values.GetEnumValue<View>();
                } catch (KeyNotFoundException) {
                    return View.Plan;
                }
            }

            internal static View Any(ArchivableDictionary values) {
                try {
                    return values.GetEnumValue<View>();
                } catch (Exception) {
                    return View.Plan;
                }
            }

            internal static View Known(ArchivableDictionary values)
                => values.ContainsKey(nameof(View)) ? values.GetEnumValue<View>() : View.Plan;
        }
        """);
}
