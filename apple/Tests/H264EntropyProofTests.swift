import Foundation

@main
struct H264EntropyProofTests {
    static func main() {
        let sps = Data([0x67, 0x64, 0, 0x28, 0x80])
        let cavlc = Data([0x68, 0xd0]) // PPS 0, SPS 0, entropy_coding_mode_flag = 0
        let cabac = Data([0x68, 0xf0]) // PPS 0, SPS 0, entropy_coding_mode_flag = 1
        func avcc(_ nal: [UInt8]) -> Data { Data([0, 0, 0, UInt8(nal.count)] + nal) }
        let idr = avcc([0x65, 0xb8]) // first_mb 0, I slice, PPS 0
        func proof(_ sets: [Data], _ frame: Data) -> HostVideoEncoder.EntropyCodingProof {
            HostVideoEncoder.entropyCodingProof(parameterSets: sets, avcc: frame)
        }
        let a = proof([sps, cavlc], idr)
        precondition(a.status == "verified_idr_pps" && a.mode == "cavlc")
        precondition(a.pictureParameterSetID == 0 && a.sequenceParameterSetID == 0)
        precondition(proof([sps, cabac], idr).mode == "cabac")
        precondition(proof([cabac], idr).status == "missing_parameter_set")
        precondition(proof([sps, cabac, cabac], idr).status == "malformed_pps")
        precondition(proof([sps, Data([0x68])], idr).status == "malformed_pps")
        precondition(proof([sps, cabac], Data([0, 0, 0, 5, 0x65])).status == "malformed_avcc")
        precondition(proof([sps, cabac], avcc([0x65, 0])).status == "malformed_idr")
        precondition(proof([sps, cabac], avcc([0x41, 0xb8])).status == "non_idr_slice")
        precondition(proof([sps, cabac], avcc([0x06, 0x80])).status == "no_idr_slice")
        precondition(proof([sps, cabac], idr + avcc([0x65, 0xb4])).status == "multiple_slice_pps")
        setenv("EIGHTREMOTE_H264_ENTROPY", "cavlc", 1)
        #if DEBUG
        precondition(HostVideoEncoder.entropyCodingRequest(width: 3024, height: 1964) == "cavlc")
        #else
        precondition(HostVideoEncoder.entropyCodingRequest(width: 3024, height: 1964) == "auto")
        #endif
        precondition(HostVideoEncoder.entropyCodingRequest(width: 1920, height: 1080) == "auto")
        setenv("EIGHTREMOTE_H264_ENTROPY", "invalid", 1)
        precondition(HostVideoEncoder.entropyCodingRequest(width: 3024, height: 1964) == "auto")
        print("H264 entropy proof tests passed")
    }
}
