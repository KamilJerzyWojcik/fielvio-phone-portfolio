import Foundation

@main struct CallServiceContractChecks {
    static func main() {
        precondition(CallServiceEndpoint.validate("https://calls.example.com")?.absoluteString == "https://calls.example.com")
        for rejected in ["http://calls.example.com", "https://user:secret@example.com", "https://example.com/path", "https://example.com?token=x", "https://example.com/#x", ""] {
            precondition(CallServiceEndpoint.validate(rejected) == nil, rejected)
        }
        precondition(CallGatewayMessage.decode(Data(#"{"type":"state","state":"connected"}"#.utf8)) == .state(.connected))
        precondition(CallGatewayMessage.decode(Data(#"{"type":"state","state":"surprise"}"#.utf8)) == nil)
        precondition(CallGatewayMessage.decode(Data(#"{"type":"state","state":"ended","terminationConfirmed":true}"#.utf8)) == .termination(confirmed: true))
        precondition(CallGatewayMessage.decode(Data(#"{"type":"state","state":"ended"}"#.utf8)) == .termination(confirmed: false))
        precondition(CallGatewayMessage.decode(Data(#"{"type":"audio","payload":"AAE="}"#.utf8)) == .audio(Data([0,1])))
        precondition(CallGatewayMessage.decode(Data(#"{"type":"audio","payload":"AA=="}"#.utf8)) == nil)
        precondition(CallGatewayMessage.decode(Data(#"{"type":"audio","payload":"not base64"}"#.utf8)) == nil)
        precondition(CallGatewayMessage.decode(Data(#"{"type":"error","code":"DESTINATION_NOT_ALLOWED"}"#.utf8)) == .failure("DESTINATION_NOT_ALLOWED"))
        print("PASS: call endpoint and bounded audio wire contract")
    }
}
