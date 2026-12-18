# [TRZ2048]

Give Rhino a panel it can construct or a provider it can register once. A panel must be public, concrete, and top-level. It needs a `GuidAttribute` and a public constructor taking no arguments, a `uint`, a `RhinoDoc`, or a `Guid` and a `RhinoDoc`. A successful plug-in load scans the plug-in assembly for exported render mesh providers with public parameterless constructors. A registration that survives through a successful return from `OnLoad` will be repeated by that scan.

Display conduits start disabled. Enable it before discarding its reference, or return the instance to the caller that controls its lifetime.

Return the description of a custom object from its own text. `AddRhinoObject` reads `ShortDescription` before the document holds the object, and `base.ShortDescription` throws without a document object.

## [01]-[REPORTS]

```csharp
internal sealed class Overlay : DisplayConduit;

internal static class Overlays {
    internal static void Show() => _ = new Overlay();
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Overlay : DisplayConduit;

internal static class Overlays {
    internal static Overlay Shown() => new Overlay { Enabled = true };
}

[Guid("29704509-1963-4B01-BBFE-C8DAB55D451B")]
public sealed class Sheet(Guid instance, RhinoDoc doc) : Eto.Forms.Panel {
    public Guid Instance { get; } = instance;

    public RhinoDoc Document { get; } = doc;
}
```
