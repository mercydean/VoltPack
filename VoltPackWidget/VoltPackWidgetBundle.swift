import SwiftUI
import WidgetKit

@main
struct VoltPackWidgetBundle: WidgetBundle {
    var body: some Widget {
        VoltPackWidget()
        BatteryLiveActivityWidget()
    }
}
