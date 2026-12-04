# What a TSCircuit board says to the agent beside it in Ladder, and the
# functions that it gives the agent's code: see Ladder's agent/for_agents.jl.
#
# A board is TSX code, which tscircuit compiles. The window holds the code,
# with the user's changes that aren't saved, so the agent changes the board
# through these functions, which change the code in the window as the
# Properties panel does. The user sees each change at once, and ⌘Z takes it
# back. In the agent's code `shown` is the board's view:
#
#     parts(shown)                     # each part: its name, kind, value, place and turn
#     move!(shown, "R1", 10, -4)       # put R1 at x = 10 mm, y = -4 mm on the PCB
#     set!(shown, "leds", 6)           # give the parameter `leds` another value
#     checks(shown)                    # what tscircuit says is wrong
#     reference(shown, "trace")        # tscircuit's own skill: here, how a <trace /> is written
#
# The functions run outside Ladder's sandbox, and tscircuit runs the board's
# code in Node, which can do anything. So no function puts code from the agent
# in the board: a place, a size or a turn is a number, and a value is plain
# text that can't end the quotes around it. The functions are those of
# agent_calls.jl, whose module the sandbox counts as the agent's own, so the
# agent's code can give them methods of its own. Each method and each check is
# here, in a module that the agent's code can't change. Each function does its
# work on the main thread, which owns the window, and waits on the code's
# thread for tscircuit's compiler.
#
# skill/ is tscircuit's skill for agents, github.com/tscircuit/skill at
# a1c8ef7 (24 Nov 2026), under its MIT licence, without its scripts, which
# need the tsci program. `reference` gives its parts.

@use "github.com/jkroso/UI.jl" window_of redraw_in!
@use "./model" ComponentInfo CircuitResult
@use "./host" LADDER host_editor
@use "./source_edit" format_num can_move_component rewrite_component_attrs rewrite_component_rotation rewrite_component_layer rewrite_component_value delete_component board_attr_text rewrite_board_attr rewrite_param_default
@use "./circuit_view" CircuitView active_result edited compile_key env_status apply_source_edit! save_file! save_circuit! reload_file! set_mode! step! can_undo can_redo tick!
@use "./agent_calls" => Calls

const LIMIT = 120                         # seconds that a function waits for tscircuit's compiler
const SKILL = joinpath(@__DIR__, "skill")
const VIEWS = Dict("pcb" => :pcb, "schematic" => :schematic, "assembly" => :assembly, "3d" => :view3d)
const VIEW_WORDS = Dict(:pcb => "PCB", :schematic => "schematic", :assembly => "assembly drawing", :view3d => "3D model")
const KIND_WORDS = Dict(:number => "a number", :string => "text", :boolean => "true or false", :expr => "code")
"Text that tscircuit takes as a value, like 10k, 4.7uF or red, and that can't end the quotes around it"
const PLAIN = r"^[A-Za-z0-9 .,+\-_/%#()µμΩ°]{0,64}$"

"Run `f` on Ladder's main thread, which owns the window, and give what `f` gives"
on_main(f) = (L = LADDER[]; L !== nothing && isdefined(L, :Offer) ? L.Offer.on_main(f) : f())

"How many of something, in words: 1 part, 3 parts"
count_words(n, one, many) = "$n $(n == 1 ? one : many)"

r3(x) = round(x; digits=3)

"`x` as a finite number, or an error that names `what`"
finite(x::Real, what) = x isa Bool || !isfinite(x) ? error("The $what must be a finite number.") : Float64(x)
finite(x, what) = error("The $what must be a number, like 12.5, and not $(repr(x)).")

"`x` as the code has it: 12.5, not 12.500"
written(x::Float64) = format_num(x; digits=4)

"`s` as a value that tscircuit takes, or an error that says what a value is"
plain(s::AbstractString) = occursin(PLAIN, strip(s)) ? String(strip(s)) :
  error("A value is plain text, like 10k, 4.7uF or red: letters, numbers, spaces and . , + - _ / % # ( ) µ Ω °, at most 64 of them.")
plain(x) = error("A value is text, like \"10k\", and not $(repr(x)).")

