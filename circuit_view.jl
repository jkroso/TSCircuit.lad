# CircuitView: ArchLang.lad / SolidCraft floating-panel UI using Ladder's native components
# (`page_crumb`, `page_levels`, `code_field`, `toast!`/`untoast!`, `news!`, `STLViewer`).

@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl" KeyPress Keys onkey
@use "github.com/jkroso/UI.jl" Box Stack Column Row Scroll Text Icon SemanticUI GrowType Alignment WrapMode width height padding background border radius shadow px describe handled window_of ishovered rect redraw_in! STLViewer show! fit_model!
@use SHA: sha256
@use Colors: @colorant_str, RGBA
@use "./model" ParamSpec BoardInfo ComponentInfo CheckIssue GlbData CircuitResult
@use "./engine" source_hash compile_sync export_file_sync request_compile! request_glb_data! install_deps_async! deps_installed find_js_runtime
@use "./source_edit" format_num can_move_component rewrite_component_rotation
@use "./canvas" CircuitCanvas fit_view! zoom_at! set_canvas_result! set_canvas_mode!
@use "./inspector" INSPECTOR_W find_selected_object apply_property_edit build_properties_drawer
@use "./codes" amount WANTS
@use "./panels" RIBBON_ROW faded mixed panel_colour panel_look Press Card Grip icon_look tab_look tool_look word_look divider menu!
@use "./host" LADDER palette dark_theme surface_back sans_font ui_label host_editor notify_news! notify_toast! notify_untoast! choose_save_path save_host_page! toggle_fullscreen! export_png_fallback

const COMPILE_DEBOUNCE_SEC = 0.18
const BLOCK_ROUND = 8px
const BROWSER_W = 244px
const ROW_H = 26px
const FIRST_CLOSED = ("Nets", "Checks")
const UNDO_MOST = 200
const GROW = GrowType.Grow
const CLEAR = RGBA(0.0, 0.0, 0.0, 0.0)

const HOME_3D = (35.0, 28.0)
const SIDES_3D = (("Top", 0.0, 90.0), ("Bottom", 0.0, -90.0), ("Front", 0.0, 0.0), ("Right", 90.0, 0.0))

const EXPORT_MENU_ITEMS = (
  ("filetype-svg", "PCB SVG", ".svg", :pcb_svg),
  ("diagram-3", "Schematic SVG", ".svg", :schematic_svg),
  ("layers", "Assembly SVG", ".svg", :assembly_svg),
  ("box", "3D Model (GLB)", ".glb", :glb),
  ("file-earmark-zip", "Gerbers + Drills", ".zip", :gerbers),
  ("cpu", "KiCad PCB", ".kicad_pcb", :kicad_pcb),
  ("diagram-2", "KiCad Schematic", ".kicad_sch", :kicad_sch),
  ("table", "Bill of Materials", ".csv", :bom),
  ("filetype-json", "Circuit JSON", ".circuit.json", :json),
  ("filetype-png", "PNG Image", ".png", :png),
)

pxf(x) = Float64(convert(px, x).value)

@def mutable struct CircuitView <: SemanticUI
  path::String = ""
  block_mode::Bool = false
  n::Int = 0
  first::Int = 0
  last::Int = 0
  lines::Vector{String} = String[]
  full::Bool = false
  tall::px = 440px
  pinned::px = 0px
  mode::Symbol = :pcb                      # :pcb, :schematic, :assembly, :view3d
  drawer::Symbol = :none                   # :none, :properties
  selected_kind::Union{Nothing,Symbol} = nothing  # :component, :board, :param
  selected_id::String = ""
  browsing::Union{Nothing,Bool} = nothing  # left browser open; default !compact(v)
  closed::Set{String} = Set{String}(FIRST_CLOSED)
  told::Set{String} = Set{String}()        # failing checks currently shown as Ladder toasts
  source::String = ""
  saved_source::String = ""
  dirty::Bool = false
  page_props::Dict{String,Any} = Dict{String,Any}()
  page_prop_exprs::Dict{String,String} = Dict{String,String}()
  result::Union{Nothing,CircuitResult} = nothing
  last_good::Union{Nothing,CircuitResult} = nothing
  result_version::UInt = UInt(0)
  compiling::Bool = false
  error_msg::String = ""
  pending_compile_at::Float64 = 0.0
  pending_lock::ReentrantLock = ReentrantLock()
  pending_result::Ref{Any} = Ref{Any}(nothing)
  pending_glb::Ref{Any} = Ref{Any}(nothing)
  pending_deps::Ref{Any} = Ref{Any}(nothing)
  pending_exports::Vector{Any} = Any[]
  exporting::Int = 0
  canvas::CircuitCanvas = CircuitCanvas()
  viewer3d::Any = nothing
  glb_hash::String = ""
  glb_requested_hash::String = ""
  glb_bytes::Union{Nothing,Vector{UInt8}} = nothing
  glb_loading::Bool = false
  glb_error::String = ""
  undo::Vector{String} = String[]
  redo::Vector{String} = String[]
  kept::String = ""
  installing_deps::Bool = false
  deps_error::String = ""
  runtime_ok::Union{Nothing,Bool} = nothing
  deps_ok::Union{Nothing,Bool} = nothing
  on_commit_source::Any = nothing
  on_jump_line::Any = nothing
  on_set_param::Any = nothing
  parts::Dict{Any,Any} = Dict{Any,Any}()
  wired::Bool = false
  preview_dirty::Bool = false
end

# --- State helpers & Ladder queries ------------------------------------------------------

part!(make, v::CircuitView, key) = begin
  node = get!(make, v.parts, key)
  node.parent === nothing && setfield!(node, :parent, v)
  node
end

ask_ladder(f, default) = (L = LADDER[]; L === nothing ? default : try f(L) catch; default end)

compile_key(v::CircuitView) = source_hash(v.source; props=v.page_props)

active_result(v::CircuitView) =
  (v.result !== nothing && v.result.ok) ? v.result :
  v.last_good !== nothing ? v.last_good :
  v.result

needs_3d(v::CircuitView) = v.mode === :view3d
edited(v::CircuitView) = v.source != v.saved_source
compact(v::CircuitView) = v.block_mode && !v.full
browsing(v::CircuitView) = something(v.browsing, !compact(v))
show_checks!(v::CircuitView) = (v.browsing = true; delete!(v.closed, "Checks"); v)

refresh_env!(v::CircuitView) = begin
  v.runtime_ok = (find_js_runtime() !== nothing)
  v.deps_ok = deps_installed()
  (v.runtime_ok, v.deps_ok)
end

env_status(v::CircuitView) =
  (v.runtime_ok === nothing || v.deps_ok === nothing) ? refresh_env!(v) : (v.runtime_ok::Bool, v.deps_ok::Bool)

