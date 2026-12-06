@use "github.com/jkroso/URI.jl/FS" => FS
@use "github.com/jkroso/Units.jl" => Units
@use "github.com/jkroso/UI.jl" Box Column px Alignment radius border background padding redraw_in! window_of focus
@use SHA: sha256
@use "./model" CircuitResult ParamSpec
@use "./engine" => Engine
@use "./source_edit" slugify_name starter_circuit format_num
@use "./syntax" tscircuit_language
@use "./host" LADDER set_ladder! has_ladder ladder palette surface_back ui_label host_editor rasterize_svg forget_svg! notify_news! notify_toast! touch_lru!
@use "./canvas" svg_cache_dir
@use "./circuit_view" CircuitView active_result edited set_source! set_page_props! save_file! reload_file! reread_file! history history! export_circuit! tick! show_checks!
@use "./agent" => Agent

const CircuitExtFile = Union{FS.File{:circuit}, FS.File{:CIRCUIT}, FS.File{:tscircuit}, FS.File{:TSCIRCUIT}}
const TsxFile = Union{FS.File{:tsx}, FS.File{:TSX}}
const CircuitFile = Union{CircuitExtFile, TsxFile}

is_circuit_file(o::CircuitExtFile) = true
is_circuit_file(o::TsxFile) = endswith(lowercase(string(o.path)), ".circuit.tsx")
is_circuit_file(::Any) = false

struct CircuitExportFormat
  format::Symbol
  label::String
  ext::String
  about::String
end

const CIRCUIT_EXPORT_FORMATS = (
  CircuitExportFormat(:pcb_svg, "PCB SVG", ".svg", "2D PCB layout vector drawing"),
  CircuitExportFormat(:schematic_svg, "Schematic SVG", ".svg", "2D electronic schematic drawing"),
  CircuitExportFormat(:assembly_svg, "Assembly SVG", ".svg", "Component placement assembly drawing"),
  CircuitExportFormat(:glb, "GLB", ".glb", "3D glTF circuit board model"),
  CircuitExportFormat(:gerbers, "Gerbers", ".zip", "Fabrication Gerber & Excellon drill archive"),
  CircuitExportFormat(:kicad_pcb, "KiCad PCB", ".kicad_pcb", "KiCad board layout file"),
  CircuitExportFormat(:kicad_sch, "KiCad Schematic", ".kicad_sch", "KiCad schematic file"),
  CircuitExportFormat(:bom, "BOM CSV", ".csv", "Bill of Materials spreadsheet"),
  CircuitExportFormat(:json, "Circuit JSON", ".circuit.json", "Intermediate Circuit JSON data"),
  CircuitExportFormat(:png, "PNG", ".png", "Raster image"),
)

const METHODS_LADDER = Ref{Any}(nothing)
const PREVIEW_SVG_FILES = String[]
const PREVIEW_SVG_KEYS = String[]
const MAX_PREVIEW_CACHE = 8
const PREVIEW_QUEUE_REF = Ref{Any}(nothing)
const CMD_DEPS_LOCK = ReentrantLock()
const CMD_DEPS_PENDING = Ref{Any}(nothing)
const CMD_DEPS_ACTIVE = Ref{Bool}(false)

# --- Formatting & data helpers -----------------------------------------------------------

escape_html(s::AbstractString) =
  replace(String(s), "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;")

parse_export_format(text::AbstractString) = begin
  q = lowercase(strip(String(text)))
  isempty(q) && return nothing
  for f in CIRCUIT_EXPORT_FORMATS
    (q == String(f.format) || q == lowercase(f.label) || q == replace(String(f.format), '_' => '-')) && return f
  end
  nothing
end

starter_block_lines() =
  String["```tscircuit"; String.(split(rstrip(starter_circuit("Blinky"), '\n'), '\n')); "```"; ""]

starter_block_caret() = (length(starter_block_lines()), 0)

circuit_title_from_lines(lines::Vector{String}, i::Int, close::Int) = begin
  for k in (i + 1):(close - 1)
    1 <= k <= length(lines) || continue
    m = match(r"<board\b[^>]*\b(?:title|name)\s*=\s*(?:\"([^\"]+)\"|'([^']+)')", lines[k])
    if m !== nothing
      t = strip(m.captures[1] === nothing ? m.captures[2] : m.captures[1])
      !isempty(t) && return String(t)
    end
  end
  ""
end

"Extract declared destructured parameter names from TSX source without invoking the worker."
declared_param_names(src::AbstractString) = begin
  m = match(r"export\s+default\s+(?:function(?:\s+[A-Za-z_$][A-Za-z0-9_$]*)?\s*)?\(\s*\{([\s\S]*?)\}", String(src))
  m === nothing && return String[]
  names = String[]
  for entry in split(m.captures[1], ',')
    pm = match(r"^\s*([A-Za-z_$][A-Za-z0-9_$]*)", entry)
    pm !== nothing && push!(names, String(pm.captures[1]))
  end
  names
end

const FLOAT_MM = typeof(1.0 * Units.mm)