"""
Wait, on the code's thread, until tscircuit has compiled the board's code.
With `model`, wait for the 3D model too. The main thread takes the answers
meanwhile, and draws.
"""
settle(v::CircuitView; model::Bool=false) = begin
  here = Threads.threadid() == 1
  from = time()
  while on_main(() -> waiting!(v, here, model))
    time() - from > LIMIT && error("tscircuit didn't finish compiling the board in $LIMIT seconds.")
    sleep(0.03)
  end
  nothing
end

"""
Take the answers that have come for `v`, or ask the window to draw a frame,
which takes them, and say whether more are still to come. Code on the main
thread, or a board that no window shows, takes them itself.
"""
waiting!(v::CircuitView, here::Bool, model::Bool) = begin
  e = host_editor(v)
  L = LADDER[]
  if here || window_of(something(e, v)) === nothing
    v.block_mode && L !== nothing ? L.block_tick!(v) : tick!(v, e)
  else
    redraw_in!(something(e, v), 0.001)
  end
  v.compiling || v.pending_compile_at > 0.0 ||
    model && v.result !== nothing && v.result.ok && v.glb_hash != compile_key(v) && isempty(v.glb_error)
end

"Why Ladder can't compile the board, in words, or nothing when it can"
cant_compile(v::CircuitView) = begin
  runtime, compiler = env_status(v)
  runtime || return "Ladder can't find Node.js or Bun, which compile the board."
  compiler || return "TSCircuit's compiler isn't installed. The user installs it with the command Install TSCircuit Compiler."
  nothing
end

"The last board that tscircuit compiled from the code of `v`, or an error that says why there's none"
compiled(v::CircuitView) = begin
  r = active_result(v)
  r !== nothing && r.ok && return r
  why = cant_compile(v)
  why === nothing || error(why)
  error("tscircuit hasn't compiled the board yet" * (isempty(v.error_msg) ? "." : ": $(v.error_msg)") * " checks(shown) says more.")
end

"The part called `name` on the board that `v` shows, or an error that says why there's none"
part_of(v::CircuitView, r::CircuitResult, name::AbstractString) = begin
  i = findfirst(c -> c.name == name, r.components)
  i === nothing && error("The board has no part called $name. Its parts are $(join((c.name for c in r.components), ", ")).")
  c = r.components[i]
  can_move_component(v.source, c) ||
    error("$name has no tag of its own in the code, as when code makes it in a loop. Change the code that makes it.")
  c
end

"What tscircuit says of the board after a change: whether it compiled, and how many errors and warnings it has"
outcome(v::CircuitView, did::AbstractString) = on_main() do
  why = cant_compile(v)
  why === nothing || return "$did But the board didn't compile: $why"
  r = v.result
  if r === nothing || !r.ok
    return "$did But tscircuit couldn't compile the board" * (isempty(v.error_msg) ? "" : ": $(v.error_msg)") *
           ". The window shows the last board that compiled. undo!(shown) takes the change back."
  end
  errs = count(d -> d.severity === :error, r.diagnostics)
  warns = count(d -> d.severity === :warning, r.diagnostics)
  "$did The board compiled with $(count_words(errs, "error", "errors")) and $(count_words(warns, "warning", "warnings"))." *
    (errs + warns > 0 ? " checks(shown) lists them." : "")
end

"Put `new`, the board's code with a change, in the window as one change that ⌘Z takes back. Call it on the main thread."
edit!(v::CircuitView, new) = begin
  new === nothing && error("Ladder couldn't find the place to change in the board's code.")
  new == v.source || apply_source_edit!(v, new; commit=true)
  v
end

"""
Change the code of `v` with `make`, which is given the code and the last board
that compiled and gives the new code. Then wait for tscircuit to compile it,
and give what it says.
"""
change!(make, v::CircuitView, did::AbstractString) = begin
  on_main(() -> edit!(v, make(v.source, compiled(v))))
  settle(v)
  outcome(v, did)
end

"The line of `c` in `parts`"
part_line(source::AbstractString, c::ComponentInfo) = (
  name = c.name, kind = replace(c.ftype, r"^simple_" => ""), value = c.value, footprint = c.footprint,
  layer = c.layer, x = r3(c.pcb_x), y = r3(c.pcb_y), rotation = r3(c.pcb_rotation),
  width = r3(c.pcb_w), height = r3(c.pcb_h), sch_x = r3(c.sch_x), sch_y = r3(c.sch_y),
  line = c.line, editable = can_move_component(source, c))

