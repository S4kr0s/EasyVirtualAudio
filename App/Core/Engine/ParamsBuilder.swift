import DAFEngine
import Foundation

/// Turns the user's routing matrix into the engine's final linear gains.
public enum ParamsBuilder {
    public static func linear(dB: Double) -> Float {
        dB <= RoutingMatrix.minGainDB ? 0 : Float(pow(10, dB / 20))
    }

    /// Balance pan law: centre is unity on both sides (Discord averages L+R, so a centred voice
    /// keeps its level); panning attenuates the opposite side linearly to silence.
    public static func panGains(_ pan: Double) -> (left: Float, right: Float) {
        let p = Float(min(max(pan, -1), 1))
        return (p <= 0 ? 1 : 1 - p, p >= 0 ? 1 : 1 + p)
    }

    public static func build(
        matrix: RoutingMatrix, activeSlots: Set<Int>, inputCount: Int,
        monitoredSlots: Set<Int> = [], monitorGainDB: Double = 0
    ) -> daf_params {
        var params = daf_params()
        daf_params_clear(&params, UInt32(min(inputCount, Int(DAF_MAX_INPUTS))))
        for slot in activeSlots where slot >= 0 && slot < Int(DAF_SLOTS) {
            daf_params_set_slot_active(&params, UInt32(slot), 1)
        }
        for cell in matrix.cells where cell.enabled && activeSlots.contains(cell.slot) {
            guard cell.input >= 0 && cell.input < inputCount && cell.input < Int(DAF_MAX_INPUTS) else { continue }
            let master = matrix.master(slot: cell.slot)
            if master.muted { continue }
            let gain = linear(dB: cell.gainDB) * linear(dB: master.gainDB)
            if gain == 0 { continue }
            let (l, r) = panGains(cell.pan)
            let slot = UInt32(cell.slot), input = UInt32(cell.input)
            daf_params_set_gain(&params, slot, 0, input, daf_params_get_gain(&params, slot, 0, input) + gain * l)
            daf_params_set_gain(&params, slot, 1, input, daf_params_get_gain(&params, slot, 1, input) + gain * r)
        }
        var mask: UInt8 = 0
        for slot in monitoredSlots.intersection(activeSlots) where slot >= 0 && slot < Int(DAF_SLOTS) {
            mask |= 1 << UInt8(slot)
        }
        daf_params_set_monitor(&params, mask, linear(dB: monitorGainDB))
        return params
    }
}
