#let flowchart = {
  import "syntax.typ": items, orientation, quoted, source, styling

  // --- [VALUES] ------------------------------------------------------------------------

  let markers = (
    arrow: ("", ">"), "none": ("", ""), both: ("<", ">"),
    circle: ("", "o"), circles: ("o", "o"), cross: ("", "x"), crosses: ("x", "x"),
  )

  let line-strokes = (normal: "-", thick: "=")
  let edge-fields = ("curve", "animate", "animation", "step")

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [FORMATTING]

  let indexed(prefix, values) = values.pairs().enumerate().map(((index, (key, value))) => (key, prefix + str(index), value))

  let caption(value, settings) = {
    let text = quoted(value)
    if settings.at("markdown", default: false) { "\"`" + text.slice(1, -1) + "`\"" } else { text }
  }

  let scalar(value) = if type(value) == str {
    let escaped = json.encode(value, pretty: false).slice(1, -1)
    "\"" + escaped.replace("\\\"", "\\u0022").replace("#", "\\u0023") + "\""
  } else if type(value) == array {
    "[" + value.map(scalar).join(",") + "]"
  } else {
    json.encode(value, pretty: false)
  }

  let metadata(id, fields) = if fields != (:) {
    id + "@{" + fields.pairs().map(((key, value)) => scalar(key) + ": " + scalar(value)).join(", ") + "}"
  }

  let presentation(class-ids, id, settings, directive: "style", target: none) = (
    items(settings.at("classes", default: none)).map(name => "class " + id + " " + class-ids.at(name)),
    styling(directive, if target == none { id } else { target }, settings.at("style", default: (:))),
  )

  let operator(edge) = {
    let line = edge.at("line", default: "normal")
    let length = edge.at("length", default: 1)
    let (start, end) = markers.at(edge.at("arrow", default: "arrow"))
    if line == "invisible" {
      "~" * (length + 2)
    } else {
      let stroke = if line == "dotted" {
        "-" + "." * length + "-"
      } else {
        line-strokes.at(line) * (length + if end == "" { 2 } else { 1 })
      }
      start + stroke + end
    }
  }

  // --- [SUBGRAPHS]

  let tree(prefix, groups) = indexed(prefix, groups).map(((key, id, value)) => {
    let settings = (label: key, members: (), groups: (:), direction: none, properties: (:)) + value
    (key: key, id: id, members: items(settings.members), children: tree(id + "_", settings.groups), settings: settings)
  })

  let walk(groups) = groups.map(group => (group,) + walk(group.children)).join(default: ())

  let node-lines(class-ids, vertex) = {
    let settings = vertex.settings
    let shape = if settings.shape == none { (:) } else { (shape: settings.shape) }
    (
      vertex.id + "[" + caption(settings.label, settings) + "]",
      metadata(vertex.id, settings.properties + shape),
      presentation(class-ids, vertex.id, settings),
    )
  }

  let group-lines(class-ids, members, groups) = groups.map(group => (
    "subgraph " + group.id + " [" + caption(group.settings.label, group.settings) + "]",
    orientation(group.settings.direction),
    group.members.map(key => members.at(key)),
    group-lines(class-ids, members, group.children),
    "end",
    metadata(group.id, group.settings.properties),
    presentation(class-ids, group.id, group.settings),
  ))

  // --- [EMISSION]

  let edge-rows(ids, edges) = edges.map(value => {
    let (pairs, settings) = if type(value) == dictionary {
      let destinations = items(value.to)
      (items(value.from).map(from => destinations.map(to => (from, to))).join(default: ()), value)
    } else { (value.windows(2), (:)) }
    if pairs != () {
      let title = settings.at("label", default: none)
      let link = operator(settings) + if title == none { "" } else { "|" + caption(title, settings) + "|" }
      let fields = edge-fields.filter(key => key in settings).map(key => (key, settings.at(key))).to-dict()
      pairs.map(((from, to)) => (ids.at(from), ids.at(to), link, fields, settings))
    } else { () }
  }).join(default: ())

  let flowchart(nodes, edges, direction: ttb, groups: (:), classes: (:), link-style: (:), ..options) = {
    let class-ids = indexed("c", classes).map(((key, id, _)) => (key, id)).to-dict() + (default: "default")
    let nodes = indexed("n", nodes).map(((key, id, value)) => (
      key, (id: id, settings: (label: key, properties: (:), shape: none) + if type(value) == dictionary { value } else { (label: value) }),
    )).to-dict()
    let groups = tree("g", groups)
    let nested = walk(groups)
    let members = nested.map(group => group.members).join(default: ()).dedup().map(key => (key, nodes.at(key).id)).to-dict()
    let ids = (
      nodes.pairs().map(((key, vertex)) => (key, vertex.id)) +
      nested.map(group => (group.key, group.id))
    ).to-dict()

    source(
      orientation(direction, prefix: "flowchart"),
      (
        classes.pairs().map(((key, fields)) => styling("classDef", class-ids.at(key), fields)),
        nodes.keys().filter(key => key not in members).map(key => node-lines(class-ids, nodes.at(key))),
        group-lines(class-ids, members, groups),
        members.keys().map(key => node-lines(class-ids, nodes.at(key))),
        edge-rows(ids, edges).enumerate().map(((index, (from, to, link, fields, settings))) => {
          let id = "e" + str(index)
          (from + " " + id + "@" + link + " " + to, metadata(id, fields), presentation(class-ids, id, settings, directive: "linkStyle", target: str(index)))
        }),
        styling("linkStyle", "default", link-style),
      ),
      ..options,
    )
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  flowchart
}
