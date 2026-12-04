@use "github.com/jkroso/Prospects.jl" @def
@use Base64: base64decode

@def struct ParamSpec
  name::String = ""
  kind::Symbol = :string    # :number, :string, :boolean, :expr
  default_value::Any = ""
  raw_default::String = ""
end

@def struct BoardInfo
  width::Float64 = 0.0
  height::Float64 = 0.0
  thickness::Float64 = 1.6
  num_layers::Int = 2
  material::String = "fr4"
  center_x::Float64 = 0.0
  center_y::Float64 = 0.0
  line::Int = 1
  span_start::Int = 0
  span_end::Int = 0
end

@def struct ComponentInfo
  id::String = ""
  name::String = ""
  ftype::String = "component"
  value::String = ""
  footprint::String = ""
  layer::String = "top"
  pcb_x::Float64 = 0.0
  pcb_y::Float64 = 0.0
  pcb_w::Float64 = 0.0
  pcb_h::Float64 = 0.0
  pcb_rotation::Float64 = 0.0
  has_pcb::Bool = false
  sch_x::Float64 = 0.0
  sch_y::Float64 = 0.0
  sch_w::Float64 = 1.0
  sch_h::Float64 = 1.0
  has_sch::Bool = false
  mpn::String = ""
  line::Int = 0
  span_start::Int = 0
  span_end::Int = 0
end

@def struct NetInfo
  name::String = ""
  connections::Int = 0
end

@def struct BomRow
  designator::String = ""
  value::String = ""
  footprint::String = ""
  comment::String = ""
  quantity::Int = 1
end

@def struct CheckIssue
  severity::Symbol = :error   # :error, :warning, :info
  code::String = ""
  message::String = ""
  line::Int = 0
  col::Int = 0
  hint::String = ""
end

@def struct GlbData
  bytes::Vector{UInt8} = UInt8[]
end

@def struct CircuitResult
  ok::Bool = false
  source_hash::String = ""
  title::String = ""
  params::Vector{ParamSpec} = ParamSpec[]
  board::Union{Nothing,BoardInfo} = nothing
  pcb_svg::String = ""
  pcb_view_box::NTuple{4,Float64} = (0.0, 0.0, 800.0, 600.0)
  pcb_transform::Union{Nothing,NTuple{6,Float64}} = nothing
  schematic_svg::String = ""
  schematic_view_box::NTuple{4,Float64} = (0.0, 0.0, 1200.0, 600.0)
  schematic_transform::Union{Nothing,NTuple{6,Float64}} = nothing
  assembly_svg::String = ""
  assembly_view_box::NTuple{4,Float64} = (0.0, 0.0, 800.0, 600.0)
  assembly_transform::Union{Nothing,NTuple{6,Float64}} = nothing
  components::Vector{ComponentInfo} = ComponentInfo[]
  nets::Vector{NetInfo} = NetInfo[]
  bom::Vector{BomRow} = BomRow[]
  diagnostics::Vector{CheckIssue} = CheckIssue[]
  trace_count::Int = 0
  via_count::Int = 0
  pad_count::Int = 0
end

as_float(v, fallback::Float64=0.0) = v isa Real ? Float64(v) : fallback
as_int(v, fallback::Int=0) = v isa Real ? round(Int, Float64(v)) : fallback
as_str(v, fallback::String="") = v === nothing ? fallback : String(v)

as_box4(v, fallback::NTuple{4,Float64}) = begin
  if v isa AbstractVector && length(v) == 4 && all(x -> x isa Real, v)
    return (Float64(v[1]), Float64(v[2]), Float64(v[3]), Float64(v[4]))
  end
  fallback
end

as_mat6(v) = begin
  if v isa AbstractVector && length(v) == 6 && all(x -> x isa Real, v)
    return (Float64(v[1]), Float64(v[2]), Float64(v[3]), Float64(v[4]), Float64(v[5]), Float64(v[6]))
  end
  nothing
end

parse_severity(s) = begin
  k = lowercase(as_str(s, "error"))
  k == "warning" ? :warning : k == "info" ? :info : :error
end

parse_param_kind(s) = begin
  k = lowercase(as_str(s, "string"))
  k == "number" ? :number : k == "boolean" ? :boolean : k == "expr" ? :expr : :string
end

parse_param_spec(d::AbstractDict) = ParamSpec(
  name = as_str(get(d, "name", "")),
  kind = parse_param_kind(get(d, "kind", "string")),
  default_value = get(d, "defaultValue", ""),
  raw_default = as_str(get(d, "rawDefault", "")),
)

parse_board_info(d) = begin
  d isa AbstractDict || return nothing
  BoardInfo(
    width = as_float(get(d, "width", 0.0)),
    height = as_float(get(d, "height", 0.0)),
    thickness = as_float(get(d, "thickness", 1.6), 1.6),
    num_layers = as_int(get(d, "num_layers", 2), 2),
    material = as_str(get(d, "material", "fr4"), "fr4"),
    center_x = as_float(get(d, "center_x", 0.0)),
    center_y = as_float(get(d, "center_y", 0.0)),
    line = as_int(get(d, "line", 1), 1),
    span_start = as_int(get(d, "span_start", 0)),
    span_end = as_int(get(d, "span_end", 0)),
  )
