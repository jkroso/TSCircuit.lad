# Right-hand Properties panel matching ArchLang.lad & SolidCraft's forms,
# using Ladder's own `code_field` (`code_input`) for editable fields wherever possible.

@use "github.com/jkroso/Prospects.jl" @def
@use "github.com/jkroso/MiniFB.jl" KeyPress KeyRelease MouseMove Keys onkey onmouse
@use "github.com/jkroso/MiniFB.jl/skia" measure_text
@use "github.com/jkroso/UI.jl" Box Column Row Scroll Text TextInput Icon SemanticUI GrowType Alignment WrapMode width height padding background border radius px describe handled focus onblur window_of ishovered cursor click_starts! click_ends! skia_font
@use Colors: @colorant_str, RGBA
@use "./model" ParamSpec BoardInfo ComponentInfo CircuitResult
@use "./source_edit" format_num can_move_component rewrite_component_pcb_pos rewrite_component_sch_pos rewrite_component_rotation rewrite_component_value rewrite_component_layer delete_component rewrite_board_size rewrite_param_default
@use "./host" palette dark_theme sans_font mono_font ui_label code_input input_code set_input_code!
@use "./panels" faded mixed panel_colour panel_look word_look menu! menu_width show_tip!

const GROW = GrowType.Grow
const CLEAR = RGBA(0.0, 0.0, 0.0, 0.0)
const INSPECTOR_W = 268px
const INSPECTOR_MAX_W = 460px
const LABEL_W = 70px
const FIELD_H = 28px

const ROTATE_OPTIONS = ((0, "0°"), (90, "90°"), (180, "180°"), (270, "270°"))
const LAYER_OPTIONS = (("top", "Top"), ("bottom", "Bottom"))

humanize_type(ftype::AbstractString) = begin
  s = replace(String(ftype), "simple_" => "")
  s = strip(replace(s, '_' => ' ', '-' => ' '))
  isempty(s) ? "Component" : uppercasefirst(s)
end

parse_number_or_eval(raw::AbstractString) = begin
  s = strip(String(raw))
  isempty(s) && return nothing
  # Strip optional trailing mm unit
  cleaned = endswith(lowercase(s), "mm") ? strip(s[1:end-2]) : s
  v = tryparse(Float64, cleaned)
  v !== nothing && isfinite(v) && return v
  # Allow simple arithmetic like `36 + 4` or `50 / 2` in Ladder's code field
  try
    ex = Meta.parse(cleaned)
    val = eval_simple_arith(ex)
    val !== nothing && isfinite(val) && return Float64(val)
  catch end
  nothing
end

eval_simple_arith(x::Real) = Float64(x)
eval_simple_arith(ex::Expr) = begin
  ex.head === :call || return nothing
  op = ex.args[1]
  args = [eval_simple_arith(a) for a in ex.args[2:end]]
  any(isnothing, args) && return nothing
  if op === :+ && length(args) >= 1
    return length(args) == 1 ? args[1] : sum(args)
  elseif op === :- && length(args) == 1
    return -args[1]
  elseif op === :- && length(args) == 2
    return args[1] - args[2]
  elseif op === :* && length(args) >= 2
    return prod(args)
  elseif op === :/ && length(args) == 2 && args[2] != 0.0
    return args[1] / args[2]
  end
  nothing
end
eval_simple_arith(::Any) = nothing

# --- Pure selection lookup & property edits ----------------------------------------------

find_selected_object(res::Union{Nothing,CircuitResult}, kind::Union{Nothing,Symbol}, id::AbstractString) = begin
  (res === nothing || kind === nothing || kind === :none) && return nothing
  if kind === :board
    return res.board
  elseif kind === :component
    for c in res.components
      c.name == id && return c
    end
  elseif kind === :param
    for p in res.params
      p.name == id && return p
    end
  end
  nothing
end