select_object!(v::CircuitView, kind::Union{Nothing,Symbol}, id::AbstractString="") = begin
  if kind === nothing || kind === :none
    v.selected_kind = nothing
    v.selected_id = ""
    v.canvas.selected_name = ""
    v.canvas.selected_board = false
    v.drawer === :properties && (v.drawer = :none)
  else
    v.selected_kind = kind
    v.selected_id = String(id)
    v.canvas.selected_name = kind === :component ? String(id) : ""
    v.canvas.selected_board = (kind === :board)
    v.drawer = :properties
  end
  v
end

has_selection(v::CircuitView) = v.selected_kind !== nothing && v.selected_kind !== :none

"The browser row currently hovered by the mouse, as `(:component, name)` or `(:board, \"board\")`, or nothing."
pointed(v::CircuitView) = begin
  for (key, node) in v.parts
    (key isa Tuple && length(key) == 2 && key[1] === :press && key[2] isa Tuple && key[2][1] === :row) || continue
    ishovered(node) || continue
    part = key[2][2]
    part === :board && return (:board, "board")
    part isa Tuple && length(part) == 2 && part[1] === :component && return (:component, String(part[2]))
  end
  nothing
end

"The component name that a 3D glTF node belongs to (from `extras.tscircuit.componentName` or `name`), or empty for the bare board."
glb_component_name(node) = begin
  node isa AbstractDict || return ""
  extras = get(node, "extras", nothing)
  tc = extras isa AbstractDict ? get(extras, "tscircuit", nothing) : nothing
  if tc isa AbstractDict
    cname = get(tc, "componentName", nothing)
    cname !== nothing && !isempty(string(cname)) && return string(cname)
  end
  ""
end

"Highlight the browser-hovered item in both 2D (`CircuitCanvas`) and 3D (`STLViewer.lit`)."
light_pointed!(v::CircuitView) = begin
  p = pointed(v)
  if p === nothing
    v.canvas.browser_hover_kind = nothing
    v.canvas.browser_hover_id = ""
  else
    v.canvas.browser_hover_kind = p[1]
    v.canvas.browser_hover_id = p[2]
  end
  if v.viewer3d !== nothing
    v.viewer3d.lit = p === nothing ? nothing :
      p[1] === :board ? (node -> isempty(glb_component_name(node))) :
      begin
        target = p[2]
        node -> begin
          cname = glb_component_name(node)
          !isempty(cname) ? cname == target : (node isa AbstractDict && string(get(node, "name", "")) == target)
        end
      end
  end
  v
end

# --- Ladder toast checks (matching ArchLang.lad; Ladder stacks multiple toasts) ----------

check_key(d::CheckIssue) = "$(d.code)|$(d.message)"
check_toast(v::CircuitView, key) = (:tscircuit_check, objectid(v), key)

show_check!(v::CircuitView, d::CheckIssue) = begin
  push!(v.told, check_key(d))
  notify_toast!(check_toast(v, check_key(d)), d.message, d.hint; kind=:error, in_window=host_editor(v))
end

tell_checks!(v::CircuitView, res) = begin
  (res === nothing || !res.ok) && return v
  failing = filter(d -> d.severity in (:error, :warning), res.diagnostics)
  now = Set(check_key(d) for d in failing)
  for key in collect(v.told)
    key in now && continue
    delete!(v.told, key)
    notify_untoast!(check_toast(v, key); in_window=host_editor(v))
  end
  for d in failing
    check_key(d) in v.told || show_check!(v, d)
  end
  v
end

check_counts(v::CircuitView) = begin
  res = v.result
  res === nothing && return (errors=0, warnings=0, total=0)
  errs = count(d -> d.severity === :error, res.diagnostics)
  warns = count(d -> d.severity === :warning, res.diagnostics)
  (errors=errs, warnings=warns, total=errs + warns)
end

# --- Canvas wiring, Undo/Redo, Compile & 3D lifecycle ------------------------------------

wire_canvas!(v::CircuitView) = begin
  c = v.canvas
  c.block_mode = v.block_mode
  c.full = v.full
  v.wired && return v
  setfield!(c, :parent, v)
  c.on_select = comp -> begin
    if comp === nothing
      select_object!(v, nothing, "")
    else
      select_object!(v, :component, comp.name)
    end
    nothing
  end
  c.on_jump_source = line -> (jump_to_line!(v, line); nothing)
  c.on_drag_preview = new_src -> (apply_source_edit!(v, new_src; commit=false); nothing)
  c.on_drag_commit = new_src -> (apply_source_edit!(v, new_src; commit=true); nothing)
  v.wired = true
  v
end

remember!(v::CircuitView, s::AbstractString) = begin
  (v.block_mode || s == v.kept) && return v
  push!(v.undo, v.kept)
  length(v.undo) > UNDO_MOST && popfirst!(v.undo)
  empty!(v.redo)
  v.kept = String(s)
  v
end

"The text `s` with a line feed alone at the end of each line"
plain(s::AbstractString) = replace(s, "\r\n" => "\n")

"""
The steps that Undo and Redo take in the board of a file, as `(text, undo,
redo)`, for the file's text: see Ladder's `file_view_history`.
"""
history(v::CircuitView) = (plain(v.kept), map(plain, v.undo), map(plain, v.redo))

"""
Take the steps that ⌘Z takes in the file's text, which is `text` now, so that
Undo in the board takes back a change to the text.
"""
history!(v::CircuitView, text, undo, redo) = begin
  v.kept = String(text)
  v.undo, v.redo = String[String(s) for s in undo], String[String(s) for s in redo]
  length(v.undo) > UNDO_MOST && deleteat!(v.undo, 1:length(v.undo)-UNDO_MOST)
  v
end

"""
Read the file of the board again when its page comes back from the file's
text or its bytes. The steps that Undo takes stay. A change that the board
doesn't know, like one to the file's bytes, is one more step.
"""
reread_file!(v::CircuitView) = begin
  was, undo, redo = v.kept, copy(v.undo), copy(v.redo)
  reload_file!(v)
  v.undo, v.redo = undo, redo
  plain(was) == plain(v.kept) || (push!(v.undo, was); empty!(v.redo))
  v
end

can_undo(v::CircuitView) = v.block_mode ? (e = host_editor(v); e !== nothing && hasproperty(e, :buf) && !isempty(e.buf.undo)) : !isempty(v.undo)
can_redo(v::CircuitView) = v.block_mode ? (e = host_editor(v); e !== nothing && hasproperty(e, :buf) && !isempty(e.buf.redo)) : !isempty(v.redo)

step!(v::CircuitView, w, which::Symbol) = begin
  if v.block_mode
    e = host_editor(v)
    (e === nothing || w === nothing) && return v
    ask_ladder(L -> L.run!(e, w, which), nothing)
    return v
  end
  from, to = which === :undo ? (v.undo, v.redo) : (v.redo, v.undo)
  isempty(from) && return v
  push!(to, v.kept)
  s = pop!(from)
  v.kept = s
  v.source = s
  v.canvas.source = s
  v.dirty = s != v.saved_source
  v.preview_dirty = false
  v.pending_compile_at = 0.0
  dispatch_compile!(v)
  v
