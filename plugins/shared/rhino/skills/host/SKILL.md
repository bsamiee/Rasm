---
name: host
description: "Use when driving Rhino or Grasshopper 2, integrating their SDKs, or evaluating geometry through Rhino.Compute"
---

# [RHINO_HOST]

Use `rhino-mcp-platform` for Rhino documents and Grasshopper 2 canvases. Use Rhino.Compute for HTTP geometry calls. Leave applications in the background.

[REFERENCES]:
- [01]-[CPP_SDK](references/cpp-sdk.md): Build settings, types, ownership, threads, and interop of the C++ SDK
- [02]-[NATIVE_SURFACE](references/native-surface.md): Managed and native extension points for modeling, interaction, display, and rendering
- [03]-[GRASSHOPPER_2](references/grasshopper-2.md): Author components, evaluate archives, and integrate graph-owned controls and preview

[SCRIPTS]:
- [01]-[INSTANCES](scripts/Instances.cs): Documents, slots, and Grasshopper 2 documents of each Rhino the router reaches

## [01]-[TOOLS]

Use `list_slots` to resolve the process and listener. Open a slot explicitly when the task needs its own process.

- `get_context` reads the selected model, viewport and open canvas summaries without opening editors
- `run_csharp` executes on Rhino's main thread. Use `__rhino_doc__` for the slot's document and `Console.WriteLine` for returned output
- Put `#r "<assembly>"` directives before statements in a `run_csharp` script

Match a member to both the referenced SDK and the target host build. On macOS, installed assemblies are under `<rhino-app>/Contents/Frameworks/RhCore.framework/Resources`, abbreviated `<rhcore>`.
- Project reference -> Use `roslyn-codelens` and `inspect_external_assembly` with the declaring namespace
- Installed assembly -> Read the adjacent XML for signatures and use `ilspycmd -t <Namespace.Type> <assembly>` for behavior and visibility
- Under `<rhcore>`, locate `RhinoCommon.dll` or `ManagedPlugIns/Grasshopper2Plugin.rhp/Grasshopper2.dll` and `GrasshopperIO.dll`

## [02]-[SESSION]

Sessions run in order:
1. `dotnet run scripts/Instances.cs` lists each Rhino with its slots, documents, and Grasshopper 2 documents
2. With none listed, `open -g -a "<rhino-app>" --args -nosplash` opens an untitled document in the background for the router to adopt
3. Use `close_doc` to close the task's document. Pass `path` to save first, or omit it to discard the document

Rhino and its router follow host rules:
- Documents hold the listener a slot names, and a Rhino opened from Dock or Finder waits at its Start window with no document
- Launch arguments reach a new instance alone, so a Rhino at its Start window leaves it through File > New or a quit and the launch above
- Tool calls with no slot listed start a Rhino that takes focus, and one already at its Start window fails that start with `startup_timeout`
- Listeners start where RhinoAI's MCP auto-load option is on and one of its agents is enabled, or where `RHINO_MCP_AUTOSTART_PORT` holds a value
- Start, progress, Settings, and About panels hide while Rhino is inactive, and a window capture still shows them
- `close_slot` closes a router-started process. Closing an adopted process goes through its application and can prompt to save
- Passive viewport hover on macOS requires a main document window. An active getter can receive pointer samples under its own rules

Slots can change owners, and writes check their document:
- Match the slot document's path or runtime serial before writing, then resolve the target object by ID in that document
- `open_doc` imports into the current model. Use a Rhino document open when saved settings, views and tables must come from the file
- Write an issue copy with `Write3dmFile` and `UpdateDocumentPath = false`
- Reopen the written file with `File3dm.Read` and compare the changed object's ID, geometry, and units
- `save_doc` success and a matching object count can describe another revision
- Match `rhinocode list --json` to the process role and document path, and pass the full `pipeId` to `--rhino`
- `compute.geometry` entries belong to the worker

## [03]-[DOCUMENT_EDITS]

Keep a preview and its eventual document edit separate while Rhino owns the getter. Resolve the target document, object and subobject from the initiating command or pointer event. Compute on owned geometry and take tolerance and units from that document. Reacquire document objects by identifier before applying the result on the host thread.

- Use the command's undo record for command edits and one `BeginUndoRecord` scope for a modeless commit outside a command
- End a record when its returned serial is nonzero. Commit once per gesture and discard the preview on cancellation or document close
- Keep persistent identity and attributes when replacing geometry. An edit that creates a new model object returns its new ID
- Redraw all affected document views after a model edit. Redraw only the affected view after a camera change

## [04]-[GRASSHOPPER_2]

- Use `g2_get_canvas_graph` to identify the open graph and its wires. Use `g2_describe_component` for port selectors before wiring
- Use proxy IDs to place types and instance IDs to address placed objects
- `g2_apply_graph` can leave successful placements and wires after a failed step. Use its returned key map and step results to resume
- Set `replace: false` when an input must keep existing sources. For successive edits, defer the solve until the last operation
- Use `g2_solve_canvas` for phase and object diagnostics, then read required graph outputs for the requested result

## [05]-[COMPUTE]

In classic Grasshopper on Mac, open File → Preferences → Solver → Hops → Use local rhino.compute instance. Hops manages a proxy and Rhino workers.

Use the configured proxy URL from desktop, VM or container clients. A forwarded call still uses the original worker and its license. An independent Linux worker uses McNeel's `rhino-compute` package and core-hour billing.

### [05.1]-[GEOMETRY_CLIENTS]