apply_property_edit(source::AbstractString, res::Union{Nothing,CircuitResult},
                    kind::Symbol, id::AbstractString, prop::Symbol, value) = begin
  obj = find_selected_object(res, kind, id)
  obj === nothing && return nothing
  if kind === :component && obj isa ComponentInfo
    if prop === :delete
      return delete_component(source, obj)
    elseif prop === :pcb_x
      v = parse_number_or_eval(string(value))
      v === nothing && return nothing
      return rewrite_component_pcb_pos(source, obj, v, obj.pcb_y; fine=true)
    elseif prop === :pcb_y
      v = parse_number_or_eval(string(value))
      v === nothing && return nothing
      return rewrite_component_pcb_pos(source, obj, obj.pcb_x, v; fine=true)
    elseif prop === :sch_x
      v = parse_number_or_eval(string(value))
      v === nothing && return nothing
      return rewrite_component_sch_pos(source, obj, v, obj.sch_y; fine=true)
    elseif prop === :sch_y
      v = parse_number_or_eval(string(value))
      v === nothing && return nothing
      return rewrite_component_sch_pos(source, obj, obj.sch_x, v; fine=true)
    elseif prop === :rotation
      deg = value isa Real && !(value isa Bool) ? round(Int, Float64(value)) : tryparse(Int, strip(string(value)))
      deg === nothing && return nothing
      return rewrite_component_rotation(source, obj, deg)
    elseif prop === :layer
      return rewrite_component_layer(source, obj, string(value))
    elseif prop === :value
      return rewrite_component_value(source, obj, string(value))
    end
  elseif kind === :board && obj isa BoardInfo
    if prop === :width
      v = parse_number_or_eval(string(value))
      v === nothing && return nothing
      return rewrite_board_size(source, obj, clamp(v, 5.0, 500.0), obj.height)
    elseif prop === :height
      v = parse_number_or_eval(string(value))
      v === nothing && return nothing
      return rewrite_board_size(source, obj, obj.width, clamp(v, 5.0, 500.0))
    end
  elseif kind === :param && obj isa ParamSpec
    if prop === :default_value
      if obj.kind === :boolean
        return rewrite_param_default(source, obj.name, Bool(value); kind=:boolean)
      elseif obj.kind === :number
        v = parse_number_or_eval(string(value))
        v === nothing && return nothing
        return rewrite_param_default(source, obj.name, v; kind=:number)
      else
        return rewrite_param_default(source, obj.name, string(value); kind=:string)
      end
    end
  end
  nothing
end

# --- Interactive inspector controls ------------------------------------------------------

field_look(on=false, hovered=false) = begin
  pal = palette()
  (height(FIELD_H), radius(5px),
   border(1px, :solid, on ? pal.accent : hovered ? mixed(pal.line, pal.ink, 0.25) : pal.line),
   background(mixed(panel_colour(pal), RGBA(0, 0, 0, 1), dark_theme() ? 0.2 : 0.03)))
end

@def mutable struct PropButton <: SemanticUI
  host::Any = nothing
  on_act::Any = nothing
  action::Any = :none
  words::String = ""
  on::Bool = false
  off::Bool = false
  danger::Bool = false
  compact::Bool = false
  icon::String = ""
  tip::String = ""
  grow_w::Bool = false
  tick::Bool = false
end

describe(b::PropButton) = begin
  pal = palette()
  hovered = ishovered(b) && !b.off
  if b.tick
    box = Box(width(15px), height(15px), radius(3.5px), Alignment.Center, justify=Alignment.Center,
              background(b.on ? pal.accent : CLEAR), border(1.5px, :solid, b.on ? pal.accent : hovered ? pal.ink : pal.dim),
      (b.on ? (Icon("check-lg", size=10px, color=pal.bg),) : ())...)
    return Row(height(24px), child_gap=7px, Alignment.Center, box,
               Box(ui_label(b.words, 12px; color=b.off ? faded(pal.dim, 0.6) : pal.ink)))
  end
  if b.compact
    icon = !isempty(b.icon) ? b.icon : b.words == "×" ? "x-lg" : ""
    ink = b.off ? faded(pal.dim, 0.5) : b.danger && hovered ? pal.removed : pal.dim
    return Box(width(24px), height(FIELD_H), radius(5px), Alignment.Center, justify=Alignment.Center,
               background(hovered ? pal.hover : CLEAR),
      isempty(icon) ? ui_label(b.words, 12px; color=ink) : Icon(icon, size=14px, color=ink))
  end
  word_look(b.words; hovered=hovered, danger=b.danger, strong=b.on, off=b.off, grow=b.grow_w)
