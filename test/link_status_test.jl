using Test
isdefined(Main, :HA_Core) || include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core

@testset "link status" begin
    row(name) = only(filter(r -> r["name"] == name, link_snapshot()))

    link_ok!("t_a")
    @test row("t_a")["state"] == "up" && row("t_a")["n_ok"] == 1 && row("t_a")["last_ok"] >= 0

    @test_logs link_fail!("t_a", "x"^300)                       # reporting never logs
    @test row("t_a")["state"] == "down" && row("t_a")["n_fail"] == 1 && length(row("t_a")["last_error"]) == 100
    link_fail!("t_a", "again")
    @test row("t_a")["n_fail"] == 2

    link_ok!("t_a")
    @test row("t_a")["state"] == "up"
    link_reconnect!("t_a")
    @test row("t_a")["n_reconnect"] == 1

    link_state!("t_b", :unavailable; kind = :entity)
    @test row("t_b")["state"] == "unavailable" && row("t_b")["kind"] == "entity" && row("t_b")["last_ok"] == -1
    @test_throws ArgumentError link_state!("t_b", :broken)

    link_expect!("t_c", 0.2; kind = :message)
    link_ok!("t_c"; kind = :message)
    @test row("t_c")["state"] == "up"
    sleep(0.4)
    @test row("t_c")["state"] == "stale"
    link_ok!("t_c"; kind = :message)
    @test row("t_c")["state"] == "up"

    @test [r["name"] for r in link_snapshot() if startswith(r["name"], "t_")] == ["t_a", "t_b", "t_c"]
    foreach(link_remove!, ("t_a", "t_b", "t_c"))
    @test !any(r -> startswith(r["name"], "t_"), link_snapshot())
end
