#if targetEnvironment(simulator)
import SwiftUI

/// Simulator-only UI test host. No microphone, fake transcription in the test target only.
/// This file is excluded from all phone builds and the team product module.
@main struct ReviewHost: App {
    @StateObject var model = MeetingProduct(
        engine:"Simulator test", availability:"Test data only · no microphone",
        generator:{ rows in
            let input = LocalBrief.cleanTurns(rows)
            return LocalBrief.assemble(input,nil,reason:"Test transcript")
        })
    @State private var installed = false

    var body: some Scene {
        WindowGroup {
            VStack(spacing:0) {
                Text("SIMULATOR TEST  ·  FICTIONAL MEETING")
                    .font(.caption2.bold()).tracking(1.3).frame(maxWidth:.infinity).padding(.vertical,5)
                    .foregroundStyle(.white).background(Color.indigo)
                MeetingScreen(model:model)
            }
            .task {
                guard !installed else { return }
                installed = true
                let product = model
                product.count = 3
                product.connect(start:{ [weak product] id,_ in
                    guard let product else { return }
                    product.recordingBegan(id)
                    product.display(id,sequence:1,seconds:36,level:0.14,caption:"Friday nahi, Monday. Approval is still pending.")
                },stop:{ [weak product] id in
                    guard let product else { return }
                    let conversation = [
                        ("A","Could you send the supplier quote?"),("B","Yes, I’ll send the supplier quote by Friday."),
                        ("C","I will review the cost sheet on Thursday at 10 am."),
                        ("A","The Jaipur-only pilot is confirmed with a budget of ₹50,000."),
                        ("C","Friday?"),("B","Friday nahi, Monday."),("C","Approval is still pending."),
                        ("A","Let’s drop the airport kiosk."),("?","Verifying the signage has no owner or date.")
                    ]
                    let rows = conversation.enumerated().map { i,row in
                        ReviewLine(id:"test-\(i+1)",start:Double(i*4),end:Double(i*4+3),text:row.1,person:row.0)
                    }
                    product.present(id,rows:rows,duration:36,configuration:"Simulator · no speech model",inputRevision:"mock")
                },clear:{ _ in })
                // Each development launch can render a particular real screen state.
                let mode = CommandLine.arguments.last ?? ""
                guard ["live","results","edit","history"].contains(mode) else { return }
                product.start()
                if mode == "live" { return }
                product.stop()
                if mode == "edit" {
                    product.rename("B",to:"Taylor")
                    product.relabel(5,as:"?")
                }
                if mode == "history" {
                    for _ in 0..<70 where product.notesBusy { try? await Task.sleep(for:.milliseconds(40)) }
                    product.ready()
                }
            }
        }
    }
}
#endif
