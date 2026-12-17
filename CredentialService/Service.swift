import Foundation
import Security

private final class Credentials:NSObject,CredentialChannel {
    private let store:OfficialKeyStore
    override init() {
        store=OfficialKeyStore()
        super.init()
    }
    private func status(_ operation:()throws->Void)->OSStatus {
        do {try operation();return errSecSuccess}
        catch let failure as OfficialKeyStore.Failure {return failure.code}
        catch {return errSecInternalComponent}
    }
    func read(_ interactive:Bool,reply:@escaping (Int32,Data?)->Void) {
        var result:Data?
        let code=status {
            if let value=try store.load(userInitiated:interactive) {result=Data(value.utf8)}
        }
        reply(code,result)
    }
    func save(_ bytes:Data,reply:@escaping (Int32)->Void) {
        guard let key=String(data:bytes,encoding:.utf8) else {reply(errSecParam);return}
        reply(status {try store.save(key)})
    }
    func remove(reply:@escaping (Int32)->Void) {reply(status {try store.forget()})}
}

@main private final class Service:NSObject,NSXPCListenerDelegate {
    static func main() {
        let listener=NSXPCListener.service()
        let server=Service()
        listener.delegate=server
        withExtendedLifetime(server) {listener.resume()}
    }
    func listener(_ listener:NSXPCListener,shouldAcceptNewConnection connection:NSXPCConnection)->Bool {
        connection.setCodeSigningRequirement(CredentialIdentity.requirement(CredentialIdentity.host))
        connection.exportedInterface=NSXPCInterface(with:CredentialChannel.self)
        connection.exportedObject=Credentials()
        connection.resume()
        return true
    }
}