"""
Give the parameter `name` the value `value`. A parameter that a sum in the
page gives changes in the page, and the rest change in the code.
"""
set_param!(v::CircuitView, name::AbstractString, value) = begin
  in_page = on_main() do
    r = compiled(v)
    i = findfirst(p -> p.name == name, r.params)
    i === nothing && error("The board has no parameter called $name." *
                           (isempty(r.params) ? "" : " Its parameters are $(join((p.name for p in r.params), ", ")).") *
                           " A parameter is a name in the braces of `export default ({ … }) =>`.")
    p = r.params[i]
    if haskey(v.page_props, name) && v.on_set_param !== nothing
      value isa Real || error("A sum in the page gives $name, so its value is a number, true or false.")
      v.on_set_param(name, value isa Bool ? string(value) : written(finite(value, "value"))) ||
        error("Ladder couldn't change $name in the page.")
      return true
    end
    wants = KIND_WORDS[p.kind]
    new = if value isa Bool
      p.kind in (:boolean, :expr) || error("$name takes $wants, not true or false.")
      rewrite_param_default(v.source, name, value; kind=:boolean)
    elseif value isa Real
      p.kind in (:number, :expr) || error("$name takes $wants, not a number.")
      rewrite_param_default(v.source, name, finite(value, "value"); kind=:number)
    else
      p.kind === :string || error("$name takes $wants, not text.")
      rewrite_param_default(v.source, name, plain(value); kind=:string)
    end
    edit!(v, new)
    false
  end
  settle(v)
  outcome(v, "Set $name to $(repr(value))$(in_page ? " in the page" : "").")
end

# --- what an agent calls ---

Calls.board(v::CircuitView) = on_main() do
  r = compiled(v)
  b = r.board
  (title = r.title, width = b === nothing ? 0.0 : r3(b.width), height = b === nothing ? 0.0 : r3(b.height),
   thickness = b === nothing ? 0.0 : b.thickness, layers = b === nothing ? 0 : b.num_layers,
   parts = length(r.components), nets = length(r.nets), traces = r.trace_count, vias = r.via_count, pads = r.pad_count,
   errors = count(d -> d.severity === :error, r.diagnostics), warnings = count(d -> d.severity === :warning, r.diagnostics),
   saved = !edited(v), view = VIEW_WORDS[v.mode])
end

Calls.parts(v::CircuitView) = on_main(() -> [part_line(v.source, c) for c in compiled(v).components])

Calls.nets(v::CircuitView) = on_main(() -> [(name = n.name, connections = n.connections) for n in compiled(v).nets])

Calls.checks(v::CircuitView) = on_main() do
  why = cant_compile(v)
  why === nothing || return [(severity = :error, message = why, line = 0, hint = "")]
  r = v.result
  r === nothing && return NamedTuple[]
  out = NamedTuple[(severity = d.severity, message = d.message, line = d.line, hint = d.hint) for d in r.diagnostics]
  if !r.ok && !isempty(v.error_msg) && !any(d -> d.message == v.error_msg, r.diagnostics)
    push!(out, (severity = :error, message = v.error_msg, line = 0, hint = ""))
  end
  out
end

Calls.parameters(v::CircuitView) = on_main() do
  [(name = p.name, kind = p.kind, value = get(v.page_props, p.name, p.default_value),
    from_page = get(v.page_prop_exprs, p.name, haskey(v.page_props, p.name) ? "" : nothing)) for p in compiled(v).params]
end

Calls.selected(v::CircuitView) = on_main() do
  k = v.selected_kind
  k === nothing || k === :none ? nothing :
    (kind = k === :component ? :part : k === :param ? :parameter : k, name = v.selected_id)
end

Calls.source(v::CircuitView) = on_main(() -> v.source)

Calls.move!(v::CircuitView, name::AbstractString, x, y; schematic::Bool=false) = begin
  sx, sy = written(finite(x, "x")), written(finite(y, "y"))
  ax, ay = schematic ? ("schX", "schY") : ("pcbX", "pcbY")
  change!(v, "Put $name at ($sx, $sy)$(schematic ? " on the schematic" : " mm").") do src, r
    rewrite_component_attrs(src, part_of(v, r, name), [(ax, sx, false), (ay, sy, false)])
  end