end

dispatch_compile!(v::CircuitView) = begin
  wire_canvas!(v)
  src = v.source
  if isempty(strip(src))
    v.compiling = false
    v.result = nothing
    v.last_good = nothing
    v.error_msg = ""
    v.glb_bytes = nothing
    v.glb_hash = ""
    v.glb_requested_hash = ""
    select_object!(v, nothing, "")
    set_canvas_result!(v.canvas, nothing; stale=false)
    return v
  end
  rt_ok, deps_ok = env_status(v)
  (rt_ok && deps_ok) || return v
  h = compile_key(v)
  props = copy(v.page_props)
  v.compiling = true
  request_compile!(objectid(v), src; props=props) do res, err
    lock(v.pending_lock) do
      v.pending_result[] = (h, res, err)
    end
  end
  v
end

dispatch_glb!(v::CircuitView, h::String) = begin
  rt_ok, deps_ok = env_status(v)
  (rt_ok && deps_ok) || return v
  src = v.source
  props = copy(v.page_props)
  v.glb_loading = true
  v.glb_requested_hash = h
  v.glb_error = ""
  request_glb_data!(objectid(v), src; props=props) do gdata, err
    lock(v.pending_lock) do
      v.pending_glb[] = (h, gdata, err)
    end
  end
  v
end

ensure_viewer3d!(v::CircuitView) = begin
  fills = !v.block_mode || v.full
  if v.viewer3d === nothing
    p = isempty(v.path) ? "board.glb" : v.path
    v.viewer3d = STLViewer(path=p, fill=fills, foot=false)
    setfield!(v.viewer3d, :parent, v)
  else
    v.viewer3d.fill = fills
  end
  fills || (v.viewer3d.height = v.tall)
  v.viewer3d
end

fit_3d!(v::CircuitView) = begin
  s = v.viewer3d
  w, h = get(v.parts, :size, (0.0, 0.0))
  (s === nothing || w <= 0.0 || h <= 0.0) && return v
  fit_model!(s, w, h; insets=v.canvas.insets)
  v
end

look_3d!(v::CircuitView, turn, tilt) = begin
  s = v.viewer3d
  s === nothing && return v
  s.turn, s.tilt = Float64(turn), Float64(tilt)
  fit_3d!(v)
end

zoom_2d!(v::CircuitView, f) = begin
  c = v.canvas
  bx, by, bw, bh = c.last_box
  zoom_at!(c, f, bx + bw / 2, by + bh / 2)
end

apply_inspector_edit!(v::CircuitView, prop::Symbol, val) = begin
  res = active_result(v)
  (res !== nothing && res.ok && has_selection(v)) || return v
  # Propagate edits to sheet-bound parameters (or sheet-bound board width/height) back up to the page sheet
  if v.on_set_param !== nothing
    if v.selected_kind === :param && prop === :default_value && haskey(v.page_props, v.selected_id)
      expr = val isa Bool ? (val ? "true" : "false") : string(val)
      v.on_set_param(v.selected_id, expr)
      return v
    elseif v.selected_kind === :board && prop in (:width, :height) && haskey(v.page_props, String(prop))
      v.on_set_param(String(prop), string(val))
      return v
    end
  end
  new_src = apply_property_edit(v.source, res, v.selected_kind, v.selected_id, prop, val)
  # Code in a field that comes to no number says why, and the field shows what it had
  if new_src === nothing && val isa AbstractString && haskey(WANTS, prop)
    no = amount(val, WANTS[prop])
    no isa String && notify_toast!(:tscircuit_field, "Can't use $(strip(val))", no; kind=:error, in_window=host_editor(v))
    return v
  end
  (new_src === nothing || new_src == v.source) && return v
  haskey(WANTS, prop) && notify_untoast!(:tscircuit_field; in_window=host_editor(v))
  prop === :delete && select_object!(v, nothing, "")
  apply_source_edit!(v, new_src; commit=true)
  v
end

apply_source_edit!(v::CircuitView, new_src::AbstractString; commit::Bool=true) = begin
  s = String(new_src)
  changed = (s != v.source)
  commit && remember!(v, s)
  v.source = s
  v.dirty = (v.source != v.saved_source)
  v.canvas.source = s
  if changed
    v.pending_compile_at = 0.0
    v.preview_dirty = !commit
    dispatch_compile!(v)
  end
  if commit && (changed || v.preview_dirty) && v.on_commit_source !== nothing
    v.preview_dirty = false
    v.on_commit_source(s)
  elseif commit
    v.preview_dirty = false
  end
  v
end

set_source!(v::CircuitView, src::AbstractString; immediate::Bool=false, from_disk::Bool=false) = begin
  wire_canvas!(v)
  s = String(src)
  v.source = s
  v.canvas.source = s
  v.preview_dirty = false
  if from_disk
    v.saved_source = s
    v.dirty = false
    v.kept = s
    empty!(v.undo)
    empty!(v.redo)
  else
    remember!(v, s)
    v.dirty = (v.source != v.saved_source)
  end
  if immediate
    v.pending_compile_at = 0.0
    dispatch_compile!(v)
  else
    v.pending_compile_at = time() + COMPILE_DEBOUNCE_SEC
  end
  v
end

set_page_props!(v::CircuitView, props::AbstractDict; exprs::Union{Nothing,AbstractDict}=nothing) = begin
  next = Dict{String,Any}(String(k) => val for (k, val) in pairs(props))
  exprs === nothing || (v.page_prop_exprs = Dict{String,String}(String(k) => String(val) for (k, val) in pairs(exprs)))
  next == v.page_props && return v
  v.page_props = next
  isempty(strip(v.source)) || dispatch_compile!(v)
  v
end

save_file!(v::CircuitView) = begin
  isempty(v.path) && error("CircuitView has no file path to save")
  write(v.path, v.source)
  v.saved_source = v.source
  v.dirty = false
  v
end

save_circuit!(v::CircuitView) = begin
  if v.block_mode
    v.on_commit_source !== nothing && v.on_commit_source(v.source)
    save_host_page!(v)
  elseif !isempty(v.path)
    try
      save_file!(v)
      notify_news!(:tscircuit_save, "Saved", basename(v.path); in_window=host_editor(v))
    catch err
      notify_toast!(:tscircuit_save, "Couldn't save circuit", sprint(showerror, err); kind=:error, in_window=host_editor(v))
    end
  end
  v
end

reload_file!(v::CircuitView) = begin
  isempty(v.path) && error("CircuitView has no file path to reload")
  isfile(v.path) || error("File not found: $(v.path)")
  set_source!(v, read(v.path, String); immediate=true, from_disk=true)
end

set_mode!(v::CircuitView, mode::Symbol) = begin
  mode in (:pcb, :schematic, :assembly, :view3d) || error("Invalid CircuitView mode: $mode")
  v.mode = mode
  mode in (:pcb, :schematic, :assembly) && set_canvas_mode!(v.canvas, mode)
  v
