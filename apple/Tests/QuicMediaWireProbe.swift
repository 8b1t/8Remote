import Foundation
func check(_ value: Bool) { precondition(value) }
func rejects(_ action: () throws -> Void) {
    do { try action(); preconditionFailure("Malformed input accepted") } catch {}
}
let control = DebugQuicMediaControl(kind: .hello, runID: Data(repeating: 1, count: 16),
    digest: Data(repeating: 2, count: 32), epoch: 1, ordinal: 0, counter: 10)
let encoded = try control.encode()
try check(encoded.count == 78 && (try DebugQuicMediaControl.decode(encoded)) == control)
let padded = Data([0xff]) + encoded
try check(DebugQuicMediaControl.decode(padded.dropFirst()) == control)
rejects { _ = try DebugQuicMediaControl.decode(encoded + Data([0])) }
rejects { _ = try DebugQuicMediaControl.decode(encoded.dropLast()) }
var unknown = encoded; unknown[5] = 99
rejects { _ = try DebugQuicMediaControl.decode(unknown) }
rejects { _ = try DebugQuicMediaControl(kind: .done, runID: Data(), digest: control.digest, epoch: 1, ordinal: 0, counter: 0).encode() }
rejects { _ = try DebugQuicMediaControl(kind: .done, runID: control.runID, digest: control.digest, epoch: 20001, ordinal: 0, counter: 0).encode() }
let key = VideoPacket(timestampUs: 1, width: 640, height: 480, isKeyframe: true,
                      parameterSets: [Data([0x67]), Data([0x68])], avcc: Data([0,0,0,1,0x65]))
let object = try DebugQuicMediaObject.encodeKeyframe(epoch: 1, packet: key)
try check(DebugQuicMediaObject.decodeKeyframe(object).epoch == 1)
try check(DebugQuicMediaObject.decodeKeyframe((Data([0]) + object).dropFirst()).packet.avcc == key.avcc)
rejects { _ = try DebugQuicMediaObject.decodeKeyframe(object + Data([0])) }
var noIDR = key; noIDR.avcc = Data([0,0,0,1,0x61])
rejects { _ = try DebugQuicMediaObject.encodeKeyframe(epoch: 1, packet: noIDR) }
var noPPS = key; noPPS.parameterSets = [Data([0x67])]
rejects { _ = try DebugQuicMediaObject.encodeKeyframe(epoch: 1, packet: noPPS) }
var dependent = noIDR; dependent.isKeyframe = false; dependent.parameterSets = []
try check(DebugQuicMediaObject.decodeDependent(dependent.encode()).avcc == dependent.avcc)
rejects { _ = try DebugQuicMediaObject.decodeDependent(key.encode()) }
var falseFlag = key; falseFlag.isKeyframe = false; falseFlag.parameterSets = []
rejects { _ = try DebugQuicMediaObject.decodeDependent(falseFlag.encode()) }
let id = try DebugQuicMediaObject.frameID(epoch: 20000, ordinal: 1799)
try check(DebugQuicMediaObject.parseFrameID(id).ordinal == 1799)
for invalid: UInt64 in [0, 1, UInt64(20001) << 32 | 1, UInt64(1) << 32 | 1800] {
    rejects { _ = try DebugQuicMediaObject.parseFrameID(invalid) }
}
print("PASS strict QUIC media control/object framing, sliced data, dependency flags and identities")

let ordinal600 = try DebugQuicMediaObject.frameID(epoch: 1, ordinal: 600)
try check(DebugQuicMediaObject.parseFrameID(ordinal600).ordinal == 600)
let maximumControl = DebugQuicMediaControl(kind: .watermark, runID: control.runID,
    digest: control.digest, epoch: 1, ordinal: 1799, counter: 0)
let maximumWire = try maximumControl.encode()
try check(DebugQuicMediaControl.decode(maximumWire).ordinal == 1799)
let decoded = DebugQuicMediaControl(kind: .decoded, runID: control.runID,
    digest: control.digest, epoch: 7, ordinal: 4, counter: 0)