end

Calls.rotate!(v::CircuitView, name::AbstractString, degrees) = begin
  d = finite(degrees, "turn")
  change!(v, "Turned $name to $(written(mod(d, 360)))°.") do src, r
    rewrite_component_rotation(src, part_of(v, r, name), d)
  end
end

Calls.layer!(v::CircuitView, name::AbstractString, layer::AbstractString) = begin
  side = lowercase(strip(layer))
  side in ("top", "bottom") || error("A layer is \"top\" or \"bottom\".")
  change!(v, "Put $name on the $side.") do src, r
    rewrite_component_layer(src, part_of(v, r, name), side)
  end
end

Calls.value!(v::CircuitView, name::AbstractString, value) = begin
  text = plain(value)
  change!(v, "Gave $name the value $text.") do src, r
    rewrite_component_value(src, part_of(v, r, name), text)
  end
end

Calls.remove!(v::CircuitView, name::AbstractString) =
  change!(v, "Took $name out of the code.") do src, r
    delete_component(src, part_of(v, r, name))
  end

Calls.set!(v::CircuitView, name::AbstractString, value) = set_param!(v, name, value)

Calls.size!(v::CircuitView, width, height) = begin
  sizes = Dict(:width => finite(width, "width"), :height => finite(height, "height"))
  all(>(0), values(sizes)) || error("A board's width and height are more than 0 mm.")
  did = "Made the board $(written(sizes[:width])) × $(written(sizes[:height])) mm."
  # A side that's a parameter, like width={width}, changes as the parameter
  named = on_main() do
    r = compiled(v)
    r.board === nothing && error("The board's code has no <board> tag.")
    out = Dict{Symbol,String}()
    for side in (:width, :height)
      m = match(r"^\{\s*([A-Za-z_$][A-Za-z0-9_$]*)\s*\}$", something(board_attr_text(v.source, r.board, String(side)), ""))
      m !== nothing && any(p -> p.name == m[1], r.params) && (out[side] = String(m[1]))
    end
    out
  end
  for (side, name) in named
    set_param!(v, name, sizes[side])
  end
  rest = [side for side in (:width, :height) if !haskey(named, side)]
  isempty(rest) && return outcome(v, did)
  change!(v, did) do src, r
    for side in rest
      src === nothing || (src = rewrite_board_attr(src, r.board, String(side), "{$(written(sizes[side]))}"))
    end
    src
  end
end

Calls.see!(v::CircuitView, view::AbstractString) = begin
  mode = get(VIEWS, lowercase(strip(view)), nothing)
  mode === nothing && error("A view is \"pcb\", \"schematic\", \"assembly\" or \"3d\".")
  on_main() do
    set_mode!(v, mode)
    e = host_editor(v)
    window_of(something(e, v)) === nothing || redraw_in!(something(e, v), 0.001)
  end
  settle(v; model=mode === :view3d)
  nothing
end

"Take back the last change, or do it again: `which` is :undo or :redo"
back!(v::CircuitView, which::Symbol, did::AbstractString) = begin
  on_main() do
    (which === :undo ? can_undo(v) : can_redo(v)) || error(which === :undo ? "There's no change to take back." : "There's no change to do again.")
    w = window_of(v)
    v.block_mode && w === nothing && error("Ladder takes back a change to a page only while a window shows the page.")
    step!(v, w, which)
  end
  settle(v)
  outcome(v, did)
end

Calls.undo!(v::CircuitView) = back!(v, :undo, "Took the last change back.")
Calls.redo!(v::CircuitView) = back!(v, :redo, "Did the change again.")

Calls.save!(v::CircuitView) = on_main() do
  v.block_mode && (save_circuit!(v); return "Saved the page.")
  save_file!(v)
  "Saved $(basename(v.path))."
end

Calls.reload!(v::CircuitView) = begin
  on_main() do
    v.block_mode && error("This board is a block in a page, and it changes when the page's file changes. There's no file of its own to read again.")
    edited(v) && error("The window has changes to the board that aren't saved, which reading the file would lose. Ask the user to save them first.")
    reload_file!(v)
  end
  settle(v)
  outcome(v, "Read $(basename(v.path)) again.")
