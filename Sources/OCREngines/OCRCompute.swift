import CoreML

/// Where the engines run their models. They run on the CPU once an engine has crashed MacPopup while loading, and
/// in the iOS app's continuous mode, which reads while the app is in the background: there iOS doesn't let apps use the
/// GPU, and the Neural Engine stalled or failed while a game was in front. Models loaded before a change keep their
/// units until they're unloaded.
public enum OCRCompute {
    nonisolated(unsafe) public static var cpuOnly = false
    /// For comparing the units' speed and energy (ocr-cli read --units, --line-units): where the models that usually run
    /// on the GPU (the detectors, Screen AI's recognizers) run instead, and the line recognizers that usually run on the
    /// CPU. `cpuOnly` still wins.
    nonisolated(unsafe) public static var unitsOverride: MLComputeUnits?
    nonisolated(unsafe) public static var lineUnitsOverride: MLComputeUnits?

    static func units(_ preferred: MLComputeUnits) -> MLComputeUnits {
        cpuOnly ? .cpuOnly : unitsOverride ?? preferred
    }

    static func lineUnits(_ preferred: MLComputeUnits = .cpuOnly) -> MLComputeUnits {
        cpuOnly ? .cpuOnly : lineUnitsOverride ?? preferred
    }

    /// The units named gpu, ane, cpu or all.
    public static func units(named name: String) -> MLComputeUnits? {
        ["gpu": .cpuAndGPU, "ane": .cpuAndNeuralEngine, "cpu": .cpuOnly, "all": .all][name]
    }
}
