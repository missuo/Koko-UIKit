import SwiftUI
import WidgetKit

// The only SwiftUI in Koko: ActivityKit has no UIKit API.
@main
struct KokoActivityBundle: WidgetBundle {
    var body: some Widget {
        CameraLiveActivity()
    }
}
