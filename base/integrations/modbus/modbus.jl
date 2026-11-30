"""
Modbus TCP client for apps, as plain functions and as pipeline input.

Self-contained apart from the `Step*` modules: it needs no engine and keeps no module state, so it is load-only and has no startup
hook. An app owns one [`Connection`](@ref) per device: it creates the connection in `initialize!` and calls `close!` in
`terminate!`. The connection opens its socket when it is first used, so an unreachable device never blocks the start.

A request that fails closes the socket and is tried again on a new connection, up to `retries` extra times, `retry_delay`
seconds apart. When `fail_after` rounds in a row failed on all attempts, the link counts as down: the connection waits
`retry` seconds before it tries again, and until then every request fails at once. Every further failed round doubles that
wait up to `retry_max`. The wait starts again at `retry` after the link has worked for `retry_stable` seconds (`0` = after
one successful request). A failed round before the link is down only fails its own request, so one bad answer of the
device does not stop the other polls. An answer with another transaction identifier, such as a late
answer of an earlier request, is skipped.
`StepModbus.read_buffer` packs the registers of a read as big-endian bytes in the buffer of a run, ready for the byte steps of `StepBuffer`
(`read_sint16`, `read_uint32_scale`, `move_buffer_pos`, ...). A write is sent at once and a failed write throws. A write with `queued=true` goes through a queue instead, is tried again at the
next [`process_writes!`](@ref) and is dropped after `retries` failed attempts.

Keep `timeout * (retries + 1)` short enough for a poll: a request can wait that long.

# Usage
```julia
conn = Modbus.Connection("192.168.0.145", 502; device_id = 1)
state = StepBase.PipelineState(nothing)
Modbus.StepModbus.read_buffer(; conn, fc = 3, first = 200, last = 216, state)   # registers 200..216, function code 3
Modbus.write_registers(conn, 400, 16000)                             # write one holding register
Modbus.counters(conn)                                                 # (; retry, reconn)
Modbus.close!(conn)
```

# Types
- `ModbusError`: exception for a failed request, a refused request or an invalid answer.
- `Connection`: connection settings, socket, counters and write queue of one device.

# Functions
- `read_registers`: read a register range as a `Vector{UInt16}`. `StepModbus.read_buffer`: the same as a step that puts big-endian bytes in the run buffer. `StepModbus.write_data`: write the run `data` to a register.
- `write_registers`: write one value (function code 6) or a vector (function code 16) at once, or queue it with `queued=true`. `process_writes!`: send the queue.
- `encode_value`: convert values to register words. `counters`: retry and reconnect counts for the app health. `close!`: close the socket.
- `_request`, `_exchange`, `_attempt`, `_open!`, `_drop!`: internal transport helpers.
"""
module Modbus

using Sockets

import ..StepBase, ..StepConversion, ..StepTolerance, ..StepRegex, ..StepBuffer
import ..HA_Core
export ModbusError, Connection, write_coil

# =============================================================================
# CONNECTION
# =============================================================================

"Exception for a failed Modbus request, an exception answer of the device or an invalid answer."
struct ModbusError <: Exception
    msg::String
end
Base.showerror(io::IO, e::ModbusError) = print(io, "ModbusError: ", e.msg)

"""
One queued write.

# Fields
- `addr::Int`: first register address.
- `value::Union{Int,Vector{UInt16}}`: single register value (function code 6) or register words (function code 16).
- `tries::Int`: failed attempts so far.
"""
mutable struct _Write
    addr::Int
    value::Union{Int,Vector{UInt16}}
    tries::Int
end

