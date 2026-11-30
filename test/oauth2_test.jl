using Test, HTTP, JSON3

isdefined(Main, :OAuth) || include(joinpath(@__DIR__, "oauth2.jl"))

@testset "oauth2" begin
    port = 18130
    form(req) = Dict(HTTP.URIs.queryparams(String(req.body)))
    calls = Dict("refresh" => 0, "cc" => 0, "poll" => 0)
    server = HTTP.serve!("127.0.0.1", port) do req
        path = HTTP.URI(req.target).path
        f = form(req)
        if path == "/device"
            HTTP.Response(200; body = JSON3.write(Dict("device_code" => "dc", "user_code" => "ABCD", "verification_uri" => "http://x/verify", "expires_in" => 30, "interval" => 0)))
        elseif path == "/token" && f["grant_type"] == "client_credentials"
            calls["cc"] += 1
            HTTP.Response(200; body = JSON3.write(Dict("access_token" => "cc$(calls["cc"])", "expires_in" => 3600)))
        elseif path == "/token" && f["grant_type"] == "urn:ietf:params:oauth:grant-type:device_code"
            calls["poll"] += 1
            calls["poll"] < 3 ? HTTP.Response(400; body = JSON3.write(Dict("error" => "authorization_pending"))) :
            HTTP.Response(200; body = JSON3.write(Dict("access_token" => "a0", "refresh_token" => "r0", "expires_in" => 3600)))
        elseif path == "/token" && f["grant_type"] == "refresh_token"
            f["refresh_token"] == "bad" && return HTTP.Response(400; body = JSON3.write(Dict("error" => "invalid_grant", "error_description" => "revoked")))
            calls["refresh"] += 1
            HTTP.Response(200; body = JSON3.write(Dict("access_token" => "a$(calls["refresh"])", "refresh_token" => "r$(calls["refresh"])", "expires_in" => 3600)))
        else
            HTTP.Response(404)
        end
    end
    base = "http://127.0.0.1:$port"
    provider(; secret = "s") = OAuth.Provider(; token_url = "$base/token", device_url = "$base/device", client_id = "c", client_secret = secret, scopes = ["api", "offline_access"])
    dir = mktempdir()

    try
        @testset "client credentials" begin
            s = OAuth.Session(provider(), joinpath(dir, "cc.json"))
            OAuth.client_credentials!(s)
            @test OAuth.authorization(s) == "Bearer cc1"
            OAuth.invalidate!(s)
            @test OAuth.token!(s) == "cc2"
            @test OAuth.token!(s) == "cc2"
        end

        @testset "device flow, refresh and persistence" begin
            path = joinpath(dir, "dev.json")
            s = OAuth.Session(provider(), path)
            info = Ref{Any}(nothing)
            OAuth.device_login!(s; notify = i -> info[] = i, timeout = 20)
            @test info[].user_code == "ABCD"
            @test OAuth.token!(s) == "a0"
            OAuth.invalidate!(s)
            @test OAuth.token!(s) == "a1"
            saved = JSON3.read(read(path, String))
            @test saved.refresh_token == "r1"
            again = OAuth.Session(provider(), path)
            @test OAuth.token!(again) == "a1"
            @test !isfile(path * ".tmp")
        end

        @testset "errors" begin
            bad = joinpath(dir, "bad.json")
            write(bad, JSON3.write(Dict("access_token" => "", "refresh_token" => "bad", "expires_at" => 0)))
            s = OAuth.Session(provider(), bad)
            e = try
                OAuth.token!(s)
            catch err
                err
            end
            @test e isa OAuth.OAuthError && e.code == "invalid_grant"
            @test JSON3.read(read(bad, String)).refresh_token == "bad"
            fresh = OAuth.Session(provider(; secret = ""), joinpath(dir, "none.json"))
            @test_throws OAuth.OAuthError OAuth.token!(fresh)
        end
    finally
        close(server)
    end
end