"Convert a typed Julia / Units.jl value from a Ladder sheet or inline sum into a JS-friendly parameter value."
sheet_value_to_js(val) = begin
  val isa Bool && return val
  if val isa Units.Length
    mm = Float64(convert(FLOAT_MM, val).value)
    mm = round(mm; digits=4)
    return isinteger(mm) ? round(Int, mm) : mm
  elseif val isa Real
    f = Float64(val)
    return isinteger(f) ? round(Int, f) : f
  elseif val isa AbstractString
    return String(val)
  elseif hasfield(typeof(val), :value) && getfield(val, :value) isa Real
    f = Float64(getfield(val, :value))
    return isinteger(f) ? round(Int, f) : f
  end
  parse_param_expr(string(val))
end

"Convert a Ladder sheet/inline-sum expression or formatted result string into a JS-friendly parameter value."
parse_param_expr(expr::AbstractString; want_kind::Symbol=:auto) = begin
  s = strip(String(expr))
  isempty(s) && return nothing
  s == "true" && return true
  s == "false" && return false
  if (startswith(s, '"') && endswith(s, '"')) || (startswith(s, '\'') && endswith(s, '\''))
    return length(s) >= 2 ? s[2:end-1] : ""
  end
  # Parse number with optional common electronics/length units (`56mm`, `1inch`, `1"`, `100mil`, `5V`, `10mA`, `2.5cm`)
  m_num = match(r"^([+-]?(?:\d+\.?\d*|\.\d+))\s*([A-Za-zΩµμ/^\d\"′″']*)$", s)
  if m_num !== nothing
    val = tryparse(Float64, m_num.captures[1])
    unit = String(m_num.captures[2])
    if val !== nothing && isfinite(val)
      if want_kind === :string && !isempty(unit)
        return s
      end
      u = lowercase(unit)
      scaled = u == "cm" ? val * 10.0 :
               u == "m" ? val * 1000.0 :
               u in ("in", "inch", "inches", "\"", "″") ? val * 25.4 :
               u in ("ft", "foot", "feet", "'", "′") ? val * 304.8 :
               u in ("mil", "mils", "thou") ? val * 0.0254 :
               val
      scaled = round(scaled; digits=4)
      return isinteger(scaled) ? round(Int, scaled) : scaled
    end
  end
  nothing
end

"Collect matching page-level sheet/sum bindings for the parameters declared by `v`."
collect_page_props(e, v::CircuitView) = begin
  out = Dict{String,Any}()
  (e === nothing || !has_ladder() || v.first <= 0) && return out
  pnames = declared_param_names(v.source)
  isempty(pnames) && return out
  # Map exact name and slugified name -> canonical TSX prop name
  by_key = Dict{String,String}()
  for pn in pnames
    by_key[pn] = pn
    by_key[slugify_name(pn; fallback=pn)] = pn
  end
  match_prop(raw_name::AbstractString) = begin
    n = strip(String(raw_name))
    haskey(by_key, n) && return by_key[n]
    get(by_key, slugify_name(n; fallback=n), nothing)
  end
  L = ladder()
  # 1. Evaluated inline sums (e.g. !`width = 48`)
  if isdefined(L, :page_sums)
    sums = try L.page_sums(e) catch; Dict{Symbol,Any}() end
    for (k, val) in sums
      prop = match_prop(String(k))
      prop === nothing && continue
      jsv = sheet_value_to_js(val)
      jsv === nothing || (out[prop] = jsv)
    end
  end
  # 2. Sheet & block bindings above `v.first`
  if isdefined(L, :page_given)
    given = try L.page_given(e, v.first; sums=true) catch; Tuple{String,String}[] end
    rows = Tuple{String,String}[(String(n), String(ex)) for (n, ex) in given if !isempty(n)]
    # Prefer typed values from `L.name_values` so Units.jl lengths (`1inch`, `2.5cm`, `18mm + 1inch`) convert accurately to mm
    typed_vals = Dict{String,Any}()
    if !isempty(rows) && isdefined(L, :name_values)
      try
        for (n, val) in L.name_values(rows)
          typed_vals[String(n)] = val
        end
      catch end
    end
    evaluated = Dict{String,String}()
    if isempty(typed_vals) && !isempty(rows) && isdefined(L, :tally)
      try
        results = L.tally(rows)
        if results isa AbstractVector && length(results) == length(rows)
          for ((n, _), r) in zip(rows, results)
            if hasproperty(r, :failed) && !r.failed && hasproperty(r, :text) && !isempty(r.text)
              evaluated[n] = String(r.text)
            end
          end
        end
      catch end
    end
    for (name, expr) in given
      prop = match_prop(name)
      prop === nothing && continue
      id = isdefined(L, :ident) ? L.ident(String(name)) : slugify_name(String(name))
      val = get(typed_vals, id, get(typed_vals, String(name), nothing))
      jsv = val !== nothing ? sheet_value_to_js(val) :
            parse_param_expr(get(evaluated, String(name), String(expr)))
      jsv === nothing || (out[prop] = jsv)
    end
  end
  out
end

