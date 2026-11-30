using Test

@testset "Device configuration" begin
    source = read(joinpath(@__DIR__, "..", "project", "apps", "a_device", "devices.jl"), String)
    base = read(joinpath(@__DIR__, "..", "base", "integrations", "device", "device.jl"), String)
    rf = read(joinpath(@__DIR__, "..", "base", "integrations", "device", "rf_device.jl"), String)
    modbus = read(joinpath(@__DIR__, "..", "base", "integrations", "device", "modbus_device.jl"), String)
    @test occursin("DeviceBase", base)
    @test occursin("DeviceRF", rf)
    @test occursin("DeviceModbus", modbus)
    @test occursin("AppDevices", source)
    @test occursin("dev_vijverpomp", source)
    @test occursin("dev_vijverlamp", source)
    @test occursin("dev_vijverlucht", source)
    @test occursin("on_controller_update", source)
end
