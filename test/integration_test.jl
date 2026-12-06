# End-to-end integration tests for TSCircuit.lad inside Ladder.
# Run with:
#   KIP_FROZEN=1 julia -O0 --threads=2,1 --project=/Users/jake/Desktop/JuliaLang/Ladder /Users/jake/Desktop/JuliaLang/TSCircuit.lad/test/integration_test.jl

@use Test: @test, @testset
@use "github.com/jkroso/URI.jl/FS" => FS
@use "/Users/jake/Desktop/JuliaLang/Ladder/main" => K
@use "/Users/jake/Desktop/JuliaLang/Ladder/app/ext_cache" ext_cache_ready ext_graph write_ext_wrapper
@use "../main" => TSCircuit
@use "../engine" => CircuitEngine
@use "../circuit_view" set_source! set_mode! tick! act! browsing show_checks! pointed glb_component_name light_pointed! tell_checks! step!
@use "../model" CircuitResult CheckIssue
@use "../view" part_names
@use "../inspector" apply_property_edit PropField
@use "../panels" Menu MenuItem
@use "../source_edit" format_num
@use "github.com/jkroso/MiniFB.jl" Keys
@use "/Users/jake/Desktop/JuliaLang/Ladder/test/drive" drive

const TSCIRCUIT_DIR = normpath(joinpath(@__DIR__, ".."))

function wait_for(pred::Function; timeout::Real=25.0, step::Real=0.02, on_tick::Function=() -> nothing)
  deadline = time() + timeout
  while time() < deadline
    on_tick()
    pred() && return true
    sleep(step)
  end
  on_tick()
  pred()
end