Use `rhino3dm` for archive reads and local openNURBS geometry. Use Compute when the calculation requires RhinoCommon on a worker. Read `/sdk` on that worker for available operations and use `RhinoComputeKey` when the proxy requires a key. [Compute features](https://developer.rhino3d.com/guides/compute/features/)

- .NET -> use `/sdk/csharp` from the chosen worker for `RhinoCompute.cs` and operation signatures
- Python -> set `compute_rhino3d.Util.url` and `Util.apiKey`
- JavaScript or TypeScript -> set `compute-rhino3d` fields `url` and `apiKey`

Python and JavaScript clients concatenate the base URL and endpoint, so end the configured base URL with `/`. Their settings and .NET's `ComputeServer` settings apply to the process or module. Set them once for a single endpoint. For requests to different workers from one service, use URL and key per request through its HTTP client. The generated .NET client uses synchronous `HttpWebRequest`. Use its method signatures with an asynchronous HTTP client where calls need cancellation or run in a shared service. [McNeel .NET guide](https://developer.rhino3d.com/guides/compute/compute-net-getting-started/)

Prefer explicit method overload routes. POST a positional argument array with the receiver first for an instance call. When the method returns `ref` or `out` values, read the result first and the remaining slots in signature order. Keep the source model's units and tolerances with the request.

### [05.2]-[GRASSHOPPER_DEFINITIONS]

POST `.gh` or `.ghx` as base64 `algo` to `/io` for named ports and `supporteddataformats`. A server-readable definition can use `pointer`. POST the same definition and named inputs to `/grasshopper`. For a capture replayed on another worker, use inline `algo` and clear `pointer` so a cached or remote definition cannot take priority. Grasshopper 2 `.ghz` files use the Grasshopper 2 evaluator. [Definition endpoints](https://github.com/mcneel/compute.rhino3d/blob/9.x/src/compute.geometry/ResthopperEndpoints.cs)

- JSON trees -> use McNeel's `EvaluateDefinition` in Python or `evaluateDefinition` in JavaScript for `values` trees
- Native Grasshopper trees -> export Last Solve request from Hops and replay `dataformat: 1` with `values-grasshopper` intact

Native values use the Grasshopper archive codec and worker-side plug-ins supplying their data types. Read `values-grasshopper.Data` when present, even when a response reports `dataformat: 0`. Keep branch paths, null slots, object IDs, attributes and units through the application boundary. [Schema](https://github.com/mcneel/compute.rhino3d/blob/9.x/src/compute.geometry/IO/Schema.cs) · [Tree codec](https://github.com/mcneel/compute.rhino3d/blob/9.x/src/compute.geometry/IO/GhPath.cs)

### [05.3]-[DIAGNOSTICS]

- Use `/healthcheck` for the proxy, `/activechildren?initialize=false` for worker count, and `/version` to exercise startup
- Read HTTP status and the response body, including Grasshopper `errors` in a successful HTTP response
- Worker responds while the macOS proxy stalls -> inspect `$TMPDIR/Compute/Logs` for socket discovery and proxy errors
- Compare returned geometry, object IDs, units and attributes against the source

## [06]-[SDK_BEHAVIOR]

RhinoCommon, Grasshopper 2, and C++ SDK members answering otherwise than their names or documentation say:

| [INDEX] | [MEMBER]                                  | [ANSWER]                                      | [USE]                                     |
| :-----: | :---------------------------------------- | :-------------------------------------------- | :---------------------------------------- |
|  [01]   | `SpaceMorph.Morph` on a non-NURBS curve   | Line ends move alone, circles collapse        | `ToNurbsCurve` first                      |
|  [02]   | `Curve.IsContinuous` at a closed start    | Always smooth                                 | Test at domain end                        |
|  [03]   | `Sun.Vector`                              | Direction light travels                       | Negated vector as direction to sun        |
|  [04]   | `ScaleValue.Create` on `1:2:3`            | `1:2`, remaining text unreported              | `LengthValue.Create` on tail, same parser |
|  [05]   | `NamedViewTable.RestoreWithAspectRatio`   | Ends Rhino on macOS                           | `Restore`, `RhinoViewport.Size` to ratio  |
|  [06]   | `PlugIn.Id` inside its constructor        | Empty                                         | `GuidAttribute` of the plug-in assembly   |
|  [07]   | `Panels.RegisterPanel`                    | Refused unless public and constructible       | Public Eto control, public constructor    |
|  [08]   | `RhinoOffsetCurveNormal` with parameters  | One per control point, shorter lists overread | Greville points of the curve alone        |
|  [09]   | `ON_MESH_POINT::SetFacePoint`             | Refuses weights off 1 by `ON_ZERO_TOLERANCE`  | Weighted sum of face corners              |
|  [10]   | `CRhinoDisplayBrush`                      | Declared in no header                         | `CRhinoDisplayPipeline_Fill2dDisplayPath` |
|  [11]   | `DrawOverlay` by `ViewCaptureSettings`    | Temporary feedback can be skipped             | `DrawForeground` while `IsInViewCapture`  |
|  [12]   | `RhinoView.Size` setter                   | Changes nothing on macOS                      | `RhinoViewport.Size` setter               |
|  [13]   | `HostUtils.RegisterDynamicCommand`        | Plain kind, transform and selection lost      | `PlugIn.RegisterCommand`                  |
|  [14]   | `ObjectAttributes.SetDisplayModeOverride` | `false` on append, `true` on replace          | `GetDisplayModeOverride` read after it    |
