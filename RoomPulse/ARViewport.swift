import SwiftUI
import RealityKit
import ARKit

/// SwiftUI wrapper for the RealityKit ARView owned by ARLiDARManager.
struct ARViewport: UIViewRepresentable {
    let manager: ARLiDARManager

    func makeUIView(context: Context) -> ARView {
        return manager.arView
    }

    func updateUIView(_ uiView: ARView, context: Context) {}
}
