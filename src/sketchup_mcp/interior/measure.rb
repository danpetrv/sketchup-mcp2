def do_probe
  p = point(@a['origin_mm'])
  {hits: @a['directions'].map do |dir|
    hit, path = @m.raytest([p, vector(dir)], true)
    next nil unless hit
    {distance_mm: p.distance(hit).to_mm, point_mm: mm(hit),
     path: Sketchup::InstancePath.new(path).persistent_id_path}
  end}
end

# Closest points on two closed axis-aligned boxes, including degenerate ones.
def box_pair(a, b)
  points = [0, 1, 2].map do |i|
    x = a.min[i].clamp(b.min[i], b.max[i])
    [x.clamp(a.min[i], a.max[i]), x]
  end
  points.transpose.map { |p| Geom::Point3d.new(p) }
end

def box_gap(a, b)
  p, q = box_pair(a, b)
  [p.distance(q).to_f, p, q]
end

def timed_check
  if Process.clock_gettime(Process::CLOCK_MONOTONIC) > @deadline
    raise 'Surface search exceeded 12 seconds. Select smaller parts or use bounds.'
  end
end

def triangles(nodes, out)
  t = tr(nodes)
  nodes.last.definition.entities.each do |e|
    next unless group?(e) || e.is_a?(Sketchup::Face)
    sub = nodes + [e]
    next if @visible && !@m.drawing_element_visible?(Sketchup::InstancePath.new(sub))
    if group?(e)
      triangles(sub, out)
      next
    end
    mesh = e.mesh(0)
    pts = mesh.points.map { |p| t * p }
    mesh.polygons.each do |poly|
      raise 'Unexpected non-triangular mesh' unless poly.length == 3
      tri = poly.map { |i| pts.fetch(i.abs - 1) }
      out << tri
      raise 'Select a smaller component (over 50000 triangles)' if out.size > 50_000
    end
    timed_check
  end
end

# Median split on the longest axis. Each node is [bounds, children, leaf triangles].
def tree(items)
  timed_check
  b = Geom::BoundingBox.new
  items.each { |tri| b.add(*tri) }
  return [b, nil, items] if items.size <= 4
  axis = [0, 1, 2].max_by { |i| b.max[i] - b.min[i] }
  sorted = items.sort_by { |tri| tri.sum { |p| p[axis].to_f } }
  n = items.size / 2
  [b, [tree(sorted.take(n)), tree(sorted.drop(n))], nil]
end

def mesh_tree(nodes)
  key = Sketchup::InstancePath.new(nodes).persistent_id_path
  @trees[key] ||= begin
    items = []
    triangles(nodes, items)
    raise "No measurable faces: #{key}" if items.empty?
    tree(items)
  end
end

def consider(p, q)
  distance = p.distance(q).to_f
  @best = [distance, p, q] if distance < @best[0]
end

def edges(tri)
  [[tri[0], tri[1]], [tri[1], tri[2]], [tri[2], tri[0]]]
end

def inside_triangle(p, tri, normal)
  edges(tri).all? { |a, b| (b-a).cross(p-a).dot(normal) >= -1e-12 }
end

# Test vertex projections and edges piercing a triangle's interior.
def against_face(src, dst, swap)
  n = (dst[1]-dst[0]).cross(dst[2]-dst[0])
  return unless n.valid?
  n.normalize!
  edges(src).each do |a, b|
    da = (a-dst[0]).dot(n)
    db = (b-dst[0]).dot(n)
    if da.abs < @best[0]
      q = a.offset(n, -da)
      swap ? consider(q, a) : consider(a, q) if inside_triangle(q, dst, n)
    end
    next unless da * db < 0
    p = Geom.linear_combination(1.0 - da/(da-db), a, da/(da-db), b)
    consider(p, p) if inside_triangle(p, dst, n)
  end
end

# Minimize over two finite segments, including parallel and endpoint cases.
def segment_pair(a, b, c, d)
  u, v, w = b-a, d-c, a-c
  uu, uv, vv, uw, vw = u.dot(u), u.dot(v), v.dot(v), u.dot(w), v.dot(w)
  return if uu.zero? || vv.zero?
  det = uu*vv - uv*uv
  s = det > 1e-14*uu*vv ? ((uv*vw - vv*uw)/det).clamp(0.0, 1.0) : 0.0
  t = ((uv*s + vw)/vv).clamp(0.0, 1.0)
  s = ((uv*t - uw)/uu).clamp(0.0, 1.0)
  consider(Geom.linear_combination(1-s, a, s, b), Geom.linear_combination(1-t, c, t, d))
end

def nearest(a, b)
  timed_check
  return if @best[0].zero? || box_gap(a.first, b.first).first >= @best[0]
  if a[1] || b[1]
    pairs = if a[1] && (!b[1] || a[0].diagonal >= b[0].diagonal)
              a[1].map { |sub| [sub, b] }
            else
              b[1].map { |sub| [a, sub] }
            end
    pairs.sort_by { |x, y| box_gap(x.first, y.first).first }.each { |x, y| nearest(x, y) }
    return
  end
  a[2].product(b[2]).each do |x, y|
    against_face(x, y, false)
    against_face(y, x, true)
    return if @best[0].zero?
    edges(x).each { |i, j| edges(y).each { |k, l| segment_pair(i, j, k, l) } }
  end
end

def compare(a, b, threshold = nil)
  raise 'Choose disjoint paths' if a.take(b.size) == b || b.take(a.size) == a
  gap = box_gap(box(a), box(b))
  return nil if threshold && gap.first > threshold
  if @a['mode'] == 'surfaces'
    @best = [Float::INFINITY]
    nearest(mesh_tree(a), mesh_tree(b))
    gap = @best
  end
  return nil if threshold && gap.first > threshold + 1e-8
  {distance_mm: gap[0].to_mm.round(5), first_mm: mm(gap[1]), second_mm: mm(gap[2])}
end

def setup_distance(visible, paths)
  @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 12
  @trees = {}
  @visible = visible
  paths.to_h do |key|
    nodes = chain(key)
    if visible && !@m.drawing_element_visible?(Sketchup::InstancePath.new(nodes))
      raise "Hidden path: #{key}"
    end
    [key, nodes]
  end
end

def do_gap
  paths = @a.values_at('first', 'second')
  nodes = setup_distance(@a['visible_only'], paths)
  compare(*nodes.values_at(*paths)).merge(mode: @a['mode'])
end

def do_clashes
  paths = @a['paths']
  raise 'Duplicate paths' unless paths.uniq == paths
  nodes = setup_distance(true, paths)
  pairs = []
  paths.combination(2) do |a, b|
    timed_check
    hit = compare(nodes[a], nodes[b], @a['clearance_mm'].mm.to_f)
    pairs << hit.merge(first: a, second: b) if hit
  end
  {mode: @a['mode'], count: pairs.size, pairs: pairs.take(200), truncated: pairs.size > 200}
end
