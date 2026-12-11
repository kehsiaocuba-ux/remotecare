import CoreMedia
import RemoteCareKit
import ReplayKit

/// Broadcast Upload Extension: runs only while the user is broadcasting.  It opens its own
/// connection to the console (appearing as "<device> (screen broadcast)") and streams frames.
final class SampleHandler: RPBroadcastSampleHandler {
    private var client: AgentClient?
    private var broadcaster: ScreenBroadcaster?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let config = AgentConfig()
        guard config.isConfigured else {
            finishBroadcastWithError(NSError(domain: "RemoteCare", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Open the RemoteCare app and enroll this device first."]))
            return
        }
        let c = AgentClient(config: config, role: .screenBroadcast)
        broadcaster = ScreenBroadcaster(client: c)
        client = c
        c.start()
    }

    override func broadcastFinished() {
        client?.stop()
        client = nil
        broadcaster = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        if sampleBufferType == .video {
            broadcaster?.offer(sampleBuffer)
        }
    }
}
