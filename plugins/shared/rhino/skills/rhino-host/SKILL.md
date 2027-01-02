---
name: rhino-host
description: "Use when driving a Rhino document, .3dm file, Grasshopper 2 canvas or Rhino.Compute request, or writing against RhinoCommon, Grasshopper 2, or the C++ SDK"
---

# [RHINO_HOST]

Use `rhino-mcp-platform` for Rhino documents and Grasshopper 2 canvases. Use Rhino.Compute for HTTP geometry calls. Leave applications in the background.

[REFERENCES]:
- [01]-[CPP_SDK](references/cpp-sdk.md): Build settings, types, ownership, threads, and interop of the C++ SDK
- [02]-[NATIVE_SURFACE](references/native-surface.md): Native or managed route to a Rhino capability
- [03]-[GRASSHOPPER_2](references/grasshopper-2.md): Grasshopper 2 SDK members for documents, solutions, canvas input, and preview

[SCRIPTS]:
- [01]-[INSTANCES](scripts/Instances.cs): Documents, slots, and Grasshopper 2 documents of each Rhino the router reaches

## [01]-[TOOLS]

Tools load through ToolSearch as `mcp__plugin_rhino_rhino-mcp-platform__<tool>`:
- `run_csharp` compiles C# 10 on Rhino's main thread with `__rhino_doc__` as the slot's `RhinoDoc`, and returns what `Console.WriteLine` prints
- `run_csharp` adds missing `using` lines for `System`, `System.Linq`, and `System.Collections.Generic` after leading `#` lines, so `#r` goes first
- Each `g2_` tool opens the Grasshopper 2 editor where none is open
- `get_context` reads selection, viewport, document, and canvas summaries without opening a canvas

On macOS, look up installed members under `<rhino-app>/Contents/Frameworks/RhCore.framework/Resources`, abbreviated `<rhcore>`.
- Referenced build of a project -> `ilspycmd -l cisde <dll>`, then `ilspycmd -t <Namespace.Type> <dll>`
- Installed RhinoCommon -> `ilspycmd -t <Namespace.Type> <rhcore>/RhinoCommon.dll`
- Installed Grasshopper 2 -> `ilspycmd -t <Namespace.Type> <rhcore>/ManagedPlugIns/Grasshopper2Plugin.rhp/Grasshopper2.dll`
- Installed Grasshopper 2 archives -> `ilspycmd -t <Namespace.Type> <rhcore>/ManagedPlugIns/Grasshopper2Plugin.rhp/GrasshopperIO.dll`

## [02]-[SESSION]

Sessions run in order:
1. `dotnet run scripts/Instances.cs` lists each Rhino with its slots, documents, and Grasshopper 2 documents
2. With none listed, `open -g -a "<rhino-app>" --args -nosplash` opens an untitled document in the background for the router to adopt
3. Use `close_doc` to close the task's document. Pass `path` to save first, or omit it to discard the document

Rhino and its router follow host rules:
- Documents hold the listener a slot names, and a Rhino opened from Dock or Finder waits at its Start window with no document
- Launch arguments reach a new instance alone, so a Rhino at its Start window leaves it through File > New or a quit and the launch above
- Tool calls with no slot listed start a Rhino that takes focus, and one already at its Start window fails that start with `startup_timeout`
- Listeners start with each document when RhinoAI's MCP auto-load is on or `RHINO_MCP_AUTOSTART_PORT` is set, unless an administrator disallows MCP
- Open an Eto menu of an inactive Rhino by pointer in its window, as an accessibility press can leave it with no event or key window and abort Rhino
- Start, progress, Settings, and About panels hide while Rhino is inactive, and a window capture still shows them
- `close_slot` closes a router-started process. Closing an adopted process goes through its application and can prompt to save
- Rhino 9.4 on macOS can ignore viewport hover in the background. Observe the expected widget state after delivery

Slots can change owners, and writes check their document:
- Resolve the `RhinoDoc` by full path and a known object ID inside the `run_csharp` call that writes it
- `open_doc` imports into the current document, so settings, views, and tables of a file need a Rhino open
- Write an issue copy with `Write3dmFile` and `UpdateDocumentPath = false`
- Reopen the written file with `File3dm.Read` and compare the changed object's ID, geometry, and units
- `save_doc` success and a matching object count can describe another revision
- Match `rhinocode list --json` to the process role and document path, and pass the full `pipeId` to `--rhino`
- `compute.geometry` entries belong to the worker
- GH2 edits target the active canvas. Record its document and existing wires before replacing connections

## [03]-[GRASSHOPPER_2]

