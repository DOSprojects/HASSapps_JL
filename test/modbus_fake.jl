# Fake Modbus TCP device for tests: holding and input registers in `regs`, writes land in `regs` and `writes`.
# `behavior[]` is :ok, :drop (close without answer), :silent (no answer), :exception or :stale (an extra answer with another
# transaction identifier first).
using Sockets

function fake_modbus(port; regs = Dict{Int,UInt16}(), behavior = Ref(:ok), writes = Any[])
    server = listen(IPv4("127.0.0.1"), port)
    clients = TCPSocket[]
    task = @async try
        while isopen(server)
            sock = try
                accept(server)
            catch
                break
            end
            push!(clients, sock)
            @async try
                while isopen(sock)
                    head = read(sock, 7)
                    length(head) == 7 || break
                    n = Int(head[5]) << 8 | head[6]
                    pdu = read(sock, n - 1)
                    mode = behavior[]
                    mode == :drop && (close(sock); break)
                    mode == :silent && continue
                    fc = pdu[1]
                    resp = if mode == :exception
                        UInt8[fc | 0x80, 2]
                    elseif fc in (3, 4)
                        a = Int(pdu[2]) << 8 | pdu[3]
                        cnt = Int(pdu[4]) << 8 | pdu[5]
                        out = UInt8[fc, 2cnt]
                        for r in a:a+cnt-1
                            v = get(regs, r, 0x0000)
                            push!(out, v >> 8, v & 0xff)
                        end
                        out
                    elseif fc == 6
                        a = Int(pdu[2]) << 8 | pdu[3]
                        regs[a] = UInt16(pdu[4]) << 8 | pdu[5]
                        push!(writes, (a, [regs[a]]))
                        pdu
                    else
                        a = Int(pdu[2]) << 8 | pdu[3]
                        cnt = Int(pdu[4]) << 8 | pdu[5]
                        vals = UInt16[UInt16(pdu[7+2i]) << 8 | pdu[8+2i] for i in 0:cnt-1]
                        for (i, v) in enumerate(vals)
                            regs[a+i-1] = v
                        end
                        push!(writes, (a, vals))
                        UInt8[16, pdu[2], pdu[3], pdu[4], pdu[5]]
                    end
                    mode == :stale && write(sock, UInt8[head[1] ⊻ 0x80, head[2], 0, 0, 0, length(resp) + 1, head[7], resp...])
                    write(sock, UInt8[head[1], head[2], 0, 0, 0, length(resp) + 1, head[7], resp...])
                end
            catch
            end
        end
    finally
        for sock in clients
            isopen(sock) && close(sock)
        end
    end
    return server, task
end
