import Foundation
import SwiftBuild

extension SWBBuildRequest {
    /// Index preparation links host tools directly into Products. Normal install builds put
    /// symlinks there instead, so the two actions must have separate build arenas.
    ///
    /// - Parameter directory: Where to put the new arena.
    func withIndexBuildArena(in directory: URL) -> Self {
        var request = self
        request.parameters.arenaInfo = parameters.arenaInfo?.forIndexing(in: directory)
        request.configuredTargets = configuredTargets.map { target in
            var target = target
            if let parameters = target.parameters {
                target.parameters?.arenaInfo = parameters.arenaInfo?.forIndexing(in: directory)
            }
            return target
        }
        return request
    }
}

private extension SWBArenaInfo {
    func forIndexing(in directory: URL) -> Self {
        guard indexRegularBuildProductsPath == nil else { return self }
        var arena = self
        let buildDirectory = directory.appending(path: "Build")
        arena.indexRegularBuildProductsPath = buildProductsPath
        arena.indexRegularBuildIntermediatesPath = buildIntermediatesPath
        arena.buildProductsPath = buildDirectory.appending(path: "Products").path
        arena.buildIntermediatesPath = buildDirectory.appending(path: "Intermediates.noindex").path
        arena.pchPath = buildDirectory.appending(path: "Intermediates.noindex/PrecompiledHeaders").path
        arena.indexPCHPath = directory.appending(path: "PrecompiledHeaders").path
        return arena
    }
}
