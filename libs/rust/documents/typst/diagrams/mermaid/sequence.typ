#let sequence = {
  import "syntax.typ": items, label, source

  // --- [VALUES] ------------------------------------------------------------------------

  let branch-token = (alt: "else", par: "and", par_over: "and", critical: "option")
  let fragment-label = (loop: "loop", opt: "opt", "break": "break")
  let heads = (filled: ">>", open: ")", "none": ">", cross: "x", bidirectional: ">>")

  let half-heads = (
    "half-top": ("|\\", "/|"), "half-bottom": ("|/", "\\|"),
    "stick-top": ("\\\\", "//"), "stick-bottom": ("//", "\\\\"),
  )

  let strokes = (solid: "-", dotted: "--")
  let escapes = (";": "\\u003b", "%": "\\u0025", "&": "\\u0026", "#": "\\u0023")

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [FORMATTING]

  let caption(value, fields) = {
    let wrap = fields.at("wrap", default: auto)
    (if wrap == auto { "" } else if wrap { "wrap: " } else { "nowrap: " }) + label(value)
  }

  let css(fill) = {
    let (red, green, blue, alpha) = rgb(fill).components()
    "rgba(" + (red, green, blue).map(channel => str(channel / 1%) + "%").join(", ") + ", " + str(alpha / 100%) + ")"
  }

  let numbered(value) = {
    if value == true { "autonumber" }
    else if value == false { "autonumber off" }
    else { "autonumber " + str(value.at("start", default: 1)) + " " + str(value.at("step", default: 1)) }
  }

  let arrow-token(head, stroke, reverse) = {
    let dash = strokes.at(stroke)
    if head in half-heads {
      let (forward, back) = half-heads.at(head)
      if reverse { back + dash } else { dash + forward }
    } else { (if head == "bidirectional" { "<<" } else { "" }) + dash + heads.at(head) }
  }

  // --- [EVENTS]

  let build-lifelines(participants) = participants.pairs().enumerate().map(((index, (key, participant))) => {
    let properties = if type(participant) == dictionary { participant } else { (label: participant) }
    let id = "p" + str(index + 1)
    let kind = properties.at("kind", default: "participant")
    let metadata = if kind in ("actor", "participant") { "" } else { "@" + json.encode((type: kind), pretty: false) }
    let role = if kind == "actor" { "actor" } else { "participant" }
    let declaration = role + " " + id + metadata + " as " + caption(properties.at("label", default: key), properties)
    (key, (id: id, declaration: declaration, box: properties.at("box", default: none), properties: properties))
  }).to-dict()

  let render-events(lifelines, events) = {
    let id(key) = lifelines.at(key).id
    events.map(event => {
      if "from" in event {
        let from = id(event.from)
        let to = lifelines.at(event.to)
        let arrow = arrow-token(event.at("head", default: "filled"), event.at("stroke", default: "solid"), event.at("reverse", default: false))
        let central = event.at("central", default: (:))
        let center-from = central.at("from", default: false)
        let center-to = central.at("to", default: false)
        let activate = event.at("activate", default: false)
        let deactivate = event.at("deactivate", default: false)
        let inline = not center-from and not center-to
        let marker = if center-to { "()" } else if inline and activate { "+" } else if inline and deactivate { "-" } else { "" }
        let create = if event.at("create", default: false) { (key: event.to, declaration: "create " + to.declaration) }
        let destroy = if "destroy" in event { "destroy " + id(event.destroy) }
        let signal = from + (if center-from { "()" } else { "" }) + arrow + marker + to.id
        (
          create, destroy, signal + ": " + caption(event.at("message", default: ""), event),
          if activate and not inline { "activate " + to.id },
          if deactivate and (activate or not inline) { "deactivate " + from },
        )
      } else if "note" in event {
        let placement = if "over" in event {
          "over " + items(event.over).map(id).join(", ")
        } else if "left" in event {
          "left of " + id(event.left)
        } else {
          "right of " + id(event.right)
        }
        "Note " + placement + ": " + caption(event.note, event)
      } else if "fragment" in event {
        let kind = event.fragment
        let separator = branch-token.at(kind, default: none)
        if separator != none {
          let branches = event.branches.enumerate().map(((index, branch)) => (
            (if index == 0 { kind } else { separator }) + " " + caption(branch.label, branch),
            render-events(lifelines, branch.events),
          ))
          if branches != () { (branches, "end") }
        } else {
          let start = if kind == "rect" { "rect " + css(event.fill) } else {
            fragment-label.at(kind) + " " + caption(event.label, event)
          }
          (start, render-events(lifelines, event.events), "end")
        }
      } else if "activate" in event {
        "activate " + id(event.activate)
      } else if "deactivate" in event {
        "deactivate " + id(event.deactivate)
      } else {
        numbered(event.number)
      }
    })
  }

  // --- [EMISSION]

  let declare-participants(lifelines, boxes, created) = {
    let initial = lifelines.pairs().filter(((key, _)) => key not in created).map(pair => pair.last())
    ((none,) + initial + (none,)).windows(3).map(((previous, participant, next)) => {
      let group = participant.box
      let open = if group != none and (previous == none or previous.box != group) {
        let settings = boxes.at(group, default: (:))
        let fill = settings.at("fill", default: none)
        "box " + (if fill == none { "transparent" } else { css(fill) }) + " " + caption(settings.at("label", default: group), settings).replace(")", "#41;")
      }
      let close = if group != none and (next == none or next.box != group) { "end" }
      (open, participant.declaration, close)
    })
  }

  let lifeline-metadata(lifelines) = lifelines.values().map(lifeline => ("properties", "links").map(field => {
    let values = lifeline.properties.at(field, default: (:))
    if values != (:) {
      field + " " + lifeline.id + ": " + json.encode(values, pretty: false).replace(regex("[;%&#]"), match => escapes.at(match.text))
    }
  }))

  let sequence(participants, events, boxes: (:), number: false, ..options) = {
    let lifelines = build-lifelines(participants)
    let statements = render-events(lifelines, events).flatten()
    let created = statements.filter(line => type(line) == dictionary).map(line => (line.key, true)).to-dict()
    let declarations = declare-participants(lifelines, boxes, created)
    let body = statements.map(line => if type(line) == dictionary { line.declaration } else { line })

    source("sequenceDiagram", (declarations, if number != false { numbered(number) }, body, lifeline-metadata(lifelines)), ..options)
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  sequence
}
