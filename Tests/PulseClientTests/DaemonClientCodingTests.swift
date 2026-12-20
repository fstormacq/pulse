import Testing
import PulseClient
import PulseProtocol

@Test
func setChargeLimitRequestRoundTrip() throws {
    let request = SetChargeLimitRequestDTO(limit: "80", forceDischarge: true)
    let data = try PulseXPCCoding.encode(request)
    #expect(try PulseXPCCoding.decode(SetChargeLimitRequestDTO.self, from: data) == request)
    #expect(String(data: data, encoding: .utf8) == #"{"forceDischarge":true,"limit":"80"}"#)
}

@Test
func setChargeLimitRequestOmitsNilForceDischarge() throws {
    let request = SetChargeLimitRequestDTO(limit: "hold")
    let data = try PulseXPCCoding.encode(request)
    #expect(try PulseXPCCoding.decode(SetChargeLimitRequestDTO.self, from: data) == request)
    #expect(String(data: data, encoding: .utf8) == #"{"limit":"hold"}"#)
}

@Test
func setFanManualRequestRoundTrip() throws {
    let request = SetFanManualRequestDTO(index: 1, rpm: 3200, force: true)
    let data = try PulseXPCCoding.encode(request)
    #expect(try PulseXPCCoding.decode(SetFanManualRequestDTO.self, from: data) == request)
    #expect(String(data: data, encoding: .utf8) == #"{"force":true,"index":1,"rpm":3200}"#)
}
