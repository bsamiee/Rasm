# [TRZ2023]

Resolve a table index in the document that consumes it. The rule follows SDK members that return row indexes and keeps uses guarded by a comparison that establishes the same document.

## [01]-[REPORTS]

```csharp
int index = source.InstanceDefinitions.Find("Frame").Index;
target.Objects.AddInstanceObject(index, Transform.Identity);
```

## [02]-[KEEPS]

```csharp
InstanceDefinition definition = source.InstanceDefinitions.Find("Frame");
target.Objects.AddInstanceObject(target.InstanceDefinitions.Find(definition.Id, true).Index, Transform.Identity);

if (ReferenceEquals(source, target))
    target.Layers.SetCurrentLayerIndex(source.Layers.CurrentLayerIndex, true);
```