end

cursor(b::PropButton) = b.off ? :arrow : :hand
onmouse(b::PropButton, e::MouseMove) = (show_tip!(e.window, b, b.tip); handled)
onkey(b::PropButton, ev::KeyPress{Keys.mouse_left}) = (click_starts!(b, ev); handled)
onkey(b::PropButton, ev::KeyRelease{Keys.mouse_left}) = click_ends!(b, ev) do
  (!b.off && b.on_act !== nothing) && b.on_act(b.action)
  handled
end

@def mutable struct PropChoice <: SemanticUI
  host::Any = nothing
  on_act::Any = nothing
  prop::Symbol = :none
  options::Vector{Any} = Any[]
  current::Any = nothing
end

describe(c::PropChoice) = begin
  pal = palette()
  i = findfirst(o -> o[1] == c.current, c.options)
  Row(width(grow=GROW), field_look(false, ishovered(c))..., padding(9px, 0px), child_gap=6px, Alignment.Center,
    Box(width(grow=GROW), Alignment.Start, clip_x=true, ui_label(i === nothing ? "" : c.options[i][2], 12px; color=pal.ink)),
    Icon("chevron-down", size=10px, color=pal.dim))
end

cursor(::PropChoice) = :hand
onkey(c::PropChoice, ev::KeyPress{Keys.mouse_left}) = (click_starts!(c, ev); handled)
onkey(c::PropChoice, ev::KeyRelease{Keys.mouse_left}) = click_ends!(c, ev) do
  w = ev.window
  w === nothing && return handled
  now = something(findfirst(o -> o[1] == c.current, c.options), 0)
  items = [("", String(o[2]), "", () -> (c.on_act === nothing || c.on_act((:prop, c.prop, o[1])); nothing)) for o in c.options]
  menu!(w, c, items; min_width=menu_width(c, 120px), now=now)
  handled
end

@def mutable struct PropField <: SemanticUI
  host::Any = nothing
  on_commit::Any = nothing
  prop::Symbol = :none
  value_text::String = ""
  suffix::String = ""
  placeholder::String = ""
  cancelled::Bool = false
  committed::Bool = false
  code::Bool = true
  input::TextInput = TextInput(
    placeholder = "",
    font_size = 12px,
    look = (_, txt) -> Row(width(grow=GROW), height(grow=GROW), Alignment.Center, clip=true, txt),
  )
  code_box::Any = nothing
end

entry(f::PropField) = f.code_box === nothing ? f.input : f.code_box
typed_text(f::PropField) = f.code_box === nothing ? f.input.text : input_code(f.code_box)
put_text!(f::PropField, text::AbstractString) = begin
  f.code_box === nothing || return (set_input_code!(f.code_box, text); f)
  f.input.text = String(text)
  f.input.anchor = 0
  f.input.cursor = 0
  f
end
is_entry(f::PropField, n) = n === f.input || (f.code_box !== nothing && (n === f.code_box || n === f.code_box.sub))

commit_prop_field!(f::PropField) = begin
  txt = strip(typed_text(f))
  f.committed = true
  (isempty(txt) || txt == f.value_text) && return false
  f.on_commit !== nothing && f.on_commit((:prop, f.prop, String(txt)))
  true
end

describe(f::PropField) = begin
  pal = palette()
  w = window_of(f)
  focused = w !== nothing && is_entry(f, w.focus)
  if !focused && !f.committed && typed_text(f) != f.value_text
    put_text!(f, f.value_text)
  end
  look = field_look(focused, ishovered(f))
  suffix_nodes = isempty(f.suffix) ? () : (Box(ui_label(f.suffix, 11px; color=pal.dim)),)
  if f.code_box === nothing
    return Row(width(grow=GROW), look..., padding(8px, 0px), child_gap=6px, Alignment.Center,
      Box(width(grow=GROW), height(grow=GROW), Alignment.Center, f.input),
      suffix_nodes...)
  end
  Row(width(grow=GROW), height(min=FIELD_H), look[2:end]..., padding(8px, 4px), child_gap=6px, Alignment.Center,
    f.code_box, suffix_nodes...)
end

