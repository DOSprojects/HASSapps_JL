using Test, HTTP, JSON3
isdefined(Main, :HA_Core) || include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core
include(joinpath(@__DIR__, "..", "base", "integrations", "http_listen", "http_listen.jl"))

@testset "http_listen" begin
    engine = Engine()
    port = 18124
    server = HttpListen.start!(engine; host = "http://127.0.0.1/", port = port)
    HttpListen.add_endpoint!("plain"; path = "/plain", method = "POST")
    HttpListen.add_endpoint!("gated"; path = "gated", interval = 3600)
    HttpListen.add_endpoint!("secure"; path = "secure", token = "abc")
    url(path) = "http://127.0.0.1:$port/$path"
    post(path, body; headers = ["Content-Type" => "application/x-www-form-urlencoded"]) =
        HTTP.post(url(path), headers, body; status_exception = false)
    pending() = Base.n_avail(engine.events)

    try
        r = post("plain", "dateutc=2026-11-03+10:00:00&tempf=50.5")
        @test r.status == 200
        ev = take!(engine.events)
        @test ev.name == "http_plain"
        @test ev.data["tempf"] == "50.5"
        @test ev.data["dateutc"] == "2026-11-03 10:00:00"

        r = post("plain", """{"a": 1}"""; headers = ["Content-Type" => "application/json"])
        @test r.status == 200
        @test take!(engine.events).data["a"] == 1

        @test post("plain", "").status == 400
        @test post("plain", "{bad"; headers = ["Content-Type" => "application/json"]).status == 400
        @test post("nothing", "a=1").status == 404
        @test HTTP.get(url("plain"); status_exception = false).status == 405

        @test post("secure", "a=1").status == 401
        @test post("secure?token=wrong", "a=1").status == 401
        @test post("secure?token=abc", "a=1").status == 200
        @test take!(engine.events).name == "http_secure"

        @test post("gated", "a=1").status == 200
        @test post("gated", "a=1").status == 200
        @test take!(engine.events).name == "http_gated"
        @test pending() == 0

        # re-adding replaces (app reload), a clashing path is refused, deleting gives 404
        HttpListen.add_endpoint!("plain"; path = "plain2")
        @test post("plain", "a=1").status == 404
        @test post("plain2", "a=1").status == 200
        @test take!(engine.events).name == "http_plain"
        @test_throws ErrorException HttpListen.add_endpoint!("other"; path = "plain2")
        HttpListen.delete_endpoint!("plain")
        @test post("plain2", "a=1").status == 404
    finally
        for name in ("plain", "gated", "secure")
            HttpListen.delete_endpoint!(name)
        end
        HttpListen.stop!(server)
    end

    @test_throws ErrorException HttpListen.add_endpoint!("bad"; path = "/")
    @test_throws ErrorException HttpListen.add_endpoint!("bad"; path = "x", interval = -1)
end
