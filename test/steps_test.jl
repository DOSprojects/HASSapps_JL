using Test
for file in (
    "step_base.jl",
    "step_conversion.jl",
    "step_tolerance.jl",
    "step_regex.jl",
    "step_buffer.jl",
)
    include(joinpath(@__DIR__, "..", "base", "modules", "steps", file))
end
using .StepBase
using .StepConversion
using .StepTolerance
using .StepRegex
using .StepBuffer

# Run `f(s)` as one section on a fresh state and return the state.
function run_on(f, data; trig = "t", stop = nothing)
    s = PipelineState(data; trig)
    section(() -> f(s), s; stop)
    return s
end

# Data after the steps; fails the test when a step stops.
function result(f, data)
    s = run_on(f, data)
    s.stop == StepBase.OK || error("stopped: $(s.msg)")
    return s.data
end

@testset "Steps" begin
    @testset "conversion" begin
        @test result(s -> to_bool(; state = s), 0) === false
        @test result(s -> to_bool(; state = s), 2.5) === true
        @test result(s -> to_bool(; state = s), false) === false
        @test result(s -> to_bool(; state = s), "0") === false
        @test result(s -> to_bool(; state = s), " OFF ") === false
        @test result(s -> to_bool(; state = s), "On") === true
        @test run_on(s -> to_bool(; state = s), "maybe").stop == StepBase.ERROR
        @test run_on(s -> to_bool(; state = s), "").stop == StepBase.ERROR
        @test run_on(s -> to_bool(; state = s), NaN).stop == StepBase.ERROR
        @test run_on(s -> to_bool(; state = s), nothing; stop = StepBase.SOFT).stop == StepBase.SOFT
        @test result(s -> to_int(; state = s), "12") === 12
        @test result(s -> to_int(; state = s), 3.9) === 3
        @test result(s -> to_int(; state = s), true) === 1
        @test run_on(s -> to_int(; state = s), "1.5").stop == StepBase.ERROR
        @test run_on(s -> to_int(; state = s), 1e30).stop == StepBase.ERROR
        @test run_on(s -> to_int(; state = s), nothing; stop = StepBase.SOFT).stop == StepBase.SOFT
        @test result(s -> to_compass(; state = s), 0) == "N" &&
              result(s -> to_compass(; state = s), 350) == "N" &&
              result(s -> to_compass(; state = s), 90) == "E"
        @test result(s -> to_compass(; state = s), 225) == "SW" &&
              result(s -> to_compass(; state = s), 180) == "S"
        @test run_on(s -> to_compass(; state = s), "north").stop == StepBase.ERROR
        @test result(s -> to_float(; digits = 2, state = s), "3.14159") === 3.14
        @test result(s -> to_float(; digits = 0, state = s), 2) === 2.0
        @test run_on(s -> to_float(; digits = 1, state = s), "abc").stop == StepBase.ERROR
        @test result(s -> float_scale(; scale = 0.1, digits = 2, state = s), "123") === 12.3
        @test result(
            s -> float_o_scale(; offset1 = -32, scale = 5 / 9, offset2 = 0, digits = 1, state = s),
            212,
        ) === 100.0
        @test occursin(
            "value=\"abc\"",
            run_on(s -> float_scale(; scale = 2, digits = 1, state = s), "abc").msg,
        )
    end

    @testset "time" begin
        ts = result(s -> timestr_to_tstamp(; pattern = "yymmddHHMMSS", state = s), "240131235959")
        @test ts == 1706745599.0
        @test result(
            s -> timestr_to_tstamp(; pattern = "yymmddHHMMSS", offset = 3600, state = s),
            "240131235959",
        ) == ts - 3600
        @test result(s -> tstamp_to_timestr(; state = s), ts) == "2024-01-31T23:59:59+00:00"
        @test result(s -> tstamp_to_timestr(; offset = 3600, state = s), ts) ==
              "2024-02-01T00:59:59+01:00"
        @test result(s -> tstamp_to_timestr(; offset = -1800, state = s), ts) ==
              "2024-01-31T23:29:59-00:30"
        @test run_on(s -> timestr_to_tstamp(; pattern = "yymmddHHMMSS", state = s), "nonsense").stop ==
              StepBase.ERROR
        @test run_on(s -> tstamp_to_timestr(; state = s), nothing).stop == StepBase.ERROR
    end

    @testset "section" begin
        @test run_on(s -> to_int(; state = s, stoptype = StepBase.SILENT), "x").stop == StepBase.SILENT
        @test run_on(s -> to_int(; state = s), "x"; stop = StepBase.SILENT).stop == StepBase.SILENT
        @test run_on(s -> to_int(; state = s), "7"; stop = StepBase.SILENT).stop == StepBase.OK
        @test run_on(s -> error("boom"), 1; stop = StepBase.SILENT).stop == StepBase.ERROR   # other errors are no stops
        @test_throws StepBase.PipelineStop to_int(; state = PipelineState("x"))                 # a direct call throws the stop
        s = run_on(s -> error("boom"), 1)
        @test s.stop == StepBase.ERROR && occursin("boom", s.msg)
        s = run_on(s -> to_int(; state = s), "x")
        @test s.stop == StepBase.ERROR && occursin("conversion failed", s.msg)
        s.data = "7"
        section(() -> to_int(; state = s), s)
        @test s.stop == StepBase.OK && s.msg == ""                                          # reset at the start of a section
        @test section(() -> nothing, s) === nothing
    end

    @testset "section log" begin
        s = PipelineState("7"; trig = "t")
        @test_logs section(() -> to_int(; state = s), s; log = true)
        @test s.stop == StepBase.OK
        s = PipelineState("x"; trig = "x")
        @test_logs (:error, r"^x: ") section(() -> to_int(; state = s), s; log = true)
        s = PipelineState("x"; trig = "s")
        @test_logs (:info, r"^s: ") section(() -> to_int(; state = s, stoptype = StepBase.SOFT), s; log = true)
        s = PipelineState("x"; trig = "q")
        @test_logs section(() -> to_int(; state = s, stoptype = StepBase.SILENT), s; log = true)
    end

    @testset "in_tolerance" begin
        gate = in_tolerance(; tolerance = 1.0)
        s = run_on(st -> gate(st), 10.0; trig = "temp")
        @test s.stop == StepBase.SILENT && occursin("not confirmed", s.msg) && occursin("temp", s.msg)
        @test run_on(st -> gate(st), 10.5).stop == StepBase.OK                # within tolerance: confirmed
        s = run_on(st -> gate(st), 20.0)
        @test s.stop == StepBase.SILENT && occursin("outside tolerance", s.msg)
        @test run_on(st -> gate(st), 10.8).stop == StepBase.OK                # reference stayed at 10.5
        @test run_on(st -> in_tolerance(; tolerance = 0)(st), 123).stop == StepBase.OK   # disabled
        # before the first confirmation the reference follows rejected values
        g2 = in_tolerance(; tolerance = 1.0, stoptype = StepBase.SOFT)
        @test run_on(st -> g2(st), 10.0).stop == StepBase.SOFT
        @test run_on(st -> g2(st), 50.0).stop == StepBase.SOFT
        @test run_on(st -> g2(st), 50.5).stop == StepBase.OK
    end

    @testset "buffer and regex" begin
        text = "0-0:1.0.0(251002214330S)\n1-0:1.8.1(002304.161*kWh)\n1-0:31.7.0(001.97*A)\n0-1:24.2.3(251002214002S)(05347.848*m3)\n"
        buf(f) = result(st -> (init_buffer(; state = st); f(st)), text)
        bufrun(f) = run_on(st -> (init_buffer(; state = st); f(st)), text)
        s = PipelineState(Dict("a" => 1))
        init_buffer(; state = s)
        @test s.buffer == s.data && s.buffer !== s.data && s.bufferpos == 1
        @test buf(st -> int_re(; pattern = r"1-0:31.7.0\((\d{3})\.", state = st)) === 1
        @test buf(st -> float_re(; pattern = r"1-0:1.8.1\((\d{6}\.\d{3})\*kWh\)", digits = 1, state = st)) === 2304.2
        @test buf(st -> tstamp_re(; pattern = r"0-0:1.0.0\((\d{12})[SW]\)", state = st)) === 1759441410
        @test buf(st -> tstamp_re(; pattern = r"0-0:1.0.0\((\d{12})[SW]\)", parse = t -> 7, state = st)) === 7
        @test buf(st -> float_and_tstamp_re(;
            pattern = r"0-1:24.2.3\((\d{12})[SW]\)\(([\d.]+)\*m3\)", digits = 3, state = st,
        )) == Dict("t" => 1759441202, "v" => 5347.848)
        s = bufrun(st -> int_re(; pattern = r"9-9:9\((\d+)\)", state = st))
        @test s.stop == StepBase.ERROR && occursin("no match", s.msg) && occursin("9-9:9", s.msg)
        @test bufrun(st -> int_re(; pattern = r"9-9:9\((\d+)\)", stoptype = StepBase.SILENT, state = st)).stop ==
              StepBase.SILENT
        @test occursin("missing capture group(1)", bufrun(st -> int_re(; pattern = r"1-0:31", state = st)).msg)
        @test occursin(
            "missing capture group(2)",
            bufrun(st -> float_and_tstamp_re(; pattern = r"1-0:31(.)", digits = 1, state = st)).msg,
        )
        @test occursin(
            "conversion failed",
            run_on(st -> (st.buffer = "x1.5y"; int_re(; pattern = r"x(\d\.\d)y", state = st)), 0).msg,
        )
        @test occursin(
            "conversion failed",
            run_on(st -> (st.buffer = "99-99"; tstamp_re(; pattern = r"(\d\d-\d\d)", state = st)), 0).msg,
        )
        @test occursin("needs a text buffer", run_on(st -> int_re(; pattern = r"a", state = st), 5).msg)
        @test buf(st -> custom_re(; pattern = r"1-0:31.7.0\(([\d.]+)\*A\)", parse = x -> 2 * Base.parse(Float64, x), state = st)) === 3.94
        @test buf(st -> custom_re(; pattern = r"0-1:24.2.3\((\d+)[SW]\)\(([\d.]+)", groups = 2, parse = (a, b) -> (a, b), state = st)) ==
              ("251002214002", "05347.848")
        s = bufrun(st -> custom_re(; pattern = r"1-0:31.7.0\(([\d.]+)", parse = x -> error("bad"), state = st))
        @test s.stop == StepBase.ERROR && occursin("conversion failed", s.msg) && occursin("bad", s.msg)
        @test occursin("no match", bufrun(st -> custom_re(; pattern = r"9-9:9\((\d+)\)", parse = identity, state = st)).msg)
        d = Dict("a" => 1, "n" => nothing)
        @test result(st -> dict_get(; key = "a", state = st), d) === 1                  # no buffer: the data dictionary
        @test result(st -> (init_buffer(; state = st); st.data = "x"; dict_get(; key = "a", state = st)), d) === 1   # the buffer dictionary wins
        s = run_on(st -> dict_get(; key = "b", state = st), d)
        @test s.stop == StepBase.ERROR && occursin("Key b not found", s.msg)
        @test run_on(st -> dict_get(; key = "b", stoptype = StepBase.SILENT, state = st), d).stop == StepBase.SILENT
        @test run_on(st -> dict_get(; key = "n", state = st), d).stop == StepBase.SILENT   # null value
        @test run_on(st -> dict_get(; key = "a", state = st), 5).stop == StepBase.ERROR    # no dictionary
    end

    @testset "byte steps" begin
        bytes = UInt8[0xff, 0xfe, 0x00, 0x01, 0x86, 0xa0, 0xff, 0xff, 0xff, 0x38, 0x12]
        function at(f)
            st = PipelineState(nothing)
            st.buffer, st.bufferpos = bytes, 1
            section(() -> f(st), st)
            return st
        end
        s = at(st -> read_sint16(; state = st))
        @test s.data === -2 && s.bufferpos == 3
        @test at(st -> read_uint16(; state = st)).data === 65534
        @test at(st -> (move_buffer_pos(; n = 2, state = st); read_uint32(; state = st))).data == 100000
        @test at(st -> (move_buffer_pos(; n = 6, state = st); read_sint32(; state = st))).data == -200
        @test at(st -> read_sint16_scale(; scale = 0.001, digits = 3, state = st)).data === -0.002
        @test at(st -> (move_buffer_pos(; n = 2, state = st); read_uint16_scale(; scale = 0.5, digits = 1, state = st))).data === 0.5
        @test at(st -> (move_buffer_pos(; n = 2, state = st); read_uint32_scale(; scale = 0.001, digits = 3, state = st))).data === 100.0
        @test at(st -> (move_buffer_pos(; n = 6, state = st); read_sint32_scale(; scale = 0.001, digits = 3, state = st))).data === -0.2
        @test at(st -> (set_buffer_pos(; pos = 3, state = st); read_uint16(; state = st))).data == 1
        s = at(st -> (move_buffer_pos(; n = 9, state = st); read_uint32(; state = st)))
        @test s.stop == StepBase.ERROR && occursin("position 10", s.msg)
        @test run_on(st -> read_uint16(; state = st), nothing).stop == StepBase.ERROR      # no byte buffer
        @test run_on(st -> read_uint16(; state = st, stoptype = StepBase.SILENT), nothing).stop == StepBase.SILENT
    end

    @testset "payload" begin
        s = run_on(st -> error("boom"), 1)
        @test s.stop == StepBase.ERROR && occursin("boom", s.msg)
        d = Dict("a" => [1])
        s = PipelineState(d)
        section(() -> push!(s.data["a"], 2), s)
        @test s.stop == StepBase.OK && d["a"] == [1]                                      # payload is copied
    end
end
