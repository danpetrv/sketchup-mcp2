def change(title)
  @m.start_operation(title, true)
  begin
    result = yield
    @m.commit_operation
    result
  rescue Exception
    @m.abort_operation
    raise
  end
end

def material(name)
  @m.materials[name] || raise("Missing material #{name}")
end

def file_path(*extensions)
  path = @a.fetch('file')
  raise 'Use an absolute local path' unless File.absolute_path?(path)
  raise 'Wrong file type' unless extensions.include?(File.extname(path).downcase)
  path
end

def do_batch
  edits = @a['edits'] || []
  dims = @a['dimensions'] || []
  raise 'Provide 1 to 200 actions' unless (1..200).cover?(edits.size + dims.size)
  change('Edit interior') do
    items = edits.map do |op|
      nodes = chain(op['path'], write: true)
      e = nodes.last
      e.name = op['name'] if op['name']
      e.layer = tag(op['tag']) if op['tag']
      e.material = material(op['material']) if op['material']
      if op['translate_mm']
        delta = Geom::Vector3d.new(op['translate_mm'].map(&:mm))
        e.transformation = Geom::Transformation.translation(tr(nodes[0...-1]).inverse * delta) * e.transformation
      end
      nodes
    end
    dimensions = dims.map do |d|
      a, b = [d['start_mm'], d['end_mm']].map { |p| point(p) }
      offset = vector(d['offset_mm'].map(&:mm))
      raise 'Degenerate dimension' if a == b || offset.parallel?(b - a)
      dim = @m.entities.add_dimension_linear(a, b, offset)
      dim.layer = tag(d['tag'])
      {id: dim.persistent_id, length_mm: a.distance(b).to_mm}
    end
    {instances: items.map { |nodes| row(nodes) }, dimensions: dimensions}
  end
end

def do_import_asset
  path = file_path('.glb', '.skp')
  raise 'File not found' unless File.file?(path)
  pos = point(@a['position_mm'])
  if File.extname(path).downcase == '.glb'
    raise 'Use a new unsaved staging document at native origin' unless @m.path.empty? && pos == ORIGIN
    before = @m.entities.to_a
    raise 'GLB import failed' unless @m.import(path, false)
    instances = (@m.entities.to_a - before).select { |x| group?(x) }
    raise 'Check placement in SketchUp, no new instance found' if instances.empty?
    return {instances: instances.map { |x| row([x]) }}
  end
  change('Insert SKP') do
    definition = @m.definitions.load(path)
    inst = @m.entities.add_instance(definition, Geom::Transformation.translation(pos))
    {instances: [row([inst])]}
  end
end

def do_export_asset
  path = file_path(@a['path'] ? '.skp' : '.glb')
  raise 'Destination exists' if File.exist?(path) || File.symlink?(path)
  ok = if @a['path']
         chain(@a['path']).last.definition.save_as(path)
       else
         @m.export(path, false)
       end
  raise 'Export failed or format unavailable' unless ok && File.size?(path)
  {file: path, bytes: File.size(path)}
end

def do_dynamic
  nodes = chain(@a['path'], write: true)
  e = nodes.last
  key = @a['attribute']
  raise 'Expected parameter name' unless key.match?(/\A[a-z][a-z0-9_]*\z/i)
  dict = 'dynamic_attributes'
  value = e.get_attribute(dict, key, e.definition.get_attribute(dict, key))
  raise 'No editable numeric value' unless Float(value, exception: false)&.finite?
  raise 'Formula-driven value' if [e, e.definition].any? { |x| x.get_attribute(dict, "_#{key}_formula").to_s != '' }
  dc = $dc_observers&.get_latest_class
  raise 'Enable Dynamic Components first' unless dc && dc.respond_to?(:redraw)
  change('Change dynamic parameter') do
    e.set_attribute(dict, key, @a['value'])
    dc.redraw(e, false)
    {before: value, after: e.get_attribute(dict, key), instance: row(nodes)}
  end
end

def do_texture
  name = @a['name']
  file = file_path('.png', '.jpg', '.jpeg')
  raise 'Missing image or material exists' unless File.file?(file) && !@m.materials[name]
  change('Create texture') do
    mat = @m.materials.add(name)
    mat.texture = file
    mat.texture.size = [@a['width_mm'].mm, @a['height_mm'].mm]
    {name: mat.name, size_mm: [mat.texture.width.to_mm, mat.texture.height.to_mm]}
  end