end

jump_to_line!(v::CircuitView, line::Int) = begin
  line > 0 || return v
  v.on_jump_line !== nothing && v.on_jump_line(line)
  v
end

wire_export_format(fmt::Symbol) =
  fmt === :pcb_svg ? "pcb-svg" :
  fmt === :schematic_svg ? "schematic-svg" :
  fmt === :assembly_svg ? "assembly-svg" :
  fmt === :kicad_pcb ? "kicad-pcb" :
  fmt === :kicad_sch ? "kicad-sch" :
  String(fmt)

export_circuit!(v::CircuitView, format::Symbol, outpath::AbstractString; in_window=nothing) = begin
  src = v.source
  props = copy(v.page_props)
  dest = abspath(String(outpath))
  active = active_result(v)
  mode_now = v.mode
  v.exporting += 1
  Threads.@spawn begin
    item = try
      if format === :png
        svg_text = active === nothing ? "" :
          mode_now === :schematic ? active.schematic_svg :
          mode_now === :assembly ? active.assembly_svg : active.pcb_svg
        if isempty(svg_text)
          res = compile_sync(src; props=props)
          svg_text = mode_now === :schematic ? res.schematic_svg : res.pcb_svg
        end
        isempty(svg_text) && error("No SVG available to export PNG")
        (kind=:png, fmt=format, path=dest, svg=svg_text, in_window=in_window, err="")
      else
        export_file_sync(src, dest, wire_export_format(format); props=props)
        (kind=:ok, fmt=format, path=dest, svg="", in_window=in_window, err="")
      end
    catch err
      (kind=:error, fmt=format, path=dest, svg="", in_window=in_window, err=sprint(showerror, err))
    end
    lock(v.pending_lock) do
      push!(v.pending_exports, item)
    end
    item
  end
end

start_install_deps!(v::CircuitView) = begin
  v.installing_deps && return v
  v.installing_deps = true
  v.deps_error = ""
  install_deps_async!() do ok, msg
    lock(v.pending_lock) do
      v.pending_deps[] = (ok, msg)
    end
  end
  v
end

tick!(v::CircuitView, e=nothing) = begin
  wire_canvas!(v)

  # 1. Drain compile result
  got_res = lock(v.pending_lock) do
    x = v.pending_result[]
    v.pending_result[] = nothing
    x
  end
  if got_res !== nothing
    key_h, res, err = got_res
    v.compiling = false
    if !isempty(strip(v.source)) && key_h == compile_key(v)
      v.result = res
      if res !== nothing && res.ok
        v.last_good = res
        v.error_msg = ""
        tell_checks!(v, res)
        if has_selection(v) && find_selected_object(res, v.selected_kind, v.selected_id) === nothing
          select_object!(v, nothing, "")
        end
        set_canvas_result!(v.canvas, res; stale=false)
      else
        err_diag = res === nothing ? nothing : findfirst(d -> d.severity === :error, res.diagnostics)
        v.error_msg = err_diag !== nothing ? res.diagnostics[err_diag].message :
                      err !== nothing ? sprint(showerror, err) : "Compilation failed"
        set_canvas_result!(v.canvas, active_result(v); stale=(v.last_good !== nothing))
      end
      v.canvas.source = v.source
      v.result_version += UInt(1)
    end
  end

  # 2. Drain 3D GLB result
  got_glb = lock(v.pending_lock) do
    x = v.pending_glb[]
    v.pending_glb[] = nothing
    x
  end
  if got_glb !== nothing
    g_key, payload, err = got_glb
    v.glb_loading = false
    if !isempty(strip(v.source)) && g_key == compile_key(v)
      bytes = payload isa GlbData ? payload.bytes : payload isa Vector{UInt8} ? payload : UInt8[]
      if !isempty(bytes)
        first_model = v.glb_bytes === nothing
        v.glb_hash = g_key
        v.glb_bytes = bytes
        v.glb_error = ""
        viewer = ensure_viewer3d!(v)
        show!(viewer, bytes)
        first_model && fit_3d!(v)
      else
        v.glb_error = err === nothing ? "Could not generate 3D PCB model" : sprint(showerror, err)
      end
    end
  end

  # 3. Drain dependency install
  got_deps = lock(v.pending_lock) do
    x = v.pending_deps[]
    v.pending_deps[] = nothing
    x
  end
  if got_deps !== nothing
    ok, msg = got_deps
    v.installing_deps = false
    refresh_env!(v)
    if ok
      v.deps_error = ""
      notify_news!(:tscircuit_deps, "TSCircuit compiler installed", "Ready to compile circuit boards."; in_window=e)
      isempty(strip(v.source)) || dispatch_compile!(v)
    else
      v.deps_error = isempty(strip(msg)) ? "Dependency installation failed" : strip(msg)
      notify_toast!(:tscircuit_deps, "Couldn't install TSCircuit compiler", first(v.deps_error, 200); kind=:error, in_window=e)
    end
  end

  # 4. Drain exports
  exports = lock(v.pending_lock) do
    isempty(v.pending_exports) ? Any[] : (xs = copy(v.pending_exports); empty!(v.pending_exports); xs)
  end
  for item in exports
    v.exporting = max(0, v.exporting - 1)
    win = something(item.in_window, e)
    if item.kind === :png
      try
        tmp = tempname() * ".svg"
        write(tmp, item.svg)
        try
          export_png_fallback(tmp, item.path)
        finally
          rm(tmp; force=true)
        end
        notify_news!(:tscircuit_export, "Exported PNG", basename(item.path); in_window=win)
      catch err
        notify_toast!(:tscircuit_export, "PNG export failed", sprint(showerror, err); kind=:error, in_window=win)
      end
    elseif item.kind === :ok
      notify_news!(:tscircuit_export, "Exported $(uppercase(String(item.fmt)))", basename(item.path); in_window=win)
    else
      notify_toast!(:tscircuit_export, "Export failed", item.err; kind=:error, in_window=win)
    end
  end

  # 5. Fire debounced compile
  if v.pending_compile_at > 0.0 && time() >= v.pending_compile_at
    v.pending_compile_at = 0.0
    dispatch_compile!(v)
  end

  # 6. Lazy 3D GLB build only when 3D view is active (coalesces in-flight jobs if params change)
  if needs_3d(v) && !isempty(strip(v.source))
    h = compile_key(v)
    if h != v.glb_hash && h != v.glb_requested_hash
      if v.result === nothing || v.result.ok
        dispatch_glb!(v, h)
      end
    end
  end

  if busy(v)
    target = e !== nothing ? e : v
    window_of(target) !== nothing && redraw_in!(target, 0.05)
  end
  v
end

# --- Window-integrated panel metrics (matching ArchLang.lad & SolidCraft) ----------------

crumb_editor(v::CircuitView) = begin
  v.block_mode && return nothing
  e = host_editor(v)
  e === nothing && return nothing
  ask_ladder(L -> L.crumb_in_page(e) ? e : nothing, nothing)