end

parse_component_info(d::AbstractDict) = ComponentInfo(
  id = as_str(get(d, "id", "")),
  name = as_str(get(d, "name", "")),
  ftype = as_str(get(d, "ftype", "component"), "component"),
  value = as_str(get(d, "value", "")),
  footprint = as_str(get(d, "footprint", "")),
  layer = as_str(get(d, "layer", "top"), "top"),
  pcb_x = as_float(get(d, "pcb_x", 0.0)),
  pcb_y = as_float(get(d, "pcb_y", 0.0)),
  pcb_w = as_float(get(d, "pcb_w", 0.0)),
  pcb_h = as_float(get(d, "pcb_h", 0.0)),
  pcb_rotation = as_float(get(d, "pcb_rotation", 0.0)),
  has_pcb = Bool(get(d, "has_pcb", false)),
  sch_x = as_float(get(d, "sch_x", 0.0)),
  sch_y = as_float(get(d, "sch_y", 0.0)),
  sch_w = as_float(get(d, "sch_w", 1.0), 1.0),
  sch_h = as_float(get(d, "sch_h", 1.0), 1.0),
  has_sch = Bool(get(d, "has_sch", false)),
  mpn = as_str(get(d, "mpn", "")),
  line = as_int(get(d, "line", 0)),
  span_start = as_int(get(d, "span_start", 0)),
  span_end = as_int(get(d, "span_end", 0)),
)

parse_net_info(d::AbstractDict) = NetInfo(
  name = as_str(get(d, "name", "")),
  connections = as_int(get(d, "connections", 0)),
)

parse_bom_row(d::AbstractDict) = BomRow(
  designator = as_str(get(d, "designator", "")),
  value = as_str(get(d, "value", "")),
  footprint = as_str(get(d, "footprint", "")),
  comment = as_str(get(d, "comment", "")),
  quantity = as_int(get(d, "quantity", 1), 1),
)

parse_check_issue(d::AbstractDict) = CheckIssue(
  severity = parse_severity(get(d, "severity", "error")),
  code = as_str(get(d, "code", "")),
  message = as_str(get(d, "message", "")),
  line = as_int(get(d, "line", 0)),
  col = as_int(get(d, "col", 0)),
  hint = as_str(get(d, "hint", "")),
)

parse_glb_data(d::AbstractDict) = begin
  b64 = as_str(get(d, "glb_base64", ""))
  bytes = isempty(b64) ? UInt8[] : base64decode(b64)
  GlbData(bytes = bytes)
end

parse_circuit_result(d::AbstractDict) = CircuitResult(
  ok = Bool(get(d, "ok", false)),
  source_hash = as_str(get(d, "source_hash", "")),
  title = as_str(get(d, "title", "")),
  params = ParamSpec[parse_param_spec(x) for x in get(d, "params", Any[]) if x isa AbstractDict],
  board = parse_board_info(get(d, "board", nothing)),
  pcb_svg = as_str(get(d, "pcb_svg", "")),
  pcb_view_box = as_box4(get(d, "pcb_view_box", nothing), (0.0, 0.0, 800.0, 600.0)),
  pcb_transform = as_mat6(get(d, "pcb_transform", nothing)),
  schematic_svg = as_str(get(d, "schematic_svg", "")),
  schematic_view_box = as_box4(get(d, "schematic_view_box", nothing), (0.0, 0.0, 1200.0, 600.0)),
  schematic_transform = as_mat6(get(d, "schematic_transform", nothing)),
  assembly_svg = as_str(get(d, "assembly_svg", "")),
  assembly_view_box = as_box4(get(d, "assembly_view_box", nothing), (0.0, 0.0, 800.0, 600.0)),
  assembly_transform = as_mat6(get(d, "assembly_transform", nothing)),
  components = ComponentInfo[parse_component_info(x) for x in get(d, "components", Any[]) if x isa AbstractDict],
  nets = NetInfo[parse_net_info(x) for x in get(d, "nets", Any[]) if x isa AbstractDict],
  bom = BomRow[parse_bom_row(x) for x in get(d, "bom", Any[]) if x isa AbstractDict],
  diagnostics = CheckIssue[parse_check_issue(x) for x in get(d, "diagnostics", Any[]) if x isa AbstractDict],
  trace_count = as_int(get(d, "trace_count", 0)),
  via_count = as_int(get(d, "via_count", 0)),
  pad_count = as_int(get(d, "pad_count", 0)),
)

export ParamSpec, BoardInfo, ComponentInfo, NetInfo, BomRow, CheckIssue, GlbData, CircuitResult,
       parse_glb_data, parse_circuit_result
