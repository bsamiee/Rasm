# [TRZ2044]

Static Rhino document events and watchers created with `includeHeadlessDocuments` disabled skip headless documents. A handler that checks for one of those documents can never match. Enable headless delivery and dispose the watcher when the subscription ends.

RhinoCommon keeps weak references to headless documents during a native read. To preserve plug-in data stored in `RuntimeData`, retain the document from `BeginOpenDocument` until the open call returns. Collection before that point can leave the caller with a new wrapper and an empty table.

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
