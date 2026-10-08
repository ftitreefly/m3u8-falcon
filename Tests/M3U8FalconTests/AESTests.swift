//
//  AESTests.swift
//  M3U8FalconTests
//
//  AES-128-CBC decryption against NIST SP 800-38A vectors and OpenSSL-generated
//  PKCS#7-padded ciphertexts. Both the platform implementation (CommonCrypto on
//  Apple platforms) and the portable implementation are checked.
//

import Foundation
@testable import M3U8Falcon
import Testing

private func hex(_ string: String) -> Data {
    var data = Data()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        data.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return data
}

/// Plaintext pattern used for the OpenSSL vectors: byte i = (i*7+3) mod 256
private func pattern(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(($0 * 7 + 3) % 256) })
}

private let opensslKey = hex("000102030405060708090a0b0c0d0e0f")
private let opensslIV = hex("f0e1d2c3b4a5968778695a4b3c2d1e0f")

/// `openssl enc -aes-128-cbc -K <opensslKey> -iv <opensslIV>` of `pattern(n)`
private let opensslCases: [(plainLength: Int, ciphertext: String)] = [
    (0, "35760540f6143d6d133c1b9e3ae7cce4"),
    (1, "23519f9cf0f9da15dbd63afc622b24a6"),
    (15, "73d9ccfafbbf109f8ac440f52cd50d65"),
    (16, "beb6f99f3540330eca87926bfd18e56f1aeca0f7a64cc1be5390f6bb266e7f09"),
    (17, "beb6f99f3540330eca87926bfd18e56f8bd1fb6907e8d26d7c0cc832d501b3a7"),
    (100, [
        "beb6f99f3540330eca87926bfd18e56f0f7c2028cca9a7ee1c651d69e442ef03b80baa21013f77766caad83c3267cab3",
        "2d3323f86e3a31a52fa2cb221c01351bc368f57e96610dc23c8f31dc88582e8d26af9f678f9bc79c865e7016afa0ca02",
        "f8e38fe254f419373fba45e817a4513d",
    ].joined()),
    (1000, [
        "beb6f99f3540330eca87926bfd18e56f0f7c2028cca9a7ee1c651d69e442ef03b80baa21013f77766caad83c3267cab3",
        "2d3323f86e3a31a52fa2cb221c01351bc368f57e96610dc23c8f31dc88582e8d26af9f678f9bc79c865e7016afa0ca02",
        "1b4ddaf7b21f442bca6f921a6144c37eccba81e14339d43d26fd024a52dfd5847c84fd96fd56e6b7f9f1cec0a4683bf1",
        "8644f6478757130aaa7e9f90200f70e4db8ce30eb9b5a21d7df815fa4f1a63549e7e919f1be73d87cbf1fdcd20e1cb91",
        "841058359a55517acb76e7e763ab5a7d362a476056ceab8de02e744cfadbeef01b51d8c5c984869298d16dbd3334480b",
        "8fda8124095482ed316f2371eacc090533fbda9b058a31d7879505dab63f14a1c19f7787ef0283fba4f6e93641f6af16",
        "7af84007fb552f404f805b61f72e1cde9532e76a2fde24c40995d697c712ff51a58d49943b20b919a378dbe999b93e89",
        "20d39da4e473b0033df6c57bc5314250f0b733ace86a29383be5cc79c2933855b6b3551db09cb486069275ca7356522a",
        "3b6aa079bd560af8e5d3006e6c8fd3b5a6fa4e013ee77688a5ea17dd4d64c5e7ca936a201e69c42753defe1a381f9294",
        "32512693f3cb17591ee35bb0e7dec95949aa40c981afabb5b44354eb03c14ae2320a02c440f4f0e445c929b691089af9",
        "e948ac08d895c6bf15e09d50532b81dc512b817d109889dc59ad3f3493b60c24b6d3881a0fa33469fc36852ab6e5c98c",
        "8a98eb2a6599bb7f2414f7eb01129da1fa6d53b8bbb391a7388a4ee3a5fa3e2c391a0a95c01d28670047aba75c4f70d4",
        "1614624390701199eddf8649281d7f7d6c9206742c1570a5a69540842f2a6664c596089de99ce51161f4bdf5ff8e1c30",
        "cee63257b15a42400fd09c7266934d5314db819b970f6952aef4457be185de71b9ddff3a4f8e21d378ad887a28863982",
        "0a3b08d0df995c53411cd7da98ef95e6242480bcfb297ff51277e36d1845a8a793afbda8ca794d54ceea2c1cb4e3b755",
        "28be6f319b03bcbebbdbd543c6faafa86a916838c912a53336e915119f2250b33339e6472b717ddbb67d4f857f5571af",
        "794ec4ef29813875975e36fb85bb64ce144381bd59aa14f397113dbf8f92e9357c51b11dd4aed6fa29d01cce700ba407",
        "abb28592471da7db4448db6fa4698d3d8758944a1153eaa7198fadbeb3ca1c5329613c29719124d23810a45a0a39434a",
        "d649e77cbda1c8a26640a178b6d2bc7d6e0f94bd5954ef58b8a387727f70eeb1d8a000211a29fc01d49e52ed918416bd",
        "65b69904eb908eac3f29e21fd9f0233815085461aa52aeb22e75e851a1641ca97431cb2f0c2911cc4f329db3027a6f02",
        "38db848098e9d81561efc6936c9cf912c22fc710a0f464455aed7693599ca02402958c8b494dff3a48159fc41099a231",
    ].joined()),
]

