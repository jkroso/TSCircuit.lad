@use "github.com/jkroso/JSON.jl" json
@use SHA: sha256
@use "./host" ladder has_ladder
@use "./model" GlbData CheckIssue CircuitResult parse_glb_data parse_circuit_result

const WORKER_DIR = joinpath(@__DIR__, "worker")
const WORKER_SCRIPT = joinpath(WORKER_DIR, "worker.mjs")
const MAX_COMPILE_CACHE = 128
const MAX_GLB_CACHE = 32
const MAX_RESTARTS = 2

const WORKER_REF = Ref{Any}(nothing)
const COMPILE_CACHE_REF = Ref{Any}(nothing)
const GLB_CACHE_REF = Ref{Any}(nothing)
const COMPILE_JOBS_REF = Ref{Any}(nothing)
const GLB_JOBS_REF = Ref{Any}(nothing)
const INIT_LOCK = ReentrantLock()
const INSTALLING_DEPS = Threads.Atomic{Bool}(false)

deps_installed() =
  isdir(joinpath(WORKER_DIR, "node_modules", "@tscircuit", "core")) &&
  isdir(joinpath(WORKER_DIR, "node_modules", "circuit-to-svg")) &&
  isdir(joinpath(WORKER_DIR, "node_modules", "sucrase"))

worker() = lock(INIT_LOCK) do
  w = WORKER_REF[]
  w === nothing || return w
  L = ladder()
  w = L.JsonWorker(
    name = "TSCircuit",
    script_path = WORKER_SCRIPT,
    worker_dir = WORKER_DIR,
    check_deps = deps_installed,
    max_restarts = MAX_RESTARTS,
  )
  WORKER_REF[] = w
  w
end

compile_cache() = lock(INIT_LOCK) do
  c = COMPILE_CACHE_REF[]
  c === nothing || return c
  c = ladder().LRUCache{String,CircuitResult}(MAX_COMPILE_CACHE)
  COMPILE_CACHE_REF[] = c
  c
end

glb_cache() = lock(INIT_LOCK) do
  c = GLB_CACHE_REF[]
  c === nothing || return c
  c = ladder().LRUCache{String,GlbData}(MAX_GLB_CACHE)
  GLB_CACHE_REF[] = c
  c
end

compile_jobs() = lock(INIT_LOCK) do
  q = COMPILE_JOBS_REF[]
  q === nothing || return q
  q = ladder().CoalesceQueue(label="TSCircuit")
  COMPILE_JOBS_REF[] = q
  q
end

glb_jobs() = lock(INIT_LOCK) do
  q = GLB_JOBS_REF[]
  q === nothing || return q
  q = ladder().CoalesceQueue(label="TSCircuit")
  GLB_JOBS_REF[] = q
  q
end

find_js_runtime() = ladder().find_js_runtime()

running() = begin
  w = WORKER_REF[]
  w !== nothing && has_ladder() && ladder().worker_running(w)
end

stop_worker!() = begin
  w = WORKER_REF[]
  w !== nothing && has_ladder() && ladder().stop_worker!(w)
  nothing
end

call_worker(op::AbstractString, payload::AbstractDict=Dict{String,Any}()) =
  ladder().call_worker(worker(), op, payload)

normalize_props(props) = begin
  out = Dict{String,Any}()
  props === nothing && return out
  for (k, v) in pairs(props)
    out[String(k)] = v
  end
  out
end

props_signature(props::AbstractDict) = begin
  isempty(props) && return ""
  ks = sort!(collect(keys(props)))
  join(["$(k)=$(json(props[k]))" for k in ks], "&")
end

source_hash(source::AbstractString; props::AbstractDict=Dict{String,Any}()) =
  bytes2hex(sha256(String(source) * "\0" * props_signature(props)))

cached_compile(key::String) = begin
  c = COMPILE_CACHE_REF[]
  c === nothing ? nothing : ladder().lru_get(c, key)
end

clear_caches!() = begin
  has_ladder() || return nothing
  L = ladder()
  COMPILE_CACHE_REF[] !== nothing && L.lru_clear!(COMPILE_CACHE_REF[])
  GLB_CACHE_REF[] !== nothing && L.lru_clear!(GLB_CACHE_REF[])
  nothing
end

ping_sync() = call_worker("ping")

compile_sync(source::AbstractString; props=Dict{String,Any}())::CircuitResult = begin
  src = String(source)
  p = normalize_props(props)
  key = source_hash(src; props=p)
  L = ladder()
  cc = compile_cache()
  cached = L.lru_get(cc, key)
  cached !== nothing && return cached
  payload = Dict{String,Any}("source" => src)
  isempty(p) || (payload["options"] = Dict{String,Any}("props" => p))
  data = call_worker("compile", payload)
  res = parse_circuit_result(data)
  L.lru_put!(cc, key, res)
  res
end

compile_glb_data_sync(source::AbstractString; props=Dict{String,Any}())::GlbData = begin
  src = String(source)
  p = normalize_props(props)
  key = source_hash(src; props=p)
  L = ladder()
  gc = glb_cache()
  cached = L.lru_get(gc, key)
  cached !== nothing && return cached
  payload = Dict{String,Any}("source" => src)
  isempty(p) || (payload["options"] = Dict{String,Any}("props" => p))
  data = call_worker("compile_glb", payload)
  glb = parse_glb_data(data)
  L.lru_put!(gc, key, glb)
  glb
end

compile_glb_sync(source::AbstractString; props=Dict{String,Any}())::Vector{UInt8} =
  compile_glb_data_sync(source; props=props).bytes

export_file_sync(source::AbstractString, path::AbstractString, format::Union{AbstractString,Symbol}; props=Dict{String,Any}()) = begin
  fmt = lowercase(String(format))
  p = normalize_props(props)
  payload = Dict{String,Any}(
    "source" => String(source),
    "path" => abspath(String(path)),
    "format" => fmt,
  )
  isempty(p) || (payload["options"] = Dict{String,Any}("props" => p))
  call_worker("export", payload)
end

worker_error_result(e) = CircuitResult(
  ok = false,
  diagnostics = [CheckIssue(severity = :error, code = "E_WORKER", message = sprint(showerror, e))],
)

request_compile!(on_done::Function, key, source::AbstractString; props=Dict{String,Any}()) =
  ladder().enqueue_coalesced!(compile_jobs(), key, (String(source), normalize_props(props)), on_done,
    sp -> compile_sync(sp[1]; props=sp[2]), worker_error_result; label="TSCircuit")
request_compile!(key, source::AbstractString, on_done::Function; props=Dict{String,Any}()) =
  request_compile!(on_done, key, source; props=props)

request_glb_data!(on_done::Function, key, source::AbstractString; props=Dict{String,Any}()) =
  ladder().enqueue_coalesced!(glb_jobs(), key, (String(source), normalize_props(props)), on_done,
    sp -> compile_glb_data_sync(sp[1]; props=sp[2]), _ -> nothing; label="TSCircuit")
request_glb_data!(key, source::AbstractString, on_done::Function; props=Dict{String,Any}()) =
  request_glb_data!(on_done, key, source; props=props)

install_deps_async!(on_done) =
  ladder().install_js_deps_async!(WORKER_DIR, deps_installed, on_done; flag=INSTALLING_DEPS, audit=false, label="TSCircuit")

__init__() = atexit(stop_worker!)

export find_js_runtime, deps_installed, running, stop_worker!, clear_caches!, source_hash, cached_compile,
       ping_sync, compile_sync, compile_glb_sync, compile_glb_data_sync,
       export_file_sync, request_compile!, request_glb_data!, install_deps_async!
