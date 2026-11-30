using Test, HTTP, JSON3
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

isdefined(Main, :HA_Core) || include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
isdefined(Main, :HttpCall) || include(joinpath(@__DIR__, "..", "base", "integrations", "http_call", "http_call.jl"))

@testset "http_call" begin
    port = 18125
    server = HTTP.serve!("127.0.0.1", port) do req
        path = HTTP.URI(req.target).path
        if path == "/json"
            body = JSON3.write(Dict("target" => req.target, "list" => [1, nothing, "x"], "obj" => Dict("a" => 1.5)))
            HTTP.Response(200; body)
        elseif path == "/text"
            HTTP.Response(200; body = "plain text")
        elseif path == "/fail"
            HTTP.Response(500; body = "boom")
        elseif path == "/slow"
            sleep(3)
            HTTP.Response(200; body = "late")
        elseif path == "/echo"
            body = JSON3.write(Dict("method" => req.method, "body" => String(req.body), "type" => HTTP.header(req, "Content-Type")))
            HTTP.Response(200; body)
        else
            HTTP.Response(404; body = "none")
        end
    end
    url(path) = "http://127.0.0.1:$port$path"
    run1(step) = (s = StepBase.PipelineState(nothing); StepBase.section(() -> step(s), s); (s.stop, s.msg, s))    # step: s -> fetch_http(; ..., state = s)

    try
        @testset "request" begin
            r = HttpCall.request("GET", url("/json"); query = ["a" => 1, "b" => "x y"])
            @test r.status == 200 && r.is_json
            @test occursin("a=1", r.data["target"]) && occursin("b=x", r.data["target"])
            @test r.data["list"] == Any[1, nothing, "x"]
            @test r.data["obj"] isa Dict{String,Any} && r.data["obj"]["a"] == 1.5
            r = HttpCall.request("get", url("/text"))
            @test r.data == "plain text" && !r.is_json
            r = HttpCall.request("POST", url("/echo"); json = Dict("a" => 1))
            @test r.data["method"] == "POST" && r.data["body"] == "{\"a\":1}" && r.data["type"] == "application/json"
            @test_throws HTTP.StatusError HttpCall.request("GET", url("/fail"))
            @test_throws HTTP.StatusError HttpCall.request("GET", url("/missing"))
            started = time()
            @test_throws HTTP.HTTPError HttpCall.request("GET", url("/slow"); timeout = 0.5)
            @test time() - started < 2.5
            @test_throws Exception HttpCall.request("GET", "http://127.0.0.1:1/")           # nothing listens there
            @test any(r -> r["name"] == "http_call:127.0.0.1:1" && r["state"] == "down", HA_Core.link_snapshot())
            @test_throws ErrorException HttpCall.request("TRACE", url("/text"))
            @test_throws ErrorException HttpCall.request("GET", url("/text"); json = 1)
            @test_throws ErrorException HttpCall.request("GET", url("/text"); timeout = 0)
        end

        @testset "fetch_http" begin
            stop, msg, s = run1(s -> HttpCall.StepHttpCall.fetch_http(; url = url("/json"), state = s))
            @test (stop, msg) == (StepBase.OK, "")
            @test s.data === s.buffer && s.data["obj"]["a"] == 1.5 && s.bufferpos == 1 && s.vars[:is_json] === true
            stop, msg, s = run1(s -> HttpCall.StepHttpCall.fetch_http(; url = url("/text"), state = s))
            @test stop == StepBase.OK && s.data == "plain text" && s.vars[:is_json] === false
            stop, msg, s = run1(s -> HttpCall.StepHttpCall.fetch_http(; url = url("/fail"), state = s))
            @test stop == StepBase.ERROR && startswith(msg, "HTTP request failed") && s.data === nothing
            stop, msg, s = run1(s -> HttpCall.StepHttpCall.fetch_http(; url = url("/fail"), state = s, retries = 1, retry_delay = 0.01))
            @test stop == StepBase.ERROR && startswith(msg, "HTTP request failed after 2 attempts")
            s2 = StepBase.PipelineState(nothing)
            StepBase.section(() -> HttpCall.StepHttpCall.fetch_http(; url = url("/fail"), state = s2, stoptype = StepBase.SILENT), s2)
            @test s2.stop == StepBase.SILENT
            stop, msg, s = run1(s -> HttpCall.StepHttpCall.fetch_http(; url = url("/json"), state = s, accept = d -> false))
            @test stop == StepBase.ERROR && occursin("rejected", msg) && s.data === nothing
            @test run1(s -> HttpCall.StepHttpCall.fetch_http(; url = url("/json"), state = s, accept = d -> haskey(d, "obj")))[1] == StepBase.OK
        end
    finally
        close(server)
    end
end
