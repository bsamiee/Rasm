#let architecture = {
  import "syntax.typ": items, quoted, source

  // --- [VALUES] ------------------------------------------------------------------------

  let sides = ((left, "L"), (right, "R"), (top, "T"), (bottom, "B"))
  let axes = (row: right, column: bottom)
  let directions = ((ltr, right), (rtl, left), (ttb, bottom), (btt, top))
  let arrows = (forward: ("", ">"), backward: ("<", ""), both: ("<", ">"), "none": ("", ""))

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [ELEMENTS]

  let record(value) = if type(value) == dictionary { value } else { (label: value) }
  let endpoint(value) = if type(value) == dictionary { value } else { (node: value) }
  let icon(settings) = if "icon" in settings and settings.icon != none { "(" + settings.icon + ")" } else { "" }

  let caption(value) = if value == none { "" } else {
    "[" + quoted(value).replace("\\", "#92;") + "]"
  }

  let normalize-groups(groups) = {
    let lineage(key) = if key == none { () } else {
      (key,) + lineage(record(groups.at(key)).at("parent", default: none))
    }
    groups.pairs().enumerate().map(((index, (key, value))) => (
      key,
      (label: key, parent: none) + record(value) + (id: "g" + str(index), lineage: lineage(key)),
    )).to-dict()
  }

  let normalize-nodes(services, junctions) = (services.pairs().map(((key, value)) => (
    key,
    (label: key, group: none) + record(value) + (kind: "service"),
  )) + junctions.pairs().map(((key, group)) => (
    key, (kind: "junction", group: group, label: none),
  ))).enumerate().map(((index, (key, value))) => (
    key, value + (id: "n" + str(index)),
  )).to-dict()

  // --- [ALIGNMENT]

  let port(side) = sides.find(pair => pair.first() == side).last()
  let opposite(side) = (right, left, bottom, top).at(sides.position(pair => pair.first() == side))
  let default-port(direction) = directions.find(pair => pair.first() == direction).last()

  let reaches(paths, frontier, target, visited: (:)) = target in frontier or (frontier != () and {
    let visited = visited + frontier.map(node => (node, none)).to-dict()
    let next = frontier.map(node => paths.at(node, default: ())).flatten()
      .filter(node => node not in visited).map(node => (node, none)).to-dict().keys()
    reaches(paths, next, target, visited: visited)
  })

  let build-alignments(align) = align.pairs().map(((axis, lines)) => lines.map(line => (
    axis: axis,
    side: axes.at(axis),
    members: line,
  ))).flatten()

  let build-adjacency(align) = align.pairs().map(((axis, lines)) => (
    axis, lines.map(line => line.windows(2).map(((from, to)) => (from: from, to: to))).flatten()
      .fold((:), (paths, step) => paths + ((step.from): paths.at(step.from, default: ()) + (step.to,))),
  )).to-dict()

  let route(alignments, adjacency, fallback-port, from, to) = if from == to { fallback-port } else {
    let line = alignments.find(line => from in line.members and to in line.members)
    if line != none {
      if line.members.position(key => key == from) < line.members.position(key => key == to) { line.side }
      else { opposite(line.side) }
    } else {
      (adjacency.pairs().map(((axis, paths)) => {
        let side = axes.at(axis)
        if reaches(paths, (from,), to) { side }
        else if reaches(paths, (to,), from) { opposite(side) }
      }) + (fallback-port,)).find(side => side != none)
    }
  }

  // --- [EMISSION]

  let connection(groups, nodes, alignments, adjacency, fallback-port, from, to, settings) = {
    let (from, to) = (endpoint(from), endpoint(to))
    let (a, b) = (nodes.at(from.node), nodes.at(to.node))
    let (start, end) = (from.at("port", default: auto), to.at("port", default: auto))
    let start = if start != auto { start }
      else if end != auto { opposite(end) }
      else { route(alignments, adjacency, fallback-port, from.node, to.node) }
    let end = if end == auto { opposite(start) } else { end }
    let boundary(endpoint, node, other) = {
      let choice = endpoint.at("boundary", default: settings.at("boundary", default: false))
      let crosses = if choice == auto {
        let peer = if other.group == none { () } else { groups.at(other.group).lineage }
        node.group != none and node.group not in peer
      } else { choice }
      node.id + if crosses { "{group}" } else { "" }
    }
    let (tail, head) = arrows.at(settings.at("arrow", default: "forward"))
    let middle = tail + "-" + caption(settings.at("label", default: none)) + "-" + head
    (boundary(from, a, b) + ":" + port(start), middle, port(end) + ":" + boundary(to, b, a)).join(" ")
  }

  let architecture(services, connections, groups: (:), junctions: (:), align: (:), direction: ltr, ..options) = {
    let groups = normalize-groups(groups)
    let nodes = normalize-nodes(services, junctions)
    let alignments = build-alignments(align)
    let adjacency = build-adjacency(align)
    let fallback-port = default-port(direction)
    let within(key) = if key == none { "" } else { " in " + groups.at(key).id }

    source(
      "architecture-beta",
      (
        groups.values().sorted(key: group => group.lineage.len()).map(group => {
          "group " + group.id + icon(group) + caption(group.label) + within(group.parent)
        }),
        nodes.values().map(node => {
          let glyph = node.at("icon-text", default: none)
          let symbol = if glyph == none { icon(node) } else { " " + json.encode(str(glyph), pretty: false) }
          node.kind + " " + node.id + symbol + caption(node.label) + within(node.group)
        }),
        connections.map(value => {
          let settings = if type(value) == dictionary { value } else { (path: value) }
          if "path" in settings {
            settings.path.windows(2).map(((from, to)) => connection(groups, nodes, alignments, adjacency, fallback-port, from, to, settings))
          } else {
            items(settings.from).map(from => items(settings.to).map(to => connection(groups, nodes, alignments, adjacency, fallback-port, from, to, settings)))
          }
        }),
        alignments.map(line => "align " + line.axis + " " + line.members.map(key => nodes.at(key).id).join(" ")),
      ),
      ..options,
    )
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  architecture
}
