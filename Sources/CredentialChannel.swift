import Foundation
import Security

// A private embedded service. No globally registered Mach port, arbitrary
// keychain queries, network endpoints or command-line credential transport.
@objc(SeekDiveCredentialChannel)
protocol CredentialChannel {
    func read(_ interactive:Bool, reply:@escaping (Int32,Data?)->Void)
    func save(_ bytes:Data, reply:@escaping (Int32)->Void)
    func remove(reply:@escaping (Int32)->Void)
}

#if !CREDENTIAL_SERVICE
struct ApplicationKeyStore {
    private final class Result: @unchecked Sendable {
        var code=errSecNotAvailable
        var data:Data?
    }
    private func request(_ work:(CredentialChannel,Result)->Void) throws ->Data? {
        let connection=NSXPCConnection(serviceName:CredentialIdentity.service)
        connection.setCodeSigningRequirement(CredentialIdentity.requirement(CredentialIdentity.service))
        connection.remoteObjectInterface=NSXPCInterface(with:CredentialChannel.self)
        connection.resume()
        defer {connection.invalidate()}
        let result=Result()
        guard let remote=connection.synchronousRemoteObjectProxyWithErrorHandler({_ in}) as? CredentialChannel
        else {throw OfficialKeyStore.Failure(code:errSecNotAvailable)}
        work(remote,result)
        guard result.code==errSecSuccess else {throw OfficialKeyStore.Failure(code:result.code)}
        return result.data
    }
    func load(userInitiated:Bool=false) throws -> String? {
        let bytes=try request { remote,result in
            remote.read(userInitiated) {status,data in result.code=status;result.data=data}
        }
        guard let bytes else {return nil}
        guard let text=String(data:bytes,encoding:.utf8),!text.isEmpty else {throw OfficialKeyStore.Failure(code:errSecDecode)}
        return text
    }
    func save(_ input:String) throws {
        _=try request { remote,result in remote.save(Data(input.utf8)){result.code=$0} }
    }
    func forget() throws {
        _=try request { remote,result in remote.remove{result.code=$0} }
    }
}
#endif
