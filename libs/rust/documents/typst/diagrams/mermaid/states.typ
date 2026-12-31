#let states = {
  import "syntax.typ": label, orientation, quoted, source, styling

  // --- [VALUES] ------------------------------------------------------------------------

  let markers = (choice: "<<choice>>", fork: "<<fork>>", join: "<<join>>")
  let sides = (left: "left", right: "right")

  // --- [OPERATIONS] --------------------------------------------------------------------

  let transition-label(transition) = {
    let caption = transition.at("label", default: none)
    if caption != none { str(caption) } else {
      let (trigger, guard, effect) = ("trigger", "guard", "effect").map(key => transition.at(key, default: none))
      (
        if trigger != none { str(trigger) },
        if guard != none { "[" + str(guard) + "]" },
        if effect != none { "/ " + str(effect) },
      ).filter(part => part != none).join(" ", default: "")
    }
  }

  let render(nodes, transitions, scope) = {
    let ids = nodes.keys().enumerate().map(((index, key)) => (key, scope + "s" + str(index))).to-dict()
    let endpoint(key) = if key == none { "[*]" } else { ids.at(key) }
    let declarations = nodes.pairs().map(((key, node)) => {
      let state = if type(node) == dictionary { node } else { (label: node) }
      let id = ids.at(key)
      let kind = state.at("kind", default: none)
      let regions = state.at("regions", default: ())
      let header = "state " + quoted(state.at("label", default: key)) + " as " + id
      let declaration = if kind != none {
        "state " + id + " " + markers.at(kind)
      } else if regions.len() == 0 {
        header
      } else {
        (
          header + " {",
          orientation(state.at("direction", default: auto)),
          regions.enumerate().map(((index, region)) => (
            orientation(region.at("direction", default: auto)),
            render(region.nodes, region.transitions, id + "r" + str(index)),
          )).intersperse("--"),
          "}",
        )
      }
      let note = state.at("note", default: none)
      (
        declaration,
        if note != none {
          let settings = if type(note) == dictionary { note } else { (text: note) }
          "note " + sides.at(settings.at("side", default: "right")) + " of " + id + " : " + label(settings.text)
        },
        styling("style", id, state.at("style", default: (:))),
      )
    })
    let links = transitions.map(transition => {
      let caption = transition-label(transition)
      let edge = endpoint(transition.from) + " --> " + endpoint(transition.to)
      edge + if caption == "" { "" } else { " : " + label(caption) }
    })
    (declarations, links)
  }

  let states(nodes, transitions, direction: auto, ..options) = {
    source("stateDiagram-v2", (orientation(direction), render(nodes, transitions, "")), ..options)
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  states
}