"Collect raw sheet/sum source expressions for page-bound parameters of `v`."
collect_page_prop_exprs(e, v::CircuitView) = begin
  out = Dict{String,String}()
  (e === nothing || !has_ladder() || v.first <= 0) && return out
  L = ladder()
  isdefined(L, :find_page_given) || return out
  for pn in declared_param_names(v.source)
    spot = try L.find_page_given(e, pn; upto=v.first) catch; nothing end
    spot === nothing || (out[pn] = String(spot.expr))
  end
  out
end

cached_circuit_for_source(src::AbstractString; props::AbstractDict=Dict{String,Any}()) = begin
  s = String(src)
  isempty(strip(s)) && return nothing
  Engine.cached_compile(Engine.source_hash(s; props=props))
end

circuit_var_name(res::CircuitResult) = begin
  t = strip(res.title)
  isempty(t) && return "board"
  slugify_name(t; fallback="board")
end

"Build a single structured Ladder sheet/inline-sum `(name, expr)` NamedTuple binding from a compiled `CircuitResult`."
circuit_block_names(res::Union{Nothing,CircuitResult}) = begin
  (res === nothing || !res.ok) && return Tuple{String,String}[]
  w = res.board === nothing ? 0.0 : res.board.width
  h = res.board === nothing ? 0.0 : res.board.height
  area_cm2 = round((w * h) / 100.0; digits=2)
  layers = res.board === nothing ? 2 : res.board.num_layers
  errs = count(d -> d.severity === :error, res.diagnostics)
  warns = count(d -> d.severity === :warning, res.diagnostics)
  expr = "(width = $(format_num(w))mm, height = $(format_num(h))mm, area = $(format_num(area_cm2))cm^2, layers = $(layers), parts = $(length(res.components)), traces = $(res.trace_count), vias = $(res.via_count), pads = $(res.pad_count), errors = $(errs), warnings = $(warns))"
  Tuple{String,String}[(circuit_var_name(res), expr)]
end

"The words for a kind of part, like `pin header` for `simple_pin_header`, and `LED` for `simple_led`"
part_kind(ftype::AbstractString) = begin
  words = replace(replace(String(ftype), r"^simple_" => ""), '_' => ' ')
  lowercase(words) in ("led", "ic", "mosfet", "usb c", "usb") ? uppercase(words) : words
end

"""
The names of some parts as a BOM writes them: a run of numbers with the same
letters before them is one range, like `R1–R5`, and commas go between the rest.
"""
part_names(names) = begin
  by_letters = Dict{String,Vector{Int}}()
  letters_order = String[]
  others = String[]
  for n in names
    m = match(r"^(\D*)(\d+)$", n)
    if m === nothing
      push!(others, n)
    else
      haskey(by_letters, m[1]) || push!(letters_order, m[1])
      push!(get!(Vector{Int}, by_letters, m[1]), parse(Int, m[2]))
    end
  end
  out = String[]
  for letters in letters_order
    nums = sort(unique(by_letters[letters]))
    i = 1
    while i <= length(nums)
      j = i
      while j < length(nums) && nums[j+1] == nums[j] + 1
        j += 1
      end
      push!(out, j - i >= 2 ? "$letters$(nums[i])–$letters$(nums[j])" :
                 j > i ? "$letters$(nums[i]), $letters$(nums[j])" : "$letters$(nums[i])")
      i = j + 1
    end
  end
  join(vcat(out, others), ", ")
end

"""
The Bill of Materials of a compiled `CircuitResult`, as a table with its names
in the first row. Parts of the same kind, value and footprint share a row, with
how many there are and their names: five 130Ω resistors are one row, `R1–R5`.
The rows are in the order of each kind's first part.
"""
bom_table_rows(res::Union{Nothing,CircuitResult}) = begin
  (res === nothing || !res.ok || isempty(res.components)) && return Vector{String}[]
  order = Tuple{String,String,String}[]
  names = Dict{Tuple{String,String,String},Vector{String}}()
  for c in res.components
    k = (part_kind(c.ftype), c.value, c.footprint)
    haskey(names, k) || push!(order, k)
    push!(get!(Vector{String}, names, k), c.name)
  end
  rows = Vector{String}[["Qty", "Parts", "Type", "Value", "Footprint"]]
  for k in order
    push!(rows, String[string(length(names[k])), part_names(names[k]), k...])
  end
  rows
end

# --- Block protocol implementation -------------------------------------------------------

circuit_block_lang(e, v::CircuitView) = begin
  if e !== nothing
    reg = get(e.nodes, :block_registry, nothing)
    if reg !== nothing
      for (lang, _, node) in reg
        node === v && return String(lang)
      end
    end
    if 1 <= v.first <= length(e.buf.lines)
      m = match(r"^\s*`{3,}\s*([A-Za-z0-9_-]+)", e.buf.lines[v.first])
      if m !== nothing
        lang = lowercase(String(m.captures[1]))
        (lang == "tscircuit" || lang == "circuit") && return lang
      end
    end
  end
  "tscircuit"
end