onkey(f::PropField, ev::KeyPress{Keys.enter}) = begin
  commit_prop_field!(f)
  f.committed = true
  w = window_of(f)
  (w !== nothing && f.host !== nothing) && focus(f.host)
  f.committed = false
  f.cancelled = false
  handled
end
onkey(f::PropField, ev::KeyPress{Keys.escape}) = begin
  f.cancelled = true
  put_text!(f, f.value_text)
  w = window_of(f)
  (w !== nothing && f.host !== nothing) && focus(f.host)
  f.cancelled = false
  f.committed = false
  handled
end
onkey(f::PropField, ev::KeyPress{K}) where K = begin
  K == Keys.tab && return nothing
  (K == Keys.mouse_left || K == Keys.mouse_right || K == Keys.mouse_middle) && return nothing
  w = ev.window
  mod_held = w !== nothing && ((Keys.cmd in w.keys) || (Keys.ctrl in w.keys))
  if mod_held
    K == Keys.s && commit_prop_field!(f)
    return nothing
  end
  handled
end
onblur(f::PropField, from) = begin
  is_entry(f, from) || return nothing
  if !f.cancelled && !f.committed
    commit_prop_field!(f)
  end
  f.cancelled = false
  f.committed = false
  handled
end

prop_btn!(part_fn, host, on_act, key, action; words="", on=false, off=false, danger=false, compact=false, icon="", tip="", grow_w=false, tick=false) = begin
  b = part_fn(() -> PropButton(), (:pbtn, key))
  b.host, b.on_act, b.action, b.words = host, on_act, action, String(words)
  b.on, b.off, b.danger, b.compact, b.icon, b.tip, b.grow_w, b.tick = on, off, danger, compact, String(icon), String(tip), grow_w, tick
  b
end

prop_field!(part_fn, host, on_act, key, prop::Symbol, val_text::AbstractString; suffix="", placeholder="", code=true) = begin
  f = part_fn(() -> PropField(), (:pfield, key))
  f.input.parent === nothing && setfield!(f.input, :parent, f)
  f.host = host
  f.on_commit = on_act
  f.prop = prop
  changed = f.value_text != String(val_text)
  f.value_text = String(val_text)
  f.suffix = String(suffix)
  f.placeholder = String(placeholder)
  f.code = code
  if code && f.code_box === nothing
    f.code_box = code_input(f.value_text)
    f.code_box === nothing || setfield!(f.code_box, :parent, f)
  end
  if changed
    w = window_of(f)
    focused = w !== nothing && is_entry(f, w.focus)
    focused || put_text!(f, f.value_text)
    f.committed = false
  end
  f
end

"Measure the widest field text so the inspector stays at `INSPECTOR_W` until text actually reaches the right edge."
inspector_panel_width(fields::Vector{PropField}) = begin
  sf = skia_font(mono_font(), 12px, "")
  max_text = 0.0
  for f in fields
    txt = typed_text(f)
    isempty(txt) && continue
    w = Float64(measure_text(sf, txt)[1])
    isempty(f.suffix) || (w += Float64(measure_text(sf, f.suffix)[1]) + 8.0)
    w > max_text && (max_text = w)
  end
  # Exact chrome: 24px card padding + 70px label + 8px row gap + 16px field padding + 2px border = 120px, plus 12px caret margin
  need = px(ceil(Int, 120.0 + max_text + 12.0))
  clamp(need, INSPECTOR_W, INSPECTOR_MAX_W)
end

prop_choice!(part_fn, host, on_act, key, prop::Symbol, current, options) = begin
  c = part_fn(() -> PropChoice(), (:pchoice, key))
  c.host, c.on_act, c.prop = host, on_act, prop
  c.options = collect(Any, options)
  c.current = current
  c
end

labelled(label_text::AbstractString, thing) =
  Row(width(grow=GROW), child_gap=8px, Alignment.Center,
    Row(width(LABEL_W), justify=Alignment.Start, clip_x=true, ui_label(label_text, 12px; color=palette().ink)),
    Box(width(grow=GROW), Alignment.Start, thing))

info_box(val_text::AbstractString) =
  Box(width(grow=GROW), height(24px), clip_x=true, Alignment.Center, ui_label(val_text, 12px; color=palette().dim))

info_line(label_text::AbstractString, val_text::AbstractString) = labelled(label_text, info_box(val_text))