end

button_line(v::CircuitView) =
  (e = crumb_editor(v); e === nothing ? nothing : ask_ladder(L -> L.under_bar(e) == 0px ? L.TOPBAR_H / 2 : nothing, nothing))

edge_rounds(v::CircuitView) = begin
  e = crumb_editor(v)
  e === nothing && return nothing
  ask_ladder(nothing) do L
    L.agent_shows(e) && return ((l, r) = L.page_card_round(e); (l, r, r, l))
    e.full_screen ? nothing : ntuple(_ -> L.WINDOW_ROUND, 4)
  end
end

corner_room(v::CircuitView) = (e = crumb_editor(v); e === nothing ? 0px : ask_ladder(L -> L.bar_corner(e), 0px))
levels_button(v::CircuitView) = (e = crumb_editor(v); e === nothing ? nothing : ask_ladder(L -> L.page_levels(e, RIBBON_ROW), nothing))
panel_gap(v::CircuitView) = button_line(v) === nothing && edge_rounds(v) === nothing ? 8px : 5px
corner_round(v::CircuitView, i) = (r = edge_rounds(v); r === nothing ? 9px : max(r[i] - panel_gap(v), 0px))
panel_round(v::CircuitView) = edge_rounds(v) === nothing ? 9px : maximum(i -> corner_round(v, i), 1:4)
tab_room(v::CircuitView) = panel_gap(v) == 5px ? 3px : 8px
ribbon_inset(v::CircuitView) = panel_gap(v) + 1px + tab_room(v)
wide_bar(v::CircuitView) = crumb_editor(v) !== nothing

card_rect(v::CircuitView, key) = (c = get(v.parts, (:card, key), nothing); c === nothing ? nothing : rect(c))

panel_insets(v::CircuitView) = begin
  box = rect(v)
  box === nothing && return (0.0, 0.0, 0.0, 0.0)
  gap = pxf(panel_gap(v))
  r = something(card_rect(v, :ribbon), card_rect(v, :ribbon_left), card_rect(v, :ribbon_right), Some(nothing))
  top = r === nothing ? 0.0 : pxf(r.top + r.height - box.top) + gap
  r = card_rect(v, :views)
  bottom = r === nothing ? 0.0 : pxf(box.top + box.height - r.top) + gap
  r = browsing(v) ? card_rect(v, :browser) : nothing
  left = r === nothing ? 0.0 : pxf(r.left + r.width - box.left) + gap
  (max(top, 0.0), 0.0, max(bottom, 0.0), max(left, 0.0))
end

# --- Actions & keyboard shortcuts --------------------------------------------------------

default_export_stem(v::CircuitView) = begin
  if !isempty(v.path)
    base = basename(v.path)
    endswith(lowercase(base), ".circuit.tsx") && return base[1:end-12]
    return splitext(base)[1]
  end
  res = active_result(v)
  (res !== nothing && !isempty(res.title)) ? lowercase(replace(strip(res.title), r"[^A-Za-z0-9_-]+" => "_")) : "board"
end

act!(v::CircuitView, action, w=nothing) = begin
  if action === :fit
    needs_3d(v) && v.viewer3d !== nothing ? look_3d!(v, v.viewer3d.turn, v.viewer3d.tilt) : fit_view!(v.canvas)
  elseif action === :home
    look_3d!(v, HOME_3D...)
  elseif action === :zoom_in
    zoom_2d!(v, 1.25)
  elseif action === :zoom_out
    zoom_2d!(v, 0.8)
  elseif action === :toggle_browser
    v.browsing = !browsing(v)
  elseif action === :show_checks
    show_checks!(v)
  elseif action === :undo || action === :redo
    step!(v, w, action)
  elseif action === :save
    save_circuit!(v)
  elseif action === :close_properties
    select_object!(v, nothing, "")
  elseif action === :toggle_full
    toggle_fullscreen!(v, !v.full)
    v.canvas.full = v.full
  elseif action === :install_deps
    start_install_deps!(v)
  elseif action === :retry_3d
    v.glb_requested_hash = ""
    v.glb_error = ""
    isempty(strip(v.source)) || dispatch_glb!(v, compile_key(v))
  elseif action isa Tuple && action[1] === :fold
    name = String(action[2])
    name in v.closed ? delete!(v.closed, name) : push!(v.closed, name)
  elseif action isa Tuple && action[1] === :look
    look_3d!(v, action[2], action[3])
  elseif action isa Tuple && action[1] === :select
    select_object!(v, action[2], action[3])
  elseif action isa Tuple && action[1] === :mode
    set_mode!(v, action[2])
  elseif action isa Tuple && action[1] === :jump_line
    jump_to_line!(v, Int(action[2]))
  elseif action isa Tuple && length(action) >= 2 && action[1] === :prop
    apply_inspector_edit!(v, action[2]::Symbol, length(action) >= 3 ? action[3] : nothing)
  elseif action isa Tuple && action[1] === :export
    fmt, ext = action[2], action[3]
    dir = isempty(v.path) ? "" : dirname(v.path)
    out = choose_save_path(w, default_export_stem(v) * ext; dir=dir)
    out === nothing || export_circuit!(v, fmt, out; in_window=host_editor(v))
  end
  handled
end

export_menu!(v::CircuitView, w) = begin
  w === nothing && return v
  anchor = get(v.parts, (:press, (:tool, :export_menu)), nothing)
  items = [(ic, lbl, ext, () -> act!(v, (:export, fmt, ext), w)) for (ic, lbl, ext, fmt) in EXPORT_MENU_ITEMS]
  menu!(w, anchor, items; min_width=220px)
  v
end

cmd_only(w) = w !== nothing && (Keys.cmd in w.keys) && !(Keys.opt in w.keys) && !(Keys.ctrl in w.keys)

onkey(v::CircuitView, ev::KeyPress{Keys.s}) = begin
  (cmd_only(ev.window) && !(Keys.shft in ev.window.keys)) || return nothing
  save_circuit!(v)
  handled
end

onkey(v::CircuitView, ev::KeyPress{Keys.z}) = begin
  (!v.block_mode && cmd_only(ev.window)) || return nothing
  step!(v, ev.window, Keys.shft in ev.window.keys ? :redo : :undo)
  handled
end

onkey(v::CircuitView, ::KeyPress{Keys.escape}) = begin
  v.drawer === :properties || return nothing
  select_object!(v, nothing, "")
  handled
end

onkey(v::CircuitView, ev::KeyPress{Keys.r}) = begin
  w = ev.window
  (w !== nothing && (Keys.cmd in w.keys || Keys.ctrl in w.keys)) && return nothing
  v.selected_kind === :component || return nothing
  comp = find_selected_object(active_result(v), :component, v.selected_id)
  (comp isa ComponentInfo && can_move_component(v.source, comp)) || return nothing
  new_src = rewrite_component_rotation(v.source, comp, comp.pcb_rotation + 90)
  new_src !== nothing && apply_source_edit!(v, new_src; commit=true)
  handled