wire_block_commit!(v::CircuitView) = begin
  if v.on_commit_source === nothing
    v.on_commit_source = new_src -> begin
      has_ladder() || return nothing
      e = host_editor(v)
      e === nothing && return nothing
      lang = circuit_block_lang(e, v)
      cleaned = String(rstrip(String(new_src), '\n'))
      new_lines = isempty(cleaned) ? String[] : String.(split(cleaned, '\n'))
      ladder().write_block!(v, lang, new_lines; reread=false)
      nothing
    end
  end
  if v.on_jump_line === nothing
    v.on_jump_line = line -> jump_to_block_line!(v, line)
  end
  if v.on_set_param === nothing
    v.on_set_param = (name, expr) -> begin
      has_ladder() || return false
      e = host_editor(v)
      e === nothing && return false
      L = ladder()
      isdefined(L, :set_page_given!) || return false
      ok = L.set_page_given!(e, String(name), String(expr); upto=v.first)
      if ok
        props = collect_page_props(e, v)
        exprs = collect_page_prop_exprs(e, v)
        set_page_props!(v, props; exprs=exprs)
      end
      ok
    end
  end
  v
end

jump_to_block_line!(v::CircuitView, line::Int) = begin
  has_ladder() || return false
  e = host_editor(v)
  e === nothing && return false
  L = ladder()
  v.full && L.full!(v, false)
  b = e.buf
  target = clamp(v.first + line, 1, max(1, length(b.lines)))
  b.caret = b.anchor = (target, 0)
  if hasproperty(e, :plain) && !e.plain && isdefined(L, :page_level!)
    L.page_level!(e)
  end
  isdefined(L, :hold!) && L.hold!(e, target, 0px)
  window_of(e) !== nothing && focus(e)
  true
end

circuit_reread!(v::CircuitView, lines) = begin
  v.block_mode = true
  wire_block_commit!(v)
  vec_lines = lines isa Vector{String} ? lines : String.(lines)
  v.lines = vec_lines
  src = join(vec_lines, "\n")
  e = host_editor(v)
  props = collect_page_props(e, v)
  exprs = collect_page_prop_exprs(e, v)
  v.page_props = props
  v.page_prop_exprs = exprs
  if src != v.source || (v.result === nothing && !v.compiling && !isempty(strip(src)))
    set_source!(v, src; immediate=true, from_disk=true)
  else
    v.saved_source = src
    v.dirty = false
  end
  v
end

circuit_block_tick!(v::CircuitView) = begin
  prev_ver = v.result_version
  e = host_editor(v)
  if e !== nothing && v.block_mode
    props = collect_page_props(e, v)
    exprs = collect_page_prop_exprs(e, v)
    set_page_props!(v, props; exprs=exprs)
  end
  tick!(v, e)
  if v.result_version != prev_ver && has_ladder()
    L = ladder()
    if isdefined(L, :table_reads)
      L.table_reads[] += 1
    end
    e !== nothing && window_of(e) !== nothing && redraw_in!(e, 0)
  end
  v
end

circuit_before_save!(v::CircuitView) = begin
  if v.block_mode && edited(v)
    wire_block_commit!(v)
    v.on_commit_source !== nothing && v.on_commit_source(v.source)
    v.saved_source = v.source
    v.dirty = false
  end
  v
end

circuit_keyboard_part(v::CircuitView) =
  (v.mode === :view3d && v.viewer3d !== nothing) ? v.viewer3d : v.canvas

circuit_block_outline(lines::Vector{String}, i::Int, close::Int) = begin
  L = ladder()
  title = circuit_title_from_lines(lines, i, close)
  label = isempty(title) ? "Circuit Board" : title
  L.Entry(i, 7, label, "cpu", min(close + 1, length(lines)))
end

circuit_block_views_at(e, n::Int) = begin
  p = e.buf.path
  found = CircuitView[]
  for lang in ("tscircuit", "circuit")
    v = get(e.nodes, (:block, lang, p, n), nothing)
    v isa CircuitView && push!(found, v)
  end
  found
end

circuit_block_names_version(e, n::Int) = begin
  vs = circuit_block_views_at(e, n)
  isempty(vs) && return UInt(0)
  length(vs) == 1 && return vs[1].result_version
  h = UInt(0)
  for v in vs
    h = hash(v.result_version, h)
  end
  h
end

circuit_block_names_lines(lines) = begin
  src = join(lines, "\n")
  circuit_block_names(cached_circuit_for_source(src))
end

circuit_block_names(e, lines, n::Int) = begin
  src = join(lines, "\n")
  vs = circuit_block_views_at(e, n)
  for v in vs
    if v.source == src
      res = active_result(v)
      res !== nothing && res.ok && return circuit_block_names(res)
    end
  end
  cached = cached_circuit_for_source(src)
  cached !== nothing && cached.ok && return circuit_block_names(cached)
  for v in vs
    (length(vs) == 1 || v.lines == lines) || continue
    res = active_result(v)
    res !== nothing && res.ok && return circuit_block_names(res)
  end
  Tuple{String,String}[]
end

