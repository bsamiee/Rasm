# [TRZ2023]

Resolve a table index in the document that consumes it. The rule follows SDK members that return or take row indexes of layers, materials, linetypes, dimension styles, instance definitions, groups, hatch patterns and section styles. Uses guarded by a comparison that establishes the same document stay, including `Equals` calls on documents or serial numbers.

## [01]-[REPORTS]

```csharp
int index = source.InstanceDefinitions.Find("Frame").Index;
target.Objects.AddInstanceObject(index, Transform.Identity);

target.Layers.FindName("Walls").LinetypeIndex = source.Linetypes.Find("Dashed");
```

## [02]-[KEEPS]

```csharp
InstanceDefinition definition = source.InstanceDefinitions.Find("Frame");
target.Objects.AddInstanceObject(target.InstanceDefinitions.Find(definition.Id, true).Index, Transform.Identity);

if (ReferenceEquals(source, target))
    target.Layers.SetCurrentLayerIndex(source.Layers.CurrentLayerIndex, true);
```
