# [TRZ2038]

Use the SDK member for a command sent as a silent script with no entry in the recent command list. TRZ2038 reports a script of one command, its quoted file path, and Enter. A command that opens a dialog needs its `-` prefix.

Other options and inputs select work the member does not do. A menu script, an echoed script, or a macro that cancels the current command also changes Rhino's command interface. Rendering commands have no document member.

## [01]-[REPORTS]

```csharp
internal static bool Undone() => RhinoApp.RunScript("_Undo", echo: false);

internal static bool Exported(string path) => RhinoApp.RunScript($"_-Export \"{path}\" _Enter", echo: false);
```

## [02]-[KEEPS]

```csharp
internal static bool Undone(RhinoDoc document) => document.Undo();

internal static bool Drawn() => RhinoApp.RunScript("_Line 0,0,0 10,0,0", echo: false);

internal static bool Rendered() => RhinoApp.RunScript("_-Render", echo: false);

internal static bool Queued(string suffix) => RhinoApp.RunScript("_Undo" + suffix, echo: false);

internal static bool AddedToRecentCommands() => RhinoApp.RunMenuScript("_Undo");
```
