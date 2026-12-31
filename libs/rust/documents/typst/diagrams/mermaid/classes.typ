#let classes = {
  import "syntax.typ": label, orientation, quoted, source, styling

  // --- [VALUES] ------------------------------------------------------------------------

  let visibilities = (public: "+", private: "-", protected: "#", package: "~")

  let links = (
    association: "-->", undirected: "--", composition: "*--", aggregation: "o--",
    inheritance: "--|>", realization: "..|>", dependency: "..>", trace: "..",
  )

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [FORMATTING]

  let ids(prefix, values) = values.keys().enumerate().map(((index, key)) => (key, prefix + str(index))).to-dict()
  let member-text(value) = label(value).replace(regex("[{}()~$*+-]"), match => "#" + str(match.text.to-unicode()) + ";")
  let generic(arguments) = if arguments != () { "~" + arguments.join(", ") + "~" } else { "" }
  let visibility(value) = visibilities.at(value, default: "")

  let multiplicity(value) = if value != none {
    if type(value) == array {
      let (minimum, maximum) = value
      quoted(if minimum == maximum { minimum } else { str(minimum) + ".." + if maximum == none { "*" } else { str(maximum) } })
    } else { quoted(value) }
  }

  let relationship(class-ids, edge) = {
    let edge = (kind: "association", label: none, from-count: none, to-count: none) + edge
    (
      class-ids.at(edge.from), multiplicity(edge.from-count), links.at(edge.kind), multiplicity(edge.to-count), class-ids.at(edge.to),
      if edge.label != none { ": " + member-text(edge.label) },
    ).filter(part => part != none).join(" ")
  }

  // --- [DECLARATIONS]

  let resolve(model, value, parameters) = {
    let spec = if type(value) == dictionary { value } else { (name: value) }
    let arguments = spec.at("arguments", default: ()).map(value => resolve(model, value, parameters))
    let target = if spec.name != none and spec.name in model and spec.name not in parameters { spec.name }
    let caption = if target == none { spec.name } else { model.at(target).at("label", default: target) }
    let direct = if target == none { () } else { (target,) }
    (
      text: if caption != none { member-text(caption) + generic(arguments.map(it => it.text)) },
      target: target,
      fields: if target == none { arguments.map(it => it.fields).flatten() } else { direct },
      uses: direct + arguments.map(it => it.uses).flatten(),
    )
  }

  let declare-fields(model, parameters, fields) = fields.pairs().map(((name, spec)) => {
    let settings = if type(spec) == dictionary { spec } else { (type: spec) }
    let field = (type: none, visibility: "", static: false, count: auto, from-count: none, ownership: auto, label: name) + settings
    let value = resolve(model, field.type, parameters)
    let kind = if field.ownership == auto {
      if field.static { "dependency" } else { "association" }
    } else { field.ownership }
    let targets = if kind == none { () } else if "target" in field {
      (field.target,).filter(it => it != none)
    } else { (if kind == "dependency" { value.uses } else { value.fields }).dedup() }
    (
      text: visibility(field.visibility) + (value.text, member-text(field.label)).filter(it => it != none).join(" ") + if field.static { "$" } else { "" },
      edges: targets.map(to => (
        to: to, kind: kind, label: field.label, from-count: field.from-count,
        to-count: if kind != "dependency" {
          if field.count != auto { field.count } else if to == value.target { 1 }
        },
      )),
      uses: if kind == none { () } else { value.uses },
    )
  })

  let declare-methods(model, parameters, methods) = methods.pairs().map(((name, specs)) => {
    let specs = if type(specs) == array { specs } else { (specs,) }
    specs.map(spec => {
      let method = (label: name, parameters: (:), returns: none, visibility: "", static: false, abstract: false) + spec
      let inputs = method.parameters.pairs().map(((name, value)) => (name, resolve(model, value, parameters)))
      let result = resolve(model, method.returns, parameters)
      let arguments = inputs.map(((name, value)) => (value.text, member-text(name)).filter(it => it != none).join(" "))
      let classifier = if method.static { "$" } else if method.abstract { "*" } else { "" }
      (
        text: visibility(method.visibility) + member-text(method.label) + "(" + arguments.join(", ") + ")" +
          classifier + if result.text != none { " " + result.text } else { "" },
        uses: inputs.map(((_, value)) => value.uses).flatten() + result.uses,
      )
    })
  }).flatten()

  let declare-class(model, class-ids, style-ids, key, class) = {
    let class = (
      label: key, parameters: (), fields: (:), methods: (:), stereotype: none,
      extends: (), implements: (), notes: (), styles: (), style: (:),
    ) + class
    let id = class-ids.at(key)
    let fields = declare-fields(model, class.parameters, class.fields)
    let methods = declare-methods(model, class.parameters, class.methods)
    let members = (
      if class.stereotype != none { "<<" + member-text(class.stereotype) + ">>" },
      fields.map(it => it.text), methods.map(it => it.text),
    ).flatten().filter(it => it != none)
    let header = "class " + id + generic(class.parameters.map(member-text)) + "[" + quoted(class.label) + "]"
    let structural = (
      fields.map(it => it.edges),
      class.extends.map(to => (to: to, kind: "inheritance")),
      class.implements.map(to => (to: to, kind: "realization")),
    ).flatten()
    let connected = ((key,) + structural.map(it => it.to)).map(to => (to, true)).to-dict()
    let dependencies = (fields + methods).map(it => it.uses).flatten().dedup()
      .filter(to => to not in connected).map(to => (to: to, kind: "dependency"))

    (key, (
      body: (
        if members == () { header } else { (header + " {", members, "}") },
        class.notes.map(note => "note for " + id + " " + quoted(note)),
      ),
      styles: class.styles.map(name => "cssClass " + quoted(id) + " " + style-ids.at(name)),
      style: styling("style", id, class.style),
      edges: (structural + dependencies).map(edge => relationship(class-ids, (from: key) + edge)),
    ))
  }

  // --- [NAMESPACES]

  let namespaces(groups, prefix) = groups.pairs().enumerate().map(((index, (key, group))) => {
    let id = prefix + str(index)
    let group = (label: key, members: (), groups: (:), notes: ()) + group
    (id: id, label: group.label, members: group.members.dedup(), children: namespaces(group.groups, id + "_"), notes: group.notes)
  })

  let bindings(groups) = groups.map(group => (
    group.members.map(key => (key, group.id)) + bindings(group.children)
  )).join(default: ())

  let group-lines(groups, owners, declarations) = groups.map(group => (
    "namespace " + group.id + "[" + quoted(group.label) + "] {",
    group.members.filter(key => owners.at(key) == group.id).map(key => declarations.at(key).body),
    group.notes.map(note => "note " + quoted(note)),
    group-lines(group.children, owners, declarations), "}",
  ))

  // --- [EMISSION]

  let classes(model, relations: (), groups: (:), styles: (:), notes: (), direction: ttb, ..options) = {
    let class-ids = ids("c", model)
    let style-ids = ids("s", styles) + (default: "default")
    let declarations = model.pairs().map(((key, class)) => declare-class(model, class-ids, style-ids, key, class)).to-dict()
    let groups = namespaces(groups, "n")
    let owners = bindings(groups).to-dict()

    source("classDiagram", (
      orientation(direction),
      declarations.keys().filter(key => key not in owners).map(key => declarations.at(key).body),
      group-lines(groups, owners, declarations),
      notes.map(note => "note " + quoted(note)),
      (declarations.values().map(it => it.edges).flatten() + relations.map(edge => relationship(class-ids, edge))).dedup(),
      declarations.values().map(it => it.styles),
      styles.pairs().map(((key, properties)) => styling("classDef", style-ids.at(key), properties)),
      declarations.values().map(it => it.style),
    ), ..options)
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  classes
}
