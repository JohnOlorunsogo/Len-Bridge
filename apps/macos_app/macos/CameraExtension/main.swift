import CoreMediaIO
import Foundation

let providerSource = LensBridgeExtensionProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