end

# --- Panel builders (matching ArchLang.lad) ----------------------------------------------

press!(look, v::CircuitView, key; act=nothing, twice=nothing, tip="", off=false) = begin
  p = part!(Press, v, (:press, key))
  p.look, p.act, p.twice, p.tip, p.off = look, act, twice, tip, off
  p
end

card!(look, v::CircuitView, key) = (c = part!(Card, v, (:card, key)); c.look = look; c)
doing(v::CircuitView, action) = e -> act!(v, action, e.window)

icon_button(v::CircuitView, key, icon, tip; act, on=false, off=false, size=15px, color=nothing) =
  press!(v, key; act=act, tip=tip, off=off) do hovered
    icon_look(icon; hovered=hovered, on=on, off=off, size=size, color=color)
  end

tool_button(v::CircuitView, key, icon, name, tip; act, on=false, off=false, color=nothing, note="", menu=false) =
  press!(v, (:tool, key); act=act, tip=tip, off=off) do hovered
    compact(v) ? icon_look(icon; hovered=hovered, on=on, off=off, color=color) :
      tool_look(icon, name; hovered=hovered, on=on, off=off, color=color, note=note, menu=menu)
  end

amber() = dark_theme() ? colorant"rgb(245,158,11)" : colorant"rgb(180,83,9)"

checks_look(v::CircuitView) = begin
  pal = palette()
  cc = check_counts(v)
  cc.errors > 0 ? ("x-circle", pal.removed, "$(cc.errors) $(cc.errors == 1 ? "error" : "errors")") :
  cc.warnings > 0 ? ("exclamation-triangle", amber(), "$(cc.warnings) $(cc.warnings == 1 ? "warning" : "warnings")") :
  ("check2-circle", pal.added, "No problems")
end

file_part(v::CircuitView, room, ground) = begin
  e = crumb_editor(v)
  crumb = e === nothing ? nothing : ask_ladder(L -> L.page_crumb(e, room, ground), nothing)
  something(crumb, Box())
end

"A flexible transparent window-drag spacer between split header cards."
drag_spacer!(v::CircuitView, key) = begin
  g = part!(Grip, v, key)
  g.drags = crumb_editor(v) !== nothing
  g.inside = Box()
  g
end

tools(v::CircuitView) = begin
  icon, colour, said = checks_look(v)
  cc = check_counts(v)
  Any[
    tool_button(v, :checks, icon, "Checks", "$(said): show them in the board browser";
                act=doing(v, :show_checks), color=colour, note=cc.total > 0 ? string(cc.total) : ""),
    tool_button(v, :export_menu, "box-arrow-up", "Export", "Export SVG, 3D GLB, Gerbers, KiCad, or BOM";
                act=e -> export_menu!(v, e.window), menu=true),
  ]
end

top_buttons(v::CircuitView) = begin
  out = Any[]
  if v.block_mode
    push!(out, icon_button(v, :full, v.full ? "fullscreen-exit" : "arrows-fullscreen",
                           v.full ? "Back to the page" : "Fill the window"; act=doing(v, :toggle_full)))
  else
    push!(out, icon_button(v, :save, "save", "Save (⌘S)"; act=doing(v, :save), off=!edited(v)))
    l = levels_button(v)
    l === nothing || push!(out, divider(), l)
  end
  out
end

"The centered floating pill for the file breadcrumb, sized to its content."
crumb_card(v::CircuitView, over, side) = begin
  e = crumb_editor(v)
  e === nothing && return Box()
  box = rect(v)
  max_w = box === nothing ? 420px : max(px(pxf(box.width) * 0.42), 180px)
  crumb = ask_ladder(L -> L.page_crumb(e, max_w, panel_colour()), nothing)
  crumb === nothing && return Box()
  card!(v, :ribbon_mid) do
    Row(height(RIBBON_ROW + 2 * over), padding(side + 6px, over), Alignment.Center,
        panel_look(panel_round(v))..., crumb)
  end
end

ribbon(v::CircuitView) = begin
  wide_bar(v) || return card!(v, :ribbon) do
    Row(height(36px), panel_look(panel_round(v))..., padding(4px, 0px), child_gap=2px, Alignment.Center,
      tools(v)..., divider(), top_buttons(v)...)
  end
  corner = max(corner_room(v) - ribbon_inset(v) - 2px, 0px)
  line = button_line(v)
  side = tab_room(v)
  over = line === nothing ? (side == 3px ? 2px : 6px) : max(line - panel_gap(v) - 1px - RIBBON_ROW / 2, 0px)
  pr = panel_round(v)

  left_card = card!(v, :ribbon_left) do
    Row(padding(side, over), child_gap=2px, Alignment.Center,
        panel_look((corner_round(v, 1), pr, pr, pr))...,
      (corner > 0px ? (Box(width(corner), height(RIBBON_ROW)),) : ())...,
      tools(v)...)
  end

  right_card = card!(v, :ribbon_right) do
    Row(padding(side, over), child_gap=2px, Alignment.Center,
        panel_look((pr, corner_round(v, 2), pr, pr))...,
      top_buttons(v)...)
  end

  Row(width(grow=GROW), Alignment.Center,
    left_card,
    drag_spacer!(v, :grip_left),
    crumb_card(v, over, side),
    drag_spacer!(v, :grip_right),
    right_card)
end

said_bar(v::CircuitView, key, words; warn=false, buttons=()) = begin
  pal = palette()
  d = dark_theme()
  bg = warn ? (d ? RGBA(0.32, 0.24, 0.08, 0.95) : colorant"rgb(254,249,231)") : (d ? colorant"rgb(92,44,44)" : colorant"rgb(253,232,230)")
  edge = warn ? (d ? colorant"rgb(120,90,30)" : colorant"rgb(240,214,150)") : (d ? colorant"rgb(140,66,66)" : colorant"rgb(240,170,160)")
  bar = card!(v, key) do
    Row(width(grow=GROW), padding(12px, 8px), child_gap=10px, radius(8px), background(bg), border(1px, :solid, edge), Alignment.Center,
      Box(width(grow=GROW), Alignment.Start, Text(String(words), size=12px, family=sans_font(), color=pal.ink, wrap=WrapMode.words)),
      buttons...)
  end
  Row(width(grow=GROW), justify=Alignment.Center, Box(width(max=720px), bar))
end