- Use `g2_get_canvas_graph` to identify the current graph, document objects and wires before changing the active canvas
- Read port order and accepted types from `g2_describe_component`, and diagnostics from `g2_solve_canvas` after edits
- Apply connected components together with `g2_apply_graph`, which places types by proxy ID or name and maps keys to instance IDs
- `g2_apply_graph` reports each step and goes on past a failure, and removes existing input sources unless `replace` is `false`
- `solve: false` on every `g2_apply_graph` call but the last solves a series once
- Save `.ghz` with `DocumentIO.Save` and read it with `DocumentIO.Open`
- For a batch, load the archive in a Rhino process with Grasshopper 2, duplicate it into an inert document, and expose the inner graph as a cluster
- Bind `Listen` and `Shout` by unique, case-sensitive user name
- Preserve tree paths, nulls, units, and tolerances across the boundary, and tell a missing output from an empty tree
- Check solution phase, messages and the actual geometric invariant before publishing. A completed solution can still produce overlapping rooms

## [04]-[COMPUTE]

Install Hops through Rhino's Package Manager. On Rhino 9.2 or later for Mac, select File → Preferences → Solver → Hops → Use local rhino.compute instance in Grasshopper. Hops manages a proxy and separate Rhino workers. [Mac setup](https://discourse.mcneel.com/t/hops-9-0-2-rhino-compute-now-runs-on-your-mac/225751)

Use the configured proxy URL from desktop, VM, or container clients. Hops usually listens on loopback port 6500. Forward it over SSH when the client cannot reach it. Forwarded calls use the original worker and its license. An independent Linux worker uses McNeel's `rhino-compute` package and core-hour billing. [Linux setup](https://developer.rhino3d.com/guides/compute/compute-linux-getting-started/)

### [04.1]-[GEOMETRY_CLIENTS]

