// --- [OPERATIONS] ----------------------------------------------------------------------

#let mermaid(source, alt: auto, fallback: auto, block: true, ..options) = {
  let diagram = raw(source, lang: "mermaid", block: block)
  if "mermaid" in sys {
    sys.mermaid(diagram, alt: alt, fallback: fallback, ..options)
  } else if fallback == auto {
    diagram
  } else {
    fallback
  }
}