"""
Connection to one Modbus TCP device. The socket is opened on first use and closed again after a failed request.

# Fields
- `host::String`: host name or IP address of the device.
- `port::Int`: TCP port.
- `device_id::Int`: unit identifier of the device.
- `timeout::Float64`: seconds to wait for a connect or an answer.
- `retries::Int`: extra attempts after a failed request, also the number of attempts of a queued write.
- `retry::Float64`: seconds to wait when the link is down; doubles per further failed round (see `backoff`).
- `retry_stable::Float64`: seconds the link must work before the wait starts again at `retry`.
- `backoff::HA_Core.BackoffUtil.Backoff`: wait policy between failed rounds, from `retry` up to `retry_max`.
- `retry_delay::Float64`: seconds to wait between the attempts of one request.
- `fail_after::Int`: consecutive failed rounds before the link counts as down.
- `reconnect_each_request::Bool`: close a successful socket so the next request opens a fresh connection.
- `sock::Union{TCPSocket,Nothing}`: open socket or `nothing`.
- `tid::UInt16`: transaction identifier of the last request.
- `retry_at::Float64`: time before which requests fail at once.
- `n_retries::Int`: failed attempts since the start.
- `n_reconnect::Int`: rounds that failed on all attempts since the start.
- `fails::Int`: consecutive failed rounds.
- `up_since::Float64`: time of the first successful request after the link was down; 0 = not set.
- `queue::Vector{_Write}`: writes that wait for [`process_writes!`](@ref).
- `lock::ReentrantLock`: serialises the requests and protects all fields above.
"""
mutable struct Connection
    host::String
    port::Int
    device_id::Int
    timeout::Float64
    retries::Int
    retry::Float64
    retry_stable::Float64
    backoff::HA_Core.BackoffUtil.Backoff
    retry_delay::Float64
    fail_after::Int
    reconnect_each_request::Bool
    sock::Union{TCPSocket,Nothing}
    tid::UInt16
    retry_at::Float64
    n_retries::Int
    n_reconnect::Int
    fails::Int
    up_since::Float64
    queue::Vector{_Write}
    lock::ReentrantLock
end

"""
Create the connection to a device; nothing is sent before the first request.

# Arguments
- `host::AbstractString`: host name or IP address.
- `port::Integer`: TCP port, default `502`.

# Keywords
- `device_id::Integer`: unit identifier, default `1`.
- `timeout::Real`: seconds to wait for a connect or an answer, default `2`.
- `retries::Integer`: extra attempts after a failed request, default `2`.
- `retry::Real`: seconds to wait when the link is down, default `10`; doubles per further failed round.
- `retry_max::Real`: largest wait in seconds, default `120` (at least `retry`).
- `retry_stable::Real`: seconds the link must work before the wait starts again at `retry`, default `0`.
- `retry_delay::Real`: seconds between the attempts of one request, default `0`.
- `fail_after::Integer`: consecutive failed rounds before the link counts as down, default `1`.
- `reconnect_each_request::Bool`: open a fresh connection per request and never wait, default `false`.
"""
function Connection(host::AbstractString, port::Integer = 502; device_id::Integer = 1, timeout::Real = 2, retries::Integer = 2, retry::Real = 10, retry_max::Real = 120, retry_stable::Real = 0, retry_delay::Real = 0, fail_after::Integer = 1, reconnect_each_request::Bool = false)
    isempty(host) && throw(ArgumentError("Modbus needs a host"))
    0 < port < 65536 || throw(ArgumentError("Modbus port $port is invalid"))
    retry_delay >= 0 || throw(ArgumentError("Modbus retry_delay must not be negative"))
    retry_stable >= 0 || throw(ArgumentError("Modbus retry_stable must not be negative"))
    fail_after >= 1 || throw(ArgumentError("Modbus fail_after must be at least 1"))
    return Connection(String(host), Int(port), Int(device_id), Float64(timeout), Int(retries), Float64(retry), Float64(retry_stable), HA_Core.BackoffUtil.Backoff(; initial = retry, max = max(retry_max, retry), jitter = 0), Float64(retry_delay), Int(fail_after), reconnect_each_request, nothing, 0x0000, 0.0, 0, 0, 0, 0.0, _Write[], ReentrantLock())
end

# =============================================================================
# TRANSPORT
# =============================================================================

"Close the socket without waiting; the caller holds the lock."
function _drop!(c::Connection)
    sock = c.sock
    c.sock = nothing
    sock === nothing || close(sock)
    return nothing
end

"Name of the link of a connection in the link health."
_link_name(c::Connection) = string("modbus:", c.host, ":", c.port)

"Close the socket of the connection and forget its link."
function close!(c::Connection)
    lock(c.lock) do
        _drop!(c)
    end
    HA_Core.link_remove!(_link_name(c))
    return nothing
end

"Open the socket when it is closed; the connect fails after `timeout` seconds."
function _open!(c::Connection)
    c.sock === nothing || return nothing
    sock = TCPSocket()
    timer = Timer(_ -> close(sock), c.timeout)
    try
        Sockets.connect!(sock, getaddrinfo(c.host), c.port)
        Sockets.wait_connected(sock)
    catch e
        close(sock)
        throw(ModbusError("cannot connect to $(c.host):$(c.port): $(e isa Exception ? sprint(showerror, e) : e)"))
    finally
        close(timer)
    end
    c.sock = sock
    return nothing
end

