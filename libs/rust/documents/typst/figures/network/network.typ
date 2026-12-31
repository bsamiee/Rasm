#let network = {
  import "routes.typ": route

  // --- [VALUES] ------------------------------------------------------------------------

  let label-keys = ("start-label", "label", "end-label")
  let edge-options = ("from-port", "to-port", "via", "bounds")

  // --- [OPERATIONS] --------------------------------------------------------------------

  // --- [GEOMETRY]

  let frame(point, size) = (x: point.first(), y: point.last(), ..size)
  let right-of(rect) = rect.x + rect.width
  let bottom-of(rect) = rect.y + rect.height
  let overlaps(a, b) = a.x < right-of(b) and b.x < right-of(a) and a.y < bottom-of(b) and b.y < bottom-of(a)
  let offset((x, y), (dx, dy), scale: 1) = (x + dx * scale, y + dy * scale)
  let centered((x, y), size) = frame((x - size.width / 2, y - size.height / 2), size)

  let bounds(points, outset: 0pt) = {
    let xs = points.map(it => it.first())
    let ys = points.map(it => it.last())
    let x = calc.min(..xs) - outset
    let y = calc.min(..ys) - outset
    (x: x, y: y, width: calc.max(..xs) + outset - x, height: calc.max(..ys) + outset - y)
  }

  let draw-polyline(points, thickness: 0pt, ..style) = {
    let rect = bounds(points, outset: thickness / 2)
    let local = points.map(point => offset(point, (rect.x, rect.y), scale: -1))
    (
      rect: rect,
      body: curve(..style, curve.move(local.first()), ..local.slice(1).map(curve.line)),
    )
  }

  // --- [ROUTING]

  let style(value, edge) = if type(value) == function { value(edge) } else { value }

  let measure-links(edges, stroke, arrow, label) = edges.map(edge => {
    let captions = label-keys.filter(key => edge.at(key, default: none) != none)
      .map(key => (key, label(edge, edge.at(key)))).filter(((_, body)) => body != none)
      .map(((key, body)) => (key: key, body: body, size: measure(body)))
    let sizes = captions.map(item => (item.key + "-size", item.size)).to-dict()
    let pen = style(stroke, edge)
    let pen = if pen == auto { std.stroke(paint: std.text.fill) } else if pen != none { std.stroke(pen) }
    let thickness = if pen == none { 0pt } else if pen.thickness == auto { 1pt } else { pen.thickness.to-absolute() }
    let head = if pen != none { style(arrow, edge) }
    let marker = if head == none { (:) } else { (end-marker: (width: head, height: 1.1 * head)) }
    (edge: edge, captions: captions, pen: pen, thickness: thickness, head: head,
     spec: (..edge, ..sizes, ..marker, shaft-width: thickness))
  })

  let route-links(links, plan, boxes, solved, layout, routing, clearance) = {
    let custom = type(routing) == function
    links.enumerate().map(((index, link)) => {
      let edge = link.edge
      let path = if solved and (layout != auto or not custom) { plan.edges.at(index) }
      let points = if path != none { path.points } else {
        let options = edge.pairs().filter(((key, _)) => key in edge-options).to-dict()
        let connect = if custom { routing } else { route }
        connect(boxes, edge.from, edge.to, clearance: clearance, ..options)
      }
      let segments = points.windows(2).filter(((a, b)) => a != b).map(((a, b)) => {
        let (dx, dy) = offset(b, a, scale: -1)
        let length = calc.norm(dx.pt(), dy.pt()) * 1pt
        (start: a, tip: b, middle: offset(a, (dx, dy), scale: 0.5), length: length, tangent: (dx / length, dy / length))
      })
      (..link, points: points, segments: segments, anchors: if path != none { path } else { (:) },
        path: if path != none { path.at("path", default: none) })
    }).filter(result => result.segments != ())
  }

  let draw-curves(routed) = routed.map(result => {
    let (pen, thickness, head) = result
    if pen == none { () } else {
      let paint = if pen.paint == auto { black } else { pen.paint }
      let path = result.path
      let line = if path == none { draw-polyline(result.points, thickness: thickness, stroke: pen) } else {
        let (commands, tangent, ..rect) = path
        (rect: rect, body: curve(..commands, stroke: pen))
      }
      if head == none or head == 0pt {
        (line,)
      } else {
        let segment = result.segments.last()
        let depth = calc.min(head.to-absolute(), segment.length)
        let (x, y) = if path != none and path.tangent != none { path.tangent } else { segment.tangent }
        let base = offset(segment.tip, (x, y), scale: -depth)
        let wings = (-0.55, 0.55).map(side => offset(base, (-y, x), scale: depth * side))
        (line, draw-polyline((segment.tip, ..wings, segment.tip), fill: paint))
      }
    }
  }).flatten()

  let place-labels(boxes, routed, clearance) = {
    let obstacles = boxes.values() + routed.map(result => {
      result.segments.map(part => bounds((part.start, part.tip), outset: clearance / 2))
    }).flatten()
    routed.fold((), (placed, result) => {
      result.captions.fold(placed, (placed, caption) => {
        let (body, size) = caption
        let key = caption.key + "-position"
        let given = result.edge.at(key, default: auto)
        let position = if given in (auto, none) { result.anchors.at(key, default: none) } else { given }
        let rect = if position != auto and position != none {
          centered(position.map(it => it.to-absolute()), size)
        } else {
          let segments = if key == "start-label-position" { (result.segments.first(),) }
            else if key == "end-label-position" { (result.segments.last(),) }
            else { result.segments.sorted(key: part => -part.length) }
          let candidates = segments.map(part => {
            let (x, y) = part.tangent
            let preferred = if y < 0 or (y == 0 and x < 0) { -1 } else { 1 }
            let distance = calc.abs(y) * size.width / 2 + calc.abs(x) * size.height / 2 + clearance
            (preferred, -preferred).map(side => centered(offset(part.middle, (y, -x), scale: distance * side), size))
          }).flatten()
          let occupied = obstacles + placed.map(item => item.rect)
          candidates.sorted(key: candidate => occupied.filter(rect => overlaps(candidate, rect)).len()).first()
        }
        placed + ((rect: rect, body: body),)
      })
    })
  }

  // --- [RENDERING]

  let render-canvas(nodes, edges, positions, groups, layout, routing, clearance, node, stroke, arrow, label) = {
    let clearance = clearance.to-absolute()
    let contents = nodes.pairs().map(((id, body)) => {
      let drawn = node(id, body)
      (id, if type(drawn) == dictionary { drawn } else { (body: drawn) })
    }).to-dict()
    let sizes = contents.map(entry => {
      let (body, ..settings) = entry
      settings + measure(body)
    })
    let containers = groups.map(group => {
      let title = group.at("title", default: none)
      (padding: clearance, ..group, ..if title == none { (:) } else { (title-size: measure(title)) })
    })
    let links = measure-links(edges, stroke, arrow, label)
    let custom = type(routing) == function
    let plan = if positions != auto and containers == (:) and custom and layout == auto and sizes.keys().all(id => id in positions) {
      sizes.pairs().map(((id, size)) => (id, frame(positions.at(id).map(it => it.to-absolute()), size))).to-dict()
    } else {
      let solve = if layout != auto { layout } else {
        sys.shoal.with(spacing: (edge: 2 * clearance), routing: if custom { auto } else { routing })
      }
      let settings = if containers == (:) { (:) } else { (groups: containers) }
      let fixed = if positions == auto { (:) } else { (positions: positions) }
      let specs = links.map(link => if custom and layout == auto {
        link.spec.pairs().filter(((key, _)) => key not in ("via", "bounds")).to-dict()
      } else { link.spec })
      solve(sizes, specs, ..settings, ..fixed)
    }
    let solved = type(plan.at("edges", default: none)) == array
    let boxes = (if solved { plan.nodes } else { plan }).pairs().map(((key, box)) => (key, sizes.at(key) + box)).to-dict()
    let routed = route-links(links, plan, boxes, solved, layout, routing, clearance)
    let curves = draw-curves(routed)
    let labels = place-labels(boxes, routed, clearance)

    let panels = containers.pairs().map(((id, group)) => {
      let bounds = plan.groups.at(id)
      let (width, height, title-position) = bounds
      let body = rect(width: width, height: height, ..group.at("style", default: (:)))
      ((rect: bounds, body: body), if title-position != none {
        (rect: centered(title-position, group.title-size), body: group.title)
      })
    }).sorted(key: pair => -(pair.first().rect.width.pt() * pair.first().rect.height.pt()))
    let backgrounds = panels.map(pair => pair.first())
    let titles = panels.map(pair => pair.last()).filter(item => item != none)
    let pieces = backgrounds + curves + contents.pairs().map(((id, entry)) => (rect: boxes.at(id), body: entry.body)) + titles + labels
    let extent = bounds(pieces.map(piece => (
      (piece.rect.x, piece.rect.y),
      (right-of(piece.rect), bottom-of(piece.rect)),
    )).join(default: ((0pt, 0pt),)))
    block(width: extent.width, height: extent.height, breakable: false, pieces.map(piece => {
      let rect = piece.rect
      place(
        left + top, dx: rect.x - extent.x, dy: rect.y - extent.y,
        block(width: rect.width, height: rect.height, spacing: 0pt, breakable: false, piece.body),
      )
    }).join())
  }

  let render-html(drawing, groups, nodes, edges, alt) = {
    let titles = groups.pairs().map(((id, group)) => [#strong(id) #group.at("title", default: none)])
    let entries = nodes.pairs().map(((id, body)) => [#strong(id) #body])
    let connections = edges.map(edge => {
      let text = label-keys.map(key => edge.at(key, default: none)).filter(body => body != none)
      [#(edge.from) → #(edge.to) #text.join([ · ])]
    })
    std.html.elem("figure", {
      std.html.elem("div", attrs: (aria-hidden: "true", style: "max-width:100%;overflow:auto"), std.html.frame(drawing))
      std.html.elem("details", std.html.elem("summary")[Network data] + list(..titles, ..entries) + list(..connections))
      if alt != none { std.html.elem("figcaption", alt) }
    })
  }

  let network(
    nodes,
    edges,
    positions: auto,
    groups: (:),
    layout: auto,
    routing: auto,
    clearance: 4pt,
    node: (id, body) => body,
    stroke: auto,
    arrow: 4pt,
    label: (edge, body) => body,
    alt: none,
    html: auto,
  ) = context {
    if target() == "paged" {
      let drawing = render-canvas(nodes, edges, positions, groups, layout, routing, clearance, node, stroke, arrow, label)
      if alt == none { drawing } else { figure(drawing, alt: alt, numbering: none) }
    } else if html != auto {
      html
    } else {
      render-html(render-canvas(nodes, edges, positions, groups, layout, routing, clearance, node, stroke, arrow, label), groups, nodes, edges, alt)
    }
  }

  // --- [EXPORTS] -----------------------------------------------------------------------

  network
}
