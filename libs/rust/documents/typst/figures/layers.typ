#let layers = {
  import "routes.typ": ports

  let groups(items, key) = {
    let groups = (:)
    for item in items {
      let id = str(key(item))
      if id not in groups { groups.insert(id, ()) }
      groups.at(id).push(item)
    }
    groups
  }

  let positions(row) = row.enumerate().map(((index, id)) => (str(id), index)).to-dict()
  let offsets(spans) = spans.fold((0pt,), (starts, span) => starts + (starts.last() + span,))

  let ranks(nodes, links) = {
    let outgoing = groups(links, link => link.ends.first().id)
    let stack = nodes.rev().map(id => (id, false))
    let seen = (:)
    let finished = ()
    while stack != () {
      let (id, exit) = stack.pop()
      if exit { finished.push(id) } else if str(id) not in seen {
        seen.insert(str(id), true)
        stack.push((id, true))
        stack += outgoing.at(str(id), default: ()).map(link => link.ends.last().id)
          .dedup().rev().map(child => (child, false))
      }
    }
    let order = finished.rev()
    let index = positions(order)
    let links = links.map(link => {
      let (a, b) = link.ends
      let ends = if index.at(str(a.id)) < index.at(str(b.id)) { link.ends } else { link.ends.rev() }
      (..link, ends: ends)
    })
    let incoming = groups(links, link => link.ends.last().id)
    let ranks = (:)
    for id in order {
      let parents = incoming.at(str(id), default: ())
      ranks.insert(str(id), calc.max(0, ..parents.map(link => ranks.at(str(link.ends.first().id)) + link.span)))
    }
    (ranks, links)
  }

  let inversions(values) = {
    if values.len() < 2 { return (values, 0) }
    let middle = calc.quo(values.len(), 2)
    let (a, first) = inversions(values.slice(0, middle))
    let (b, second) = inversions(values.slice(middle))
    let (i, j, count, ordered) = (0, 0, first + second, ())
    while i < a.len() and j < b.len() {
      if a.at(i) <= b.at(j) { ordered.push(a.at(i)); i += 1 } else {
        ordered.push(b.at(j)); j += 1; count += a.len() - i
      }
    }
    (ordered + a.slice(i) + b.slice(j), count)
  }

  let order-ranks(rows, incoming, outgoing) = {
    let span = calc.max(1pt, ..rows.flatten().map(item => item.span))
    let score(rows) = rows.windows(2).map(((upper, lower)) => {
      let index = positions(lower.map(item => item.id))
      let targets = upper.map(item => outgoing.at(str(item.id), default: ()).map(((a, b)) => (
        a.offset, (index.at(str(b.id)), b.offset),
      )).sorted().map(pair => pair.last())).join(default: ())
      inversions(targets).last()
    }).sum(default: 0)
    let sweep(rows, links) = rows.slice(1).fold((rows.first(),), (placed, row) => {
      let index = positions(placed.last().map(item => item.id))
      let next = row.enumerate().sorted(key: ((slot, item)) => {
        let targets = links.at(str(item.id), default: ()).map(((a, b)) => index.at(str(b.id)) + (b.offset - a.offset) / (2 * span))
        (targets.sum(default: slot) / calc.max(1, targets.len()), slot)
      }).map(pair => pair.last())
      placed + (next,)
    })
    let best = rows
    let minimum = score(rows)
    for reverse in (false, true, false, true) {
      if minimum == 0 { break }
      rows = if reverse { sweep(rows.rev(), outgoing).rev() } else { sweep(rows, incoming) }
      let crossings = score(rows)
      if crossings < minimum { best = rows; minimum = crossings }
    }
    best
  }

  let project(samples) = {
    let mean(pool) = pool.total / pool.weight
    let pools = ()
    for (shift, weight) in samples {
      let pool = (total: shift * weight, weight: weight, count: 1)
      while pools != () and mean(pools.last()) > mean(pool) {
        let prior = pools.pop()
        pool = (total: prior.total + pool.total, weight: prior.weight + pool.weight, count: prior.count + pool.count)
      }
      pools.push(pool)
    }
    pools.map(pool => (mean(pool),) * pool.count).flatten()
  }

  (sizes, edges, direction: ltr, rank-gap: 32pt, node-gap: 16pt, component-gap: 24pt, edge-gap: 4pt) => {
    let names = sizes.keys()
    let nodes = range(names.len())
    let indices = names.zip(nodes).to-dict()
    let axis = int(direction.axis() != ltr.axis())
    let backward = direction.sign() < 0
    let axes = ((left, right), (top, bottom))
    let flow = axes.at(axis)
    let cross = axes.at(1 - axis)
    let sides = (if backward { flow.rev() } else { flow }) + cross
    let dimension(size) = ((size.width, size.height), (size.height, size.width)).at(axis)
    let dimensions = sizes.values().map(dimension)
    let port(name, choice) = {
      let id = indices.at(name)
      let candidates = if choice == auto { () } else { ports(choice, sizes.at(name)) }
      let (side, distance) = candidates.first(default: (auto, 0pt))
      let half = dimensions.at(id).last() / 2
      let offset = if side in flow { distance - half } else { (int(side == cross.last()) - int(side == cross.first())) * half }
      (id: id, side: side, offset: offset)
    }
    let links = edges.map(edge => {
      let ends = (edge.from, edge.to).zip(("from-port", "to-port")).map(((name, key)) => (
        port(name, edge.at(key, default: auto))
      ))
      let label = edge.at("label-size", default: none)
      (ends: ends, span: calc.max(1, edge.at("min-span", default: 1)),
        label: if label == none { (0pt, 0pt) } else { dimension(label) })
    }).sorted(key: link => (link.ends.map(end => end.id), link.span, link.ends.map(end => end.offset), link.label))
    let self-loop(link) = link.ends.first().id == link.ends.last().id
    let loops = groups(links.filter(self-loop), link => link.ends.first().id)
    let links = links.filter(link => not self-loop(link))
    let owners = nodes
    let root(id, parents) = {
      while parents.at(id) != id { id = parents.at(id) }
      id
    }
    for link in links {
      let (a, b) = link.ends.map(end => root(end.id, owners)).sorted()
      owners.at(b) = a
    }
    let owners = nodes.map(id => root(id, owners))
    let members = groups(nodes, id => owners.at(id))
    let links = groups(links, link => owners.at(link.ends.first().id))
    let vertex(id, rank, size, pad) = (
      id: id, rank: rank, size: size, pad: pad,
      depth: size.first() + pad.first() + pad.at(1), span: size.last() + pad.at(2) + pad.last(),
    )

    let components = members.pairs().map(((key, nodes)) => {
      let (rank, links) = ranks(nodes, links.at(key, default: ()))
      let rank-at(end) = rank.at(str(end.id))
      let scale = 1 + int(links.any(link => link.label != (0pt, 0pt)
        and calc.odd(link.ends.map(rank-at).sum())))
      let depth = scale * calc.max(..rank.values()) + 1
      let real = nodes.map(id => {
        let pad = sides.enumerate().map(((i, side)) => loops.at(str(id), default: ()).filter(link => (
          link.ends.any(end => end.side == auto or end.side == side)
        )).map(link => 2 * edge-gap + link.label.at(calc.quo(i, 2))).sum(default: 0pt))
        vertex(id, scale * rank.at(str(id)), dimensions.at(id), pad)
      })
      let chains = links.enumerate().map(((index, link)) => {
        let (a, b) = link.ends
        let (start, end) = link.ends.map(end => scale * rank-at(end))
        let middle = calc.quo(start + end, 2)
        let joints = range(start + 1, end).map(rank => {
          vertex(names.len() + index * depth + rank, rank, link.label.map(span => span * int(rank == middle)), (0pt,) * 4)
        })
        let segments = ((a,) + joints.map(joint => (id: joint.id, offset: 0pt)) + (b,)).windows(2)
        (joints, segments)
      })
      let vertices = real + chains.map(chain => chain.first()).flatten()
      let segments = chains.map(chain => chain.last()).join(default: ())
      let outgoing = groups(segments, pair => pair.first().id)
      let incoming = groups(segments.map(pair => pair.rev()), pair => pair.first().id)
      let by-rank = groups(vertices, item => item.rank)
      let rows = range(depth).map(rank => by-rank.at(str(rank)))
      let bands = order-ranks(rows, incoming, outgoing).map(items => {
        let padding(item) = (node-gap, edge-gap).at(int(item.id >= names.len()))
        let starts = offsets(items.map(item => item.span + padding(item)))
        let centers = items.zip(starts).map(((item, start)) => (
          start + item.pad.at(2) + (item.size.last() + padding(item) - starts.last()) / 2
        ))
        (items: items, centers: centers, depth: calc.max(..items.map(item => item.depth)))
      })
      let centers = bands.map(band => band.items.zip(band.centers).map(((item, center)) => (
        str(item.id), center,
      ))).join(default: ()).to-dict()
      let incident = groups(segments + segments.map(pair => pair.rev()), pair => pair.first().id)
      let reverse = bands.rev()
      for (rows, neighbors) in ((bands, incoming), (reverse, outgoing), (bands, incident), (reverse, incident)) {
        for band in rows {
          let samples = band.items.zip(band.centers).map(((item, center)) => {
            let key = str(item.id)
            let targets = neighbors.at(key, default: ()).map(((a, b)) => centers.at(str(b.id)) + b.offset - a.offset)
            let weight = calc.max(1, targets.len())
            (targets.sum(default: centers.at(key)) / weight - center, weight)
          })
          for (item, center, shift) in band.items.zip(band.centers, project(samples)) {
            centers.insert(str(item.id), center + shift)
          }
        }
      }
      let gap = rank-gap / scale
      let starts = offsets(bands.map(band => band.depth + gap))
      let cross-start(item) = centers.at(str(item.id)) - item.size.last() / 2
      let low = calc.min(..vertices.map(item => cross-start(item) - item.pad.at(2)))
      let high = calc.max(..vertices.map(item => cross-start(item) + item.size.last() + item.pad.last()))
      let boxes = bands.zip(starts).map(((band, start)) => band.items.filter(item => item.id < names.len()).map(item => (
        item.id, start + (band.depth - item.depth) / 2 + item.pad.first(), cross-start(item) - low, ..item.size,
      ))).join(default: ())
      (span: high - low, depth: starts.last() - gap, boxes: boxes)
    })

    let starts = offsets(components.map(component => component.span + component-gap))
    let extent = calc.max(0pt, ..components.map(component => component.depth))
    components.zip(starts).map(((component, start)) => component.boxes.map(((id, along, across, depth, span)) => {
      let along = if backward { extent - along - depth } else { along }
      let across = across + start
      (id, ((x: along, y: across, width: depth, height: span), (x: across, y: along, width: span, height: depth)).at(axis))
    })).join(default: ()).sorted(key: pair => pair.first()).map(((id, box)) => (names.at(id), box)).to-dict()
  }
}