end

def do_map_texture
  nodes = chain(@a['face_path'], face: true, write: true)
  mat = material(@a['material'])
  raise 'Material has no texture' unless mat.texture
  inv = tr(nodes[0...-1]).inverse
  mapping = @a['points_mm'].zip(@a['uv']).flat_map do |xyz, uv|
    [inv * point(xyz), Geom::Point3d.new(uv)]
  end
  change('Place texture') do
    raise 'Texture mapping failed' unless nodes.last.position_material(mat, mapping, true)
    {face: @a['face_path'], material: mat.name}
  end
end

def do_section
  origin, normal = @a.values_at('origin_mm', 'normal')
  raise 'Supply both origin and normal' if origin.nil? != normal.nil?
  change('Set active section') do
    if origin
      plane = @m.entities.add_section_plane(point(origin), vector(normal))
      plane.name = @a['name']
    end
    @m.entities.active_section_plane = plane
    @m.rendering_options['DisplaySectionCuts'] = true if plane
    {active: plane&.persistent_id}
  end
end

# Tangent arcs in world coordinates. Reserve room for both fillets on each edge.
def rounded(points, radii, segments)
  raise 'One radius per vertex required' unless radii.length == points.length
  trims = []
  arcs = points.each_with_index.map do |p, i|
    radius = radii[i].mm
    if radius.zero?
      trims << 0
      next [p]
    end
    u, v = points[i-1] - p, points[(i+1) % points.length] - p
    alpha = u.angle_between(v) * 0.5
    raise 'Degenerate corner' if u.parallel?(v)
    trims << radius / Math.tan(alpha)
    center = p.offset(u.normalize + v.normalize, radius / Math.sin(alpha))
    start = p.offset(u, trims.last)
    finish = p.offset(v, trims.last)
    a, b = start - center, finish - center
    axis = a.cross(b)
    angle = a.angle_between(b)
    (0..segments).map { |j| start.transform(Geom::Transformation.rotation(center, axis, angle*j/segments)) }
  end
  points.each_with_index do |p, i|
    raise 'Corner radii exceed edge length' if trims[i-1] + trims[i] >= p.distance(points[i-1])
  end
  arcs.flatten(1)
end

def do_profile
  nodes = @a['parent'] ? chain(@a['parent'], write: true) : []
  raise 'Shared parent' if shared?(nodes)
  raise 'Zero extrusion' if @a['height_mm'].zero?
  change('Extrude profile') do
    ents = nodes.empty? ? @m.entities : nodes.last.definition.entities
    g = ents.add_group
    g.name = @a['name']
    g.transformation = tr(nodes).inverse
    points = @a['points_mm'].map { |p| point(p) }
    if @a['corner_radii_mm']
      points = rounded(points, @a['corner_radii_mm'], @a['segments'])
    end
    face = g.entities.add_face(points)
    raise 'Invalid polygon' unless face
    # SketchUp forces a face on the ground plane to face down.
    normal = Geom::Vector3d.new
    points.each_with_index do |p, i|
      normal += (p - points[0]).cross(points[(i+1) % points.size] - points[0])
    end
    face.reverse! unless face.normal.samedirection?(normal)
    face.pushpull(@a['height_mm'].mm)
    raise 'Extrusion did not produce a solid' unless g.manifold?
    row(nodes + [g])
  end
end

def do_sweep
  pts = @a['rail_mm'].map { |p| point(p) }
  change('Sweep pipe') do
    g = @m.entities.add_group
    g.name = @a['name']
    edges = g.entities.add_curve(pts)
    circle = g.entities.add_circle(pts.first, pts[1] - pts.first, @a['radius_mm'].mm, @a['segments'])
    face = g.entities.add_face(circle)
    raise 'Sweep failed' unless face && face.followme(edges)
    g.entities.erase_entities(edges.select(&:valid?)) if edges.any?(&:valid?)
    raise 'Sweep did not produce a solid' unless g.manifold?
    row([g])
  end
end