circuit_block_tables!(e, i::Int, t::Int, under::AbstractString, out) = begin
  src = join(e.buf.lines[i+1:t-1], "\n")
  res = nothing
  reg = get(e.nodes, :block_registry, nothing)
  if reg !== nothing
    p = e.buf.path
    for (lang, bpath, node) in reg
      if bpath == p && (lang == "tscircuit" || lang == "circuit") && node isa CircuitView &&
         (node.first == i || node.source == src)
        res = active_result(node)
        res !== nothing && res.ok && break
      end
    end
  end
  res === nothing && (res = cached_circuit_for_source(src))
  rows = bom_table_rows(res)
  length(rows) > 1 && push!(out, (first=i, last=t, under=String(under), rows=rows, headed=true, ranged=false))
  nothing
end

circuit_block_html(e, v::CircuitView) = begin
  res = active_result(v)
  if (res === nothing || !res.ok || isempty(res.pcb_svg)) && !isempty(strip(v.source))
    res = cached_circuit_for_source(v.source; props=v.page_props)
    if res === nothing && Engine.deps_installed() && Engine.find_js_runtime() !== nothing
      res = try Engine.compile_sync(v.source; props=v.page_props) catch; nothing end
    end
  end
  if res !== nothing && res.ok
    svg = v.mode === :schematic && !isempty(res.schematic_svg) ? res.schematic_svg :
          v.mode === :assembly && !isempty(res.assembly_svg) ? res.assembly_svg : res.pcb_svg
    isempty(svg) || return "<div class=\"tscircuit-board\">$(svg)</div>"
  end
  "<pre><code class=\"language-tsx\">$(escape_html(v.source))</code></pre>"
end

# --- File view & preview hooks -----------------------------------------------------------

jump_to_file_line!(e, v::CircuitView, line::Int) = begin
  L = ladder()
  e.buf.view == :file && L.file_level!(e, :text)
  b = e.buf
  target = clamp(line, 1, max(1, length(b.lines)))
  b.caret = b.anchor = (target, 0)
  isdefined(L, :hold!) && L.hold!(e, target, 0px)
  window_of(e) !== nothing && focus(e)
  true
end

register_file_view!(e, v::CircuitView) = begin
  list = get!(() -> CircuitView[], e.nodes, :tscircuit_file_views)::Vector{CircuitView}
  any(x -> x === v, list) || push!(list, v)
  v
end

in_circuit_node(node, v::CircuitView) = begin
  cur = node
  while cur !== nothing
    cur === v && return true
    cur = hasfield(typeof(cur), :parent) ? getfield(cur, :parent) : nothing
  end
  false
end

sync_file_focus!(e, v::CircuitView) = begin
  w = window_of(e)
  w === nothing && return nothing
  popup = hasproperty(e, :popup) ? e.popup : :none
  if popup == :none
    (w.focus === e || w.focus === nothing) && focus(v)
  elseif in_circuit_node(w.focus, v)
    focus(e)
  end
  nothing
end

circuit_file_view(e, path::AbstractString) = begin
  p = String(path)
  key = (:tscircuit_file, p)
  v = get(e.nodes, key, nothing)
  if !(v isa CircuitView)
    v = CircuitView(path=p, block_mode=false)
    v.on_jump_line = line -> jump_to_file_line!(e, v, line)
    e.nodes[key] = v
    register_file_view!(e, v)
    if isfile(p)
      set_source!(v, read(p, String); immediate=true, from_disk=true)
    end
  else
    v.path = p
    v.block_mode = false
    v.on_jump_line === nothing && (v.on_jump_line = line -> jump_to_file_line!(e, v, line))
    register_file_view!(e, v)
  end
  L = ladder()
  L.own!(L.node!(L.Document, e, :document), v)
  e.buf.view == :file && sync_file_focus!(e, v)
  v
end

circuit_file_edited(e, path::AbstractString) = begin
  v = get(e.nodes, (:tscircuit_file, String(path)), nothing)
  v isa CircuitView && edited(v)
end

circuit_leave_file!(e, path::AbstractString) = begin
  v = get(e.nodes, (:tscircuit_file, String(path)), nothing)
  if v isa CircuitView && edited(v)
    try
      save_file!(v)
    catch err
      notify_toast!(:tscircuit_save, "Couldn't save circuit", sprint(showerror, err); kind=:error, in_window=e)
    end
  end
  nothing
end

circuit_reload_file!(e, path::AbstractString) = begin
  p = String(path)
  v = get(e.nodes, (:tscircuit_file, p), nothing)
  if v isa CircuitView && isfile(p)
    reread_file!(v)
  end
  nothing
end

"The steps that Undo takes in the board of the file at `path`, for the file's text: see Ladder's `file_view_history`"
circuit_file_history(e, path::AbstractString) = history(circuit_file_view(e, path))

"Take the steps that ⌘Z takes in the text of the file at `path`: see Ladder's `file_view_history!`"
circuit_file_history!(e, path::AbstractString, text, undo, redo) = (history!(circuit_file_view(e, path), text, undo, redo); nothing)

