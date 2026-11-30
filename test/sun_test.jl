using Test
using Dates
isdefined(Main, :HA_Core) || include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core
include(joinpath(@__DIR__, "..", "base", "modules", "sun", "sun.jl"))
using .Sun

@testset "sun" begin
    @testset "sun_time" begin
        rise = sun_time(Date(2026, 6, 21), 50.85, 4.35, :sunrise)
        set = sun_time(Date(2026, 6, 21), 50.85, 4.35, :sunset)
        @test Time(rise) < Time(4, 0) && Time(rise) > Time(3, 0)
        @test Time(set) > Time(19, 0) && Time(set) < Time(20, 30)
        @test sun_time(Date(2026, 6, 21), 80.0, 0.0, :sunrise) === nothing
    end

    @testset "TrigSun as a wall-clock trigger" begin
        @test TrigSun(:sunrise) isa AbstractScheduledTrigger
        @test_throws ErrorException TrigSun(:noon)
        store = ProjectStore(
            mktempdir(),
            Dict{String,Any}(
                "engine" => Dict{String,Any}("app_dir" => "apps", "integration_dir" => "integrations", "module_dir" => "modules"),
                "logs" => Dict{String,Any}("log_dir" => mktempdir()),
                "location" => Dict("latitude" => 50.85, "longitude" => 4.35, "elevation" => 0.0, "time_zone" => "UTC"),
            ),
            Dict{String,Any}(),
        )
        from = DateTime(2026, 6, 21, 0, 0, 0)
        next = next_fire(TrigSun(:sunset), store, from)
        later = next_fire(TrigSun(:sunset, 10), store, from)
        @test next > from
        @test later - next == Minute(10)
        @test next_fire(TrigSun(:sunset), store, next + Second(1)) > next
    end
end
