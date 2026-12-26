import AppKit
import Combine
import Foundation

@MainActor
final class IslandViewModel: ObservableObject {
    @Published var mode: IslandMode = .system
    @Published var nowPlaying = NowPlayingState()
    @Published var lyricText = "暂无歌词"
    @Published var bluetoothBanner: BluetoothBanner?
    @Published var powerBanner: PowerBanner?
    @Published var networkBanner: NetworkBanner?
    @Published var showDetails = false
    @Published var zoomProgress: CGFloat = 0
    @Published var cameraGap: CGFloat = 179
    @Published var barHeight: CGFloat = 32
    @Published var screenWidth: CGFloat = 1440
    @Published var hasCameraHousing = true
    @Published var isExpansionSettled = false
}
