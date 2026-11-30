using Test, Sockets
isdefined(Main, :HA_Core) || include(joinpath(@__DIR__, "..", "base", "core", "_core.jl"))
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

isdefined(Main, :Modbus) || include(joinpath(@__DIR__, "..", "base", "integrations", "modbus", "modbus.jl"))

include(joinpath(@__DIR__, "modbus_fake.jl"))

@testset "Modbus" begin
    port = 18502
    regs = Dict{Int,UInt16}(200 => 0x0010, 201 => 0xffff, 400 => 16000)
    behavior = Ref(:ok)
    writes = Any[]
    server, server_task = fake_modbus(port; regs, behavior, writes)
    try
        c = Modbus.Connection("127.0.0.1", port; timeout = 0.5, retries = 1, retry = 0.3)
        @test Modbus.counters(c) == (; retry = 0, reconn = 0) && c.sock === nothing

        @testset "read" begin
            @test Modbus.read_registers(c, 3, 200, 201) == UInt16[0x0010, 0xffff]
            @test Modbus.read_registers(c, 4, 400, 400) == UInt16[16000]
            s = StepBase.PipelineState(nothing)
            StepBase.section(s) do
                Modbus.StepModbus.read_buffer(; conn = c, fc = 3, first = 200, last = 201, state = s)
            end
            @test s.buffer == UInt8[0x00, 0x10, 0xff, 0xff] && s.bufferpos == 1
            s = StepBase.PipelineState(nothing)
            StepBase.section(s) do
                Modbus.StepModbus.read_buffer(; conn = c, fc = 3, first = 200, last = 201, state = s)
                StepBuffer.read_uint16(; state = s)
                StepBuffer.read_sint16(; state = s)
            end
            @test (s.stop, s.msg) == (StepBase.OK, "") && s.data == -1
            @test c.sock !== nothing
            row = only(filter(r -> r["name"] == "modbus:127.0.0.1:$port", HA_Core.link_snapshot()))
            @test row["state"] == "up" && row["n_ok"] > 0 && row["n_fail"] == 0
            @test_throws Modbus.ModbusError Modbus.read_registers(c, 5, 0, 1)
            @test_throws Modbus.ModbusError Modbus.read_registers(c, 3, 10, 9)
            @test_throws Modbus.ModbusError Modbus.read_registers(c, 3, 0, 200)
        end

        @testset "write" begin
            Modbus.write_registers(c, 400, 12000)
            @test regs[400] == 12000 && writes[end] == (400, UInt16[12000])
            Modbus.write_registers(c, 500, UInt16[1, 2, 3])
            @test writes[end] == (500, UInt16[1, 2, 3]) && regs[502] == 3
            Modbus.write_registers(c, 400, 1; queued = true)
            @test regs[400] == 12000                       # queued only
            Modbus.process_writes!(c)
            @test regs[400] == 1

            s = StepBase.PipelineState(7)
            Modbus.StepModbus.write_data(; conn = c, fc = 6, addr = 400, state = s)
            @test regs[400] == 7
            s = StepBase.PipelineState(UInt16[4, 5])
            Modbus.StepModbus.write_data(; conn = c, fc = 16, addr = 500, state = s)
            @test writes[end] == (500, UInt16[4, 5])
            for (fc, data) in ((6, UInt16[1]), (16, 1), (6, 70000), (3, 1))
                s = StepBase.PipelineState(data)
                StepBase.section(s) do
                    Modbus.StepModbus.write_data(; conn = c, fc, addr = 400, state = s, stoptype = StepBase.SILENT)
                end
                @test s.stop == StepBase.SILENT
            end
            @test regs[400] == 7
        end

        @testset "encode" begin
            @test Modbus.encode_value(5, "int16") == UInt16[5]
            @test Modbus.encode_value(-1, "int16") == UInt16[0xffff]
            @test Modbus.encode_value([1, 2], "uint16") == UInt16[1, 2]
            @test Modbus.encode_value(100000, "uint32") == UInt16[0x0001, 0x86a0]
            @test Modbus.encode_value(-2, "int32") == UInt16[0xffff, 0xfffe]
            @test Modbus.encode_value(1.0, "float32") == UInt16[0x3f80, 0x0000]
            @test_throws ArgumentError Modbus.encode_value(1, "int64")
        end

        @testset "failures" begin
            behavior[] = :exception
            @test_throws Modbus.ModbusError Modbus.read_registers(c, 3, 200, 200)
            st = Modbus.counters(c)
            @test st.retry == 2 && st.reconn == 1
            behavior[] = :ok
            err = try Modbus.read_registers(c, 3, 200, 200) catch e e end
            @test err isa Modbus.ModbusError && occursin("waiting", err.msg)        # backoff, no attempt
            sleep(0.4)
            @test Modbus.read_registers(c, 3, 200, 200) == UInt16[0x0010]            # recovered

            behavior[] = :silent
            t0 = time()
            @test_throws Modbus.ModbusError Modbus.read_registers(c, 3, 200, 200)
            @test time() - t0 < 2.5
            sleep(0.4)
            behavior[] = :drop
            @test_throws Modbus.ModbusError Modbus.read_registers(c, 3, 200, 200)
            sleep(0.4)
            poll = StepBase.PipelineState(nothing)
            StepBase.section(poll) do
                Modbus.StepModbus.read_buffer(; conn = c, fc = 3, first = 200, last = 200, state = poll)
            end
            @test poll.stop == StepBase.ERROR && occursin("Modbus poll failed fc=3 200..200", poll.msg)
            sleep(0.4)
            poll = StepBase.PipelineState(nothing)
            StepBase.section(poll) do
                Modbus.StepModbus.read_buffer(; conn = c, fc = 3, first = 200, last = 200, state = poll, stoptype = StepBase.SILENT)
            end
            @test poll.stop == StepBase.SILENT
            c.retry_at = 0.0                                                           # skip the grown backoff wait
            behavior[] = :ok
            Modbus.close!(c)
            @test c.sock === nothing
            @test Modbus.read_registers(c, 3, 200, 200) == UInt16[0x0010]            # reopens

            dead = Modbus.Connection("127.0.0.1", 18599; timeout = 0.5, retries = 0, retry = 0.1)
            @test_throws Modbus.ModbusError Modbus.read_registers(dead, 3, 0, 0)
            row = only(filter(r -> r["name"] == "modbus:127.0.0.1:18599", HA_Core.link_snapshot()))
            @test row["state"] == "down" && row["n_fail"] == 1 && row["n_reconnect"] == 1 && !isempty(row["last_error"])
            Modbus.write_registers(dead, 1, 1; queued = true)
            sleep(0.2)
            @test_logs (:error, r"Modbus write dropped") Modbus.process_writes!(dead)
            @test isempty(dead.queue)
            Modbus.close!(dead)
            @test !any(r -> r["name"] == "modbus:127.0.0.1:18599", HA_Core.link_snapshot())
        end

        @testset "stale answer and consecutive failures" begin
            behavior[] = :stale
            @test Modbus.read_registers(c, 3, 200, 200) == UInt16[0x0010]            # the extra frame is skipped
            two = Modbus.Connection("127.0.0.1", port; timeout = 0.5, retries = 0, retry = 0.3, fail_after = 2)
            behavior[] = :exception
            @test_throws Modbus.ModbusError Modbus.read_registers(two, 3, 200, 200)
            behavior[] = :ok
            @test Modbus.read_registers(two, 3, 200, 200) == UInt16[0x0010]          # one failed round does not block
            behavior[] = :exception
            @test_throws Modbus.ModbusError Modbus.read_registers(two, 3, 200, 200)
            @test_throws Modbus.ModbusError Modbus.read_registers(two, 3, 200, 200)
            behavior[] = :ok
            err = try Modbus.read_registers(two, 3, 200, 200) catch e e end
            @test err isa Modbus.ModbusError && occursin("waiting", err.msg)         # two rounds in a row failed
            Modbus.close!(two)
        end

        @test_throws ArgumentError Modbus.Connection("", 502)
        @test_throws ArgumentError Modbus.Connection("host", 70000)
        Modbus.close!(c)
    finally
        close(server)
        istaskdone(server_task) || schedule(server_task, InterruptException(); error = true)
    end
end
