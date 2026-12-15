# [TRZ2005]

`RunScript` in command without `ScriptRunner` style, add `Style.ScriptRunner`.

## [01]-[REPORTS]

```csharp
internal sealed class PlainCommand : Command {
    public override string EnglishName => "Plain";

    protected override Result RunCommand(RhinoDoc doc, RunMode mode) => RhinoApp.RunScript("_Line", echo: true) ? Result.Success : Result.Failure;
}
```

## [02]-[KEEPS]

```csharp
[CommandStyle(Style.ScriptRunner)]
internal sealed class ScriptedCommand : Command {
    public override string EnglishName => "Scripted";

    protected override Result RunCommand(RhinoDoc doc, RunMode mode) => RhinoApp.RunScript("_Line", echo: true) ? Result.Success : Result.Failure;
}
```
