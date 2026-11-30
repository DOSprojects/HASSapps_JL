using Test

include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
using .HA_Core

@testset "Callback error logging" begin
    struct QuietError <: Exception end
    HA_Core.log_backtrace(::QuietError) = false
    bt = Base.StackTraces.StackTrace()
    @test HA_Core._logged_exception(ErrorException("x"), bt) isa Tuple
    @test HA_Core._logged_exception(QuietError(), bt) isa QuietError
end

@testset "Log size parsing" begin
    @test HA_Core._parse_size(1048576) == 1048576
    @test HA_Core._parse_size("1.2MB") == 1258291
    @test_throws ErrorException HA_Core._parse_size(-1)
end

@testset "File logger" begin
    dir = mktempdir()
    path = joinpath(dir, "sub", "t.log")
    log(logger, text) = Base.CoreLogging.with_logger(() -> @info(text), logger)
    logger = HA_Core._FileLogger(path, Base.CoreLogging.Info; source = "t")
    @test isfile(path)
    log(logger, "one")
    log(logger, "two")
    @test count(==('\n'), read(path, String)) == 2
    # a log cut down from outside while the logger exists must not get NUL bytes
    write(path, "kept\n")
    log(logger, "three")
    text = read(path, String)
    @test !occursin('\0', text) && startswith(text, "kept\n") && occursin("t: three", text)
    # a removed log is created again
    rm(path)
    log(logger, "four")
    @test occursin("t: four", read(path, String))
    close(logger)
    log(logger, "after close")
    @test !occursin("after close", read(path, String))

    @testset "rotation uses the size of the file" begin
        rpath = joinpath(dir, "r.log")
        rl = HA_Core._FileLogger(rpath, Base.CoreLogging.Info; max_size = 120, generations = 2)
        for i in 1:12
            log(rl, "message number $i")
        end
        @test isfile(rpath) && isfile(rpath * ".1") && isfile(rpath * ".2") && !isfile(rpath * ".3")
        @test all(filesize(f) <= 120 for f in (rpath, rpath * ".1", rpath * ".2"))
        # the size is read from disk: a file filled from outside rotates at the next message
        write(rpath, "x"^119)
        log(rl, "next")
        @test read(rpath * ".1", String) == "x"^119 && occursin("next", read(rpath, String))
        close(rl)
    end
end