notices(v::CircuitView) = begin
  out = Any[]
  rt_ok, deps_ok = env_status(v)
  if !rt_ok
    push!(out, said_bar(v, :no_runtime, "Node.js or Bun is needed to compile TSCircuit boards."; warn=true))
  elseif !deps_ok || v.installing_deps
    words = v.installing_deps ? "Installing the TSCircuit compiler…" :
            isempty(v.deps_error) ? "The TSCircuit compiler isn't installed." : "Install failed: $(first(v.deps_error, 120))"
    install = press!(v, :install_deps; act=doing(v, :install_deps), off=v.installing_deps) do hovered
      word_look("Install TSCircuit Compiler"; hovered=hovered, strong=true, off=v.installing_deps)
    end
    push!(out, said_bar(v, :no_compiler, words; warn=true, buttons=(install,)))
  end
  res = v.result
  if res !== nothing && !res.ok && !isempty(v.error_msg)
    i = findfirst(d -> d.severity === :error, res.diagnostics)
    line = i === nothing ? 0 : res.diagnostics[i].line
    words = line > 0 ? "Line $(line): $(v.error_msg)" : v.error_msg
    go = line > 0 ? (press!(v, :error_line; act=doing(v, (:jump_line, line)), tip="Show line $(line) in TSX") do hovered
      word_look("Show"; hovered=hovered)
    end,) : ()
    push!(out, said_bar(v, :compile_error, words; buttons=go))
  end
  if needs_3d(v) && !isempty(v.glb_error) && v.glb_bytes !== nothing
    retry = press!(v, :retry_3d_bar; act=doing(v, :retry_3d)) do hovered
      word_look("Try Again"; hovered=hovered)
    end
    push!(out, said_bar(v, :glb_error, "The 3D model couldn't be updated: $(first(v.glb_error, 120))"; warn=true, buttons=(retry,)))
  end
  out
end

state_chip(v::CircuitView) = begin
  needs_3d(v) && v.glb_bytes === nothing || return ()
  pal = palette()
  words, retry = if v.glb_loading
    ("Making the 3D PCB model…", false)
  elseif !isempty(v.glb_error)
    ("No 3D model: $(first(v.glb_error, 80))", true)
  elseif v.result !== nothing && !v.result.ok
    ("Fix the circuit errors to see it in 3D.", false)
  else
    ("No 3D model yet.", false)
  end
  again = retry ? (press!(v, :retry_3d; act=doing(v, :retry_3d)) do hovered
    word_look("Try Again"; hovered=hovered)
  end,) : ()
  (card!(v, :state_chip) do
    Row(height(36px), padding(0px, retry ? 4px : 14px, 0px, 14px), child_gap=8px, Alignment.Center, panel_look(18px)...,
      Box(ui_label(words, 12px; color=pal.dim)), again...)
  end,)
end

# --- Left collapsible Browser panel (matching ArchLang.lad) ------------------------------

folder(v::CircuitView, name, count, icon; color=nothing) =
  press!(v, (:folder, name); act=doing(v, (:fold, name))) do hovered
    pal = palette()
    open = !(name in v.closed)
    Row(width(grow=GROW), height(ROW_H), padding(0px, 8px, 0px, 8px), radius(5px), child_gap=7px, Alignment.Center,
        background(hovered ? pal.hover : CLEAR),
      Icon(open ? "chevron-down" : "chevron-right", size=10px, color=pal.dim),
      Icon(icon, size=14px, color=something(color, pal.dim)),
      Box(ui_label("$(name) ($(count))", 12.5px; color=pal.ink)),
      Box(width(grow=GROW)))
  end

part_row(v::CircuitView, key, icon, name; note="", on=false, act=nothing, twice=nothing, tip="", color=nothing, dim=false, depth=1) =
  press!(v, (:row, key); act=act, twice=twice, tip=tip) do hovered
    pal = palette()
    Row(width(grow=GROW), height(ROW_H), padding(0px, 8px, 0px, 25px + 17px * depth), radius(5px), child_gap=7px, Alignment.Center,
        background(on ? pal.active : hovered ? pal.hover : CLEAR),
      Icon(icon, size=14px, color=something(color, dim ? faded(pal.dim, 0.7) : pal.dim)),
      Box(width(grow=GROW), clip_x=true, Alignment.Start, ui_label(name, 12.5px; color=dim ? pal.dim : pal.ink)),
      (isempty(note) ? () : (Box(ui_label(note, 11.5px; color=pal.dim)),))...)
  end

browser_rows(v::CircuitView) = begin
  pal = palette()
  rows = Any[]
  res = active_result(v)
  on(kind, id) = v.selected_kind === kind && v.selected_id == id
  pick(kind, id) = doing(v, (:select, kind, id))
  jump(line) = line > 0 ? doing(v, (:jump_line, line)) : nothing

  if res !== nothing
    if res.board !== nothing
      b = res.board
      push!(rows, part_row(v, :board, "aspect-ratio", isempty(res.title) ? "Board" : res.title;
                           note="$(format_num(b.width))×$(format_num(b.height))",
                           on=on(:board, "board"), act=pick(:board, "board"), twice=jump(b.line), depth=0))
    end

    if !isempty(res.params)
      push!(rows, folder(v, "Parameters", length(res.params), "sliders"))
      if !("Parameters" in v.closed)
        for p in res.params
          bound = haskey(v.page_props, p.name)
          eff = bound ? v.page_props[p.name] : p.default_value
          val_s = eff isa Real && !(eff isa Bool) ? format_num(eff; digits=2) : string(eff)
          note_s = bound ? "$(val_s) · sheet" : val_s
          push!(rows, part_row(v, (:param, p.name), "sliders", p.name;
                               note=note_s, on=on(:param, p.name), act=pick(:param, p.name),
                               color=(bound ? pal.accent : nothing)))
        end
      end
    end

    if !isempty(res.components)
      push!(rows, folder(v, "Components", length(res.components), "cpu"))
      if !("Components" in v.closed)
        for c in res.components
          note_s = isempty(c.value) ? c.footprint : c.value
          push!(rows, part_row(v, (:component, c.name), "cpu", c.name;
                               note=note_s, on=on(:component, c.name),
                               act=pick(:component, c.name), twice=jump(c.line),
                               tip=c.line > 0 ? "Double-click to go to line $(c.line)" : ""))
        end
      end
    end

    if !isempty(res.nets)
      push!(rows, folder(v, "Nets", length(res.nets), "diagram-3"))
      if !("Nets" in v.closed)
        for net in res.nets
          push!(rows, part_row(v, (:net, net.name), "bezier2", net.name; dim=true))
        end
      end
    end
  end

  diags = v.result === nothing ? CheckIssue[] : filter(d -> d.severity in (:error, :warning), v.result.diagnostics)
  icon, colour, _ = checks_look(v)
  push!(rows, folder(v, "Checks", length(diags), icon; color=colour))
  if !("Checks" in v.closed)
    if isempty(diags)
      push!(rows, part_row(v, (:check, 0), "check2", "No problems"; dim=true))
    else
      for (i, d) in enumerate(diags)
        col = d.severity === :error ? pal.removed : amber()
        ic = d.severity === :error ? "x-circle" : "exclamation-triangle"
        tip = d.line > 0 ? "Double-click to go to line $(d.line)" : ""
        push!(rows, part_row(v, (:check, i), ic, d.message;
                             note=d.line > 0 ? "L$(d.line)" : "", tip=tip, color=col,
                             act=_ -> (show_check!(v, d); nothing), twice=jump(d.line)))
      end
    end
  end
  rows
