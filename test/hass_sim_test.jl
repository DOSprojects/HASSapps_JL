using Test, HTTP, JSON3
using Revise
includet(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core
import .HA_Core: initialize!
if !isdefined(Main, :StepBase)
    for file in ("step_base.jl", "step_conversion.jl", "step_tolerance.jl", "step_regex.jl", "step_buffer.jl")
        include(joinpath(@__DIR__, "..", "base", "modules", "steps", file))
    end
end
using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

include(joinpath(@__DIR__, "..", "base", "integrations", "hass", "hass.jl"))

# Mock Home Assistant websocket server
const WS = Ref{Any}(nothing)
const LOG = Channel{Any}(20)
const STATES = [
    Dict(
        "entity_id" => "sensor.temp",
        "state" => "20.5",
        "attributes" => Dict("unit" => "C"),
    ),
    Dict("entity_id" => "light.kitchen", "state" => "off", "attributes" => Dict()),
]
const SERVICES = Dict(
    "light" => Dict("turn_on" => Dict("response" => Dict("optional" => false))),
    "switch" => Dict("toggle" => Dict()),
)

function ws_session(ws)
    WS[] = ws
    HTTP.WebSockets.send(ws, JSON3.write(Dict("type" => "auth_required")))
    auth = JSON3.read(HTTP.WebSockets.receive(ws))
    if auth.access_token != "good"
        HTTP.WebSockets.send(ws, JSON3.write(Dict("type" => "auth_invalid")))
        return
    end
    HTTP.WebSockets.send(ws, JSON3.write(Dict("type" => "auth_ok")))
    for raw in ws
        m = JSON3.read(raw)
        m.type in ("call_service", "fire_event") && put!(LOG, m)
        m.type == "hang" && continue
        if m.type == "ping"
            reply = Dict("id" => m.id, "type" => "pong")
        elseif m.type == "call_service" && m.domain == "bad"
            reply = Dict(
                "id" => m.id,
                "type" => "result",
                "success" => false,
                "error" => Dict("code" => "not_found", "message" => "no such service"),
            )
        else
            result =
                m.type == "get_states" ? STATES :
                m.type == "get_config" ?
                Dict("state" => "RUNNING", "version" => "2026.1") :
                m.type == "get_services" ? SERVICES : nothing
            reply = Dict(
                "id" => m.id,
                "type" => "result",
                "success" => true,
                "result" => result,
            )
        end
        HTTP.WebSockets.send(ws, JSON3.write(reply))
    end
end

# The REST side knows only the template endpoint; every other request is answered with 400, as before.
const PLATFORMS = Dict("mypyllant" => ["sensor.temp", "sensor.none", "light.kitchen"])

function rest_reply(http::HTTP.Stream)
    body = String(read(http))
    status, text = 400, "unsupported"
    if http.message.method == "POST" && http.message.target == "/api/template"
        req = JSON3.read(body)
        if req.variables.platform == "broken"
            status, text = 400, "template error"
        else
            status, text = 200, JSON3.write(get(PLATFORMS, string(req.variables.platform), String[]))
        end
    end
    HTTP.setstatus(http, status)
    HTTP.setheader(http, "Content-Type" => "text/plain")
    HTTP.setheader(http, "Content-Length" => string(sizeof(text)))
    HTTP.startwrite(http)
    write(http, text)
    return nothing
end

server = HTTP.listen!("127.0.0.1", 18123) do http::HTTP.Stream
    HTTP.WebSockets.isupgrade(http.message) ? HTTP.WebSockets.upgrade(ws_session, http) : rest_reply(http)
end

mutable struct TestApp <: AbstractApp
    ctx::AppContext
end
const SEEN = Channel{Any}(20)
function initialize!(app::TestApp)
    add_handle!(app, "temp", TrigState("sensor.temp"), (a, d) -> put!(SEEN, ("state", d)))
    add_handle!(
        app,
        "start",
        TrigEvent("plugin_started"),
        (a, d) -> put!(SEEN, ("started", d)),
    )
    add_handle!(
        app,
        "stop",
        TrigEvent("plugin_stopped"),
        (a, d) -> put!(SEEN, ("stopped", d)),
    )
end

wait_for(f; t = 20.0) = timedwait(f, t; pollint = 0.02) == :ok
function next_seen(kind)
    wait_for(() -> isready(SEEN)) || return nothing
    k, d = take!(SEEN)
    return k == kind ? d : next_seen(kind)
end

engine = Engine()
engtask = Threads.@spawn start_engine!(engine)
app = register_app!(engine, "test", TestApp)
c = Hass.start!(engine; url = "http://127.0.0.1:18123", token = "good", retry = 0.5)

@testset "Hass" begin
    started = next_seen("started")
    @test started !== nothing && started["metadata"]["version"] == "2026.1"
    @test Hass.is_connected(c)
    @test Hass.client() === c

    @testset "cache" begin
        t = Hass.entity_state(c, "sensor.temp")
        @test t isa Hass.EntityState && t.state == "20.5" && t.attributes["unit"] == "C"
        @test Hass.entity_state(c, "sensor.none") === nothing
        @test collect(keys(Hass.entity_states_cache(c; domain = "light"))) == ["light.kitchen"]
        @test length(Hass.entity_states_cache(c)) == 2
        @test Hass.entity_exists(c, "sensor.temp") && !Hass.entity_exists(c, "sensor.nope")
        @test Hass.config(c)["version"] == "2026.1"
        @test haskey(Hass.service_defs(c), "light")
    end

    @testset "set_state attributes" begin
        merged(attrs, replace = false) = Hass._merged_attributes(c, "sensor.temp", attrs, replace)
        @test merged(Dict("source" => "x")) == Dict("unit" => "C", "source" => "x")
        @test merged(Dict("unit" => "F"))["unit"] == "F"
        @test merged(Dict("source" => "x"), true) == Dict("source" => "x")
        @test Hass._merged_attributes(c, "sensor.none", Dict("a" => 1), false) == Dict("a" => 1)
        @test Hass.entity_state(c, "sensor.temp").attributes == Dict("unit" => "C")    # the cache is not modified
    end

    @testset "steps" begin
        run1(step, data = nothing) = (s = StepBase.PipelineState(data); StepBase.section(() -> step(s), s); (s.stop, s.msg))
        s = StepBase.PipelineState(nothing)
        StepBase.section(() -> Hass.StepHass.get_sensor(; id = "sensor.temp", state = s), s)
        @test (s.stop, s.msg) == (StepBase.OK, "") && s.data == "20.5"
        stop, msg = run1(s -> Hass.StepHass.get_sensor(; id = "sensor.none", state = s))
        @test stop == StepBase.ERROR && occursin("not found", msg)
        s2 = StepBase.PipelineState(nothing)
        StepBase.section(() -> Hass.StepHass.get_sensor(; id = "sensor.none", state = s2, stoptype = StepBase.SOFT), s2)
        @test s2.stop == StepBase.SOFT
        s3 = StepBase.PipelineState(nothing)
        StepBase.section(() -> Hass.StepHass.get_sensor_attr(; id = "sensor.temp", state = s3), s3)
        @test s3.stop == StepBase.OK && s3.data == Dict("state" => "20.5", "attr" => Dict("unit" => "C"))
        s3.data["attr"]["unit"] = "F"
        @test Hass.entity_state(c, "sensor.temp").attributes == Dict("unit" => "C")    # a copy, the cache is not modified
        stop, msg = run1(s -> Hass.StepHass.get_sensor_attr(; id = "sensor.none", state = s))
        @test stop == StepBase.ERROR && occursin("not found", msg)
        s4 = StepBase.PipelineState(["sensor.temp", "sensor.none", "light.kitchen"])
        StepBase.section(() -> Hass.StepHass.get_sensors_attr(; state = s4), s4)
        @test s4.stop == StepBase.OK && sort(collect(keys(s4.data))) == ["light.kitchen", "sensor.temp"]
        @test s4.data["sensor.temp"] == Dict("state" => "20.5", "attr" => Dict("unit" => "C"))
        s5 = StepBase.PipelineState(nothing)
        StepBase.section(() -> Hass.StepHass.list_entities(; platform = "mypyllant", state = s5), s5)
        @test s5.stop == StepBase.OK && s5.data == ["sensor.temp", "sensor.none", "light.kitchen"]
        StepBase.section(() -> Hass.StepHass.get_sensors_attr(; state = s5), s5)
        @test sort(collect(keys(s5.data))) == ["light.kitchen", "sensor.temp"]
        stop, msg = run1(s -> Hass.StepHass.list_entities(; platform = "unknown", state = s))
        @test stop == StepBase.ERROR && occursin("No entities", msg)
        stop, msg = run1(s -> Hass.StepHass.list_entities(; platform = "broken", state = s))
        @test stop == StepBase.ERROR && occursin("failed", msg)
        stop, msg = run1(s -> Hass.StepHass.get_sensors_attr(; state = s), "sensor.temp")
        @test stop == StepBase.ERROR && occursin("vector", msg)
        stop, msg = run1(s -> Hass.StepHass.set_sensor(; id = "sensor.none", state = s), 1)    # the existence check comes before any request
        @test stop == StepBase.ERROR && occursin("not found", msg)
        stop, msg = run1(s -> Hass.StepHass.set_binary_sensor(; id = "sensor.temp", state = s), "yes")
        @test stop == StepBase.ERROR && occursin("Bool", msg)
        stop, msg = run1(s -> Hass.StepHass.set_binary_sensor(; id = "binary_sensor.none", state = s), true)
        @test stop == StepBase.ERROR && occursin("not found", msg)
    end

    @testset "events" begin
        new = Dict(
            "entity_id" => "sensor.temp",
            "state" => "21.0",
            "attributes" => Dict("unit" => "C"),
        )
        ev = Dict(
            "id" => 2,
            "type" => "event",
            "event" => Dict(
                "event_type" => "state_changed",
                "origin" => "LOCAL",
                "data" => Dict(
                    "entity_id" => "sensor.temp",
                    "old_state" => STATES[1],
                    "new_state" => new,
                ),
            ),
        )
        HTTP.WebSockets.send(WS[], JSON3.write(ev))
        d = next_seen("state")
        @test d["old"] == "20.5" && d["new"] == "21.0"
        @test d["new_state"].state == "21.0" && d["old_state"].attributes["unit"] == "C"
        @test d["metadata"]["origin"] == "LOCAL"
        @test Hass.entity_state(c, "sensor.temp").state == "21.0"
    end

    @testset "services" begin
        S = Hass.services(c)
        @test :light in propertynames(S) && :turn_on in propertynames(S.light)
        S.light.turn_on(entity_id = "light.kitchen", brightness = 120)
        m = take!(LOG)
        @test m.domain == "light" && m.service == "turn_on"
        @test m.service_data.brightness == 120 && m.target.entity_id == "light.kitchen"
        @test m.return_response == true                          # the service must return a response
        Hass.services(Hass.client()).switch.toggle(
            target = Dict("entity_id" => "switch.a"),
            name = "x",
        )
        m = take!(LOG)
        @test !haskey(m, :return_response) && m.service_data.name == "x"
        S.homeassistant.turn_on(entity_id = "light.kitchen", brightness = 5)    # a service Hass does not know
        m = take!(LOG)
        @test m.domain == "homeassistant" &&
              m.service == "turn_on" &&
              m.service_data.brightness == 5
        S.notify.notify(message = "hi", title = nothing)
        m = take!(LOG)
        @test m.service_data.message == "hi" && !haskey(m.service_data, :title)
        Hass.call_service(
            c,
            "script/turn_on";
            entity_id = "script.foo",
            variables = Dict("x" => 1),
        )
        m = take!(LOG)
        @test m.service_data.variables.x == 1 && m.target.entity_id == "script.foo"
    end

    @testset "actions" begin
        Hass.fire_event(c, "my_event"; a = 1)
        m = take!(LOG)
        @test m.event_type == "my_event" && m.event_data.a == 1
        @test Hass.ping(c) >= 0
        @test_throws Hass.HassError Hass.call_service(c, "bad/svc")
        take!(LOG)
        @test_throws ArgumentError Hass.call_service(c, "noslash")
        @test_throws ArgumentError Hass.set_state(c, "../evil", "x")
        @test_throws ArgumentError Hass.get_history(c, "bad id")
        s = StepBase.PipelineState(nothing)
        StepBase.section(s) do
            Hass.StepHass.read_history(; ids = "bad id", state = s, stoptype = StepBase.SILENT)
        end
        @test s.stop == StepBase.SILENT && startswith(s.msg, "History failed")
        s = StepBase.PipelineState(nothing)
        StepBase.section(s) do
            Hass.StepHass.run_service(; service = "bad/svc", state = s, stoptype = StepBase.SILENT)
        end
        @test s.stop == StepBase.SILENT
        take!(LOG)
    end

    @testset "rest pause" begin
        d = Hass.Client(c.engine, "http://127.0.0.1:1", "token", nothing, 1.0, 1.0, 0.0)
        @test_logs (:warn, r"REST call failed, calls paused for .* s: GET api/x") match_mode = :any begin
            @test_throws Exception Hass.rest(d, "GET", "api/x"; timeout = 1)
        end
        err = try Hass.rest(d, "GET", "api/x") catch e e end
        @test err isa Hass.HassError && err.code == "not_connected" && occursin(r"paused for \d+ s after: GET api/x", err.message)
        row = only(filter(r -> r["name"] == "hass:rest", HA_Core.link_snapshot()))
        @test row["state"] == "down" && row["n_fail"] == 1
        HA_Core.link_remove!("hass:rest")
    end

    @testset "reconnect" begin
        t = Threads.@spawn try
            Hass.call_ws(c, Dict("type" => "hang"); timeout = 5)
        catch e
            e
        end
        sleep(0.3)
        close(WS[])
        res = fetch(t)
        @test res isa Hass.HassError && res.code == "disconnected"
        @test next_seen("stopped") !== nothing
        @test next_seen("started") !== nothing
        @test Hass.is_connected(c)
    end

    @testset "refresh" begin
        # the reconnect above started a new refresh loop; a shorter interval is used from the next connection on
        c.refresh = 0.3
        close(WS[])
        @test next_seen("started") !== nothing
        push!(STATES, Dict("entity_id" => "sensor.late", "state" => "1", "attributes" => Dict()))
        @test wait_for(() -> Hass.entity_state(c, "sensor.late") !== nothing)   # arrives without any event
        pop!(STATES)
        @test wait_for(() -> Hass.entity_state(c, "sensor.late") === nothing)
    end
end

stop_engine!(engine)
@test wait_for(() -> Hass.CLIENT[] === nothing)   # cleared once the client has fully stopped
@test_throws ArgumentError Hass.client()
close(server)
