---
name: dotnet-ui
description: "Use when drawing or hosting .NET UI, covering interaction, layout, rendering, shaped text, and native control integration"
---

# [DOTNET_UI]

[REFERENCES]:
- [01]-[SKIA](references/skia.md): SkiaSharp drawing, resource ownership, and GPU presentation
- [02]-[TEXT](references/text.md): Text drawn by the application, from reading order and shaping to carets and composition
- [03]-[ETO](references/eto.md): Native controls, pixel interop, and platform events

## [01]-[INTERACTION]

Choose native controls when they supply the required interaction and layout. Draw when interaction depends on shared custom geometry or application-rendered frames. Keep placement and state transitions independent of the host toolkit.

- Decode host input into typed actions and derive paint, hits, keyboard order, tooltips, and accessibility frames from one placed tree
- Give actions stable identities across measurement and paint. Release capture and focus when an action disappears or the host takes either back
- Keep preview, commit, and cancel distinct. Derive undo labels and accessible values from the committed action, target, and culture
- Route text through native composition. Use a native editor or implement its marked text, selection, range bounds, and cancellation contract
- Project role, actions, value, and bounds once per accessible part. Keep the currently focused item reachable through virtualization
- Use one theme projection per appearance change and distinguish requested interaction, dismissal, and cancellation at a windowless boundary

## [02]-[PLACEMENT]

- Measure fractional logical sizes under the current style and available space. Resolve responsive alternatives before placing controls
- Window variable-size collections by stable item keys and measured bounds. Preserve the visible anchor when rows resize, move, or arrive
- Take one clock sample for placement, clip, and hit testing. Interpolate shared edges once and derive adjacent intervals from them
- Resolve reduced motion to the final interaction state. Schedule animation while a visible transition or timed material needs another frame
- Convert invalidation to device pixels by rounding outward once. Include old and new paint bounds, glyph overhang, and filter reach
- On host scale or extent changes, publish the backing and its placement together. Reuse logical layout and recordings whose inputs agree

## [03]-[RENDERING]

- Choose raster for CPU presentation and a GPU target for shared textures. Bind extent, row stride, alpha, and color space at the adapter
- Restrict repaint to damage on retained backing. Redraw a fresh drawable or copy in unchanged pixels from a retained backing
- Cull with conservative painted bounds in the canvas coordinate space. Include stroke, shadow, filter, and descendant reach
- Retain stable outlines, glyph runs, and display lists. Rasterize a subtree when replay costs more than reuse and a copy
- Key a raster by source revision, physical size, scale, color format, color space, and device generation. Bound cache retention
- Isolate timed paints and moving children from cached content. Group opacity, filtered content, and a backdrop each have distinct inputs
- Sample the backdrop beyond the output shape by the filter's reach. Composite through the original coverage and respect stacking order
- Bind runtime effects by the compiled uniform and child layout. Keep one immutable program and confine binding storage to the draw

## [04]-[ART_AND_COLOR]

- Parse Svg.Skia art off the paint path. Keep one picture per source, viewport, stylesheet, font resolver, and external asset revision
- Resolve SVG `currentColor` before recording art that defines its own colors. Tint reusable silhouettes from their coverage at draw time
- Resolve animation assets before painting and draw with the scene clock. Supply a still state under reduced motion
- Use Unicolour for palette conversion, contrast, and gamut mapping at style resolution. Derive transforms and curves once for pixel passes
- Give `SKColorF` and pixels their actual color space. Use a linear target for linear-light composition and a float format for extended range
- Give the compositor the target's pixel format and color space. Resolve display range at presentation so edits keep scene-referred values

## [05]-[TEXT]

- Shape with resolved face, axes, direction, language, and features. Keep cluster and grapheme mappings for hits, carets, and selection
- Measure advances for layout and ink for damage. Resolve fallback before measuring and keep its metrics relative to the primary baseline
- Shape a paragraph once and break it for each width from the same runs. Key shaped runs by text, style, and language
- Use paint-only overrides to recolor laid text. Invalidate layout when a change affects metrics, wrap, direction, or fallback

## [06]-[PRESENTATION]

- Resolve the native adapter at mount. Bind host subscriptions to load and unload and keep view operations on their dispatcher
- For CPU presentation, lock host pixels, wrap their stride in Skia, paint, dispose the Skia surface, unlock, then blit
- Acquire a GPU drawable when ready to record. Order presentation after rendering through the host queue or shared synchronization primitive
- Publish asynchronous results against mount identity, source revision, and display target. Release superseded results when their readers finish
- Treat target unavailability, device loss, and a failed submission as separate outcomes. Refresh resources belonging to a replaced device