end

"The parts of tscircuit's skill, by their paths in skill/, like SKILL.md and elements/trace.md"
topics() = sort!([relpath(joinpath(dir, f), SKILL) for (dir, _, files) in walkdir(SKILL) for f in files
                  if endswith(f, ".md") || endswith(f, ".tsx")])

"""
The path in skill/ of the part that `topic` names: a file's name, like
\"SYNTAX\", an element's, like \"trace\" or \"<trace />\", or a link of the
skill's, like \"./elements/trace.md\"
"""
topic_file(topic::AbstractString) = begin
  t = lowercase(replace(strip(topic), r"#.*$" => "", r"^\./" => "", r"^<\s*" => "", r"\s*/?>$" => "", r"\.(md|tsx)$" => ""))
  isempty(t) && (t = "skill")
  all = topics()
  stem(p) = lowercase(first(splitext(p)))
  for found in (p -> stem(p) == t, p -> stem(p) == "elements/" * replace(t, "." => ""), p -> stem(p) == "templates/" * t)
    i = findfirst(found, all)
    i === nothing || return all[i]
  end
  top = [first(splitext(p)) for p in all if !occursin('/', p)]
  error("tscircuit's skill has no part called $topic. Its parts are $(join(top, ", ")), " *
        "an element's page by its name, like \"trace\" or \"chip\", and the examples in templates/, like \"minimal-board\".")
end

const LADDER_NOTE = """
  [In Ladder: Ladder compiles the board itself, with its own copy of tscircuit, so
  this skill's `tsci` commands and project files aren't needed here. `checks(shown)`
  gives tscircuit's errors and `look()` shows the board. Change the board's code as
  `guide(shown)` says. A link in the skill, like ./SYNTAX.md or ./elements/trace.md,
  is a name that `reference(shown, name)` takes. The skill follows the newest
  tscircuit: when `checks(shown)` says that an element or a prop is unknown,
  Ladder's copy is older.]

  """

Calls.reference(v::CircuitView, topic::AbstractString="") = begin
  file = topic_file(topic)
  text = read(joinpath(SKILL, file), String)
  file == "SKILL.md" || return text
  LADDER_NOTE * replace(text, r"\A---\n.*?\n---\n"s => "")
end

# --- what the board says of itself ---

"What the board is and how an agent works with it: with `TOOLS` it's what `guide(shown)` says"
about(v::CircuitView) = """
  The window shows a TSCircuit board: an electronic circuit and its printed circuit board (PCB), written as TSX code that tscircuit compiles. \
  Ladder compiles the code itself, and the window shows the PCB, the schematic, the assembly drawing or a 3D model. \
  The window holds the code, with the user's changes that aren't saved.

  Read and change the board with the functions below, through the julia tool. \
  Each function whose name ends in ! changes the code in the window, waits for tscircuit to compile it, and says whether it compiled. \
  The user sees the change at once and takes it back with ⌘Z. \
  A place or a size is a number of millimetres, and a turn is a number of degrees. \
  A part's name is its `name` in the code, like R1. \
  A function that puts a number in the code puts it in place of what was there, even code like `{width / 2}`. \
  After a change, call `look()` and read the picture to check what the user sees.

  To add or take out parts, traces (the wires) or anything else, change the TSX code itself. `source(shown)` gives it. \
  For a board in a file of its own, change the file with your own tools, and then call `reload!(shown)`. \
  For a board in a page, change its tscircuit block in the page's file. \
  When `status(shown)` says that the board has changes that aren't saved, ask the user to save them before you change the file.

  `reference(shown)` gives tscircuit's own skill for agents: how the code is written, its elements and their props. \
  `reference(shown, "SYNTAX")` or `reference(shown, "trace")` gives one part of it. \
  Read it before you write code for the board, and don't make up props that it doesn't have."""