try check(DebugQuicMediaControl.decode(decoded.encode()) == decoded)
rejects { _ = try DebugQuicMediaControl(kind: .watermark, runID: control.runID,
    digest: control.digest, epoch: 1, ordinal: 1800, counter: 0).encode() }
var oldVersion = encoded; oldVersion[4] = 1
rejects { _ = try DebugQuicMediaControl.decode(oldVersion) }
print("PASS control v2 and 1800-frame fixture ordinal boundaries")

let repairControl = DebugQuicMediaControl(kind: .repairDependent, runID: control.runID,
    digest: control.digest, epoch: 7, ordinal: 4, counter: 0)
try check(DebugQuicMediaControl.decode(repairControl.encode()) == repairControl)
let originalDependentBytes = try dependent.encode()
let repairWire = try DebugQuicDependentRepair.encode(epoch: 7, ordinal: 4, bytes: originalDependentBytes)
check(DebugQuicDependentRepair.matches(repairWire))
check(!DebugQuicDependentRepair.matches(object))
let repairRoundtrip = try DebugQuicDependentRepair.decode(repairWire)
check(repairRoundtrip.epoch == 7 && repairRoundtrip.ordinal == 4 && repairRoundtrip.bytes == originalDependentBytes)
try check(DebugQuicDependentRepair.decode((Data([0xff]) + repairWire).dropFirst()).bytes == originalDependentBytes)
rejects { _ = try DebugQuicDependentRepair.decode(repairWire.dropLast()) }
rejects { _ = try DebugQuicDependentRepair.decode(repairWire + Data([0])) }
var badRepairPrefix = repairWire; badRepairPrefix[4] = 2
rejects { _ = try DebugQuicDependentRepair.decode(badRepairPrefix) }
var badRepairLength = repairWire; badRepairLength[24] ^= 1
rejects { _ = try DebugQuicDependentRepair.decode(badRepairLength) }
for invalidIdentity: (UInt64, UInt64) in [(0, 1), (20001, 1), (1, 0), (1, 1800)] {
    rejects { _ = try DebugQuicDependentRepair.encode(epoch: invalidIdentity.0, ordinal: invalidIdentity.1, bytes: originalDependentBytes) }
}
var zeroRepairEpoch = repairWire
for i in 5..<13 { zeroRepairEpoch[i] = 0 }
rejects { _ = try DebugQuicDependentRepair.decode(zeroRepairEpoch) }
rejects { _ = try DebugQuicDependentRepair.encode(epoch: 1, ordinal: 1, bytes: Data()) }
rejects { _ = try DebugQuicDependentRepair.encode(epoch: 1, ordinal: 1, bytes: key.encode()) }
// Construct a valid dependent object at the exact payload limit, then one byte over.
var maximumDependent = dependent
let nalCount = DebugQuicDependentRepair.maximumBodyBytes - originalDependentBytes.count + 1
var maximumAVCC = Data(); maximumAVCC.appendBE(UInt32(nalCount))
maximumAVCC.append(0x61); maximumAVCC.append(Data(repeating: 0, count: nalCount - 1))
maximumDependent.avcc = maximumAVCC
let maximumDependentBytes = try maximumDependent.encode()
check(maximumDependentBytes.count == DebugQuicDependentRepair.maximumBodyBytes)
let maximumRepairWire = try DebugQuicDependentRepair.encode(epoch: 20000, ordinal: 1799, bytes: maximumDependentBytes)
check(maximumRepairWire.count < 65536)
try check(DebugQuicDependentRepair.decode(maximumRepairWire).bytes == maximumDependentBytes)
rejects { _ = try DebugQuicDependentRepair.encode(epoch: 1, ordinal: 1, bytes: maximumDependentBytes + Data([0])) }
rejects { _ = try DebugQuicDependentRepair.decode(maximumRepairWire + Data([0])) }
print("PASS bounded dependent repair control/status roundtrip, exact bytes, malformed framing and 32-KiB boundary")