preview_queue() = begin
  q = PREVIEW_QUEUE_REF[]
  q === nothing || return q
  q = ladder().PreviewQueue(max_jobs=64)
  PREVIEW_QUEUE_REF[] = q
  q
end

preview_svg_key(res::CircuitResult) = begin
  isempty(res.pcb_svg) && return nothing
  dir = svg_cache_dir()
  mkpath(dir)
  tag = first(isempty(res.source_hash) ? bytes2hex(sha256(res.pcb_svg)) : res.source_hash, 16)
  path = joinpath(dir, "preview_$(tag).svg")
  if !isfile(path)
    tmp = path * ".tmp.$(getpid())"
    write(tmp, res.pcb_svg)
    mv(tmp, path; force=true)
  end
  touch_lru!(PREVIEW_SVG_FILES, path, MAX_PREVIEW_CACHE, old -> rm(old; force=true))
  key = rasterize_svg(path, 800)
  key === nothing && return nothing
  touch_lru!(PREVIEW_SVG_KEYS, String(key), MAX_PREVIEW_CACHE, forget_svg!)
  key
end

circuit_file_preview(l, o, note) = begin
  is_circuit_file(o) || return nothing
  path = string(o.path)
  isfile(path) || return nothing
  src = try read(path, String) catch; return nothing end
  isempty(strip(src)) && return nothing
  h = Engine.source_hash(src)
  res = Engine.cached_compile(h)
  if res === nothing
    if Engine.deps_installed() && Engine.find_js_runtime() !== nothing
      job_key = (path, h)
      L = ladder()
      st = L.preview_request!(preview_queue(), job_key, () -> Engine.compile_sync(src); on_ready=(_, _) -> begin
        wake = isdefined(L, :STARTUP_WAKE) ? L.STARTUP_WAKE[] : C_NULL
        wake != C_NULL && ccall(wake, Cvoid, ())
      end)
      if st[1] === :ready && st[2] isa CircuitResult
        res = st[2]
      else
        note(st[1] === :error ? "Circuit preview unavailable" : "Compiling circuit preview…")
        return Box(padding(12px), radius(6px), background(surface_back()),
                   ui_label(st[1] === :error ? "Circuit preview unavailable" : "Circuit preview loading…", 12px; color=palette().dim))
      end
    else
      note("TSCircuit board")
      return Box(padding(12px), radius(6px), background(surface_back()),
                 ui_label("Circuit preview loading…", 12px; color=palette().dim))
    end
  end

  if res.ok && res.board !== nothing
    b = res.board
    note("$(format_num(b.width))×$(format_num(b.height)) mm · $(length(res.components)) parts")
  else
    note("Circuit has compile errors")
  end
  key = preview_svg_key(res)
  L = ladder()
  if key !== nothing && isdefined(L, :framed)
    return L.framed(key)
  end
  Box(padding(12px), radius(6px), background(surface_back()),
      ui_label(res.ok ? "$(length(res.components)) parts" : "Compile error", 12px; color=palette().dim))
end

# --- Frame tick & Palette commands -------------------------------------------------------

tscircuit_tick!(e) = begin
  pending_deps = lock(CMD_DEPS_LOCK) do
    x = CMD_DEPS_PENDING[]
    CMD_DEPS_PENDING[] = nothing
    x
  end
  if pending_deps !== nothing
    CMD_DEPS_ACTIVE[] = false
    ok, msg = pending_deps
    if ok
      notify_news!(:tscircuit_deps, "TSCircuit compiler installed", "Ready to compile circuit boards."; in_window=e)
    else
      notify_toast!(:tscircuit_deps, "Couldn't install TSCircuit compiler",
                    first(isempty(strip(msg)) ? "Install failed" : strip(msg), 200); kind=:error, in_window=e)
    end
  end

  views = get(e.nodes, :tscircuit_file_views, nothing)
  if views !== nothing
    for v in views
      v isa CircuitView && tick!(v, e)
    end
  end
  nothing
end

active_circuit_view(e) = begin
  b = e.buf
  if !isempty(b.path)
    v = get(e.nodes, (:tscircuit_file, b.path), nothing)
    v isa CircuitView && b.view == :file && return v
  end
  reg = get(e.nodes, :block_registry, nothing)
  if reg !== nothing
    line = b.caret[1]
    fallback = nothing
    for (lang, bpath, node) in reg
      if bpath == b.path && (lang == "tscircuit" || lang == "circuit") && node isa CircuitView
        node.full && return node
        node.first <= line <= node.last && return node
        fallback === nothing && (fallback = node)
      end
    end
    fallback !== nothing && return fallback
  end
  nothing
end

has_active_circuit(e) = active_circuit_view(e) !== nothing

export_circuit_cmd!(e, fmt::CircuitExportFormat) = begin
  v = active_circuit_view(e)
  v === nothing && (notify_toast!(:tscircuit_export, "No active circuit", "Open a .circuit.tsx file or tscircuit block first."; in_window=e); return nothing)
  w = window_of(e)
  dir = isempty(v.path) ? "" : dirname(v.path)
  stem = isempty(v.path) ? "board" : replace(basename(v.path), r"\.(circuit\.tsx|tscircuit|circuit)$"i => "")
  dest = choose_save_path(w, stem * fmt.ext; dir=dir)
  dest === nothing && return nothing
  export_circuit!(v, fmt.format, dest; in_window=e)
  dest
