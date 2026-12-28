#import "layers.typ": layers
#import "routes.typ": route

#let network(
  nodes,
  edges,
  positions: auto,
  groups: (:),
  layout: auto,
  routing: route,
  clearance: 4pt,
  node: (id, body) => body,
  stroke: auto,
  arrow: 4pt,
  label: (edge, body) => body,
  alt: none,
  html: auto,
) = context {
  let draw() = {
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
    let frame(point, size) = (x: point.first(), y: point.last(), ..size)
    let labels = edges.map(edge => {
      let value = edge.at("label", default: none)
      let body = if value != none { label(edge, value) }
      if body != none { (body: body, size: measure(body)) }
    })
    let plan = if positions == auto {
      let solve = if layout != auto { layout } else if containers == (:) { layers } else { sys.shoal }
      let settings = if containers == (:) { (:) } else { (groups: containers) }
      solve(sizes, edges.zip(labels).map(((edge, caption)) =>
        if caption == none { edge } else { edge + (label-size: caption.size) }
      ), ..settings)
    } else {
      sizes.pairs().map(((id, size)) => (id, frame(positions.at(id).map(it => it.to-absolute()), size))).to-dict()
    }
    let solved = type(plan.at("edges", default: none)) == array
    let boxes = if solved { plan.nodes } else { plan }

    let right-of(rect) = rect.x + rect.width
    let bottom-of(rect) = rect.y + rect.height
    let overlaps(a, b) = a.x < right-of(b) and b.x < right-of(a) and a.y < bottom-of(b) and b.y < bottom-of(a)
    let offset((x, y), (dx, dy), scale: 1) = (x + dx * scale, y + dy * scale)
    let bounds(points, outset: 0pt) = {
      let xs = points.map(it => it.first())
      let ys = points.map(it => it.last())
      let x = calc.min(..xs) - outset
      let y = calc.min(..ys) - outset
      (x: x, y: y, width: calc.max(..xs) + outset - x, height: calc.max(..ys) + outset - y)
    }
    let centered((x, y), size) = frame((x - size.width / 2, y - size.height / 2), size)
    let draw(points, thickness: 0pt, ..style) = {
      let rect = bounds(points, outset: thickness / 2)
      let local = points.map(point => offset(point, (rect.x, rect.y), scale: -1))
      (
        rect: rect,
        body: curve(..style, curve.move(local.first()), ..local.slice(1).map(curve.line)),
      )
    }

    let style(value, edge) = if type(value) == function { value(edge) } else { value }
    let routed = edges.zip(labels).enumerate().map(((index, (edge, caption))) => {
      let path = if solved and "via" not in edge and "bounds" not in edge { plan.edges.at(index) }
      let points = if path != none { path.points } else {
        let options = edge.pairs().filter(((key, _)) => key in ("from-port", "to-port", "via", "bounds")).to-dict()
        routing(boxes, edge.from, edge.to, clearance: clearance, ..options)
      }
      let anchor = if path != none { path.at("label-position", default: none) }
      let segments = points.windows(2).filter(((a, b)) => a != b).map(((a, b)) => {
        let (dx, dy) = offset(b, a, scale: -1)
        let length = calc.norm(dx.pt(), dy.pt()) * 1pt
        (start: a, tip: b, middle: offset(a, (dx, dy), scale: 0.5), length: length, tangent: (dx / length, dy / length))
      })
      (edge: edge, caption: caption, points: points, segments: segments, anchor: anchor,
        path: if path != none { path.at("path", default: none) })
    }).filter(result => result.segments != ())

    let curves = routed.map(result => {
      let pen = style(stroke, result.edge)
      if pen == none { () } else {
        let pen = if pen == auto { std.stroke(paint: std.text.fill) } else { std.stroke(pen) }
        let thickness = if pen.thickness == auto { 1pt } else { pen.thickness.to-absolute() }
        let paint = if pen.paint == auto { black } else { pen.paint }
        let path = result.path
        let line = if path == none { draw(result.points, thickness: thickness, stroke: pen) } else {
          let (commands, tangent, ..rect) = path
          (rect: rect, body: curve(..commands, stroke: pen))
        }
        let head = style(arrow, result.edge)
        if head == none or head == 0pt {
          (line,)
        } else {
          let segment = result.segments.last()
          let depth = calc.min(head.to-absolute(), segment.length)
          let (x, y) = if path != none and path.tangent != none { path.tangent } else { segment.tangent }
          let base = offset(segment.tip, (x, y), scale: -depth)
          let wings = (-0.55, 0.55).map(side => offset(base, (-y, x), scale: depth * side))
          (line, draw((segment.tip, ..wings, segment.tip), fill: paint))
        }
      }
    }).flatten()

    let obstacles = boxes.values() + routed.map(result => {
      result.segments.map(part => bounds((part.start, part.tip), outset: clearance / 2))
    }).flatten()
    let labels = routed.fold((), (placed, result) => {
      if result.caption == none { placed } else {
        let (body, size) = result.caption
        let position = result.edge.at("label-position", default: result.anchor)
        let rect = if position != auto and position != none {
          centered(position.map(it => it.to-absolute()), size)
        } else {
          let candidates = result.segments.sorted(key: part => -part.length).map(part => {
            let (x, y) = part.tangent
            let preferred = if y < 0 or (y == 0 and x < 0) { -1 } else { 1 }
            let distance = calc.abs(y) * size.width / 2 + calc.abs(x) * size.height / 2 + clearance
            (preferred, -preferred).map(side => centered(offset(part.middle, (y, -x), scale: distance * side), size))
          }).flatten()
          let occupied = obstacles + placed.map(item => item.rect)
          candidates.sorted(key: candidate => occupied.filter(rect => overlaps(candidate, rect)).len()).first()
        }
        placed + ((rect: rect, body: body),)
      }
    })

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
    let extent = bounds(((0pt, 0pt),) + pieces.map(piece => (
      (piece.rect.x, piece.rect.y),
      (right-of(piece.rect), bottom-of(piece.rect)),
    )).join())
    block(width: extent.width, height: extent.height, breakable: false, pieces.map(piece => {
      let rect = piece.rect
      place(
        left + top, dx: rect.x - extent.x, dy: rect.y - extent.y,
        block(width: rect.width, height: rect.height, spacing: 0pt, breakable: false, piece.body),
      )
    }).join())
  }

  if target() == "paged" {
    let drawing = draw()
    if alt == none { drawing } else { figure(drawing, alt: alt, numbering: none) }
  } else if html != auto { html } else {
    let titles = groups.pairs().map(((id, group)) => [#strong(id) #group.at("title", default: none)])
    let entries = nodes.pairs().map(((id, body)) => [#strong(id) #body])
    let connections = edges.map(edge => [#(edge.from) → #(edge.to) #edge.at("label", default: none)])
    std.html.elem("figure", {
      std.html.elem("div", attrs: (aria-hidden: "true", style: "max-width:100%;overflow:auto"), std.html.frame(draw()))
      std.html.elem("details", std.html.elem("summary")[Network data] + list(..titles, ..entries) + list(..connections))
      if alt != none { std.html.elem("figcaption", alt) }
    })
  }
}