"Send one PDU and return the PDU of the answer; a read that takes longer than `timeout` seconds closes the socket and fails. Frames with another transaction identifier are skipped."
function _exchange(c::Connection, pdu::Vector{UInt8})
    sock = c.sock::TCPSocket
    c.tid += 0x0001
    req = UInt8[c.tid >> 8, c.tid & 0xff, 0, 0, 0, length(pdu) + 1, c.device_id, pdu...]
    timer = Timer(_ -> close(sock), c.timeout)
    try
        write(sock, req)
        while true
            head = read(sock, 7)
            length(head) == 7 || throw(ModbusError("connection closed by the device"))
            n = Int(head[5]) << 8 | head[6]
            n >= 2 || throw(ModbusError("answer too short"))
            body = read(sock, n - 1)
            length(body) == n - 1 || throw(ModbusError("connection closed by the device"))
            (UInt16(head[1]) << 8 | head[2]) == c.tid && return body
        end
    catch e
        e isa ModbusError && rethrow()
        throw(ModbusError("no answer: $(sprint(showerror, e))"))
    finally
        close(timer)
    end
end

"One attempt: open when needed, exchange and check the exception answer and the function code; returns the answer body."
function _attempt(c::Connection, pdu::Vector{UInt8})
    _open!(c)
    body = _exchange(c, pdu)
    if body[1] == pdu[1] | 0x80
        throw(ModbusError("device answered exception code $(length(body) > 1 ? body[2] : 0) to function $(pdu[1])"))
    end
    body[1] == pdu[1] || throw(ModbusError("unexpected function code $(body[1]) in the answer"))
    return body
end

"""
Send one request with `retries` extra attempts, `retry_delay` apart; every failed attempt closes the socket and counts as a retry.
A round that fails on all attempts counts as one failure; from `fail_after` failures in a row the link counts as down and the
connection waits, doubling per failed round up to `retry_max`, and requests fail at once meanwhile.

# Arguments
- `c::Connection`: the connection.
- `pdu::Vector{UInt8}`: request without the Modbus header.

# Keywords
- `attempts::Union{Nothing,Base.RefValue{Int}}=nothing`: receives the number of attempts made, also when the request fails; `0` when it failed before the first attempt.

# Returns
The answer body.
"""
function _request(c::Connection, pdu::Vector{UInt8}; attempts::Union{Nothing,Base.RefValue{Int}} = nothing)
    link = _link_name(c)
    lock(c.lock) do
        now = time()
        if now < c.retry_at
            HA_Core.link_state!(link, :backoff)
            throw(ModbusError("waiting $(round(c.retry_at - now; digits = 1)) s before the next connection attempt"))
        end
        last = nothing
        for attempt in 0:c.retries
            attempts === nothing || (attempts[] = attempt + 1)
            try
                body = _attempt(c, pdu)
                c.fails = 0
                HA_Core.link_ok!(link)
                if c.backoff.failures > 0
                    t = time()
                    c.up_since == 0 && (c.up_since = t)
                    if t - c.up_since >= c.retry_stable
                        HA_Core.BackoffUtil.reset_backoff!(c.backoff)
                        c.up_since = 0.0
                    end
                end
                c.reconnect_each_request && _drop!(c)
                return body
            catch e
                e isa ModbusError || rethrow()
                last = e
                c.n_retries += 1
                _drop!(c)
                attempt < c.retries && c.retry_delay > 0 && sleep(c.retry_delay)
            end
        end
        c.n_reconnect += 1
        HA_Core.link_reconnect!(link)
        HA_Core.link_fail!(link, last.msg)
        if c.reconnect_each_request
            c.retry_at = 0.0
            throw(last)
        end
        c.fails += 1
        c.up_since = 0.0
        c.fails >= c.fail_after && (c.retry_at = time() + HA_Core.BackoffUtil.next_delay!(c.backoff))
        throw(last)
    end
end

# =============================================================================
# READ AND WRITE
# =============================================================================

"""
Read the registers `first` to `last` (both included) of the device.

# Arguments
- `c::Connection`: connection to the device.
- `fc::Integer`: function code, `3` holding registers or `4` input registers.
- `first::Integer`, `last::Integer`: first and last register address.

# Keywords
- `attempts::Union{Nothing,Base.RefValue{Int}}=nothing`: receives the number of attempts made, also when the read fails, see `_request`.

# Returns
- `Vector{UInt16}`: the register values.
"""
function read_registers(c::Connection, fc::Integer, first::Integer, last::Integer; attempts::Union{Nothing,Base.RefValue{Int}} = nothing)
    fc in (3, 4) || throw(ModbusError("invalid function code $fc"))
    count = last - first + 1
    1 <= count <= 125 || throw(ModbusError("invalid register range $first..$last"))
    0 <= first <= 0xffff || throw(ModbusError("invalid register address $first"))
    body = _request(c, UInt8[fc, first >> 8, first & 0xff, count >> 8, count & 0xff]; attempts)
    length(body) == 2 + 2count && body[2] == 2count || throw(ModbusError("answer has the wrong length for $count registers"))
    return UInt16[UInt16(body[1+2i]) << 8 | body[2+2i] for i in 1:count]