Use `rhino3dm` for archive reads and local openNURBS geometry. Use Compute when the calculation requires RhinoCommon on a worker. Read `/sdk` on that worker for available operations and use `RhinoComputeKey` when the proxy requires a key. [Compute features](https://developer.rhino3d.com/guides/compute/features/)

- .NET -> use `/sdk/csharp` from the chosen worker for `RhinoCompute.cs` and operation signatures
- Python -> set `compute_rhino3d.Util.url` and `Util.apiKey`
- JavaScript or TypeScript -> set `compute-rhino3d` fields `url` and `apiKey`

Python and JavaScript clients concatenate the base URL and endpoint, so end the configured base URL with `/`. Their settings and .NET's `ComputeServer` settings apply to the process or module. Set them once for a single endpoint. For requests to different workers from one service, use URL and key per request through its HTTP client. The generated .NET client uses synchronous `HttpWebRequest`. Use its method signatures with an asynchronous HTTP client where calls need cancellation or run in a shared service. [McNeel .NET guide](https://developer.rhino3d.com/guides/compute/compute-net-getting-started/)

Prefer explicit method overload routes. POST a positional argument array with the receiver first for an instance call. When the method returns `ref` or `out` values, read the result first and the remaining slots in signature order. Keep the source model's units and tolerances with the request.

### [04.2]-[GRASSHOPPER_DEFINITIONS]

POST `.gh` or `.ghx` as base64 `algo` to `/io` for named ports and `supporteddataformats`. A server-readable definition can use `pointer`. POST the same definition and named inputs to `/grasshopper`. For a capture replayed on another worker, use inline `algo` and clear `pointer` so a cached or remote definition cannot take priority. Grasshopper 2 `.ghz` files use the Grasshopper 2 evaluator. [Definition endpoints](https://github.com/mcneel/compute.rhino3d/blob/9.x/src/compute.geometry/ResthopperEndpoints.cs)

- JSON trees -> use McNeel's `EvaluateDefinition` in Python or `evaluateDefinition` in JavaScript for `values` trees
- Native Grasshopper trees -> export Last Solve request from Hops and replay `dataformat: 1` with `values-grasshopper` intact

Native values use the Grasshopper archive codec and worker-side plug-ins supplying their data types. Read `values-grasshopper.Data` when present, even when a response reports `dataformat: 0`. Keep branch paths, null slots, object IDs, attributes and units through the application boundary. [Schema](https://github.com/mcneel/compute.rhino3d/blob/9.x/src/compute.geometry/IO/Schema.cs) · [Tree codec](https://github.com/mcneel/compute.rhino3d/blob/9.x/src/compute.geometry/IO/GhPath.cs)

### [04.3]-[DIAGNOSTICS]

- Use `/healthcheck` for the proxy, `/activechildren?initialize=false` for worker count, and `/version` to exercise startup
- Read HTTP status and the response body, including Grasshopper `errors` in a successful HTTP response
- Worker responds while the macOS proxy stalls -> inspect `$TMPDIR/Compute/Logs` for socket discovery in Hops 9.0.2
- Compare returned geometry, object IDs, units and attributes against the source

## [05]-[SDK_BEHAVIOR]

RhinoCommon, Grasshopper 2, and C++ SDK members answering otherwise than their names or documentation say:

| [INDEX] | [MEMBER]                                     | [ANSWER]                                      | [USE]                                     |
| :-----: | :------------------------------------------- | :-------------------------------------------- | :---------------------------------------- |
|  [01]   | `SpaceMorph.Morph` on a non-NURBS curve      | Line ends move alone, circles collapse        | `ToNurbsCurve` first                      |
|  [02]   | `Curve.IsContinuous` at a closed start       | Always smooth                                 | Test at domain end                        |
|  [03]   | `Sun.Vector`                                 | Direction light travels                       | Negated vector as direction to sun        |
|  [04]   | `ScaleValue.Create` on `1:2:3`               | `1:2`, remaining text unreported              | `LengthValue.Create` on tail, same parser |
|  [05]   | `NamedViewTable.RestoreWithAspectRatio`      | Ends Rhino on macOS                           | `Restore`, `RhinoViewport.Size` to ratio  |
|  [06]   | `PlugIn.Id` inside its constructor           | Empty                                         | `GuidAttribute` of the plug-in assembly   |
|  [07]   | `Panels.RegisterPanel`                       | Refused unless public and constructible       | Public Eto control, public constructor    |
|  [08]   | `RhinoOffsetCurveNormal` with parameters     | One per control point, shorter lists overread | Greville points of the curve alone        |
|  [09]   | `ON_MESH_POINT::SetFacePoint`                | Refuses weights off 1 by `ON_ZERO_TOLERANCE`  | Weighted sum of face corners              |
|  [10]   | `CRhinoDisplayBrush`                         | Declared in no header                         | `CRhinoDisplayPipeline_Fill2dDisplayPath` |
|  [11]   | Grasshopper 2 parameter of an unknown type   | Generic parameter                             | Registered type with its own parameter    |
|  [12]   | Empty metadata list of a Grasshopper 2 twig  | Throws, as each item needs an entry           | No list                                   |
|  [13]   | `DrawOverlay` by `ViewCaptureSettings`       | Never called                                  | `DrawForeground` while `IsInViewCapture`  |
|  [14]   | `RhinoView.Size` setter                      | Changes nothing on macOS                      | `RhinoViewport.Size` setter               |
|  [15]   | `HostUtils.RegisterDynamicCommand`           | Plain kind, transform and selection lost      | `PlugIn.RegisterCommand`                  |
|  [16]   | `ObjectAttributes.SetDisplayModeOverride`    | `false` on append, `true` on replace          | `GetDisplayModeOverride` read after it    |
|  [17]   | `AbstractParameter.ExpressionEnabled`        | `true` on every new parameter                 | Non-blank `ExpressionText` beside it      |
|  [18]   | Grasshopper 2 pin on a component, no input   | Throws in `CreateCoverageStencils`, 9.4.26356 | One input on the component                |
|  [19]   | `ObjectTable` under LINQ `Select`, `OrderBy` | Indexed slots, deleted objects and `null`     | `GetObjectList` with default settings     |
|  [20]   | `ObjectTable.GetObjectIdList` on macOS       | IDs of no object, 9.4.26356                   | `Id` of each `GetObjectList` object       |
|  [21]   | `GetObject.AppendToPickList`                 | Object list stays empty                       | `GetMultiple` again, preselection off     |
|  [22]   | `CRhinoViewport::FromViewportId`             | Viewport of any open document holding the id  | `CRhinoDoc::ViewportFromId`               |
|  [23]   | `GroupTable.RemapObjects`                    | Groups of the active document, wrong indices  | `Add`, then `ModifyAttributes` per object |
|  [24]   | `ObjectTable.GripUpdate`                     | Null for unmoved grips, active document alone | `ActiveDoc` compared before it            |
|  [25]   | `AngularDimension.GetDisplayLines`           | `true` with empty lines and arcs, 9.4.26357   | `ON_DimAngular::GetDisplayLines`          |
|  [26]   | `OrdinateDimension.GetDisplayLines`          | `false` for every dimension, 9.4.26357        | `ON_DimOrdinate::GetDisplayLines`         |
