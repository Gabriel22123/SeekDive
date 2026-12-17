import Foundation

@main struct ModelPrivacyTest {
    static func main() throws {
        let key="memory-only-fixture"
        let encoded="gh"+"p_"+String(repeating:"A",count:35)
        let block="-----BEGIN "+"PRIVATE KEY-----\nsample\n-----END "+"PRIVATE KEY-----"
        let cases=[
            ("find "+key,key),
            (#"{"password":"sample text with spaces","other":42}"#,"sample"),
            ("token = sample value","sample"),
            ("验证码为 12 34 56","34"),
            ("verification code is 492001","492001"),
            ("Authorization: Bearer sample.abc","sample"),
            ("private material\n"+block,"sample"),
            ("a\n"+String(block.prefix(35)),"sample"),
            ("open "+encoded,encoded),
            ("/"+"Users"+"/example/Documents","example")
        ]
        let image=Observation(png:Data(),demo:false)
        for (text,marker) in cases {
            let safe=ModelTextPrivacy.sanitized(text,key:key)
            precondition(safe.contains(ModelTextPrivacy.hidden) && !safe.contains(marker))
            precondition(ModelTextPrivacy.sanitized(safe,key:key)==safe)
            do {
                _=try DeepSeek.request(image,text,key)
                preconditionFailure("Private subquery was accepted")
            } catch is Issue {}
        }
        let normal="Read the selected option at 09:15 and check the next step"
        try ModelTextPrivacy.validate(normal,key:key)
        try ModelTextPrivacy.validate("Show basic settings for task-123456789012345",key:key)
        let request=try DeepSeek.request(image,normal,key)
        precondition(request.value(forHTTPHeaderField:"Authorization")=="Bearer "+key)
        let body=String(decoding:request.httpBody!,as:UTF8.self)
        precondition(!body.contains(key) && body.contains(normal))
        print("OK model text privacy, sensitive subqueries rejected, regular task preserved")
    }
}
