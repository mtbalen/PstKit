import Foundation
@testable import PstKit
import Testing

@Suite struct CryptTests {
    @Test func tablesAreTheSpecsPermutations() {
        #expect(Set(Crypt.r).count == 256 && Set(Crypt.s).count == 256)
        // MS-PST 5.1 lists mpbbR from 65, 54, 19, 98 and mpbbI from 71, 241, 180, 230.
        #expect(Array(Crypt.r.prefix(4)) == [65, 54, 19, 98])
        #expect(Array(Crypt.i.prefix(4)) == [71, 241, 180, 230])
    }

    @Test func permuteRoundTrips() {
        let plain = (0..<1000).map { UInt8(truncatingIfNeeded: $0 * 7) }
        var bytes = plain
        Crypt.encodePermute(&bytes)
        #expect(bytes != plain)
        Crypt.decodePermute(&bytes)
        #expect(bytes == plain)
    }

    @Test(arguments: [UInt32(0), 4, 0x1234_5678, 0xFFFF_FFFF])
    func cyclicRoundTrips(_ key: UInt32) {
        let plain = (0..<70_000).map { UInt8(truncatingIfNeeded: $0 * 13 + 1) }
        var bytes = plain
        Crypt.encodeCyclic(&bytes, key: key)
        #expect(bytes != plain)
        Crypt.decodeCyclic(&bytes, key: key)
        #expect(bytes == plain)
    }

    @Test func cyclicDependsOnTheKey() {
        var a = [UInt8](repeating: 0, count: 16), b = a
        Crypt.encodeCyclic(&a, key: 4)
        Crypt.encodeCyclic(&b, key: 8)
        #expect(a != b)
    }
}
