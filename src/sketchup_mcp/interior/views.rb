def page(name)
  @m.pages.find { |p| p.name == name } || raise("Missing scene #{name}")
end

def immediate
  opts = @m.options['PageOptions']
  old = opts['ShowTransition']
  opts['ShowTransition'] = false
  yield
ensure
  opts['ShowTransition'] = old
end

def do_switch
  immediate { @m.pages.selected_page = page(@a['name']) }
  @v.refresh
  do_state
end

def do_scene
  flags = PAGE_USE_CAMERA | PAGE_USE_LAYER_VISIBILITY
  name = @a['name']
  change('Save interior view') do
    if @a['update']
      page(name).update(flags)
    else
      raise 'Scene exists, pass update=true explicitly' if @m.pages[name]
      @m.pages.add(name, flags)
    end
    {scene: page(name).name}
  end
end

def tag(name)
  @m.layers[name] || raise("Missing tag #{name}")
end

def do_visibility
  p = page(@a['scene']) if @a['scene']
  raise 'Scene does not store tag visibility' if p && !p.use_hidden_layers?
  targets = @a['tags'].map { |name, on| [tag(name), on] }
  all = folders
  (@a['folders'] || {}).each { |key, on| targets << [all.fetch(key), on] }
  raise 'Untagged must remain visible' if targets.include?([@m.layers[0], false])
  change('Change tag visibility') do
    targets.each do |obj, on|
      if p
        p.set_visibility(obj, on)
      else
        obj.visible = on
      end
    end
    {scene: p&.name, targets: targets.size}
  end
end

def camera_for(spec)
  if spec['focus']
    raise 'Choose focus or eye and target' if spec['eye_mm'] || spec['target_mm']
    b = box(chain(spec['focus']))
    dir = {'front'=>[0,-1,0], 'right'=>[1,0,0], 'left'=>[-1,0,0],
           'back'=>[0,1,0], 'top'=>[0,0,1], 'iso'=>[1,-1,0.8]}.fetch(spec['side'])
    up = spec['side'] == 'top' ? Y_AXIS : Z_AXIS
    size = [b.diagonal, 1.mm].max
    eye = b.center.offset(vector(dir), 2 * size)
    c = Sketchup::Camera.new(eye, b.center, up, false)
    c.height = size * 1.12 * [1.0, @v.vpheight.to_f / @v.vpwidth].max
    return c
  end
  raise 'Supply both eye_mm and target_mm' unless spec['eye_mm'] && spec['target_mm']
  eye, target = [spec['eye_mm'], spec['target_mm']].map { |p| point(p) }
  up = vector(spec['up'])
  raise 'Invalid camera direction or up' if eye == target || (target - eye).parallel?(up)
  Sketchup::Camera.new(eye, target, up, true, spec['fov'] || 55)
end

def do_camera
  @v.camera = camera_for(@a)
  @v.refresh
  do_state
end

def camera_copy
  c = @v.camera
  raise 'Cannot restore a two-point or photo camera' if c.is_2d?
  copy = Sketchup::Camera.new(c.eye, c.target, c.up, c.perspective?)
  copy.aspect_ratio = c.aspect_ratio
  if c.perspective?
    copy.image_width = c.image_width
    copy.fov = c.fov
  else
    copy.height = c.height
  end
  copy
end

# Read the page's stored overrides, even when the active view has unsaved edits.
def saved_visibility(p)
  return {} unless p.use_hidden_layers?
  overrides = p.layers || []
  hidden = p.layer_folders || []
  tags = @m.layers.to_h do |layer|
    default_off = (layer.page_behavior & LAYER_HIDDEN_BY_DEFAULT) != 0
    [layer, overrides.include?(layer) == default_off]
  end
  tags.merge(folders.values.to_h { |f| [f, !hidden.include?(f)] })
end

def do_scene_visibility
  p = page(@a['name'])
  vis = saved_visibility(p)
  {scene: p.name, stored: p.use_hidden_layers?, camera: p.use_camera?,
   tags: @m.layers.to_h { |l| [l.name, vis[l]] }, folders: folders.transform_values { |f| vis[f] }}
end

def preview(spec)
  if spec['scene']
    p = page(spec['scene'])
    saved_visibility(p).each { |l, on| l.visible = on if l.visible? != on }
    @v.camera = p.camera if p.use_camera?
  end
  if spec['eye_mm'] || spec['target_mm'] || spec['focus'] || spec['fov']
    @v.camera = camera_for(spec)
  end
  @v.refresh
end

def do_capture
  original = camera_copy
  vis = (@m.layers.to_a + folders.values).to_h { |l| [l, l.visible?] }
  size = @a['size']
  scale = size.to_f / [@v.vpwidth, @v.vpheight].max
  w, h = [@v.vpwidth, @v.vpheight].map { |n| [(n * scale).round, 1].max }
  images = []
  Dir.mktmpdir('interior-') do |dir|
    @a['views'].each do |spec|
      begin
        preview(spec)
        file = File.join(dir, 'frame.png')
        ok = @v.write_image(filename: file, width: w, height: h, antialias: true, transparent: false)
        raise 'Failed to capture viewport' unless ok
        images << [File.binread(file)].pack('m0')
        raise 'Reduce image size or number of views' if images.sum(&:bytesize) > 14 * 1024 * 1024
      ensure
        vis.each { |l, on| l.visible = on if l.visible? != on }
        @v.camera = original
        @v.refresh
      end
    end
  end
  {images: images, width: w, height: h, count: images.size}
end