end

browser(v::CircuitView) = begin
  open = browsing(v)
  pal = palette()
  res = active_result(v)
  dims = (res === nothing || !res.ok || res.board === nothing) ? "" :
         "$(format_num(res.board.width))×$(format_num(res.board.height)) mm"
  title = press!(v, :browser_title; act=doing(v, :toggle_browser), tip=open ? "Hide the list" : "Show the list") do hovered
    Row(width(grow=GROW), height(34px), padding(12px, 0px), child_gap=7px, Alignment.Center,
        (open ? (border(1px, :solid, faded(pal.line, 0.7))[:bottom],) : ())...,
      Icon(open ? "chevron-down" : "chevron-right", size=10px, color=hovered ? pal.ink : pal.dim),
      Box(ui_label("Board", 13px; color=pal.ink, weight="Semibold")),
      Box(width(grow=GROW)),
      (isempty(dims) ? () : (Box(ui_label(dims, 11.5px; color=pal.dim)),))...)
  end
  open || return (card!(v, :browser) do
    Column(width(BROWSER_W), panel_look(panel_round(v))..., Alignment.Start, title)
  end,)
  box = rect(v)
  top, _, bottom, _ = panel_insets(v)
  wide_bar(v) || (top = 0.0)
  room = box === nothing ? 400.0 : max(120.0, pxf(box.height) - top - bottom - 36.0 - 2 * pxf(panel_gap(v)))
  rows = browser_rows(v)
  (card!(v, :browser) do
    Column(width(BROWSER_W), panel_look(panel_round(v))..., clip=true, Alignment.Start, title,
      Scroll(width(grow=GROW), height(max=px(room)), key=:browser_rows,
        Column(width(grow=GROW), padding(4px), Alignment.Start, rows...)))
  end,)
end

# --- Right Properties panel & Bottom View bar --------------------------------------------

side(v::CircuitView) = begin
  v.drawer === :properties || return ()
  errored = v.result !== nothing && !v.result.ok
  box = rect(v)
  top, _, bottom, _ = panel_insets(v)
  room = box === nothing ? 600.0 : max(160.0, pxf(box.height) - top - bottom - 2 * pxf(panel_gap(v)))
  (card!(v, :side) do
    build_properties_drawer(v, v.source, active_result(v), v.selected_kind, v.selected_id, v.page_props,
                            action -> act!(v, action), (make, key) -> part!(make, v, key);
                            page_prop_exprs=v.page_prop_exprs, errored=errored, corners=panel_round(v), tall=px(room))
  end,)
end

tab(v::CircuitView, name, mode) =
  press!(v, (:tab, mode); act=doing(v, (:mode, mode))) do hovered
    tab_look(name; hovered=hovered, on=(v.mode === mode))
  end

side_view(v::CircuitView, name, turn, tilt) =
  press!(v, (:view, name); act=doing(v, (:look, turn, tilt)), tip="Look from the $(lowercase(name))") do hovered
    pal = palette()
    Box(height(28px), padding(8px, 0px), radius(6px), Alignment.Center, background(hovered ? pal.hover : CLEAR),
      ui_label(name, 11.5px; color=pal.dim))
  end

views(v::CircuitView) = card!(v, :views) do
  pal = palette()
  how = needs_3d(v) ? (
    icon_button(v, :home, "house", "The first view"; act=doing(v, :home)),
    Box(width(1px), height(20px), background(pal.line)),
    (side_view(v, name, turn, tilt) for (name, turn, tilt) in SIDES_3D)...,
  ) : (
    icon_button(v, :zoom_out, "zoom-out", "Smaller"; act=doing(v, :zoom_out)),
    icon_button(v, :zoom_in, "zoom-in", "Bigger"; act=doing(v, :zoom_in)),
  )
  Row(height(36px), panel_look(panel_round(v))..., padding(4px, 0px), child_gap=2px, Alignment.Center,
    tab(v, "PCB", :pcb), tab(v, "Schematic", :schematic), tab(v, "Assembly", :assembly), tab(v, "3D", :view3d),
    Box(width(1px), height(20px), background(pal.line)),
    icon_button(v, :fit, "fullscreen", needs_3d(v) ? "Show all of the board" : "Fit board to view"; act=doing(v, :fit)),
    how...)
end

scene_3d(v::CircuitView) =
  v.glb_bytes === nothing ? Box(width(grow=GROW), height(grow=GROW), background(surface_back())) : ensure_viewer3d!(v)

busy(v::CircuitView) = v.compiling || v.glb_loading || v.installing_deps || v.exporting > 0 || v.pending_compile_at > 0.0

describe(v::CircuitView) = begin
  wire_canvas!(v)
  light_pointed!(v)
  busy(v) && window_of(v) !== nothing && redraw_in!(v, 0.05)
  pal = palette()
  v.canvas.insets = panel_insets(v)
  box = rect(v)
  box === nothing || (v.parts[:size] = (pxf(box.width), pxf(box.height)))
  gap = panel_gap(v)
  framed = needs_3d(v) && v.glb_bytes !== nothing
  inside = (v.block_mode && !v.full) ?
    (height(v.tall), radius(BLOCK_ROUND), (framed ? () : (border(1px, :solid, pal.line),))...) :
    (height(grow=GROW),)
  bottom = Row(width(grow=GROW), justify=Alignment.Center, views(v))
  panels = if wide_bar(v)
    Column(width(grow=GROW), height(grow=GROW), padding(gap), child_gap=gap, Alignment.Start,
      ribbon(v),
      notices(v)...,
      Row(width(grow=GROW), height(grow=GROW), Alignment.Start, child_gap=gap,
        browser(v)...,
        Row(width(grow=GROW), justify=Alignment.Center, state_chip(v)...),
        side(v)...),
      bottom)
  else
    Column(width(grow=GROW), height(grow=GROW), padding(gap), child_gap=gap, Alignment.Start,
      Row(width(grow=GROW), height(grow=GROW), Alignment.Start, child_gap=gap,
        browser(v)...,
        Column(width(grow=GROW), child_gap=gap, Alignment.Center, notices(v)..., state_chip(v)...),
        Column(child_gap=gap, Alignment.End, ribbon(v), side(v)...)),
      bottom)
  end
  Stack(width(grow=GROW), inside..., Alignment.Start, clip=true, background(surface_back()),
    Box(width(grow=GROW), height(grow=GROW), needs_3d(v) ? scene_3d(v) : v.canvas),
    panels)
end

export CircuitView, active_result, edited, set_source!, set_page_props!, save_file!,
       save_circuit!, reload_file!, reread_file!, history, history!, set_mode!, jump_to_line!, export_circuit!, tick!,
       show_checks!, browsing, compact, act!, pointed, glb_component_name, light_pointed!,
       tell_checks!
