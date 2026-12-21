# Evaluated inside a fresh anonymous class, so no plugin globals survive calls.
def run(action, args)
  @m = Sketchup.active_model or raise 'No active document'
  @v = @m.active_view
  @doc = @m.object_id.to_s
  @a = args
  reads = %w[state find inspect snapshot gap clashes probe capture scene_visibility]
  writes = %w[camera switch scene visibility import_asset export_asset dynamic texture map_texture section batch profile sweep]
  raise 'Unknown operation' unless (reads + writes).include?(action)
  if writes.include?(action)
    raise 'Active document changed. Read interior_state again' unless args['document'] == @doc
    raise 'Close the open edit context first' if @m.active_path
  end
  result = public_send("do_#{action}")
  result.merge(document: @doc)
end

def group?(e)
  e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
end

def label(e)
  e.name.empty? ? e.definition.name : e.name
end

def point(a)
  Geom::Point3d.new(a.map(&:mm))
end

def vector(a)
  v = Geom::Vector3d.new(a)
  raise 'Zero vector' unless v.valid?
  v
end

def mm(p)
  p.to_a.map { |v| v.to_mm.round(5) }
end

def chain(key, face: false, write: false)
  ip = @m.instance_path_from_pid_path(key)
  raise "Missing path #{key}" unless ip && ip.valid? && ip.persistent_id_path == key
  nodes = ip.to_a
  raise 'Unexpected path type' unless face ? nodes.last.is_a?(Sketchup::Face) : group?(nodes.last)
  if write
    nodes.each do |e|
      raise 'Locked instance' if group?(e) && e.locked?
    end
    raise 'Shared parent. Make it unique first' if shared?(nodes[0...-1])
  end
  nodes
end

def shared?(ancestors)
  ancestors.any? { |e| e.definition.count_used_instances > 1 }
end

def tr(nodes)
  nodes.reduce(Geom::Transformation.new) { |t, e| t * e.transformation }
end

def box(nodes)
  local = nodes.last.definition.bounds
  raise 'Empty bounds' unless local.valid?
  t = tr(nodes)
  b = Geom::BoundingBox.new
  8.times { |i| b.add(t * local.corner(i)) }
  b
end

def bounds(nodes)
  return nil unless nodes.last.definition.bounds.valid?
  b = box(nodes)
  {min: mm(b.min), max: mm(b.max)}
end

def row(nodes)
  ip = Sketchup::InstancePath.new(nodes)
  e = nodes.last
  {path: ip.persistent_id_path, names: nodes.map { |n| label(n) }, id: e.entityID,
   tag: e.layer.name, material: e.material&.name, shared_parent: shared?(nodes[0...-1]),
   visible: @m.drawing_element_visible?(ip), bbox_mm: bounds(nodes)}
end

def walk(nodes, &block)
  ents = nodes.empty? ? @m.entities : nodes.last.definition.entities
  ents.each do |e|
    next unless group?(e)
    sub = nodes + [e]
    yield sub
    walk(sub, &block)
  end
end

def do_find
  under = @a['under'] ? chain(@a['under']) : []
  if @a['room_outline']
    room = chain(@a['room_outline'])
    faces = room.last.definition.entities.grep(Sketchup::Face)
    raise 'Room needs one horizontal face' unless faces.size == 1
    face = faces.first
    transform = tr(room)
    raise 'Room face is not horizontal' unless (transform.inverse * Z_AXIS).parallel?(face.normal)
  end
  total = 0
  rows = []
  walk(under) do |nodes|
    e = nodes.last
    next if @a['tag'] && e.layer.name != @a['tag']
    next unless [e.name, e.definition.name].any? { |n| n.downcase.include?(@a['name'].downcase) }
    next unless nodes[0...-1].map { |n| label(n) }.join(' / ').downcase.include?(@a['ancestor'].downcase)
    unless @a['visible'].nil?
      next unless @m.drawing_element_visible?(Sketchup::InstancePath.new(nodes)) == @a['visible']
    end
    if face
      next unless e.definition.bounds.valid?
      p = (transform.inverse * box(nodes).center).project_to_plane(face.plane)
      next unless [Sketchup::Face::PointInside, Sketchup::Face::PointOnEdge,
                   Sketchup::Face::PointOnVertex].include?(face.classify_point(p))
    end
    rows << row(nodes) if total >= @a['offset'] && rows.length < @a['limit']
    total += 1
  end
  {instances: rows, total: total, truncated: total > @a['offset'] + rows.length}
end

def do_snapshot
  rows = []
  walk([]) do |nodes|
    r = row(nodes)
    r.delete(:id)
    r[:transform] = tr(nodes).to_a.map { |v| v.to_f.round(9) }
    rows << r
  end
  {rows: rows}
end

def do_inspect
  nodes = chain(@a['path'])
  e = nodes.last
  t = tr(nodes)
  dc = [e.definition, e].map { |o| o.attribute_dictionary('dynamic_attributes')&.to_h || {} }
  children = e.definition.entities.select { |x| group?(x) }
  row(nodes).merge(origin_mm: mm(t.origin), axes: [t.xaxis, t.yaxis, t.zaxis].map(&:to_a),
    placements: e.definition.count_used_instances, dynamic_attributes: dc.first.merge(dc.last),
    child_count: children.length, children: children.first(80).map { |x| row(nodes + [x]) },
    faces: e.definition.entities.grep(Sketchup::Face).first(64).map do |f|
      {path: Sketchup::InstancePath.new(nodes + [f]).persistent_id_path,
       material: f.material&.name, center_mm: mm(t * f.bounds.center)}
    end)
end

def folders(container = @m.layers, prefix = '', result = {})
  container.folders.each do |f|
    key = prefix + f.name
    raise "Ambiguous folder #{key}" if result.key?(key)
    result[key] = f
    folders(f, key + '/', result)
  end
  result
end

def do_state
  c = @v.camera
  {title: @m.title, file: @m.path, modified: @m.modified?,
   editing: (@m.active_path || []).map { |e| label(e) },
   scene: @m.pages.selected_page&.name, scenes: @m.pages.map(&:name),
   tags: @m.layers.to_h { |l| [l.name, {visible: l.visible?, folder: l.folder&.name}] },
   folders: folders.transform_values(&:visible?),
   sections: @m.active_section_planes.map { |p| p.name },
   camera: {eye_mm: mm(c.eye), target_mm: mm(c.target), up: c.up.to_a,
     perspective: c.perspective?, fov: c.perspective? ? c.fov : nil,
     height_mm: c.perspective? ? nil : c.height.to_mm}}
end
