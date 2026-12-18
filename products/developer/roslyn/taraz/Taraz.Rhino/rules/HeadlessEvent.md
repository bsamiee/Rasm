# [TRZ2044]

Static Rhino document events skip headless documents. A handler waiting for a particular headless document will never receive a matching event. Use an event watcher with headless delivery enabled and dispose it when the subscription ends.

## [01]-[REPORTS]

```csharp
using RhinoDoc document = RhinoDoc.CreateHeadless(null);
EventHandler<RhinoObjectEventArgs> handler = (_, e) => {
    if (ReferenceEquals(e.TheObject.Document, document)) Count(e);
};
RhinoDoc.AddRhinoObject += handler;
try {
    Populate(document);
}
finally {
    RhinoDoc.AddRhinoObject -= handler;
}
```

## [02]-[KEEPS]

```csharp
using RhinoDoc document = RhinoDoc.CreateHeadless(null);
using EventWatcher watcher = new(includeHeadlessDocuments: true);
watcher.AddRhinoObject += (_, e) => {
    if (ReferenceEquals(e.TheObject.Document, document)) Count(e);
};
Populate(document);
```