kind_icon(kind::Symbol) =
  kind === :board ? "aspect-ratio" : kind === :param ? "sliders" : "cpu"

"Build the right-hand Properties card for a selected component, board, or parameter."
build_properties_drawer(host, source::AbstractString, res::Union{Nothing,CircuitResult},
                        kind::Union{Nothing,Symbol}, id::AbstractString, page_props::AbstractDict,
                        on_act, part_fn; page_prop_exprs::AbstractDict=Dict{String,String}(),
                        errored::Bool=false, corners=9px, tall=nothing) = begin
  pal = palette()
  obj = find_selected_object(res, kind, id)
  line = faded(pal.line, 0.7)

  title = if obj isa ComponentInfo
    obj.name
  elseif obj isa BoardInfo
    isempty(res === nothing ? "" : res.title) ? "Board" : res.title
  elseif obj isa ParamSpec
    obj.name
  else
    "Properties"
  end

  can_edit_comp = obj isa ComponentInfo && can_move_component(source, obj)
  jump_line = obj isa ComponentInfo ? obj.line : obj isa BoardInfo ? obj.line : 0
  jump_btn = jump_line > 0 ? (prop_btn!(part_fn, host, on_act, ((kind, id), :jump), (:jump_line, jump_line);
                                        compact=true, icon="code-slash", tip="Show line $(jump_line) in TSX"),) : ()
  del_btn = can_edit_comp ? (prop_btn!(part_fn, host, on_act, ((kind, id), :delete), (:prop, :delete, nothing);
                                       compact=true, danger=true, icon="trash", tip="Delete $(obj.name)"),) : ()

  header = Row(width(grow=GROW), height(40px), padding(0px, 6px, 0px, 12px), child_gap=6px, Alignment.Center,
               border(1px, :solid, line)[:bottom],
               Icon(obj === nothing ? "sliders" : kind_icon(kind), size=16px, color=pal.ink),
               Box(width(grow=GROW), clip_x=true, Alignment.Start, ui_label(title, 13.5px; color=pal.ink, weight="Semibold")),
               jump_btn..., del_btn...,
               prop_btn!(part_fn, host, on_act, :close_props, :close_properties; words="×", compact=true, tip="Close (Esc)"))

  notice = errored ? (
    Row(width(grow=GROW), padding(12px, 7px), Alignment.Center,
        background(dark_theme() ? RGBA(0.32, 0.24, 0.08, 0.9) : colorant"rgb(254,249,231)"),
        border(1px, :solid, line)[:bottom],
        Text("Fix the circuit errors to edit parts", size=11.5px, family=sans_font(),
             color=dark_theme() ? colorant"rgb(251,191,36)" : colorant"rgb(146,64,14)",
             wrap=WrapMode.words)),
  ) : ()

  card(panel_w, body...) =
    Column(width(panel_w), panel_look(corners)..., clip=true, Alignment.Start,
      header, notice...,
      Scroll(width(grow=GROW), (tall === nothing ? () : (height(max=max(tall - 40px, 80px)),))...,
             key=:properties_rows,
        Column(width(grow=GROW), padding(12px, 10px), child_gap=7px, Alignment.Start, body...)))

  obj === nothing && return card(INSPECTOR_W, Text("Select a component, parameter, or the board to inspect its properties.",
                                                   size=12px, family=sans_font(), color=pal.dim, wrap=WrapMode.words))

  obj_key = (kind, id)
  rows = Any[]
  fields = PropField[]
  track_field(f::PropField) = (push!(fields, f); f)

  if kind === :component && obj isa ComponentInfo
    push!(rows, info_line("Type", humanize_type(obj.ftype)))
    if can_edit_comp
      push!(rows, labelled("Value", track_field(prop_field!(part_fn, host, on_act, (obj_key, :value), :value, obj.value; code=false))))
    elseif !isempty(obj.value)
      push!(rows, info_line("Value", obj.value))
    end
    isempty(obj.footprint) || push!(rows, info_line("Footprint", obj.footprint))
    if can_edit_comp
      push!(rows, labelled("Layer", prop_choice!(part_fn, host, on_act, (obj_key, :layer), :layer, lowercase(obj.layer), LAYER_OPTIONS)))
      push!(rows, labelled("PCB X", track_field(prop_field!(part_fn, host, on_act, (obj_key, :pcb_x), :pcb_x, format_num(obj.pcb_x); suffix="mm"))))
      push!(rows, labelled("PCB Y", track_field(prop_field!(part_fn, host, on_act, (obj_key, :pcb_y), :pcb_y, format_num(obj.pcb_y); suffix="mm"))))
      push!(rows, labelled("Rotate", prop_choice!(part_fn, host, on_act, (obj_key, :rotation), :rotation, mod(round(Int, obj.pcb_rotation), 360), ROTATE_OPTIONS)))
      push!(rows, labelled("Sch X", track_field(prop_field!(part_fn, host, on_act, (obj_key, :sch_x), :sch_x, format_num(obj.sch_x)))))
      push!(rows, labelled("Sch Y", track_field(prop_field!(part_fn, host, on_act, (obj_key, :sch_y), :sch_y, format_num(obj.sch_y)))))
    else
      push!(rows, info_line("Layer", uppercasefirst(obj.layer)))
      push!(rows, info_line("PCB", "$(format_num(obj.pcb_x)), $(format_num(obj.pcb_y)) mm · $(round(Int, obj.pcb_rotation))°"))
      push!(rows, info_line("Schematic", "$(format_num(obj.sch_x)), $(format_num(obj.sch_y))"))
    end

  elseif kind === :board && obj isa BoardInfo
    push!(rows, labelled("Width", track_field(prop_field!(part_fn, host, on_act, (obj_key, :width), :width, format_num(obj.width); suffix="mm"))))
    push!(rows, labelled("Height", track_field(prop_field!(part_fn, host, on_act, (obj_key, :height), :height, format_num(obj.height); suffix="mm"))))
    push!(rows, info_line("Layers", "$(obj.num_layers) · $(uppercase(obj.material)) ($(format_num(obj.thickness)) mm)"))
    if res !== nothing
      push!(rows, info_line("Stats", "$(length(res.components)) parts · $(res.trace_count) traces · $(res.pad_count) pads"))
    end

  elseif kind === :param && obj isa ParamSpec
    bound = haskey(page_props, obj.name)
    eff = bound ? page_props[obj.name] : obj.default_value
    val_str = eff isa Real && !(eff isa Bool) ? format_num(eff; digits=3) : string(eff)
    push!(rows, info_line("Type", uppercasefirst(String(obj.kind))))
    if bound
      raw_expr = String(get(page_prop_exprs, obj.name, val_str))
      push!(rows, info_line("Source", "Page sheet"))
      if obj.kind === :boolean
        push!(rows, labelled("Value", prop_btn!(part_fn, host, on_act, (obj_key, :bool), (:prop, :default_value, !(eff == true));
                                                words=(eff == true ? "True" : "False"), on=(eff == true), tick=true)))
      else
        push!(rows, labelled("Sheet", track_field(prop_field!(part_fn, host, on_act, (obj_key, :default_value), :default_value, raw_expr;
                                                              code=(obj.kind !== :string)))))
      end
      if strip(raw_expr) != val_str
        push!(rows, info_line("Value", val_str))
      end
    elseif obj.kind === :boolean
      push!(rows, labelled("Enabled", prop_btn!(part_fn, host, on_act, (obj_key, :bool), (:prop, :default_value, !(eff == true));
                                                words=(eff == true ? "True" : "False"), on=(eff == true), tick=true)))
    elseif obj.kind === :number
      push!(rows, labelled("Default", track_field(prop_field!(part_fn, host, on_act, (obj_key, :default_value), :default_value, val_str; code=true))))
    else
      push!(rows, labelled("Default", track_field(prop_field!(part_fn, host, on_act, (obj_key, :default_value), :default_value, val_str; code=false))))
    end
  end

  panel_w = inspector_panel_width(fields)
  field_room = max(panel_w - LABEL_W - 50px, 120px)
  for f in fields
    f.code_box === nothing || (f.code_box.wide = field_room)
  end

  card(panel_w, rows...)
end

export INSPECTOR_W, PropButton, PropField, PropChoice, commit_prop_field!,
       find_selected_object, apply_property_edit, build_properties_drawer
