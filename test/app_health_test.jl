using Test
isdefined(Main, :HA_Core) || include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core
import .HA_Core: app_config, initialize!

struct MonApp <: AbstractApp
    ctx::AppContext
end

app_config(::Type{MonApp}) = AppConfig(lastrun_timeout = 0.5)

const MON_STARTS = Ref(0)
initialize!(::MonApp) = (MON_STARTS[] += 1; nothing)

mon_ok(app, data) = nothing
mon_fail(app, data) = error("boom")
mon_soft(app, data) = stop_callback(StopSoft, "not now")
mon_silent(app, data) = stop_callback(StopSilent)
mon_spawn(app, data) = stop_callback(StopSpawn)
mon_hang(app, data) = sleep(5)

# StepBase loaded next to the engine core, as in the running project; its PipelineStop then ends a callback like stop_callback.
module StepBridge
import ..HA_Core
include(joinpath(@__DIR__, "..", "base", "modules", "steps", "step_base.jl"))
end
mon_step_error(app, data) = throw(StepBridge.StepBase.PipelineStop("read failed", StepBridge.StepBase.ERROR))
mon_step_silent(app, data) = throw(StepBridge.StepBase.PipelineStop("spike", StepBridge.StepBase.SILENT))

@testset "app health" begin
    dir = mktempdir()
    config = Dict{String,Any}(
        "engine" => Dict{String,Any}(
            "app_dir" => "apps",
            "integration_dir" => "integrations",
            "module_dir" => "modules",
            "supervisor" => Dict{String,Any}("restart_delay" => 1.0, "restart_throttle" => 2, "restart_lock_timeout" => 0.3, "startup_check_delay" => 0.1, "scheduler_interval" => 0.3),
        ),
        "logs" => Dict{String,Any}("log_dir" => dir),
        "location" => Dict{String,Any}("latitude" => 0.0, "longitude" => 0.0, "elevation" => 0.0, "time_zone" => "UTC"),
    )
    engine = Engine(ProjectStore(dir, config, Dict{String,Any}()))
    register_app!(engine, "mon", MonApp)
    app = engine.apps["mon"].app
    entry = engine.apps["mon"]
    snapshot() = only(health_snapshot(engine)["apps"])
    run!(cb) = HA_Core._dispatch(app, cb, Dict{String,Any}())
    wait_for(f; t = 5.0) = timedwait(f, t) == :ok

    @testset "counters" begin
        @test snapshot()["status"] == "running"
        for cb in (mon_ok, mon_ok, mon_fail, mon_soft, mon_silent, mon_spawn)
            run!(cb)
        end
        @test wait_for(() -> snapshot()["run"] == 6)
        row = snapshot()
        @test (row["ok"], row["fail"], row["soft"], row["silent"], row["spawn"]) == (2, 1, 1, 1, 1)
        rows = Dict(r["name"] => r for r in health_snapshot(engine)["triggers"])
        @test rows["mon_ok"]["run"] == 2
        @test rows["mon_fail"]["fail"] == 1
        HA_Core._reset_daily!(engine)
        @test snapshot()["today"] == 0
        @test snapshot()["run"] == 6
    end

    @testset "step stop" begin
        before = snapshot()
        run!(mon_step_error)
        run!(mon_step_silent)
        @test wait_for(() -> snapshot()["run"] == before["run"] + 2)
        row = snapshot()
        @test (row["fail"] - before["fail"], row["silent"] - before["silent"]) == (1, 1)
    end

    @testset "hooks and command" begin
        got = Ref{Any}(nothing)
        register_health_hook!("test", (_, snap) -> got[] = snap)
        HA_Core._publish!(engine, true)
        @test got[]["live"] === true
        delete_health_hook!("test")
        got[] = nothing
        HA_Core._publish!(engine, false)
        @test got[] === nothing
        @test_logs (:error, r"unknown app")         health_command!(engine, "nope:restart")
                @test_logs (:error, r"Unknown health command") health_command!(engine, "mon:dance")
                @test health_command!(engine, "no colon") === nothing
    end

    @testset "restart on stalled app" begin
        starts = MON_STARTS[]
        entry.stats.ts_run = time()
        HA_Core._check_all!(engine)
        @test snapshot()["status"] == "running"
        sleep(0.7)
        @test_logs (:warn, r"stalled") match_mode = :any HA_Core._check_all!(engine)
        @test MON_STARTS[] == starts + 1
        @test snapshot()["status"] == "running"
        @test snapshot()["stopinfo"] == "lastrun_timeout"
        @test snapshot()["restarts"] == 1
        # backoff doubled: a second stall right away waits for the new delay
        @test entry.stats.delay == 2.0
        sleep(0.7)
        HA_Core._check_all!(engine)
        @test snapshot()["restarts"] == 1
        @test snapshot()["status"] == "restart_requested"
        sleep(1.4)
        HA_Core._check_all!(engine)
        @test snapshot()["restarts"] == 2
    end

    @testset "restart command" begin
        starts = MON_STARTS[]
        health_command!(engine, "mon:restart")
        @test MON_STARTS[] == starts + 1
        @test snapshot()["status"] == "running"
    end

    @testset "hung callback keeps the lock" begin
        app = engine.apps["mon"].app
        HA_Core._dispatch(app, mon_hang, Dict{String,Any}())
        sleep(0.3)
        starts = MON_STARTS[]
        @test_throws AppLockTimeout stop_app!(engine, "mon"; timeout = 0.2)
        @test engine.apps["mon"].app !== nothing
        sleep(0.7)
        entry.stats.ts_restart = 0.0
        @test_logs match_mode = :any (:error, r"Restart of app mon failed") HA_Core._check_all!(engine)
        @test snapshot()["status"] == "restart_failed"
        @test snapshot()["stopinfo"] == "lock_timeout"
        @test MON_STARTS[] == starts
    end

    # the hung callback ends after 5s; wait so the app can stop cleanly
    stop_app!(engine, "mon")
    @test snapshot()["status"] == "stopped"

    @testset "supervisor loop" begin
        engine.running = true
        task = Threads.@spawn HA_Core._health_loop(engine)
        @test wait_for(() -> isfile(joinpath(dir, "health.log")) && isfile(joinpath(dir, "heartbeat")))
        engine.running = false
        wait(task)
        @test !istaskfailed(task)
    end
end
