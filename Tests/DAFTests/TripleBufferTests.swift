import DAFEngine
import Foundation
import Testing

@Suite("Parameter triple buffer")
struct TripleBufferTests {
    @Test func readerAlwaysSeesCompleteParameterSets() {
        let tb = UnsafeMutablePointer<daf_triple>.allocate(capacity: 1)
        defer { tb.deallocate() }
        var initial = daf_params()
        daf_params_clear(&initial, 32)
        daf_triple_init(tb, &initial)
        let shared = UnsafeSendable(value: tb)
        let done = ManagedAtomicFlag()

        let writer = Thread {
            var p = daf_params()
            for gen in 1...200_000 {
                daf_params_clear(&p, 32)
                p.generation = UInt64(gen)
                for slot in 0..<8 {
                    for input in 0..<32 {
                        daf_params_set_gain(&p, UInt32(slot), UInt32(gen & 1), UInt32(input), Float(gen))
                    }
                }
                daf_triple_publish(shared.value, &p)
            }
            done.set()
        }
        writer.start()

        var torn = 0
        var lastGen: UInt64 = 0
        var regressions = 0
        while !done.isSet {
            let p = daf_triple_acquire(tb)!
            let gen = p.pointee.generation
            if gen < lastGen { regressions += 1 }
            lastGen = gen
            guard gen > 0 else { continue }
            let side = UInt32(gen & 1)
            for slot in 0..<8 {
                for input in 0..<32 where daf_params_get_gain(p, UInt32(slot), side, UInt32(input)) != Float(gen) {
                    torn += 1
                }
            }
        }
        #expect(torn == 0)
        #expect(regressions == 0)
        #expect(daf_triple_acquire(tb)!.pointee.generation == 200_000)
    }
}