end

check_circuit_cmd!(e) = begin
  v = active_circuit_view(e)
  v === nothing && return nothing
  show_checks!(v)
  window_of(e) !== nothing && redraw_in!(e, 0)
  v
end

new_circuit_board!(e, name::String) = begin
  L = ladder()
  raw = strip(name)
  isempty(raw) && (raw = "Blinky")
  stem = replace(raw, r"\.(circuit\.tsx|tscircuit|circuit)$"i => "")
  isempty(strip(stem)) && (stem = "Blinky")
  dir = if !isempty(e.buf.path) && isdir(dirname(e.buf.path))
    dirname(e.buf.path)
  elseif !isempty(e.folder) && isdir(e.folder)
    e.folder
  else
    pwd()
  end
  path = if isdefined(L, :free_path)
    L.free_path(e, dir, stem, ".circuit.tsx")
  else
    cand = joinpath(dir, stem * ".circuit.tsx")
    k = 2
    while ispath(cand)
      cand = joinpath(dir, "$(stem) $(k).circuit.tsx")
      k += 1
    end
    cand
  end
  write(path, starter_circuit(stem))
  L.open!(e, path)
  isdefined(L, :list_files!) && L.list_files!(e)
  path
end

install_tscircuit_compiler!(e) = begin
  if CMD_DEPS_ACTIVE[] || Engine.INSTALLING_DEPS[]
    notify_news!(:tscircuit_deps, "Installing TSCircuit compiler…", "Installation is already in progress."; in_window=e)
    return false
  end
  if Engine.find_js_runtime() === nothing
    notify_toast!(:tscircuit_deps, "Node.js or Bun required",
                  "Install Node.js or Bun to compile TSCircuit boards."; kind=:error, in_window=e)
    return false
  end
  CMD_DEPS_ACTIVE[] = true
  notify_news!(:tscircuit_deps, "Installing TSCircuit compiler…", "Running npm install in background."; in_window=e)
  Engine.install_deps_async!() do ok, msg
    lock(CMD_DEPS_LOCK) do
      CMD_DEPS_PENDING[] = (ok, msg)
    end
    L = LADDER[]
    wake = (L !== nothing && isdefined(L, :STARTUP_WAKE)) ? L.STARTUP_WAKE[] : C_NULL
    wake != C_NULL && ccall(wake, Cvoid, ())
  end
  window_of(e) !== nothing && redraw_in!(e, 0.1)
  true
end

# --- Registration & precompile-safe initialization ---------------------------------------

