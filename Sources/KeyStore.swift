import Foundation
import Security
import LocalAuthentication

// The login keychain owns access control. Never persist the value in defaults,
// project files, task logs or command arguments.
struct OfficialKeyStore {
    typealias Query=[String:Any]
    // macOS login-keychain items can still prompt when a query only sets an
    // LAContext. Scope the legacy interaction flag to the synchronous read.
    // No item ACLs, system settings or other processes are modified.
    private static let accessLock=NSLock()
    private static func copyItem(_ query:Query,silent:Bool)->(OSStatus,Data?) {
        accessLock.withLock {
            var fields=query
            var wasAllowed:DarwinBoolean=false
            if silent {
                let context=LAContext()
                context.interactionNotAllowed=true
                fields[kSecUseAuthenticationContext as String]=context
                guard SecKeychainGetUserInteractionAllowed(&wasAllowed)==errSecSuccess,
                      SecKeychainSetUserInteractionAllowed(false)==errSecSuccess
                else {return (errSecInteractionNotAllowed,nil)}
            }
            defer {
                if silent {_=SecKeychainSetUserInteractionAllowed(wasAllowed.boolValue)}
            }
            var out:CFTypeRef?
            let status=SecItemCopyMatching(fields as CFDictionary,&out)
            return (status,out as? Data)
        }
    }
    struct Backend {
        var copy:(Query,Bool)->(OSStatus,Data?) = OfficialKeyStore.copyItem
        var add:(Query)->OSStatus = {q in accessLock.withLock{SecItemAdd(q as CFDictionary,nil)}}
        var update:(Query,Query)->OSStatus = {q,f in accessLock.withLock{SecItemUpdate(q as CFDictionary,f as CFDictionary)}}
        var remove:(Query)->OSStatus = {q in accessLock.withLock{SecItemDelete(q as CFDictionary)}}
    }
    struct Failure:LocalizedError {
        let code:OSStatus
        var errorDescription:String? {
            switch code {
            case errSecParam:
                return "请检查官方 API Key 是否完整，不能包含空格或换行。"
            case 100002, errSecCSStaticCodeNotFound:
                // Security can return UNIX ENOENT when the running executable
                // was moved or removed before the ACL was constructed.
                return "系统找不到所需文件（\(code)）。若应用刚更新，请退出并重新打开 SeekDive，再试一次。"
            case errSecUserCanceled:
                return "已取消钥匙串操作。"
            case errSecInteractionNotAllowed, errSecAuthFailed:
                return "钥匙串未允许访问（\(code)）。原密钥仍保留。"
            case errSecNotAvailable:
                return "凭据组件暂时不可用，请从完整的应用包启动。"
            case errSecNoDefaultKeychain, errSecNoSuchKeychain:
                return "未找到默认钥匙串（\(code)）。请在「钥匙串访问」中检查登录钥匙串。"
            case errSecDecode:
                return "无法核对已存的密钥，请重新保存。"
            default:
                return "钥匙串操作失败（\(code)）。请重新打开设置后重试。"
            }
        }
    }
    private let backend:Backend
    private let query:Query=[
        kSecClass as String:kSecClassGenericPassword,
        kSecAttrService as String:CredentialIdentity.host+".deepseek.official",
        kSecAttrAccount as String:"api.deepseek.com"
    ]
    init(backend:Backend=Backend()){self.backend=backend}
    func load(userInitiated:Bool=false) throws -> String? {
        var q=query
        q[kSecReturnData as String]=true
        q[kSecMatchLimit as String]=kSecMatchLimitOne
        let (status,bytes)=backend.copy(q,!userInitiated)
        if status==errSecItemNotFound {return nil}
        guard status==errSecSuccess else {throw Failure(code:status)}
        guard let bytes,let key=String(data:bytes,encoding:.utf8),!key.isEmpty else {throw Failure(code:errSecDecode)}
        return key
    }
    func save(_ input:String) throws {
        let key=input.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !key.isEmpty,key.utf8.count<=1024,!key.contains(where:{$0.isWhitespace}),
              key.rangeOfCharacter(from:.controlCharacters)==nil else {throw Failure(code:errSecParam)}
        let fields=[kSecValueData as String:Data(key.utf8)]
        var status=backend.update(query,fields)
        if status==errSecItemNotFound {
            var q=query
            q[kSecAttrLabel as String]="SeekDive · DeepSeek 官方 API Key"
            q[kSecValueData as String]=fields[kSecValueData as String]
            status=backend.add(q)
            if status==errSecDuplicateItem {status=backend.update(query,fields)}
        }
        guard status==errSecSuccess else {throw Failure(code:status)}
        // Do not dismiss the secure field or claim success on an unreadable write.
        guard try load(userInitiated:true)==key else {throw Failure(code:errSecDecode)}
    }
    func forget() throws {
        let status=backend.remove(query)
        guard status==errSecSuccess || status==errSecItemNotFound else {throw Failure(code:status)}
    }
}