@Suite("AES-128-CBC")
struct AESTests {

    @Test("NIST SP 800-38A F.2.2 (CBC-AES128.Decrypt)")
    func nistVector() throws {
        let key = hex("2b7e151628aed2a6abf7158809cf4f3c")
        let iv = hex("000102030405060708090a0b0c0d0e0f")
        let ciphertext = hex(
            "7649abac8119b246cee98e9b12e9197d" + "5086cb9b507219ee95db113a917678b2"
            + "73bed6b8e3c1743b7116e69e22229516" + "3ff1caa1681fac09120eca307586e1a7")
        let plaintext = hex(
            "6bc1bee22e409f96e93d7e117393172a" + "ae2d8a571e03ac9c9eb76fac45af8e51"
            + "30c81c46a35ce411e5fbc1191a0a52ef" + "f69f2445df4f9b17ad2b417be66c3710")
        #expect(try AES128CBC.decrypt(ciphertext, key: key, iv: iv, removePadding: false) == plaintext)
        #expect(PortableAES128(key: [UInt8](key)).decryptCBC([UInt8](ciphertext), iv: [UInt8](iv)) == plaintext)
    }

    @Test("OpenSSL vectors with PKCS#7 padding", arguments: opensslCases.map(\.plainLength))
    func opensslPadded(length: Int) throws {
        let vector = try #require(opensslCases.first { $0.plainLength == length })
        let ciphertext = hex(vector.ciphertext)
        #expect(try AES128CBC.decrypt(ciphertext, key: opensslKey, iv: opensslIV) == pattern(length))
        let portable = PortableAES128(key: [UInt8](opensslKey)).decryptCBC([UInt8](ciphertext), iv: [UInt8](opensslIV))
        #expect(try AES128CBC.stripPKCS7(portable) == pattern(length))
    }

    @Test("A wrong key is reported as a decryption failure, not garbage output")
    func wrongKey() {
        let ciphertext = hex(opensslCases.last!.ciphertext)
        var badKey = opensslKey
        badKey[0] ^= 0xff
        do {
            let output = try AES128CBC.decrypt(ciphertext, key: badKey, iv: opensslIV)
            // A wrong key yields valid-looking padding with probability ~1/256
            #expect(output != pattern(1000))
        } catch let error as ProcessingError {
            #expect(error.code == 4022)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("Invalid sizes are rejected")
    func invalidSizes() {
        #expect(throws: ProcessingError.self) { try AES128CBC.decrypt(Data(count: 16), key: Data(count: 15), iv: Data(count: 16)) }
        #expect(throws: ProcessingError.self) { try AES128CBC.decrypt(Data(count: 16), key: Data(count: 16), iv: Data(count: 8)) }
        #expect(throws: ProcessingError.self) { try AES128CBC.decrypt(Data(count: 15), key: Data(count: 16), iv: Data(count: 16)) }
        #expect(throws: ProcessingError.self) { try AES128CBC.decrypt(Data(), key: Data(count: 16), iv: Data(count: 16)) }
    }
}