end

"""
Convert values to register words.

# Arguments
- `value`: one number or a vector of numbers.
- `datatype::AbstractString`: `"int16"`, `"uint16"`, `"int32"`, `"uint32"` or `"float32"`; 32-bit values take two words, high word first.

# Returns
- `Vector{UInt16}`: the register words.
"""
function encode_value(value, datatype::AbstractString)
    values = value isa AbstractVector ? value : [value]
    words = UInt16[]
    for v in values
        if datatype == "int16"
            push!(words, reinterpret(UInt16, Int16(v)))
        elseif datatype == "uint16"
            push!(words, UInt16(v))
        elseif datatype in ("int32", "uint32", "float32")
            raw = datatype == "int32" ? reinterpret(UInt32, Int32(v)) : datatype == "uint32" ? UInt32(v) : reinterpret(UInt32, Float32(v))
            push!(words, UInt16(raw >> 16), UInt16(raw & 0xffff))
        else
            throw(ArgumentError("unsupported data type for write: $datatype"))
        end
    end
    return words
end

"""
Write one register (an integer, function code 6) or several registers (a vector of words, function code 16). The write is sent at once
and a failed write throws a [`ModbusError`](@ref). With `queued=true` the write is only queued and [`process_writes!`](@ref) sends it
later.

# Arguments
- `c::Connection`: connection to the device.
- `addr::Integer`: first register address.
- `value`: an integer or a `Vector{UInt16}`, see [`encode_value`](@ref).

# Keywords
- `queued::Bool=false`: queue the write instead of sending it at once; a failed write is tried again and dropped with an error in the log after `retries` attempts.
"""
function write_registers(c::Connection, addr::Integer, value::Union{Integer,Vector{UInt16}}; queued::Bool = false)
    item = _Write(Int(addr), value isa Integer ? Int(value) : value, 0)
    if queued
        lock(c.lock) do
            push!(c.queue, item)
        end
    else
        lock(c.lock) do
            _write(c, item)
        end
    end
    return nothing
end

"Write one Modbus coil with function code 5; `force=true` sends it immediately."
function write_coil(c::Connection, addr::Integer, value::Bool; force::Bool = false)
    0 <= addr <= 0xffff || throw(ModbusError("invalid coil address $addr"))
    force || throw(ArgumentError("coil writes require force=true"))
    lock(c.lock) do
        body = _request(c, UInt8[5, addr >> 8, addr & 0xff, value ? 0xff : 0x00, value ? 0x00 : 0x00])
        length(body) == 5 || throw(ModbusError("answer to the coil write has the wrong length"))
    end
    return nothing
end

"Send one queued write."
function _write(c::Connection, w::_Write)
    a = w.addr
    if w.value isa Integer
        v = w.value
        body = _request(c, UInt8[6, a >> 8, a & 0xff, (v >> 8) & 0xff, v & 0xff])
        length(body) == 5 || throw(ModbusError("answer to the write has the wrong length"))
    else
        n = length(w.value)
        pdu = UInt8[16, a >> 8, a & 0xff, n >> 8, n & 0xff, 2n]
        for word in w.value
            push!(pdu, word >> 8, word & 0xff)
        end
        body = _request(c, pdu)
        length(body) == 5 || throw(ModbusError("answer to the write has the wrong length"))
    end
    return nothing
end

"""
Send the queued writes in order. A failed write stays in the queue for the next call and is dropped, with an error in the
log, after `retries` failed attempts (at least one).
"""
function process_writes!(c::Connection)
    pending = lock(c.lock) do
        items = copy(c.queue)
        empty!(c.queue)
        items
    end
    keep = _Write[]
    for w in pending
        try
            _write(c, w)
        catch e
            e isa ModbusError || rethrow()
            w.tries += 1
            if w.tries < max(c.retries, 1)
                push!(keep, w)
            else
                @error "Modbus write dropped" addr = w.addr value = w.value reason = e.msg
            end
        end
    end
    isempty(keep) || lock(c.lock) do
        prepend!(c.queue, keep)
    end
    return nothing
end

"Retry and reconnect counters without taking the lock, so the health loop never waits for a running request."
counters(c::Connection) = (; retry = c.n_retries, reconn = c.n_reconnect)

include("step_modbus.jl")

end # module Modbus
