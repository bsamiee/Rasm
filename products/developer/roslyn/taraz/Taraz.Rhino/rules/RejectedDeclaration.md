# [TRZ2309]

Grasshopper 2 refuses incompatible conversion signatures, generic methods, and conversions with `Merit.Zilch`. A non-generic method on a generic type can register through a delegate bound to the constructed type. The input and output must still differ after binding. Plug-in discovery cannot construct an open conversion repository, and a method obtained from the open type definition still has unbound parameters.

Grasshopper keeps the first conversion registered for an input and output type. It registers its own conversions before those of a plug-in, and it discovers repositories in parallel, so a second method for the same pair is dropped.

Plug-in assemblies need an assembly `Guid` attribute. Assistants derive `TypeAssistant<T>`, which turns text support on when both `Format` and `Parse` are overridden and storage support when both `Write` and `Read` are.

Preferences list a setting with a `Nomen` from a static field of a non-generic type. Findings also cover constant malformed composite formats, settings missing a name or file or holding a type the reader cannot deserialize, registration arguments the host refuses, parameters added twice, and assignments overwriting the sandbox subscription list. A custom format supplied at runtime is not reported.

Assign a parameter's short code to `FallbackName`. `VariableParameterMaintenance` runs on every load, and a generated `UserName` assigned there replaces the name a user typed.

Check conversion and assistant registration results because Grasshopper can refuse them. Use an `int`-backed enum with integer preset helpers.

Read hashes from a solution started in a validating mode, through `StartWait` or an awaited `Start`. Disable plug-in resolution for file loads on a headless path. Read an `int` metadata entry before widening it to `BigInteger`. Find unbaked objects with `BakeDataState.None` in a separate search.

An immediate second solve can cancel the first or reuse its component results under a different solution ID. Schedule automatic solves on active documents and let the caller start an inert document's solution.

`History.FirstUndo` and `History.FirstRedo` point in opposite directions. Only the current undo record can be withdrawn with a single undo. Removing an older record changes the history even if no undo ran.

`PluginRequirements.Restorable` excludes every core plug-in. Check `Missing` for core failures before requesting packages.

## [01]-[REPORTS]

```csharp
[Merit(Merit.Fair)]
public static int Counted(string text) => text.Length;
```

```csharp
ConversionRepository.CustomError(typeof(string), typeof(int), "Cannot convert {2}");
```

## [02]-[KEEPS]

```csharp
[Merit(Merit.Fair)]
public static void Counted(string text, out int count) => count = text.Length;
```

```csharp
ConversionRepository.CustomError(typeof(string), typeof(int), "Cannot convert {0} to {1}");
```
