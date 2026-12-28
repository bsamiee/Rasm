#let ports(choice, size, default: 50%) = {
  let sides = (left, right, top, bottom)
  let pair = type(choice) == array and choice.len() == 2 and choice.first() in sides and (
    type(choice.last()) in (ratio, length, relative, int, float, decimal)
  )
  let choices = if choice == auto { sides } else if pair or type(choice) != array { (choice,) } else { choice }
  choices.map(item => {
    let (side, value) = if type(item) == array { item } else { (item, default) }
    let span = if side in (left, right) { size.height } else { size.width }
    let distance = if type(value) in (int, float, decimal) { float(value) * span } else {
      let extent = value + 0pt + 0%
      extent.ratio * span + if extent.length.em == 0 { extent.length } else { extent.length.to-absolute() }
    }
    (side, calc.max(0pt, calc.min(span, distance)))
  })
}

#let route(boxes, from, to, clearance: 4pt, from-port: auto, to-port: auto, via: (), bounds: auto) = {
  let clearance = calc.max(0pt, clearance)
  let sides = (left, right, top, bottom)
  let axis(heading) = calc.quo(heading, 2)
  let sign(heading) = 2 * calc.rem(heading, 2) - 1
  let reverse(heading) = heading - sign(heading)
  let turns(a, b) = int(a != b) * (1 + int(axis(a) == axis(b)))
  let distance((x, y), (u, v)) = calc.abs(x - u) + calc.abs(y - v)
  let adjacent(points) = points.slice(0, calc.min(1, points.len())) + points.windows(2).filter(((a, b)) => a != b).map(pair => pair.last())
  let via = adjacent(via)
  let span(box, pad) = ((box.x - pad, box.x + box.width + pad), (box.y - pad, box.y + box.height + pad))
  let boundary = if bounds != auto { span(bounds, 0pt) }
  let contains((low, high), value) = low <= value and value <= high
  let inside(point) = boundary == none or boundary.zip(point).all(pair => contains(..pair))
  let along(a, b, point) = ((a.first() == b.first() and point.first() == a.first()
    or a.last() == b.last() and point.last() == a.last()) and (a <= point and point <= b or b <= point and point <= a))
  if not via.all(inside) { return () }

  let obstacles = boxes.pairs().map(((id, box)) => (id, span(box, clearance)))
    .filter(((_, rect)) => rect.all(((low, high)) => low < high))
  let padded = obstacles.map(pair => pair.last())
  let except(ids) = obstacles.filter(((id, _)) => id not in ids).map(pair => pair.last())
  let slice-at(rects, dim, cross) = rects.filter(rect => {
    let (low, high) = rect.at(1 - dim)
    low < cross and cross < high
  }).map(rect => rect.at(dim))
  let profile(rects, dim, cross) = {
    let merged = ()
    for (low, high) in slice-at(rects, dim, cross).sorted() {
      let (start, end) = merged.at(-1, default: (low, low))
      if low < end { merged.at(-1) = (start, calc.max(end, high)) } else { merged.push((low, high)) }
    }
    merged
  }
  let open(intervals, a, b) = {
    let start = calc.min(a, b)
    let (low, high) = (0, intervals.len())
    while low < high {
      let middle = calc.quo(low + high, 2)
      if intervals.at(middle).last() <= start { low = middle + 1 } else { high = middle }
    }
    low == intervals.len() or calc.max(a, b) <= intervals.at(low).first()
  }
  let visible(rects, a, b, dim) = open(profile(rects, dim, a.at(1 - dim)), a.at(dim), b.at(dim))
  let replace((x, y), dim, value) = if dim == 0 { (value, y) } else { (x, value) }
  let terminals(id, choice, fraction) = {
    let node = boxes.at(id)
    let box = span(node, 0pt)
    let shape = node.at("contour", default: auto)
    ports(choice, node, default: fraction).map(((side, offset)) => {
      let heading = sides.position(value => value == side)
      let dim = axis(heading)
      let edge = box.at(dim).at(calc.rem(heading, 2))
      let cross = box.at(1 - dim).first() + offset
      let (depth, half) = if dim == 0 { (node.width / 2, node.height / 2) } else { (node.height / 2, node.width / 2) }
      let across = calc.abs(offset - half)
      let inset = if half == 0pt { 0pt } else if shape == "diamond" {
        depth * (across / half)
      } else if shape in (circle, ellipse) {
        depth * (1 - calc.sqrt(calc.max(0, 1 - calc.pow(across / half, 2))))
      } else if shape == "stadium" or type(shape) == length {
        let radius = calc.min(half, depth, if shape == "stadium" { half } else { shape.to-absolute() })
        let delta = calc.max(0pt, across - half + radius)
        radius - calc.sqrt(calc.max(0, radius.pt() * radius.pt() - delta.pt() * delta.pt())) * 1pt
      } else { 0pt }
      let border = replace((cross, cross), dim, edge - sign(heading) * inset)
      (border: border, gate: replace(border, dim, edge + clearance * sign(heading)), heading: heading)
    }).filter(port => inside(port.border)).dedup()
  }
  let sources = terminals(from, from-port, if from == to { 100% / 3 } else { 50% })
  let targets = terminals(to, to-port, if from == to { 200% / 3 } else { 50% })
  if sources == () or targets == () { return () }

  let consume(stage, a, b) = {
    while stage < via.len() and along(a, b, via.at(stage)) {
      a = via.at(stage)
      stage += 1
    }
    stage
  }
  let nearest(point) = calc.min(..targets.map(target => distance(point, target.border)))
  let remaining = (0pt,)
  for length in ((nearest(via.at(-1, default: targets.first().border)),) + via.windows(2).rev().map(pair => distance(..pair))) {
    remaining.push(remaining.last() + length)
  }
  let estimate(point, stage) = if stage == via.len() { nearest(point) } else {
    distance(point, via.at(stage)) + remaining.at(via.len() - stage)
  }
  let direct = if from != to {
    let blockers = except((from, to))
    sources.map(source => targets.filter(target => {
      let (a, b, heading) = (source.border, target.border, source.heading)
      let dim = axis(heading)
      (target.heading == reverse(heading) and a != b and a.at(1 - dim) == b.at(1 - dim)
        and (b.at(dim) - a.at(dim)) * sign(heading) > 0pt and consume(0, a, b) == via.len()
        and visible(blockers, a, b, dim))
    }).map(target => (
      score: (distance(source.border, target.border), 0),
      points: adjacent((source.border,) + via + (target.border,)),
    ))).flatten().sorted(key: path => path.score).at(0, default: none)
  }
  if direct != none and sources.all(source => estimate(source.border, 0) >= direct.score.first()) { return direct.points }

  let reachable(id, ports) = {
    let blockers = except((id,))
    ports.filter(port => inside(port.gate) and (clearance == 0pt
      or visible(blockers, port.border, port.gate, axis(port.heading))))
  }
  let (starts, ends) = (reachable(from, sources), reachable(to, targets))
  let terminals = starts + ends
  let accessible(point) = (not padded.any(rect => rect.zip(point).all((((low, high), value)) => low < value and value < high))
    or terminals.any(port => along(port.border, port.gate, point)))
  if starts == () or ends == () or not via.all(accessible) or (via == () and from == to
    and terminals.map(port => port.border).dedup().len() == 1) {
    return if direct == none { () } else { direct.points }
  }

  let gates = terminals.map(port => port.gate) + via
  let axes = range(2).map(dim => {
    let projections = (padded + if boundary == none { () } else { (boundary,) }).map(rect => rect.at(dim)).flatten()
    adjacent((projections + gates.map(point => point.at(dim)))
      .filter(value => boundary == none or contains(boundary.at(dim), value)).sorted())
  })
  let axes = if clearance == 0pt and boundary == none {
    let gaps = axes.map(values => values.windows(2).map(((a, b)) => b - a)).flatten()
    if gaps == () { axes } else {
      let step = calc.min(..gaps)
      axes.map(values => (values.first() - step,) + values + (values.last() + step,))
    }
  } else { axes }
  let columns = axes.first().len()
  let plane = columns * axes.last().len()
  let locate(point) = axes.zip(point).map(((values, value)) => values.position(item => item == value))
  let cell((col, row)) = row * columns + col
  let entry(indices, point, heading, stage, score, parent) = {
    let slot = (stage * plane + cell(indices)) * sides.len() + heading
    let key = if clearance == 0pt and type(parent) == array { -slot - 1 } else { slot }
    (key: str(key), rank: (score.first() + estimate(point, stage), score.last(), -score.first(), key),
     indices: indices, point: point, heading: heading, stage: stage, score: score, parent: parent)
  }
  let queue = starts.map(port => entry(locate(port.gate), port.gate, port.heading,
    consume(0, port.border, port.gate), (clearance, 0), port.border)).dedup(key: step => step.key)
    .sorted(key: step => step.rank)
  let best = queue.map(step => (step.key, step)).to-dict()
  let arrivals = (:)
  for port in ends {
    let key = str(cell(locate(port.gate)))
    arrivals.insert(key, arrivals.at(key, default: ()) + (port,))
  }
  let rows = (:)
  let winner = direct

  while queue != () {
    let step = queue.first()
    if winner != none and step.rank.slice(0, 2) >= winner.score { break }
    let last = queue.pop()
    let slot = 0
    while slot * 2 + 1 < queue.len() {
      let child = slot * 2 + 1
      if child + 1 < queue.len() and queue.at(child + 1).rank < queue.at(child).rank { child += 1 }
      if last.rank <= queue.at(child).rank { break }
      queue.at(slot) = queue.at(child)
      slot = child
    }
    if queue != () { queue.at(slot) = last }
    if best.at(step.key).score != step.score { continue }

    for port in arrivals.at(str(cell(step.indices)), default: ()) {
      let heading = reverse(port.heading)
      if clearance == 0pt and (step.heading != heading or type(step.parent) == array) { continue }
      if via == () and type(step.parent) == array and step.parent == port.border { continue }
      if consume(step.stage, step.point, port.border) != via.len() { continue }
      let score = (step.score.first() + clearance, step.score.last() + turns(step.heading, heading))
      if winner == none or score < winner.score { winner = (score: score, border: port.border, step: step) }
    }

    for heading in range(sides.len()) {
      if clearance == 0pt and type(step.parent) == array and step.heading != heading { continue }
      let dim = axis(heading)
      let values = axes.at(dim)
      let index = step.indices.at(dim) + sign(heading)
      if index < 0 or index >= values.len() { continue }
      let cross = step.indices.at(1 - dim)
      let key = str(cross * 2 + dim)
      if key not in rows { rows.insert(key, profile(padded, dim, step.point.at(1 - dim))) }
      let (a, b) = (step.point.at(dim), values.at(index))
      if not open(rows.at(key), a, b) { continue }
      let point = replace(step.point, dim, b)
      let indices = replace(step.indices, dim, index)
      let stage = step.stage + int(via.at(step.stage, default: none) == point)
      let score = (step.score.first() + calc.abs(b - a), step.score.last() + turns(step.heading, heading))
      let next = entry(indices, point, heading, stage, score, step.key)
      let prior = best.at(next.key, default: none)
      if prior != none and prior.score <= score { continue }
      best.insert(next.key, next)
      let slot = queue.len()
      queue.push(next)
      while slot > 0 {
        let parent = calc.quo(slot - 1, 2)
        if queue.at(parent).rank <= next.rank { break }
        queue.at(slot) = queue.at(parent)
        slot = parent
      }
      queue.at(slot) = next
    }
  }

  if winner == none { return () }
  if "points" in winner { return winner.points }
  let cursor = winner.step
  let suffix = (winner.border,) + via.slice(cursor.stage).rev()
  while type(cursor.parent) == str {
    suffix.push(cursor.point)
    cursor = best.at(cursor.parent)
  }
  let points = adjacent((cursor.parent,) + via.slice(0, cursor.stage) + (cursor.point,) + suffix.rev())
  if points.len() < 2 { return () }
  let path = (points.first(),)
  let stage = 0
  for (a, b, c) in points.windows(3) {
    stage += int(via.at(stage, default: none) == a)
    if not along(a, c, b) or via.at(stage, default: none) == b { path.push(b) }
  }
  path + (points.last(),)
}