"What the board shows now, in words, for the agent with each message"
status(v::CircuitView) = on_main() do
  home = v.block_mode ? "a tscircuit block of the page" : "its file, $(basename(v.path))"
  r = active_result(v)
  title = r === nothing || isempty(r.title) ? "" : " \"$(r.title)\""
  lines = String["The window shows the TSCircuit board$title in $home, in its $(VIEW_WORDS[v.mode]) view."]
  why = cant_compile(v)
  if why !== nothing
    push!(lines, why)
  elseif v.compiling || v.pending_compile_at > 0.0
    push!(lines, "tscircuit is compiling it.")
  elseif v.result !== nothing && !v.result.ok
    push!(lines, "tscircuit couldn't compile its code" * (isempty(v.error_msg) ? "." : ": $(v.error_msg)") *
                 (v.last_good === nothing ? "" : " The window shows the last board that compiled."))
  end
  if r !== nothing && r.ok
    errs = count(d -> d.severity === :error, r.diagnostics)
    warns = count(d -> d.severity === :warning, r.diagnostics)
    push!(lines, "It has $(count_words(length(r.components), "part", "parts")), $(count_words(r.trace_count, "trace", "traces")), " *
                 "$(count_words(errs, "error", "errors")) and $(count_words(warns, "warning", "warnings")).")
  end
  k = v.selected_kind
  k === nothing || k === :none ||
    push!(lines, k === :board ? "The board is selected." : "The $(k === :param ? "parameter" : "part") $(v.selected_id) is selected.")
  edited(v) && push!(lines, "It has changes that aren't saved.")
  join(lines, " ")
end

"Each function that the board offers an agent, as Ladder's `Tool` takes it: the function, how it's called, and what it does"
const TOOLS = (
  (Calls.board, "board(shown)", "The board's title, size, layers and counts of parts, nets, traces, errors and warnings, and whether it's saved."),
  (Calls.parts, "parts(shown)", "Each part: name, kind, value, footprint, layer, x, y, rotation and size on the PCB, place on the schematic, line in the code, and `editable`: whether the functions below can change it."),
  (Calls.nets, "nets(shown)", "The board's nets, each with its name and how many pins it joins."),
  (Calls.checks, "checks(shown)", "What tscircuit says is wrong: each problem's severity, words, line in the code and hint."),
  (Calls.parameters, "parameters(shown)", "The board's parameters: each has its name, kind and value, and `from_page`, the sum in the page that gives it, or nothing."),
  (Calls.selected, "selected(shown)", "What the user has selected in the window: its kind and name, or nothing."),
  (Calls.source, "source(shown)", "The board's TSX code, as the window has it now."),
  (Calls.move!, "move!(shown, name, x, y; schematic=false)", "Put a part at x, y in mm on the PCB (its pcbX and pcbY), or on the schematic with schematic=true. In a <group>, x and y are from the group's place."),
  (Calls.rotate!, "rotate!(shown, name, degrees)", "Turn a part on the PCB to that many degrees."),
  (Calls.layer!, "layer!(shown, name, layer)", "Put a part on the \"top\" or \"bottom\" of the board."),
  (Calls.value!, "value!(shown, name, value)", "Give a part a value, like \"10k\", \"100nF\" or \"red\". It goes in the part's resistance, capacitance, inductance, color or value."),
  (Calls.remove!, "remove!(shown, name)", "Take a part's tag out of the code. Its traces stay, and checks(shown) then names them."),
  (Calls.set!, "set!(shown, name, value)", "Give a parameter a number, true or false, or plain text. A parameter that a sum in the page gives changes in the page."),
  (Calls.size!, "size!(shown, width, height)", "Make the board width × height mm. A side that's a parameter, like width={width}, changes as the parameter."),
  (Calls.see!, "see!(shown, view)", "Show the \"pcb\", \"schematic\", \"assembly\" or \"3d\" view, for the next look()."),
  (Calls.undo!, "undo!(shown)", "Take back the last change, as ⌘Z does. In a page, that's the page's last change."),
  (Calls.redo!, "redo!(shown)", "Do again the change that was taken back."),
  (Calls.save!, "save!(shown)", "Write the board to its file, or save its page. Only when the user asks."),
  (Calls.reload!, "reload!(shown)", "Read the board's file again, after you changed it with your own tools. It won't while the window has changes that aren't saved."),
  (Calls.reference, "reference(shown, topic=\"\")", "tscircuit's own skill for agents, or one part of it, like \"SYNTAX\", \"FOOTPRINTS\" or an element, like \"trace\". It's long, so give it a name and read parts of it."))