try
  @testset "lazy startup & idempotent registration" begin
    TSCircuit.stop_worker!()
    @test !TSCircuit.running()

    TSCircuit.start(K)
    @test !TSCircuit.running()

    TSCircuit.start(K)
    @test !TSCircuit.running()

    @test haskey(K.BLOCKS, "tscircuit") && K.BLOCKS["tscircuit"] === TSCircuit.CircuitView
    @test haskey(K.BLOCKS, "circuit") && K.BLOCKS["circuit"] === TSCircuit.CircuitView
    @test haskey(K.EACH_FRAME, :tscircuit)
    @test haskey(K.AT_QUIT, :tscircuit)
    @test haskey(K.COMMANDS, :export_circuit)
    @test haskey(K.COMMANDS, :check_circuit)
    @test haskey(K.COMMANDS, :new_circuit_board)
    @test haskey(K.COMMANDS, :install_tscircuit_compiler)
  end

  @testset "ext_cache compatibility (precompile-safe, zero @use splats)" begin
    @test ext_cache_ready(TSCIRCUIT_DIR) == true
    g = ext_graph(TSCIRCUIT_DIR)
    @test g !== nothing
    i_host = findfirst(p -> endswith(p, "host.jl"), g.order)
    i_view = findfirst(p -> endswith(p, "view.jl"), g.order)
    i_main = findfirst(p -> endswith(p, "main.jl"), g.order)
    @test i_host !== nothing && i_view !== nothing && i_main !== nothing
    @test i_host < i_view < i_main

    wdir = mktempdir()
    try
      pkg_id = Base.PkgId(Base.UUID("22222222-3333-4444-8555-666666666666"), "LadExt_TSCircuit_test")
      src_path = write_ext_wrapper(wdir, pkg_id, g, K)
      @test isfile(src_path)
      @test isfile(joinpath(wdir, "Project.toml"))
      ast = Meta.parseall(read(src_path, String); filename=src_path)
      @test ast isa Expr
    finally
      rm(wdir; recursive=true, force=true)
    end
  end

  @testset "syntax highlighting" begin
    parts(line, lang) = [t.text => t.kind for t in K.tokens(line, lang) if !(t.kind == :plain && all(isspace, t.text))]
    toks = parts("export default () => (<board width=\"30mm\"><resistor footprint=\"0402\" /></board>) // led", "tscircuit")
    @test ("export" => :keyword) in toks
    @test ("board" => :keyword) in toks
    @test ("resistor" => :keyword) in toks
    @test ("// led" => :comment) in toks
  end

  @testset ".circuit.tsx & .tscircuit file hooks (plain .tsx untouched)" begin
    dir = mktempdir()
    try
      plain_tsx = joinpath(dir, "App.tsx")
      write(plain_tsx, "export default () => <div>Hello</div>\n")
      o_plain = FS.File(plain_tsx)
      @test !TSCircuit.is_circuit_file(o_plain)
      @test K.has_file_view(o_plain) == false
      @test K.look(plain_tsx).view != :file

      circuit_path = joinpath(dir, "blinky.circuit.tsx")
      write(circuit_path, TSCircuit.starter_circuit("Blinky"))
      o = FS.File(circuit_path)
      @test TSCircuit.is_circuit_file(o)
      @test K.has_file_view(o) == true
      @test K.file_view_label(o) == "the circuit board for the file"
      @test K.entry_icon(o) == "cpu"
      @test K.look(circuit_path).view == :file
      @test K.file_views(K.Buffer(path=circuit_path, view=:file)) == K.FILE_VIEWS

      e = K.build_editor(circuit_path)
      @test e.buf.view == :file
      doc = K.node!(K.Document, e, :document)
      @test K.levels(doc)[end] == "the circuit board for the file"
      @test K.page_covers(e, o) == true

      v = K.page_view(e, o)
      @test v isa TSCircuit.CircuitView
      @test !v.block_mode
      @test !K.page_edited(e, o)

      ok = wait_for(() -> v.result !== nothing && v.result.ok && v.result_version > 0;
                    on_tick=() -> K.EACH_FRAME[:tscircuit](e))
      @test ok
      @test v.result.board !== nothing
      @test v.result.board.width ≈ 36.0 atol=0.1
      @test length(v.result.components) == 4

      # Breadcrumb preview
      notes = String[]
      crumb = K.Breadcrumb()
      prev_node = K.peek(crumb, circuit_path, ".tsx", w -> push!(notes, w))
      @test prev_node !== nothing
      @test !isempty(notes)
      @test occursin("mm", notes[1])
      @test occursin("parts", notes[1])

      # Dirty edit -> step down :file -> :text saves edit
      edited_src = replace(v.source, "width = 36," => "width = 44,")
      set_source!(v, edited_src; immediate=false, from_disk=false)
      @test K.page_edited(e, o) == true

      K.file_level!(e, :text)
      @test e.buf.view == :text
      @test !K.page_edited(e, o)
      @test occursin("width = 44,", read(circuit_path, String))
      # The change in the board is a step that ⌘Z takes back in the text
      @test length(e.buf.undo) == 1 && any(l -> occursin("width = 36,", l), e.buf.undo[1][1])

      # Edit in :text -> step back up :text -> :file reloads & recompiles
      idx = findfirst(l -> occursin("width = 44,", l), e.buf.lines)
      @test idx !== nothing
      e.buf.lines[idx] = replace(e.buf.lines[idx], "width = 44," => "width = 48,")
      e.buf.version += 1
      prev_ver = v.result_version

      K.file_level!(e, :file)
      @test e.buf.view == :file
      reloaded = wait_for(() -> v.result_version > prev_ver && v.result !== nothing && v.result.ok;
                          on_tick=() -> K.EACH_FRAME[:tscircuit](e))
      @test reloaded
      @test v.result.board.width ≈ 48.0 atol=0.1
      # The board has the steps that the text had: Undo takes back the changes, and Redo makes them again
      @test length(v.undo) == 1 && occursin("width = 36,", v.undo[1]) && occursin("width = 48,", v.kept) && !K.page_edited(e, o)
      step!(v, nothing, :undo)
      @test occursin("width = 36,", v.source) && isempty(v.undo) && K.page_edited(e, o)
      step!(v, nothing, :redo)
      @test occursin("width = 48,", v.source) && isempty(v.redo) && !K.page_edited(e, o)
      # A change to the file while the page shows its bytes is one more step
      K.file_level!(e, :hex)
      write(circuit_path, replace(read(circuit_path, String), "width = 48," => "width = 50,"))
      K.file_level!(e, :file)
      @test length(v.undo) == 2 && occursin("width = 48,", v.undo[2]) && occursin("width = 50,", v.source)
      step!(v, nothing, :undo)
      @test occursin("width = 48,", v.source)
      K.file_level!(e, :text); K.file_level!(e, :file)
      @test occursin("width = 48,", read(circuit_path, String)) && length(v.undo) == 1 && length(v.redo) == 1

      # Lazy 3D GLB on switching to :view3d
      @test v.glb_bytes === nothing
      set_mode!(v, :view3d)
      got3d = wait_for(() -> v.glb_bytes !== nothing && length(v.glb_bytes) > 500;
                       on_tick=() -> K.EACH_FRAME[:tscircuit](e))
      @test got3d
      @test v.glb_bytes[1:4] == Vector{UInt8}("glTF")

      # ArchLang-style UI describe + Ladder components (ribbon, browser, bottom views, right properties with code_field)
      set_mode!(v, :pcb)
      @test browsing(v) == true
      ui_node = K.describe(v)
      @test ui_node !== nothing
      @test haskey(v.parts, (:card, :ribbon_left)) && haskey(v.parts, (:card, :ribbon_right))
      @test haskey(v.parts, (:card, :browser))
      @test haskey(v.parts, (:card, :views))

      # Select a component -> opens right Properties panel with Ladder code_field inputs
      act!(v, (:select, :component, "R1"))
      @test v.drawer === :properties
      @test v.selected_kind === :component && v.selected_id == "R1"
      ui_sel = K.describe(v)
      @test ui_sel !== nothing
      @test haskey(v.parts, (:card, :side))
      # Verify Ladder's native CodeField was wired into the inspector's PCB X field
      pcb_x_field = get(v.parts, (:pfield, ((:component, "R1"), :pcb_x)), nothing)
      @test pcb_x_field isa PropField
      @test pcb_x_field.code_box !== nothing

      # Verify 3D glTF component matching & 2D browser hover state
      @test glb_component_name(Dict("name" => "R1", "extras" => Dict("tscircuit" => Dict("componentName" => "R1")))) == "R1"
      @test glb_component_name(Dict("name" => "Box0")) == ""
      @test pointed(v) === nothing
      light_pointed!(v)
      @test v.canvas.browser_hover_kind === nothing
      @test v.viewer3d !== nothing && v.viewer3d.lit === nothing

      # Apply inspector edit (rotation + board size + param default)
      act!(v, (:prop, :rotation, 90))
      @test occursin("pcbRotation={90}", v.source)
      act!(v, (:select, :param, "width"))
      act!(v, (:prop, :default_value, "54"))
      @test occursin("width = 54,", v.source)
      act!(v, :close_properties)
      @test v.drawer === :none
    finally
      rm(dir; recursive=true, force=true)
    end
  end

  @testset "Markdown ```tscircuit block: live sheet parameters, block_names, BOM table & HTML" begin
    dir = mktempdir()
    try
      md_path = joinpath(dir, "hardware.md")
      write(md_path, """
      # Parametric LED Bar

      ```sheet
      width = 52
      leds = 3
      ```

      ```tscircuit
      export default ({ width = 30, leds = 1 }: { width?: number; leds?: number }) => (
        <board width={width} height={20} title="LED Bar">
          {Array.from({ length: leds }, (_, i) => (
            <group key={i} pcbX={-10 + i * 10}>
              <resistor name={`R\${i + 1}`} resistance="470ohm" footprint="0402" pcbY={-3} schX={-3 + i * 4} schY={2} />
              <led name={`D\${i + 1}`} color="green" footprint="0603" pcbY={3} schX={-3 + i * 4} schY={-2} />
              <trace from={`.R\${i + 1} > .pin1`} to={`.D\${i + 1} > .pin1`} />
            </group>
          ))}
        </board>
      )
      ```
      """)

      e = K.build_editor(md_path)
      # Find the tscircuit fence and instantiate its block view
      fence_i = findfirst(l -> strip(l) == "```tscircuit", e.buf.lines)
      @test fence_i !== nothing
      fence_t = findnext(l -> strip(l) == "```", e.buf.lines, fence_i + 1)
      @test fence_t !== nothing

      v = K.block_make(TSCircuit.CircuitView, 1)
      v.first = fence_i
      v.last = fence_t
      setfield!(v, :parent, e)
      e.nodes[(:block, "tscircuit", md_path, 1)] = v
      reg = get!(e.nodes, :block_registry, Any[])
      push!(reg, ("tscircuit", md_path, v))

      K.reread!(v, e.buf.lines[fence_i+1:fence_t-1])

      ok = wait_for(() -> v.result !== nothing && v.result.ok && v.result_version > 0;
                    on_tick=() -> K.block_tick!(v))
      @test ok
      # Sheet parameters (width=52, leds=3) were bound automatically into TSX props!
      @test v.page_props["width"] == 52
      @test v.page_props["leds"] == 3
      @test v.result.board.width ≈ 52.0 atol=0.1
      @test length(v.result.components) == 6

      # block_names exposes led_bar NamedTuple
      bnames = K.block_names(TSCircuit.CircuitView, e, e.buf.lines[fence_i+1:fence_t-1], 1)
      @test length(bnames) == 1
      @test bnames[1][1] == "led_bar"
      @test occursin("width = 52mm", bnames[1][2])
      @test occursin("parts = 6", bnames[1][2])

      # block_tables! exposes live BOM table
      tables = Any[]
      K.block_tables!(TSCircuit.CircuitView, e, fence_i, fence_t, "Parametric LED Bar", tables)
      @test length(tables) == 1
      @test tables[1].rows[1] == ["Qty", "Parts", "Type", "Value", "Footprint"]
      @test length(tables[1].rows) == 3  # header + one row for the resistors and one for the LEDs
      @test tables[1].rows[2][1:4] == ["3", "R1–R3", "resistor", "470Ω"]
      @test tables[1].rows[3][1:3] == ["3", "D1–D3", "LED"]
      @test part_names(["R1", "R2", "R3", "R5", "R7", "R8", "J1"]) == "R1–R3, R5, R7, R8, J1"
      @test part_names(["U1", "TP"]) == "U1, TP"

      # Fullscreen expand/collapse (can_fill + full_block)
      @test K.can_fill(v) == true
      push!(get!(e.nodes, :fillable_registry, Any[]), (md_path, v))
      K.full!(v, true)
      @test v.full == true
      @test K.filling(v) == true
      @test K.full_block(e) === v
      K.full!(v, false)
      @test v.full == false
      @test K.full_block(e) === nothing

      # block_html embeds SVG
      html = K.block_html(e, v)
      @test occursin("<div class=\"tscircuit-board\">", html)
      @test occursin("<svg", html)
    finally
      rm(dir; recursive=true, force=true)
    end
  end

  @testset "examples/led_bar.md: input sheet -> parametric board -> output metrics & cost sheet" begin
    md_path = joinpath(TSCIRCUIT_DIR, "examples", "led_bar.md")
    @test isfile(md_path)
    e = K.build_editor(md_path)

    fence_i = findfirst(l -> strip(l) == "```tscircuit", e.buf.lines)
    @test fence_i !== nothing
    fence_t = findnext(l -> strip(l) == "```", e.buf.lines, fence_i + 1)
    @test fence_t !== nothing

    v = K.block_make(TSCircuit.CircuitView, 1)
    v.first = fence_i
    v.last = fence_t
    setfield!(v, :parent, e)
    e.nodes[(:block, "tscircuit", md_path, 1)] = v
    reg = get!(e.nodes, :block_registry, Any[])
    push!(reg, ("tscircuit", md_path, v))

    K.reread!(v, e.buf.lines[fence_i+1:fence_t-1])
    ok = wait_for(() -> v.result !== nothing && v.result.ok && v.result_version > 0;
                  on_tick=() -> K.block_tick!(v))
    @test ok

    # Input sheet bindings match whatever Design Inputs values are in examples/led_bar.md
    leds_n = Int(v.page_props["leds"])
    @test leds_n >= 1
    @test v.page_props["pitch"] > 0
    @test v.page_props["height"] > 0
    @test v.page_props["width"] > 0
    @test v.page_props["vcc"] > 0
    @test v.page_props["target_ma"] > 0
    @test v.result.board.width ≈ Float64(v.page_props["width"]) atol=0.1
    @test v.result.board.height ≈ Float64(v.page_props["height"]) atol=0.1
    @test length(v.result.components) == 2 + 2 * leds_n  # J1 + C1 + leds*(R+D)
    @test count(d -> d.severity === :error, v.result.diagnostics) == 0

    # The Bill of Materials filter shows the board's parts, one row for each kind. It shows the columns that its
    # `show:` line names, which leave out the board table's Footprint.
    filter_i = findfirst(l -> strip(l) == "```filter", e.buf.lines)
    @test filter_i !== nothing
    filter_t = findnext(l -> strip(l) == "```", e.buf.lines, filter_i + 1)
    @test "show: Qty, Parts, Type, Value" in strip.(e.buf.lines[filter_i+1:filter_t-1])
    bom = K.filter_page_table(e, e.buf.lines[filter_i+1:filter_t-1], K.page_tables(e), filter_i)
    @test bom !== nothing
    @test bom[1] == ["Qty", "Parts", "Type", "Value"]
    @test [r[2] for r in bom[2:end]] == ["J1", "C1", "R1–R$leds_n", "D1–D$leds_n"]
    @test [r[1] for r in bom[2:end]] == ["1", "1", "$leds_n", "$leds_n"]

    # Downstream Power & Production Estimate sheet evaluates cleanly with `led_bar` output bindings
    sheet2_i = findnext(l -> strip(l) == "```sheet", e.buf.lines, fence_t + 1)
    @test sheet2_i !== nothing
    sheet2_t = findnext(l -> strip(l) == "```", e.buf.lines, sheet2_i + 1)
    @test sheet2_t !== nothing
    given = K.page_given(e, sheet2_i; sums=true)
    @test any(p -> p[1] == "led_bar", given)
    sheet2_rows = Tuple{String,String}[
      (strip(split(l, '='; limit=2)[1]), strip(split(l, '='; limit=2)[2]))
      for l in e.buf.lines[sheet2_i+1:sheet2_t-1] if occursin('=', l)
    ]
    sheet2_res = K.tally(sheet2_rows; given=given)
    @test length(sheet2_res) == length(sheet2_rows)
    @test all(r -> !r.failed && !isempty(r.text), sheet2_res)
  end

  @testset "bidirectional sheet & inline-sum parameter editing" begin
    dir = mktempdir()
    try
      md_path = joinpath(dir, "led_bar.md")
      base_md = read(joinpath(TSCIRCUIT_DIR, "examples", "led_bar.md"), String)
      # Normalize Design Inputs sheet in the temp copy so assertions are independent of user edits
      base_md = replace(base_md, r"```sheet\n[\s\S]*?```" => """```sheet
leds =      4
pitch =     9mm
height =    22mm
width =     18mm + leds * pitch
vcc =       5V
target_ma = 10mA
```"""; count=1)
      write(md_path, base_md)
      e = K.build_editor(md_path)

      fence_i = findfirst(l -> strip(l) == "```tscircuit", e.buf.lines)
      fence_t = findnext(l -> strip(l) == "```", e.buf.lines, fence_i + 1)
      v = K.block_make(TSCircuit.CircuitView, 1)
      v.first = fence_i
      v.last = fence_t
      setfield!(v, :parent, e)
      e.nodes[(:block, "tscircuit", md_path, 1)] = v
      push!(get!(e.nodes, :block_registry, Any[]), ("tscircuit", md_path, v))

      K.reread!(v, e.buf.lines[fence_i+1:fence_t-1])
      @test wait_for(() -> v.result !== nothing && v.result.ok && v.result_version > 0;
                     on_tick=() -> K.block_tick!(v))

      # Raw sheet expression captured for formula row `width = 18mm + leds * pitch`
      @test v.page_prop_exprs["width"] == "18mm + leds * pitch"
      @test v.page_prop_exprs["height"] == "22mm"

      # Selecting a sheet-bound parameter shows an editable Ladder code_field in the inspector
      act!(v, (:select, :param, "width"))
      K.describe(v)
      wf = get(v.parts, (:pfield, ((:param, "width"), :default_value)), nothing)
      @test wf isa PropField
      @test wf.code_box !== nothing
      @test wf.value_text == "18mm + leds * pitch"
      @test wf.code_box.wide.value >= 145

      # 1. Edit `leds` from 4 -> 6 via inspector: propagates to sheet & recalculates `width = 18 + 6*9 = 72`
      prev_ver = v.result_version
      act!(v, (:select, :param, "leds"))
      act!(v, (:prop, :default_value, "6"))
      @test any(l -> l == "leds =      6", e.buf.lines)
      @test v.page_props["leds"] == 6
      @test v.page_props["width"] == 72
      @test wait_for(() -> v.result_version > prev_ver && v.result !== nothing && v.result.ok;
                     on_tick=() -> K.block_tick!(v))
      @test v.result.board.width ≈ 72.0 atol=0.1
      @test length(v.result.components) == 14

      # 2. Edit unit-bearing `height` with bare number "28": preserves `mm` unit & alignment in sheet
      prev_ver = v.result_version
      act!(v, (:select, :param, "height"))
      act!(v, (:prop, :default_value, "28"))
      @test any(l -> l == "height =    28mm", e.buf.lines)
      @test wait_for(() -> v.result_version > prev_ver && v.result !== nothing && v.result.ok;
                     on_tick=() -> K.block_tick!(v))
      @test v.result.board.height ≈ 28.0 atol=0.1

      # 2b. Edit `height` to `1inch` (Imperial unit): converts via Units.jl to 25.4mm and stays sheet-bound!
      prev_ver = v.result_version
      act!(v, (:select, :param, "height"))
      act!(v, (:prop, :default_value, "1inch"))
      @test any(l -> l == "height =    1inch", e.buf.lines)
      @test v.page_props["height"] ≈ 25.4 atol=0.01
      @test v.page_prop_exprs["height"] == "1inch"
      @test wait_for(() -> v.result_version > prev_ver && v.result !== nothing && v.result.ok;
                     on_tick=() -> K.block_tick!(v))
      @test v.result.board.height ≈ 25.4 atol=0.1

      # 3. Edit board height from Board inspector: also propagates to sheet-bound `height`
      act!(v, (:select, :board, "board"))
      act!(v, (:prop, :height, "30mm"))
      @test any(l -> l == "height =    30mm", e.buf.lines)

      # 3b. Rapid parameter edits while in 3D view coalesce & update GLB without freezing glb_loading
      set_mode!(v, :view3d)
      @test wait_for(() -> v.glb_bytes !== nothing && !v.glb_loading; on_tick=() -> K.block_tick!(v))
      old_glb = v.glb_bytes
      # Rapidly step leds 6 -> 5 -> 7 without waiting between edits
      K.set_page_given!(e, "leds", "5"; upto=fence_i)
      K.block_tick!(v)
      K.set_page_given!(e, "leds", "7"; upto=fence_i)
      K.block_tick!(v)
      @test wait_for(() -> v.result !== nothing && v.result.ok && length(v.result.components) == 16 &&
                           v.glb_hash == CircuitEngine.source_hash(v.source; props=v.page_props) && !v.glb_loading;
                     on_tick=() -> K.block_tick!(v))
      @test v.glb_bytes !== old_glb
      @test length(v.glb_bytes) > length(old_glb)   # 7 LEDs has more geometry than 6

      # 3c. >16 LEDs (>50 traces) routes cleanly with zero DRC/autorouter errors
      set_mode!(v, :pcb)
      K.set_page_given!(e, "leds", "18"; upto=fence_i)
      @test wait_for(() -> v.result !== nothing && v.result.ok && length(v.result.components) == 38 && !v.compiling;
                     on_tick=() -> K.block_tick!(v))
      @test v.result.trace_count == 56
      @test count(d -> d.severity === :error, v.result.diagnostics) == 0

      # 3d. Direct vector SVG drawing via Ladder's web/svg.jl (zero temp files, crisp at any zoom)
      @test isdefined(K, :parse_svg) && isdefined(K, :draw_svg)
      for mode in (:pcb, :schematic)
        set_mode!(v, mode)
        info = Ref(K.Skia.sk_image_info_t(C_NULL, K.Skia.SK_COLOR_TYPE_RGBA_8888, K.Skia.SK_ALPHA_TYPE_PREMUL, Int32(320), Int32(200)))
        surf = K.Skia.sk_surface_make_raster_n32_premul(pointer_from_objref(info), C_NULL)
        @test surf != C_NULL
        ctx = K.Skia.sk_surface_get_canvas(surf)
        K.Skia.sk_canvas_clear(ctx, UInt32(0))
        ui = K.ConcreteRect(top=K.px(0), left=K.px(0), width=K.px(320), height=K.px(200))
        K.draw(ctx, (K.px(320), K.px(200)), ui, v.canvas)
        img = K.Skia.sk_surface_make_image_snapshot(surf)
        @test img != C_NULL
        K.Skia.sk_image_unref(img)
        K.Skia.sk_surface_unref(surf)
      end
      @test length(v.canvas.svg_cache) >= 2

      # 4. Inline named sum propagation (`!`vcc = 5V`` -> `!`vcc = 12V``)
      sum_path = joinpath(dir, "inline.md")
      write(sum_path, "Supply rail !`vcc = 5V` powers the board.\n")
      es = K.build_editor(sum_path)
      spot = K.find_page_given(es, "vcc")
      @test spot !== nothing && spot.kind === :sum && spot.expr == "5V"
      @test K.set_page_given!(es, "vcc", "12") == true
      @test es.buf.lines[1] == "Supply rail !`vcc = 12V` powers the board."

      # 5. Multiple failing DRC checks emit toasts that auto-dismiss when checks pass
      many_bad = CircuitResult(ok=true, diagnostics=[
        CheckIssue(severity=:error, code="E_TRACE", message="Trace $k is not connected") for k in 1:4
      ])
      K.clear_toasts!(e)
      tell_checks!(v, many_bad)
      @test length(K.toasts_in(e)) == 4
      tell_checks!(v, CircuitResult(ok=true, diagnostics=CheckIssue[]))
      @test isempty(K.toasts_in(e))
    finally
      rm(dir; recursive=true, force=true)
    end
  end

  @testset "Rotate takes any angle, and the menus open" begin
    # Every menu of the extension threw once (popup! takes its anchor as a keyword), and
    # UI.jl only logs an error from a click, so the box did nothing. Click them for real.
    dir = mktempdir()
    try
      md_path = joinpath(dir, "led_bar.md")
      # The example as committed, and not as someone has it open now
      write(md_path, read(`git -C $TSCIRCUIT_DIR show HEAD:examples/led_bar.md`, String))
      e = K.build_editor(md_path)
      w = K.window!(e, size=(K.px(1400), K.px(1100)))
      D = drive(w, latest=true)
      v = nothing
      compiled() = begin
        vs = [n for n in values(e.nodes) if n isa TSCircuit.CircuitView]
        v = isempty(vs) ? nothing : vs[1]
        v !== nothing && v.result !== nothing && v.result.ok
      end
      tick() = (D.frames(); K.EACH_FRAME[:tscircuit](e))
      wait_for(compiled; on_tick=tick)
      @test v !== nothing && v.result.ok
      act!(v, (:select, :component, "C1"))
      D.frames()
      c1() = v.result.components[findfirst(x -> x.name == "C1", v.result.components)]

      value = v.parts[(:pfield, ((:component, "C1"), :value))]
      @test value.code_box !== nothing   # the value has the colours of code, as PCB X has

      # Each number is Julia code with its unit, not a number with a unit beside it
      pcb_x = v.parts[(:pfield, ((:component, "C1"), :pcb_x))]
      @test pcb_x.value_text == format_num(c1().pcb_x) * "mm"   # pcbX={-width / 2 + 4}, which only tscircuit works out
      rotate = v.parts[(:pfield, ((:component, "C1"), :rotation))]
      @test rotate.code_box !== nothing
      @test rotate.value_text == format_num(mod(c1().pcb_rotation, 360)) * "°"   # the number, as the file has no code for it

      # Type an angle in radians, press Return: tscircuit gets degrees, and the field keeps the code
      D.click(rotate.code_box)
      D.key(Keys.a, Keys.cmd)
      D.typed("π/4*rad")
      built = v.result_version
      D.key(Keys.enter)
      @test occursin("pcbRotation={45 /* π/4*rad = 45 */}", v.source)
      # The field shows the new code at once, and not the old angle until tscircuit has built the circuit again
      @test rotate.value_text == "π/4*rad"
      @test parentmodule(typeof(rotate)).typed_text(rotate) == "π/4*rad"
      @test v.result_version == built
      @test wait_for(() -> compiled() && c1().pcb_rotation ≈ 45; on_tick=tick)
      D.frames()
      @test rotate.value_text == "π/4*rad"

      # ⌘Return shows what the code comes to under the field, over what's there. It shows all of its line, and the
      # code keeps the field's width.
      K.RUN_WAIT[] = Inf
      tall = K.rect(rotate.code_box).height
      D.click(rotate.code_box)
      D.key(Keys.a, Keys.cmd)
      D.typed("45dgr")
      D.key(Keys.enter, Keys.cmd)
      D.frames()
      box = parentmodule(typeof(rotate.code_box)).code_outcome!(rotate.code_box)
      @test box !== nothing && startswith(box.brief, "UndefVarError")
      @test box.shown == box.brief && !endswith(box.shown, "…")
      @test K.rect(rotate.code_box).height == tall   # the code is still on one line
      field_r, box_r = K.rect(rotate.code_box), K.rect(box)
      @test box_r.top >= field_r.top + field_r.height
      # A box that would go past the window's right edge moves left
      @test box_r.left + box_r.width <= w.size[1]
      # A degree has the name tscircuit gives it too
      D.key(Keys.a, Keys.cmd)
      D.typed("45deg")
      D.key(Keys.enter)
      @test occursin("pcbRotation=\"45deg\"", v.source)

      # One amount goes in as tscircuit writes it, and a sum goes in a comment
      act!(v, (:prop, :rotation, "22.5°"))
      @test occursin("pcbRotation=\"22.5deg\"", v.source)
      @test wait_for(() -> compiled() && c1().pcb_rotation ≈ 22.5; on_tick=tick)
      D.frames()
      @test rotate.value_text == "22.5°"
      act!(v, (:prop, :rotation, "360° + 30"))
      @test occursin("pcbRotation={30 /* 360° + 30 = 30 */}", v.source)
      @test wait_for(() -> compiled() && c1().pcb_rotation ≈ 30; on_tick=tick)

      # A length in tscircuit's units stays as typed, even below zero, and the other field keeps its own code
      pcb_y = v.parts[(:pfield, ((:component, "C1"), :pcb_y))]
      act!(v, (:prop, :pcb_y, "-4mm"))
      @test occursin("pcbY=\"-4mm\"", v.source)
      act!(v, (:prop, :pcb_x, "1cm + 2mm"))
      @test occursin("pcbX={12 /* 1cm + 2mm = 12 */}", v.source)
      @test occursin("pcbY=\"-4mm\"", v.source)
      @test wait_for(() -> compiled() && c1().pcb_x ≈ 12 && c1().pcb_y ≈ -4; on_tick=tick)
      D.frames()
      @test pcb_x.value_text == "1cm + 2mm"
      @test pcb_y.value_text == "-4mm"

      # A number changed by hand in the file shows as that number
      set_source!(v, replace(v.source, "pcbX={12 /* 1cm + 2mm = 12 */}" => "pcbX={14 /* 1cm + 2mm = 12 */}"); immediate=false, from_disk=false)
      @test wait_for(() -> compiled() && c1().pcb_x ≈ 14; on_tick=tick)
      D.frames()
      @test pcb_x.value_text == "14mm"

      # Code that comes to no length changes nothing, and a toast says why
      K.clear_toasts!(e)
      before = v.source
      act!(v, (:prop, :pcb_x, "45°"))
      @test v.source == before
      @test any(t -> occursin("isn't a length", t.words), K.toasts_in(e))
      act!(v, (:prop, :pcb_x, "2mm +"))
      @test v.source == before
      @test any(t -> startswith(t.words, "ParseError"), K.toasts_in(e))
      act!(v, (:prop, :pcb_x, "-5mm"))
      @test isempty(K.toasts_in(e))

      layer = v.parts[(:pchoice, ((:component, "C1"), :layer))]
      D.at(layer)
      @test K.hittest(w) === layer
      D.click(layer)
      menus = collect(K.popups(w))
      @test length(menus) == 1 && only(menus).content isa Menu
      # The popup holds the menu, which keeps its items in `rows`
      rows = only(menus).content.rows
      @test [r.words for r in rows] == ["Top", "Bottom"]
      D.click(rows[2])
      @test isempty(K.popups(w))
      @test occursin("layer=\"bottom\"", v.source)

      D.click(v.parts[(:press, (:tool, :export_menu))])
      @test length(collect(K.popups(w))) == 1
      K.close_popup!(w)
      close(w)
    finally
      rm(dir; recursive=true, force=true)
    end
  end

  @testset "AT_QUIT cleanly stops worker" begin
    K.AT_QUIT[:tscircuit]()
    @test !TSCircuit.running()
  end
finally
  TSCircuit.stop_worker!()
end