install_methods!(L::Module) = begin
  METHODS_LADDER[] === L && return nothing
  Core.eval(@__MODULE__, quote
    $L.entry_icon(o::CircuitExtFile) = "cpu"
    $L.entry_icon(o::TsxFile) = is_circuit_file(o) ? "cpu" : "file-earmark-code"
    $L.page_view(e, o::CircuitExtFile) = circuit_file_view(e, string(o.path))
    $L.page_view(e, o::TsxFile) = is_circuit_file(o) ? circuit_file_view(e, string(o.path)) : nothing
    $L.page_covers(e, o::CircuitFile) = is_circuit_file(o)
    $L.page_edited(e, o::CircuitFile) = is_circuit_file(o) && circuit_file_edited(e, string(o.path))

    $L.block_name(::Type{CircuitView}) = "Circuit Board"
    $L.block_icon(::Type{CircuitView}) = "cpu"
    $L.block_make(::Type{CircuitView}, n::Int) = CircuitView(n=n, block_mode=true)
    $L.block_insert(::Type{CircuitView}) = ("Circuit Board", starter_block_lines(), starter_block_caret())
    $L.block_outline(::Type{CircuitView}, lines::Vector{String}, i::Int, close::Int) = circuit_block_outline(lines, i, close)
    $L.block_table_kind(::Type{CircuitView}) = "bill of materials"
    $L.block_tables!(::Type{CircuitView}, e, i::Int, t::Int, under::AbstractString, out) = circuit_block_tables!(e, i, t, under, out)
    $L.block_names(::Type{CircuitView}, lines) = circuit_block_names_lines(lines)
    $L.block_names(::Type{CircuitView}, e, lines, n::Int) = circuit_block_names(e, lines, n)
    $L.block_names_version(::Type{CircuitView}, e, n::Int) = circuit_block_names_version(e, n)
    $L.block_names_whole(::Type{CircuitView}) = true
    $L.block_html(e, v::CircuitView) = circuit_block_html(e, v)
    $L.reread!(v::CircuitView, lines) = circuit_reread!(v, lines)
    $L.block_tick!(v::CircuitView) = circuit_block_tick!(v)
    $L.before_save!(v::CircuitView) = circuit_before_save!(v)
    $L.keyboard_part(v::CircuitView) = circuit_keyboard_part(v)
    $L.before_fill!(v::CircuitView, on::Bool) = (v.canvas.full = on; v)

    $L.choices_for(::Type{CircuitExportFormat}, e) = collect(CIRCUIT_EXPORT_FORMATS)
    $L.typed_as(::Type{CircuitExportFormat}, text) = parse_export_format(text)
    $L.worded(f::CircuitExportFormat) = f.label
    $L.sidenote(f::CircuitExportFormat) = f.about
    $L.works_here(e, ::Val{:export_circuit}) = has_active_circuit(e)
    $L.works_here(e, ::Val{:check_circuit}) = has_active_circuit(e)
  end)
  isdefined(L, :crumb_in_page) && Core.eval(@__MODULE__, :($L.crumb_in_page(e, o::CircuitFile) = is_circuit_file(o)))
  isdefined(L, :has_file_view) && Core.eval(@__MODULE__, :($L.has_file_view(o::CircuitFile) = is_circuit_file(o)))
  isdefined(L, :file_view_label) && Core.eval(@__MODULE__, :($L.file_view_label(o::CircuitFile) = is_circuit_file(o) ? "the circuit board for the file" : ""))
  isdefined(L, :leave_file_view!) && Core.eval(@__MODULE__, :($L.leave_file_view!(e, o::CircuitFile) = is_circuit_file(o) ? circuit_leave_file!(e, string(o.path)) : nothing))
  isdefined(L, :reload_file_view!) && Core.eval(@__MODULE__, :($L.reload_file_view!(e, o::CircuitFile) = is_circuit_file(o) ? circuit_reload_file!(e, string(o.path)) : nothing))
  # One list of the steps that ⌘Z takes goes between the file's text and its view
  isdefined(L, :file_view_history) && Core.eval(@__MODULE__, :($L.file_view_history(e, o::CircuitFile) = is_circuit_file(o) ? circuit_file_history(e, string(o.path)) : nothing))
  isdefined(L, :file_view_history!) && Core.eval(@__MODULE__, :($L.file_view_history!(e, o::CircuitFile, text, undo, redo) = is_circuit_file(o) ? circuit_file_history!(e, string(o.path), text, undo, redo) : nothing))
  isdefined(L, :file_preview) && Core.eval(@__MODULE__, :($L.file_preview(l, o::CircuitFile, note) = circuit_file_preview(l, o, note)))
  # What a board says to the agent beside it, and the functions that it gives the agent's code: see agent.jl
  isdefined(L, :Offer) && Core.eval(@__MODULE__, quote
    $L.Offer.about(v::CircuitView) = Agent.about(v)
    $L.Offer.status(v::CircuitView) = Agent.status(v)
    $L.Offer.tools(v::CircuitView) = $L.Offer.Tool[$L.Offer.Tool(f, use, does) for (f, use, does) in Agent.TOOLS]
  end)
  METHODS_LADDER[] = L
  nothing
end

register_runtime!(L::Module) = begin
  isdefined(L, :register_language!) && isdefined(L, :Language) &&
    L.register_language!(("circuit", "tscircuit"), tscircuit_language(L))
  L.BLOCKS["tscircuit"] = CircuitView
  L.BLOCKS["circuit"] = CircuitView
  isdefined(L, :add_insert!) && L.add_insert!("Circuit Board", starter_block_lines(), starter_block_caret())
  L.EACH_FRAME[:tscircuit] = tscircuit_tick!
  L.AT_QUIT[:tscircuit] = () -> Engine.stop_worker!()

  group = "TSCircuit"
  L.add_command!(export_circuit_cmd!; name=:export_circuit, group=group,
                 title="Export the active circuit board (SVG, GLB, Gerbers, KiCad, BOM, JSON, or PNG)")
  L.add_command!(check_circuit_cmd!; name=:check_circuit, group=group,
                 title="Show DRC and ERC checks for the active circuit board")
  L.add_command!(new_circuit_board!; name=:new_circuit_board, group=group,
                 title="Create a new .circuit.tsx board in the current folder")
  L.add_command!(install_tscircuit_compiler!; name=:install_tscircuit_compiler, group=group,
                 title="Install or update the TSCircuit Node.js compiler dependencies")
  nothing
end

register!(L::Module) = begin
  set_ladder!(L)
  install_methods!(L)
  register_runtime!(L)
  nothing
end

function __init__()
  has_ladder() && register!(ladder())
  nothing
end

if has_ladder()
  if Base.generating_output()
    install_methods!(ladder())
  else
    register!(ladder())
  end
end

export CircuitExtFile, TsxFile, CircuitFile, is_circuit_file,
       CircuitExportFormat, CIRCUIT_EXPORT_FORMATS,
       declared_param_names, collect_page_props, circuit_block_names, bom_table_rows, part_names, part_kind,
       active_circuit_view, has_active_circuit,
       export_circuit_cmd!, check_circuit_cmd!, new_circuit_board!, install_tscircuit_compiler!,
       tscircuit_tick!, register!
