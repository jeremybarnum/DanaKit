//
//  DanaKitWatchPlugin.swift
//  DanaKit
//
//  The watch loads this kit at run time, as the phone loads its plugins: this is the DanaKit-watchOS bundle's principal
//  class. The phone's plugin (DanaKitPlugin) brings the pump manager's screens; the watch has none.
//

#if os(watchOS)
import Foundation
import LoopKit

@objc(DanaKitWatchPlugin)
final class DanaKitWatchPlugin: NSObject, PumpManagerPlugin {
    var pumpManagerType: PumpManager.Type? { DanaKitPumpManager.self }
}
#endif
